/**
 * marketplace-bundle: zip bundles for the marketplace.
 *   POST /marketplace-bundle/upload    raw zip (application/zip), ?skip_review=1, optional x-boss-setup-message
 *                                      (base64 UTF-8, skills only)                 -> precheck, store, marketplace_submit_bundle
 *   POST /marketplace-bundle/download  {slug, agent[, auto_install]}                 -> marketplace_install_v2 (or marketplace_auto_install_fetch when auto_install) + signed URL
 *   POST /marketplace-bundle/review    {version_id}                               -> signed URL for the creator or a platform reader
 *   POST /marketplace-bundle/previews  {slugs}                                    -> {previews: [{slug, version, preview}]}, the colours of live theme listings; not an install
 *   POST /marketplace-bundle/logo      raw image/svg+xml or image/png, ?slug=     -> cleaned (logo.ts), then marketplace_logo_submit; waits for review
 * Every answer is JSON. Errors are {error, message} with a 4xx/5xx; zip contents and stack traces are never echoed.
 */
import { validateBundle } from "./zip.ts";
import { BundleError, setupMessageFromHeader } from "./manifest.ts";
import type { ThemePackage } from "./theme.ts";
import { cleanLogo, LogoError, type LogoMime, MAX_LOGO_UPLOAD } from "./logo.ts";

export const MAX_BYTES = 10 * 1024 * 1024;
/** Past this an oversized upload is cut off rather than drained. */
const DRAIN_LIMIT = 64 * 1024 * 1024;
const SLUG = /^[a-z0-9][a-z0-9-]{1,46}$/;
const ROUTES = ["upload", "download", "review", "previews", "logo"];
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export interface PrecheckArgs {
  userId: string;
  manifest: unknown;
  skipReview: boolean;
}

export interface SubmitArgs {
  userId: string;
  manifest: unknown;
  path: string;
  sha256: string;
  size: number;
  skipReview: boolean;
  /** The publisher's set-up message for installers, normalised; null when none. */
  setupMessage: string | null;
}

export interface LogoArgs {
  userId: string;
  slug: string;
  mime: LogoMime;
  /** Our own copy of the picture, base64. */
  data: string;
  sha256: string;
  mono: boolean;
}

/** Everything the function needs from the outside world, so the handler is testable without a stack. */
export interface Deps {
  /** The caller's user id from their JWT, or null. */
  user(jwt: string): Promise<string | null>;
  /** marketplace_flags() (public). */
  flags(): Promise<{ bundles: boolean }>;
  /** marketplace_bundle_precheck as the service role: {error} or {}. Nothing is stored before it passes. */
  precheck(a: PrecheckArgs): Promise<Record<string, unknown>>;
  /** Stores bundles/<user id>/<sha256>.zip in the private bucket without overwriting. */
  put(path: string, bytes: Uint8Array): Promise<"created" | "exists">;
  /** Deletes a stored bundle with the service role (cleanup of an object this request created). */
  remove(path: string): Promise<void>;
  /** marketplace_submit_bundle as the service role. Returns the RPC's JSON. */
  submit(a: SubmitArgs): Promise<Record<string, unknown>>;
  /**
   * marketplace_install_v2 as the user (anon key + the user's JWT). With autoInstall it calls
   * marketplace_auto_install_fetch(slug, agent) instead: same JSON, nothing recorded or counted.
   */
  install(
    jwt: string,
    slug: string,
    agent: string | null,
    autoInstall: boolean,
  ): Promise<Record<string, unknown>>;
  /** A 120 second download URL for a stored bundle. */
  sign(path: string): Promise<string>;
  /** marketplace_bundle_access as the service role: the path, or null. */
  access(userId: string, versionId: string): Promise<string | null>;
  /** marketplace_theme_bundles as the service role: the live bundle of each theme listing. */
  themes(slugs: string[]): Promise<ThemeBundle[]>;
  /** A stored bundle's bytes, read with the service role. */
  read(path: string): Promise<Uint8Array>;
  /** marketplace_logo_submit as the service role. Returns the RPC's JSON. */
  submitLogo(a: LogoArgs): Promise<Record<string, unknown>>;
}

export interface ThemeBundle {
  slug: string;
  version: number;
  path: string;
}

