import { inflateSync, strFromU8 } from "fflate";

export const ENGINE_PLUGIN_ID = "ai.rever.boss.plugin.dynamic.max";
/**
 * An engine jar is ~40 MB today. The console publishes it wrapped in the agent's adapter (the engine plus ~100 KB of
 * persona) to the plugin store, whose uploads stop at 50 MiB: a bigger engine would import and then fail at publish,
 * so it is refused here, before anything is stored. Keep in step with the agent-engines bucket limit.
 */
export const MAX_ENGINE_BYTES = 49 * 1024 * 1024;

export class EngineCheckError extends Error {}

const SEMVER = /^\d+\.\d+\.\d+$/;
const PLUGIN_JSON = "META-INF/boss-plugin/plugin.json";
const SOURCE_PROPS = "META-INF/max-source.properties";
const TEMPLATE = "META-INF/agent-adapter-template.jar";
const CAPABILITIES = "META-INF/max-agent-capabilities.json";
/** A Max engine's central directory is ~1.2 MB (11.5k entries); anything far past that is not one. */
const MAX_CENTRAL_DIRECTORY = 16 * 1024 * 1024;

/**
 * Random access to a jar without holding it: the edge worker's memory cap ("Memory limit exceeded", 546
 * WORKER_RESOURCE_LIMIT) rules out buffering a 40 MB engine. `read` returns exactly `length` bytes at `offset`.
 */
export interface JarSource {
  size: number;
  read(offset: number, length: number): Promise<Uint8Array>;
}

export function bytesSource(bytes: Uint8Array): JarSource {
  return {
    size: bytes.length,
    read: (offset, length) => {
      if (offset < 0 || length < 0 || offset + length > bytes.length) return Promise.reject(new EngineCheckError("the engine is not a jar"));
      return Promise.resolve(bytes.subarray(offset, offset + length));
    },
  };
}

interface Entry { method: number; compressed: number; size: number; local: number }

const notJar = (): never => { throw new EngineCheckError("the engine is not a jar"); };
const u16 = (b: Uint8Array, o: number) => b[o] | (b[o + 1] << 8);
const u32 = (b: Uint8Array, o: number) => (b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24)) >>> 0;
const u64 = (b: Uint8Array, o: number) => {
  const v = u32(b, o) + u32(b, o + 4) * 2 ** 32;
  return Number.isSafeInteger(v) ? v : notJar();
};

async function readAt(src: JarSource, offset: number, length: number): Promise<Uint8Array> {
  if (offset < 0 || length < 0 || offset + length > src.size) notJar();
  const b = await src.read(offset, length);
  if (b.length !== length) notJar();
  return b;
}

/**
 * The central directory entries named in `wanted`, as the JVM sees the jar (it reads the central directory, not
 * the local headers). Reads only the end record and the directory, never the other entries' data. A wanted name
 * listed twice is refused: which copy a reader picks would be ambiguous.
 */
async function centralEntries(src: JarSource, wanted: Set<string>): Promise<Map<string, Entry>> {
  if (src.size < 22) notJar();
  const tailLen = Math.min(src.size, 22 + 0xffff);
  const tailStart = src.size - tailLen;
  const tail = await readAt(src, tailStart, tailLen);
  let e = -1;
  for (let i = tail.length - 22; i >= 0; i--) {
    if (u32(tail, i) === 0x06054b50 && i + 22 + u16(tail, i + 20) <= tail.length) { e = i; break; }
  }
  if (e < 0) notJar();
  let count = u16(tail, e + 10);
  let cdSize = u32(tail, e + 12);
  let cdOffset = u32(tail, e + 16);
  if (count === 0xffff || cdSize === 0xffffffff || cdOffset === 0xffffffff) {
    // Zip64: the locator sits just before the end record and points at the zip64 end record.
    const loc = await readAt(src, tailStart + e - 20, 20);
    if (u32(loc, 0) !== 0x07064b50) notJar();
    const z = await readAt(src, u64(loc, 8), 56);
    if (u32(z, 0) !== 0x06064b50) notJar();
    count = u64(z, 32);
    cdSize = u64(z, 40);
    cdOffset = u64(z, 48);
  }
  if (cdSize > MAX_CENTRAL_DIRECTORY || cdOffset + cdSize > src.size) notJar();
  const cd = await readAt(src, cdOffset, cdSize);
  const found = new Map<string, Entry>();
  let p = 0;
  for (let i = 0; i < count; i++) {
    if (p + 46 > cd.length || u32(cd, p) !== 0x02014b50) notJar();
    const nameLen = u16(cd, p + 28), extraLen = u16(cd, p + 30), commentLen = u16(cd, p + 32);
    if (p + 46 + nameLen + extraLen + commentLen > cd.length) notJar();
    const name = strFromU8(cd.subarray(p + 46, p + 46 + nameLen));
    if (wanted.has(name)) {
      if (found.has(name)) notJar();
      let compressed = u32(cd, p + 20), size = u32(cd, p + 24), local = u32(cd, p + 42);
      if (compressed === 0xffffffff || size === 0xffffffff || local === 0xffffffff) {
        // Zip64 extra field (0x0001): only the overflowing values, in this order.
        const extra = cd.subarray(p + 46 + nameLen, p + 46 + nameLen + extraLen);
        let x = 0;
        while (x + 4 <= extra.length && u16(extra, x) !== 0x0001) x += 4 + u16(extra, x + 2);
        if (x + 4 > extra.length) notJar();
        let f = x + 4;
        const next = () => {
          if (f + 8 > extra.length) notJar();
          const v = u64(extra, f);
          f += 8;
          return v;
        };
        if (size === 0xffffffff) size = next();
        if (compressed === 0xffffffff) compressed = next();
        if (local === 0xffffffff) local = next();
      }
      found.set(name, { method: u16(cd, p + 10), compressed, size, local });
    }
    p += 46 + nameLen + extraLen + commentLen;
  }
  return found;
}