/** The caller has no right to the thing they asked for. */
export class Unauthorized extends Error {}

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Allow-Headers":
    "authorization, apikey, content-type, x-client-info, x-boss-setup-message",
};

function json(status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}
const fail = (status: number, error: string, message: string) => json(status, { error, message });

const MESSAGES: Record<string, string> = {
  bundles_disabled: "Bundles are turned off.",
  http_connectors_disabled: "HTTP connectors are turned off.",
  script_connectors_disabled: "Script connectors are turned off.",
  restricted_disabled: "Listings restricted to agents are turned off.",
  unknown_agent: "A listed agent does not exist.",
  agent_restriction_not_allowed: "You may not restrict a listing to one of those agents.",
  agent_not_allowed: "This listing cannot be installed in this agent.",
  review_required: "Script connectors always wait for review.",
  review_skip_not_allowed: "You may not skip review.",
  not_found: "No such listing.",
  slug_taken: "That name belongs to another publisher.",
  kind_mismatch: "That name is already used by a listing of the other kind.",
  listing_suspended: "That listing is suspended.",
  submission_rate_limited: "Too many submissions today. Try again tomorrow.",
  invalid_bundle: "The bundle is not valid.",
  invalid_manifest: "boss.json is not valid.",
  bundle_too_large: "The bundle is too large.",
  invalid_category: "That category does not exist.",
  invalid_tag: "A tag is not valid.",
  too_many_tags: "At most 8 tags.",
  connector_requires_public_https: "Connector hosts must be public https hosts.",
  invalid_connector: "The connector settings are not valid.",
  invalid_theme: "theme.json is not a valid Max theme.",
  invalid_setup_message:
    "The set-up message must be plain text of at most 1000 characters, and only skills have one.",
  not_a_connector: "Only connectors have a logo.",
  logo_rate_limited: "Too many logo changes today. Try again tomorrow.",
  logo_too_large: "The logo file must be at most 256 KB.",
  logo_type: "The logo must be an SVG or a PNG file.",
  logo_unchanged: "That logo is already in use.",
};
const message = (code: string) => MESSAGES[code] ?? "The request was refused.";

/** HTTP status for a refusal code from the database. */
export function statusFor(code: string): number {
  if (["slug_taken", "kind_mismatch", "listing_suspended", "logo_unchanged"].includes(code)) {
    return 409;
  }
  if (code === "submission_rate_limited" || code === "logo_rate_limited") return 429;
  if (code === "not_found") return 404;
  if (code === "agent_not_allowed" || code.endsWith("_disabled")) return 403;
  if (
    ["review_skip_not_allowed", "agent_restriction_not_allowed", "review_required"].includes(code)
  ) return 403;
  if (code === "bundle_too_large" || code === "logo_too_large") return 413;
  if (code === "logo_type") return 415;
  return 400;
}

function bearer(req: Request): string | null {
  const m = /^Bearer\s+([A-Za-z0-9._~+/-]+=*)$/.exec(req.headers.get("authorization") ?? "");
  return m ? m[1] : null;
}

/** Reads the body up to `max` bytes; null when it is larger. */
async function readCapped(req: Request, max = MAX_BYTES): Promise<Uint8Array | null> {
  const declared = Number(req.headers.get("content-length") ?? "");
  const over = Number.isFinite(declared) && declared > max;
  if (!req.body) return over ? null : new Uint8Array(0);
  const reader = req.body.getReader();
  const chunks: Uint8Array[] = [];
  let n = 0;
  // An oversized body is drained, not cancelled: the edge runtime sends no reply while the request body is unread.
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    n += value.length;
    if (n > DRAIN_LIMIT) {
      reader.cancel().catch(() => {});
      return null;
    }
    if (n <= max) chunks.push(value);
  }
  if (over || n > max) return null;
  const out = new Uint8Array(n);
  let o = 0;
  for (const c of chunks) {
    out.set(c, o);
    o += c.length;
  }
  return out;
}

async function sha256Hex(b: Uint8Array): Promise<string> {
  const d = new Uint8Array(await crypto.subtle.digest("SHA-256", b as unknown as BufferSource));
  return [...d].map((x) => x.toString(16).padStart(2, "0")).join("");
}

function encodeBase64(b: Uint8Array): string {
  let s = "";
  for (let i = 0; i < b.length; i += 8192) s += String.fromCharCode(...b.subarray(i, i + 8192));
  return btoa(s);
}

async function readJson(req: Request): Promise<Record<string, unknown> | null> {
  const raw = await readCapped(req);
  if (!raw || raw.length > 4096) return null;
  try {
    const v = JSON.parse(new TextDecoder().decode(raw));
    return v && typeof v === "object" && !Array.isArray(v) ? v as Record<string, unknown> : null;
  } catch {
    return null;
  }
}

function refusal(r: Record<string, unknown>): Response | null {
  if (typeof r.error !== "string") return null;
  return fail(statusFor(r.error), r.error, message(r.error));
}

/** Most themes one /previews call answers, and how many bundles it reads at once. */
export const MAX_PREVIEWS = 50;
const READS = 4;
/** Previews kept per warm instance. A path names the bundle's hash, so an entry never goes stale. */
const CACHED = 500;

export function createApp(deps: Deps): (req: Request) => Promise<Response> {
  const seen = new Map<string, ThemePackage["preview"]>();

  async function preview(path: string): Promise<ThemePackage["preview"] | null> {
    const kept = seen.get(path);
    if (kept) return kept;
    try {
      const p = validateBundle(await deps.read(path)).theme?.preview ?? null;
      if (p) {
        if (seen.size >= CACHED) seen.delete(seen.keys().next().value!);
        seen.set(path, p);
      }
      return p;
    } catch (e) {
      // One unreadable bundle costs its own preview, never the others'.
      console.error("marketplace-bundle", "previews", e instanceof Error ? e.name : "error");
      return null;
    }
  }

  async function previews(req: Request, jwt: string): Promise<Response> {
    if (!(await deps.user(jwt))) return fail(401, "unauthorized", "Sign in again.");
    const slugs = (await readJson(req))?.slugs;
    if (
      !Array.isArray(slugs) || slugs.length > MAX_PREVIEWS ||
      !slugs.every((s) => typeof s === "string" && SLUG.test(s))
    ) {
      return fail(400, "invalid_request", `slugs: at most ${MAX_PREVIEWS} listing names.`);
    }
    const found = slugs.length ? await deps.themes([...new Set(slugs as string[])]) : [];
    const out: { slug: string; version: number; preview: ThemePackage["preview"] }[] = [];
    for (let i = 0; i < found.length; i += READS) {
      const batch = found.slice(i, i + READS);
      const got = await Promise.all(batch.map((t) => preview(t.path)));
      batch.forEach((t, n) => {
        const p = got[n];
        if (p) out.push({ slug: t.slug, version: t.version, preview: p });
      });
    }
    return json(200, { previews: out });
  }

  async function upload(req: Request, jwt: string, url: URL): Promise<Response> {
    const userId = await deps.user(jwt);
    if (!userId) return fail(401, "unauthorized", "Sign in again.");
    if (!(req.headers.get("content-type") ?? "").toLowerCase().startsWith("application/zip")) {
      return fail(415, "invalid_bundle", "Send the bundle as application/zip.");
    }
    // Refuse before storing anything when bundles are off.
    if (!(await deps.flags()).bundles) {
      return fail(403, "bundles_disabled", message("bundles_disabled"));
    }
    const bytes = await readCapped(req);
    if (!bytes) return fail(413, "bundle_too_large", message("bundle_too_large"));
    let manifest: unknown;
    let setupMessage: string | null;
    try {
      manifest = validateBundle(bytes).manifest;
      setupMessage = setupMessageFromHeader(req.headers.get("x-boss-setup-message"));
      if (setupMessage !== null && (manifest as { kind?: unknown }).kind !== "skill") {
        throw new BundleError("invalid_setup_message", "setup message: skills only");
      }
    } catch (e) {
      if (e instanceof BundleError) return fail(statusFor(e.code), e.code, e.message);
      return fail(400, "invalid_bundle", message("invalid_bundle"));
    }
    const skipReview = url.searchParams.get("skip_review") === "1";
    // Every refusal that does not need the object comes first: a refused upload stores nothing.
    const pre = await deps.precheck({ userId, manifest, skipReview });
    const early = refusal(pre);
    if (early) return early;
    const sha = await sha256Hex(bytes);
    // Per user, so removing this request's object can never race another user's identical upload.
    const path = `bundles/${userId}/${sha}.zip`;
    const stored = await deps.put(path, bytes);
    const r = await deps.submit({
      userId,
      manifest,
      path,
      sha256: sha,
      size: bytes.length,
      skipReview,
      setupMessage,
    });
    const refused = refusal(r);
    if (refused && stored === "created") {
      try {
        await deps.remove(path);
      } catch {
        console.error("marketplace-bundle", "upload", "cleanup failed");
      }
    }
    return refused ?? json(200, r);
  }

  async function download(req: Request, jwt: string): Promise<Response> {
    const body = await readJson(req);
    const slug = body?.slug;
    const agent = body?.agent ?? null;
    const autoInstall = body?.auto_install === true;
    if (
      typeof slug !== "string" || !SLUG.test(slug) ||
      (agent !== null && (typeof agent !== "string" || agent.length > 128)) ||
      (body?.auto_install !== undefined && typeof body.auto_install !== "boolean") ||
      (autoInstall && agent === null)
    ) {
      return fail(400, "invalid_request", "slug and agent are required.");
    }
    const r = await deps.install(jwt, slug, agent as string | null, autoInstall);
    const refused = refusal(r);
    if (refused) return refused;
    const path = typeof r.bundle_path === "string" ? r.bundle_path : null;
    return json(200, path ? { ...r, url: await deps.sign(path) } : r);
  }

  async function review(req: Request, jwt: string): Promise<Response> {
    const userId = await deps.user(jwt);
    if (!userId) return fail(401, "unauthorized", "Sign in again.");
    const body = await readJson(req);
    const vid = body?.version_id;
    if (typeof vid !== "string" || !UUID.test(vid)) {
      return fail(400, "invalid_request", "version_id is required.");
    }
    const path = await deps.access(userId, vid);
    if (!path) return fail(403, "forbidden", "You cannot download that bundle.");
    return json(200, { url: await deps.sign(path) });
  }

  async function logo(req: Request, jwt: string, url: URL): Promise<Response> {
    const userId = await deps.user(jwt);
    if (!userId) return fail(401, "unauthorized", "Sign in again.");
    const slug = url.searchParams.get("slug") ?? "";
    if (!SLUG.test(slug)) return fail(400, "invalid_request", "slug is required.");
    const type = (req.headers.get("content-type") ?? "").split(";")[0].trim().toLowerCase();
    if (type !== "image/svg+xml" && type !== "image/png") {
      return fail(415, "logo_type", message("logo_type"));
    }
    const bytes = await readCapped(req, MAX_LOGO_UPLOAD);
    if (!bytes) return fail(413, "logo_too_large", message("logo_too_large"));
    try {
      const l = cleanLogo(bytes, type);
      const r = await deps.submitLogo({
        userId,
        slug,
        mime: l.mime,
        data: encodeBase64(l.bytes),
        sha256: await sha256Hex(l.bytes),
        mono: l.mono,
      });
      return refusal(r) ?? json(200, r);
    } catch (e) {
      if (e instanceof LogoError) return fail(statusFor(e.code), e.code, e.message);
      throw e;
    }
  }

  return async (req: Request): Promise<Response> => {
    if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS });
    const url = new URL(req.url);
    const parts = url.pathname.split("/").filter(Boolean);
    const at = parts.lastIndexOf("marketplace-bundle");
    const route = at >= 0 ? parts.slice(at + 1).join("/") : "";
    if (req.method !== "POST" || !ROUTES.includes(route)) {
      return fail(404, "not_found", "No such route.");
    }
    const jwt = bearer(req);
    if (!jwt) return fail(401, "unauthorized", "Sign in again.");
    try {
      if (route === "upload") return await upload(req, jwt, url);
      if (route === "download") return await download(req, jwt);
      if (route === "previews") return await previews(req, jwt);
      if (route === "logo") return await logo(req, jwt, url);
      return await review(req, jwt);
    } catch (e) {
      if (e instanceof Unauthorized) return fail(401, "unauthorized", "Sign in again.");
      console.error("marketplace-bundle", route, e instanceof Error ? e.name : "error");
      return fail(502, "service_unavailable", "Try again in a moment.");
    }
  };
}