/** An entry's bytes, or undefined past `max` (as before: an oversized entry counts as absent). */
async function entryBytes(src: JarSource, e: Entry | undefined, max: number): Promise<Uint8Array | undefined> {
  if (!e || e.size > max) return undefined;
  // Deflate grows incompressible data by a few bytes per block, never more than this.
  if (e.compressed > max + Math.ceil(max / 1000) + 1024) return undefined;
  const h = await readAt(src, e.local, 30);
  if (u32(h, 0) !== 0x04034b50) notJar();
  const data = await readAt(src, e.local + 30 + u16(h, 26) + u16(h, 28), e.compressed);
  if (e.method === 0) return e.compressed === e.size ? data : notJar();
  if (e.method !== 8) notJar();
  let out: Uint8Array;
  try {
    // One spare byte: an entry that inflates past its declared size is caught, and never grows the buffer.
    out = inflateSync(data, { out: new Uint8Array(e.size + 1) });
  } catch {
    return notJar();
  }
  return out.length === e.size ? out : notJar();
}

/** A Max-built engine jar, checked: Max's plugin id, a semver, its packed source at `expectCommit`, a pin-enforcing adapter template. */
export async function checkEngineJar(jar: JarSource, expectCommit: string): Promise<{ version: string; commit: string }> {
  const entries = await centralEntries(jar, new Set([PLUGIN_JSON, SOURCE_PROPS, TEMPLATE]));
  const pj = await entryBytes(jar, entries.get(PLUGIN_JSON), 64 * 1024);
  if (!pj) throw new EngineCheckError("the engine has no plugin.json");
  let manifest: { pluginId?: unknown; version?: unknown };
  try { manifest = JSON.parse(strFromU8(pj)); } catch { throw new EngineCheckError("the engine's plugin.json is not JSON"); }
  if (!manifest || manifest.pluginId !== ENGINE_PLUGIN_ID) throw new EngineCheckError("the jar is not a Max engine");
  if (typeof manifest.version !== "string" || !SEMVER.test(manifest.version)) throw new EngineCheckError("the engine has no plain version");
  const props = await entryBytes(jar, entries.get(SOURCE_PROPS), 64 * 1024);
  if (!props) throw new EngineCheckError("the engine does not carry its source");
  const commit = /^commit=([0-9a-f]{40})$/m.exec(strFromU8(props))?.[1];
  if (!commit || commit !== expectCommit) throw new EngineCheckError("the engine was not built from the claimed commit");
  const template = await entryBytes(jar, entries.get(TEMPLATE), 20 * 1024 * 1024);
  if (!template) throw new EngineCheckError("the engine carries no adapter template");
  let capabilities: unknown;
  try {
    const t = bytesSource(template);
    const caps = await entryBytes(t, (await centralEntries(t, new Set([CAPABILITIES]))).get(CAPABILITIES), 8191);
    capabilities = JSON.parse(strFromU8(caps!)).capabilities;
  } catch { capabilities = null; }
  if (!Array.isArray(capabilities) || !capabilities.includes("repo-engine-pin-v1")) {
    throw new EngineCheckError("rebase onto a newer Max: this adapter does not enforce repository engine pins");
  }
  return { version: manifest.version, commit };
}

export async function sha256Hex(bytes: Uint8Array): Promise<string> {
  const d = await crypto.subtle.digest("SHA-256", bytes as BufferSource);
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("");
}
