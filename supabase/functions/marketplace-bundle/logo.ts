/**
 * Connector logos. A publisher's file is never stored or served: it is read under a strict allowlist and written
 * again from scratch, so nothing the publisher put in it that is not a plain drawing can come out.
 *
 * SVG: shapes, groups, gradients, clips and masks only. Scripts, event handlers, links, embedded images, style
 * sheets, text, filters, entities and references outside the file are refused, not quietly stripped.
 * PNG: the pixels are decoded, fitted into a square of at most 128 px and encoded again. Metadata, colour profiles,
 * extra frames and anything after the image are gone.
 *
 * The Kotlin copy for connectors a person adds themselves is ConnectorLogo.kt in boss-plugin-max. Both are tested
 * against fixtures/logos.json: change them together.
 */
import { Unzlib, zlibSync } from "fflate";

/** What a publisher may send, and what is kept. */
export const MAX_LOGO_UPLOAD = 256 * 1024;
export const MAX_LOGO_BYTES = 64 * 1024;
const MAX_SIDE = 128;
const MIN_SOURCE = 16;
const MAX_SOURCE = 2048;
const MAX_RATIO = 3;
const MAX_ELEMENTS = 500;
const MAX_DEPTH = 32;
const MAX_ATTRIBUTES = 64;

export type LogoMime = "image/svg+xml" | "image/png";

export interface Logo {
  mime: LogoMime;
  bytes: Uint8Array;
  /** One neutral ink on nothing: drawn in the text colour, so it reads in light and dark. */
  mono: boolean;
}

export type LogoCode = "logo_type" | "logo_too_large" | "logo_unsafe" | "logo_invalid";

/** A refused file. The message is fixed text, never a piece of the file. */
export class LogoError extends Error {
  constructor(readonly code: LogoCode, message: string) {
    super(message);
  }
}
const unsafe = (m: string) => new LogoError("logo_unsafe", m);
const invalid = (m: string) => new LogoError("logo_invalid", m);

const PNG = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];

/** Reads an uploaded logo and returns our own copy of it. Throws LogoError. */
export function cleanLogo(input: Uint8Array, type?: string): Logo {
  if (input.length > MAX_LOGO_UPLOAD) {
    throw new LogoError("logo_too_large", "The logo file must be at most 256 KB.");
  }
  const png = PNG.every((b, i) => input[i] === b);
  const mime: LogoMime = png ? "image/png" : "image/svg+xml";
  if (type !== undefined && type !== mime) {
    throw new LogoError("logo_type", "The logo must be an SVG or a PNG file.");
  }
  return png ? cleanPng(input) : cleanSvg(input);
}

// SVG

const NUM = "[-+]?(?:\\d{1,9}(?:\\.\\d{0,12})?|\\.\\d{1,12})(?:[eE][-+]?\\d{1,2})?";
const NUMS = `${NUM}(?:[\\s,]+${NUM}){0,7}`;
const re = (s: string) => new RegExp(`^(?:${s})$`);
const NUMBER = re(NUM);
const LENGTH = re(`${NUM}(?:px|%)?`);
const LIST = re(`none|${NUM}(?:px|%)?(?:[\\s,]+${NUM}(?:px|%)?){0,15}`);
const PATH = /^[MmLlHhVvCcSsQqTtAaZz0-9eE.,+\-\s]*$/;
const POINTS = /^[0-9eE.,+\-\s]*$/;
const WORD = /^[a-zA-Z-]{1,24}$/;
const ID = /^[A-Za-z_][\w.:-]{0,63}$/;
const COLOUR = re(
  `#[0-9a-fA-F]{3,4}|#[0-9a-fA-F]{6}|#[0-9a-fA-F]{8}|[a-zA-Z]{3,24}|rgba?\\(\\s*${NUM}%?(?:[\\s,/]+${NUM}%?){2,3}\\s*\\)`,
);
const REF = /^url\(\s*(['"]?)#([A-Za-z_][\w.:-]{0,63})\1\s*\)$/;
const TRANSFORM = re(
  `\\s*(?:(?:matrix|translate|scale|rotate|skewX|skewY)\\(\\s*${NUMS}\\s*\\)[\\s,]*){0,8}`,
);

type Rule = (v: string) => boolean;
const is = (r: RegExp): Rule => (v) => r.test(v);
/** Attributes a CSS declaration may also set. */
const PRESENTATION: Record<string, Rule> = {
  "fill": is(COLOUR),
  "stroke": is(COLOUR),
  "stop-color": is(COLOUR),
  "color": is(COLOUR),
  "opacity": is(LENGTH),
  "fill-opacity": is(LENGTH),
  "stroke-opacity": is(LENGTH),
  "stop-opacity": is(LENGTH),
  "stroke-width": is(LENGTH),
  "stroke-miterlimit": is(NUMBER),
  "stroke-dashoffset": is(LENGTH),
  "stroke-dasharray": is(LIST),
  "stroke-linecap": is(WORD),
  "stroke-linejoin": is(WORD),
  "fill-rule": is(WORD),
  "clip-rule": is(WORD),
  "mask-type": is(WORD),
  "display": is(WORD),
  "visibility": is(WORD),
  "clip-path": () => false,
  "mask": () => false,
};
const ATTRIBUTES: Record<string, Rule> = {
  ...PRESENTATION,
  "id": is(ID),
  "d": is(PATH),
  "points": is(POINTS),
  "transform": is(TRANSFORM),
  "gradientTransform": is(TRANSFORM),
  "gradientUnits": is(WORD),
  "spreadMethod": is(WORD),
  "clipPathUnits": is(WORD),
  "maskUnits": is(WORD),
  "maskContentUnits": is(WORD),
  ...Object.fromEntries(
    [
      "x",
      "y",
      "x1",
      "y1",
      "x2",
      "y2",
      "cx",
      "cy",
      "r",
      "rx",
      "ry",
      "fx",
      "fy",
      "width",
      "height",
      "offset",
      "pathLength",
    ].map((k) => [k, is(LENGTH)]),
  ),
};
const SHAPES = new Set(["path", "circle", "ellipse", "rect", "line", "polyline", "polygon"]);
const GRADIENTS = new Set(["linearGradient", "radialGradient"]);
const ELEMENTS = new Set([
  "svg",
  "g",
  "defs",
  "stop",
  "clipPath",
  "mask",
  ...SHAPES,
  ...GRADIENTS,
]);
/** Say nothing about the drawing, so they go with everything in them. */
const IGNORED = new Set(["title", "desc", "metadata"]);
const REFUSED: Record<string, string> = {
  script: "The logo contains a script.",
  foreignObject: "The logo contains embedded web content.",
  iframe: "The logo contains embedded web content.",
  a: "The logo contains a link.",
  image: "The logo contains an embedded image. Use shapes only, or upload a PNG.",
  feImage: "The logo contains an embedded image. Use shapes only, or upload a PNG.",
  use: "The logo reuses shapes by link. Expand them before exporting, or upload a PNG.",
  style:
    "The logo contains a style sheet. Export it with presentation attributes, or upload a PNG.",
  text: "The logo contains text. Turn it into outlines, or upload a PNG.",
  animate: "The logo is animated. Upload a still image.",
  animateTransform: "The logo is animated. Upload a still image.",
  animateMotion: "The logo is animated. Upload a still image.",
  set: "The logo is animated. Upload a still image.",
};
const REFUSED_LOWER = new Map(Object.entries(REFUSED).map(([k, v]) => [k.toLowerCase(), v]));
const UNSUPPORTED = "The logo uses a drawing feature we do not support. Upload a PNG instead.";
const OUTSIDE = "The logo refers to something outside the file.";

interface Node {
  name: string;
  attrs: Map<string, string>;
  /** Attributes that point at a gradient, clip or mask in this file. */
  refs: Map<string, string>;
  children: Node[];
}

const local = (name: string) => name.slice(name.lastIndexOf(":") + 1);

/** Reads one tag's attributes. Every value is checked here, including those that are then left out. */
function attributes(src: string, from: number): { attrs: [string, string][]; end: number } {
  const attrs: [string, string][] = [];
  const names = new Set<string>();
  const one = /\s+([A-Za-z_][\w:.-]*)\s*=\s*(?:"([^"<]*)"|'([^'<]*)')/y;
  let at = from;
  for (;;) {
    one.lastIndex = at;
    const m = one.exec(src);
    if (!m) return { attrs, end: at };
    at = one.lastIndex;
    const name = m[1];
    const value = (m[2] ?? m[3] ?? "").trim();
    if (names.has(name) || attrs.length >= MAX_ATTRIBUTES) {
      throw invalid("The logo is not a valid SVG file.");
    }
    names.add(name);
    if (/^on/i.test(local(name))) throw unsafe("The logo contains an event handler.");
    if (/^(href|src|base)$/i.test(local(name))) throw unsafe("The logo contains a link.");
    if (/^xmlns(:|$)/.test(name)) continue;
    if (/url\s*\(|javascript:|@import|expression\s*\(/i.test(value) && name !== "style") {
      if (!REF.test(value)) throw unsafe(OUTSIDE);
    }
    attrs.push([name, value]);
  }
}

/** Keeps the attributes we know. An unknown one is left out; a known one with a strange value refuses the file. */
function keep(name: string, raw: [string, string][]): Pick<Node, "attrs" | "refs"> {
  const attrs = new Map<string, string>();
  const refs = new Map<string, string>();
  const put = (key: string, value: string) => {
    const ref = REF.exec(value);
    if (ref) {
      if (!["fill", "stroke", "clip-path", "mask"].includes(key)) return;
      attrs.delete(key);
      refs.set(key, ref[2]);
      return;
    }
    if ((key === "clip-path" || key === "mask") && value === "none") return;
    if (!ATTRIBUTES[key](value)) throw invalid(UNSUPPORTED);
    refs.delete(key);
    attrs.set(key, value);
  };
  let style: string | null = null;
  for (const [k, v] of raw) {
    if (k === "style") style = v;
    else if (Object.hasOwn(ATTRIBUTES, k)) put(k, v);
  }
  // A declaration wins over the attribute of the same name, as in a browser.
  for (const d of style?.split(";") ?? []) {
    const colon = d.indexOf(":");
    if (colon < 0) {
      if (d.trim()) throw invalid(UNSUPPORTED);
      continue;
    }
    const k = d.slice(0, colon).trim().toLowerCase();
    const v = d.slice(colon + 1).trim();
    if (/url\s*\(|javascript:|@|expression\s*\(|\\/i.test(v) && !REF.test(v)) throw unsafe(OUTSIDE);
    if (Object.hasOwn(PRESENTATION, k)) put(k, v);
  }
  if (name === "svg") { for (const k of ["x", "y", "width", "height"]) attrs.delete(k); }
  return { attrs, refs };
}

function cleanSvg(input: Uint8Array): Logo {
  let src: string;
  try {
    src = new TextDecoder("utf-8", { fatal: true }).decode(input);
  } catch {
    throw new LogoError("logo_type", "The logo must be an SVG or a PNG file.");
  }
  // deno-lint-ignore no-control-regex
  if (/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/.test(src) || !/^\s*</.test(src)) {
    throw new LogoError("logo_type", "The logo must be an SVG or a PNG file.");
  }
  const bad = () => invalid("The logo is not a valid SVG file.");
  let root: Node | null = null;
  let box = "";
  let count = 0;
  const open: { name: string; node: Node | null }[] = [];
  const name = /<([A-Za-z_][\w:.-]*)/y;
  const close = /<\/([A-Za-z_][\w:.-]*)\s*>/y;
  const finish = /\s*(\/?)>/y;
  const doctype = /<!DOCTYPE\s+svg[^<>[\]]*>/iy;
  let at = 0;
  for (;;) {
    const lt = src.indexOf("<", at);
    if (lt < 0) break;
    if (src.startsWith("<!--", lt)) {
      const end = src.indexOf("-->", lt + 4);
      if (end < 0) throw bad();
      at = end + 3;
      continue;
    }
    if (src.startsWith("<?", lt)) {
      const end = src.indexOf("?>", lt);
      if (end < 0) throw bad();
      if (!/^<\?xml\s/.test(src.slice(lt, lt + 6))) throw unsafe(OUTSIDE);
      at = end + 2;
      continue;
    }
    if (src.startsWith("<!", lt)) {
      doctype.lastIndex = lt;
      if (!doctype.test(src)) throw unsafe("The logo contains definitions we do not allow.");
      at = doctype.lastIndex;
      continue;
    }
    if (src.startsWith("</", lt)) {
      close.lastIndex = lt;
      const m = close.exec(src);
      if (!m || open.pop()?.name !== m[1]) throw bad();
      at = close.lastIndex;
      continue;
    }
    name.lastIndex = lt;
    const m = name.exec(src);
    if (!m) throw bad();
    const tag = m[1];
    const refused = REFUSED_LOWER.get(local(tag).toLowerCase());
    if (refused) throw unsafe(refused);
    const read = attributes(src, name.lastIndex);
    finish.lastIndex = read.end;
    const end = finish.exec(src);
    if (!end) throw bad();
    at = finish.lastIndex;
    if (++count > MAX_ELEMENTS || open.length >= MAX_DEPTH) {
      throw invalid("The logo is too detailed. Simplify it, or upload a PNG.");
    }
    let node: Node | null = null;
    const parent = open.at(-1);
    if (!parent) {
      if (root || tag !== "svg") throw bad();
      box = viewBox(read.attrs);
      node = root = { name: tag, ...keep(tag, read.attrs), children: [] };
    } else if (parent.node && !tag.includes(":") && !IGNORED.has(tag)) {
      if (!ELEMENTS.has(tag) || tag === "svg") throw invalid(UNSUPPORTED);
      node = { name: tag, ...keep(tag, read.attrs), children: [] };
      parent.node.children.push(node);
    }
    if (!end[1]) open.push({ name: tag, node });
  }
  if (!root || open.length) throw bad();
  const mono = inks(root);
  const out = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="${box}"${write(root).slice(4)}`;
  const bytes = new TextEncoder().encode(out);
  if (bytes.length > MAX_LOGO_BYTES) {
    throw new LogoError(
      "logo_too_large",
      "The logo is too detailed. Simplify it, or upload a PNG.",
    );
  }
  return { mime: "image/svg+xml", bytes, mono };
}

/** The drawing's own box, from viewBox or from width and height. */
function viewBox(attrs: [string, string][]): string {
  const get = (k: string) => attrs.find(([n]) => n === k)?.[1];
  const px = (v?: string) => (v && /^\d{1,5}(\.\d{1,6})?(px)?$/.test(v) ? parseFloat(v) : NaN);
  const v = get("viewBox")?.split(/[\s,]+/) ??
    ["0", "0", String(px(get("width"))), String(px(get("height")))];
  if (v.length !== 4 || !v.every((n) => NUMBER.test(n))) {
    throw invalid("The logo needs a viewBox, or a width and height in pixels.");
  }
  const [w, h] = [Number(v[2]), Number(v[3])];
  if (!(w > 0 && h > 0 && w <= 100000 && h <= 100000)) {
    throw invalid("The logo needs a viewBox, or a width and height in pixels.");
  }
  ratio(w, h);
  return v.join(" ");
}

function ratio(w: number, h: number) {
  if (Math.max(w, h) / Math.min(w, h) > MAX_RATIO) {
    throw invalid("The logo is too wide or too tall. Use the symbol, close to square.");
  }
}

function write(n: Node): string {
  let s = `<${n.name}`;
  // Every value has matched a rule without quotes, angle brackets or ampersands.
  for (const [k, v] of n.attrs) s += ` ${k}="${v.replace(/\s+/g, " ")}"`;
  for (const [k, v] of n.refs) s += ` ${k}="url(#${v})"`;
  return n.children.length ? `${s}>${n.children.map(write).join("")}</${n.name}>` : `${s}/>`;
}

/** Checks what points where, that something is drawn, and whether it is drawn in one neutral ink. */
function inks(root: Node): boolean {
  const ids = new Map<string, Node>();
  const collect = (n: Node) => {
    const id = n.attrs.get("id");
    if (id !== undefined) {
      if (ids.has(id)) throw invalid("The logo is not a valid SVG file.");
      ids.set(id, n);
    }
    n.children.forEach(collect);
  };
  collect(root);

  let shapes = 0;
  const paints = new Set<string>();
  const walk = (
    n: Node,
    fill: string,
    stroke: string,
    ink: string,
    hidden: boolean,
    clip: boolean,
  ) => {
    clip ||= n.name === "clipPath" || n.name === "mask";
    for (const [k, id] of n.refs) {
      const target = ids.get(id)?.name ?? "";
      const paint = k === "fill" || k === "stroke";
      if (paint ? !GRADIENTS.has(target) : target !== (k === "mask" ? "mask" : "clipPath")) {
        throw invalid(UNSUPPORTED);
      }
      // A clip inside a clip can be nested into an enormous amount of drawing.
      if (!paint && clip) throw invalid(UNSUPPORTED);
    }
    ink = n.attrs.get("color") ?? ink;
    fill = n.refs.has("fill") ? "gradient" : own(n.attrs.get("fill"), fill);
    stroke = n.refs.has("stroke") ? "gradient" : own(n.attrs.get("stroke"), stroke);
    hidden ||= clip || n.name === "defs" || n.attrs.get("display") === "none";
    if (SHAPES.has(n.name) && !hidden) {
      shapes++;
      for (const p of n.name === "line" ? [stroke] : [fill, stroke]) {
        if (p !== "none" && p !== "transparent") paints.add(p === "currentcolor" ? ink : p);
      }
    }
    n.children.forEach((c) => walk(c, fill, stroke, ink, hidden, clip));
  };
  walk(root, "black", "none", "black", false, false);
  if (!shapes || !paints.size) throw invalid("The logo is empty.");
  return paints.size === 1 && neutral([...paints][0]);
}
const own = (v: string | undefined, inherited: string) =>
  v === undefined || v === "inherit" ? inherited : v.toLowerCase();

/** Black, white or a grey. Anything we cannot read counts as a colour and is shown as drawn. */
function neutral(c: string): boolean {
  if (["black", "white", "gray", "grey", "currentcolor"].includes(c.toLowerCase())) return true;
  const hex = /^#([0-9a-f]{3,8})$/i.exec(c)?.[1];
  if (!hex) return false;
  const step = hex.length <= 4 ? 1 : 2;
  const rgb = [0, 1, 2].map((i) => {
    const part = hex.slice(i * step, (i + 1) * step);
    return parseInt(step === 1 ? part + part : part, 16);
  });
  return grey(rgb[0], rgb[1], rgb[2]);
}
const grey = (r: number, g: number, b: number) => Math.max(r, g, b) - Math.min(r, g, b) <= 24;

// PNG

const TABLE = Uint32Array.from({ length: 256 }, (_, n) => {
  let c = n;
  for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
  return c >>> 0;
});
function crc(b: Uint8Array): number {
  let c = 0xffffffff;
  for (const x of b) c = TABLE[(c ^ x) & 255] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

interface Pixels {
  width: number;
  height: number;
  /** 8 bit RGBA. */
  data: Uint8Array;
}

function cleanPng(input: Uint8Array): Logo {
  const source = readPng(input);
  for (const side of [MAX_SIDE, 96, 64]) {
    const p = fit(source, side);
    const mono = oneInk(p.data);
    const bytes = writePng(p);
    if (bytes.length <= MAX_LOGO_BYTES) return { mime: "image/png", bytes, mono };
  }
  throw new LogoError("logo_too_large", "The logo is too detailed. Use a simpler image.");
}

const CHANNELS: Record<number, number> = { 0: 1, 2: 3, 3: 1, 4: 2, 6: 4 };
const DEPTHS: Record<number, number[]> = {
  0: [1, 2, 4, 8, 16],
  2: [8, 16],
  3: [1, 2, 4, 8],
  4: [8, 16],
  6: [8, 16],
};

export function readPng(input: Uint8Array): Pixels {
  const bad = () => invalid("The logo is not a valid PNG file.");
  const dv = new DataView(input.buffer, input.byteOffset, input.byteLength);
  let head: Uint8Array | null = null;
  let palette: Uint8Array | null = null;
  let clear: Uint8Array | null = null;
  const idat: Uint8Array[] = [];
  let ended = false;
  for (let at = 8; !ended;) {
    if (at + 12 > input.length) throw bad();
    const size = dv.getUint32(at);
    if (size > input.length - at - 12) throw bad();
    const type = String.fromCharCode(...input.subarray(at + 4, at + 8));
    const body = input.subarray(at + 8, at + 8 + size);
    if (dv.getUint32(at + 8 + size) !== crc(input.subarray(at + 4, at + 8 + size))) throw bad();
    if (!head && type !== "IHDR") throw bad();
    if (type === "IHDR") {
      if (head || size !== 13) throw bad();
      head = body;
      // Before anything is unpacked: the sizes say how much there would be.
      const [w, h] = [dv.getUint32(at + 8), dv.getUint32(at + 12)];
      if (w > MAX_SOURCE || h > MAX_SOURCE) {
        throw new LogoError("logo_too_large", "The logo must be at most 2048 by 2048 pixels.");
      }
      if (w < MIN_SOURCE || h < MIN_SOURCE) {
        throw invalid("The logo must be at least 16 by 16 pixels.");
      }
      ratio(w, h);
    } else if (type === "PLTE") palette = body;
    else if (type === "tRNS") clear = body;
    else if (type === "IDAT") idat.push(body);
    else if (type === "IEND") ended = true;
    // A chunk a reader must understand, and we do not.
    else if (!(type.charCodeAt(0) & 32)) throw bad();
    at += size + 12;
  }
  if (!head || !idat.length) throw bad();
  const width = new DataView(head.buffer, head.byteOffset).getUint32(0);
  const height = new DataView(head.buffer, head.byteOffset).getUint32(4);
  const [depth, colour, compression, filter, interlace] = head.subarray(8);
  if (!DEPTHS[colour]?.includes(depth) || compression || filter || interlace > 1) throw bad();
  if (interlace) {
    throw invalid("Interlaced PNG files are not supported. Save it without interlacing.");
  }
  if (colour === 3 && (!palette || palette.length % 3 || palette.length > 768)) throw bad();

  const channels = CHANNELS[colour];
  const row = Math.ceil(width * channels * depth / 8);
  const bpp = Math.max(1, channels * depth >> 3);
  const raw = inflate(idat, (row + 1) * height);
  if (!raw) throw bad();
  unfilter(raw, row, bpp, height, bad);

  const data = new Uint8Array(width * height * 4);
  const max = (1 << depth) - 1;
  const word = (
    b: Uint8Array | null,
    i: number,
  ) => (b && b.length >= i * 2 + 2 ? b[i * 2] << 8 | b[i * 2 + 1] : -1);
  const key = colour === 0
    ? [word(clear, 0)]
    : colour === 2
    ? [word(clear, 0), word(clear, 1), word(clear, 2)]
    : null;
  const s = [0, 0, 0, 0];
  for (let y = 0; y < height; y++) {
    const line = y * (row + 1) + 1;
    for (let x = 0; x < width; x++) {
      for (let c = 0; c < channels; c++) {
        const i = x * channels + c;
        s[c] = depth === 8
          ? raw[line + i]
          : depth === 16
          ? raw[line + i * 2] << 8 | raw[line + i * 2 + 1]
          : raw[line + (i * depth >> 3)] >> (8 - depth - (i * depth & 7)) & max;
      }
      const o = (y * width + x) * 4;
      const eight = (v: number) =>
        depth === 16 ? v >> 8 : depth === 8 ? v : Math.round(v * 255 / max);
      if (colour === 3) {
        if (s[0] * 3 + 2 >= palette!.length) throw bad();
        data.set(palette!.subarray(s[0] * 3, s[0] * 3 + 3), o);
        data[o + 3] = clear && s[0] < clear.length ? clear[s[0]] : 255;
      } else if (channels <= 2) {
        data[o] = data[o + 1] = data[o + 2] = eight(s[0]);
        data[o + 3] = channels === 2 ? eight(s[1]) : key && key[0] === s[0] ? 0 : 255;
      } else {
        for (let c = 0; c < 3; c++) data[o + c] = eight(s[c]);
        data[o + 3] = channels === 4
          ? eight(s[3])
          : key && key[0] === s[0] && key[1] === s[1] && key[2] === s[2]
          ? 0
          : 255;
      }
    }
  }
  return { width, height, data };
}

/** Unpacks to exactly `size` bytes, stopping as soon as there would be more. */
function inflate(parts: Uint8Array[], size: number): Uint8Array | null {
  const out = new Uint8Array(size);
  let n = 0;
  let over = false;
  const z = new Unzlib((chunk) => {
    if (n + chunk.length > size) {
      over = true;
      throw new Error("over");
    }
    out.set(chunk, n);
    n += chunk.length;
  });
  try {
    parts.forEach((p, i) => {
      for (let at = 0; at < p.length || at === 0; at += 8192) {
        z.push(p.slice(at, at + 8192), i === parts.length - 1 && at + 8192 >= p.length);
      }
    });
  } catch {
    return null;
  }
  return over || n !== size ? null : out;
}

function unfilter(raw: Uint8Array, row: number, bpp: number, height: number, bad: () => Error) {
  for (let y = 0; y < height; y++) {
    const at = y * (row + 1);
    const kind = raw[at];
    if (kind > 4) throw bad();
    for (let x = 0; x < row; x++) {
      const i = at + 1 + x;
      const a = x >= bpp ? raw[i - bpp] : 0;
      const b = y ? raw[i - row - 1] : 0;
      const c = y && x >= bpp ? raw[i - row - 1 - bpp] : 0;
      raw[i] += kind === 0
        ? 0
        : kind === 1
        ? a
        : kind === 2
        ? b
        : kind === 3
        ? (a + b) >> 1
        : paeth(a, b, c);
    }
  }
}
function paeth(a: number, b: number, c: number): number {
  const p = a + b - c;
  const [pa, pb, pc] = [Math.abs(p - a), Math.abs(p - b), Math.abs(p - c)];
  return pa <= pb && pa <= pc ? a : pb <= pc ? b : c;
}

/** Fits the picture into the middle of a transparent square of at most `max` pixels. It is never enlarged. */
function fit(p: Pixels, max: number): Pixels {
  const scale = Math.min(1, max / Math.max(p.width, p.height));
  const w = Math.max(1, Math.round(p.width * scale));
  const h = Math.max(1, Math.round(p.height * scale));
  const side = Math.max(w, h);
  const data = new Uint8Array(side * side * 4);
  const [ox, oy] = [(side - w) >> 1, (side - h) >> 1];
  for (let y = 0; y < h; y++) {
    const [y0, y1] = [
      Math.floor(y * p.height / h),
      Math.max(Math.floor((y + 1) * p.height / h), Math.floor(y * p.height / h) + 1),
    ];
    for (let x = 0; x < w; x++) {
      const [x0, x1] = [
        Math.floor(x * p.width / w),
        Math.max(Math.floor((x + 1) * p.width / w), Math.floor(x * p.width / w) + 1),
      ];
      let [r, g, b, a, n] = [0, 0, 0, 0, 0];
      for (let sy = y0; sy < y1; sy++) {
        for (let sx = x0; sx < x1; sx++) {
          const i = (sy * p.width + sx) * 4;
          const alpha = p.data[i + 3];
          r += p.data[i] * alpha;
          g += p.data[i + 1] * alpha;
          b += p.data[i + 2] * alpha;
          a += alpha;
          n++;
        }
      }
      if (!a) continue;
      data.set(
        [Math.round(r / a), Math.round(g / a), Math.round(b / a), Math.round(a / n)],
        ((y + oy) * side + x + ox) * 4,
      );
    }
  }
  return { width: side, height: side, data };
}

/** One grey ink on a see-through ground. */
function oneInk(data: Uint8Array): boolean {
  let [low, high, seen, clear] = [255, 0, 0, 0];
  for (let i = 0; i < data.length; i += 4) {
    if (data[i + 3] < 16) {
      clear++;
      continue;
    }
    if (data[i + 3] < 128) continue;
    if (!grey(data[i], data[i + 1], data[i + 2])) return false;
    low = Math.min(low, data[i]);
    high = Math.max(high, data[i]);
    seen++;
  }
  if (!seen && clear * 4 === data.length) throw invalid("The logo is empty.");
  return seen > 0 && clear * 4 >= data.length / 20 && high - low <= 32;
}

export function writePng(p: Pixels): Uint8Array {
  const row = p.width * 4;
  const raw = new Uint8Array((row + 1) * p.height);
  for (let y = 0; y < p.height; y++) {
    const at = y * (row + 1);
    raw[at] = 4;
    for (let x = 0; x < row; x++) {
      const i = y * row + x;
      const a = x >= 4 ? p.data[i - 4] : 0;
      const b = y ? p.data[i - row] : 0;
      const c = y && x >= 4 ? p.data[i - row - 4] : 0;
      raw[at + 1 + x] = p.data[i] - paeth(a, b, c);
    }
  }
  const head = new Uint8Array(13);
  const dv = new DataView(head.buffer);
  dv.setUint32(0, p.width);
  dv.setUint32(4, p.height);
  head.set([8, 6, 0, 0, 0], 8);
  const parts = [
    Uint8Array.from(PNG),
    chunk("IHDR", head),
    chunk("IDAT", zlibSync(raw, { level: 9 })),
    chunk("IEND", new Uint8Array(0)),
  ];
  const out = new Uint8Array(parts.reduce((n, b) => n + b.length, 0));
  let at = 0;
  for (const b of parts) {
    out.set(b, at);
    at += b.length;
  }
  return out;
}
function chunk(type: string, body: Uint8Array): Uint8Array {
  const out = new Uint8Array(body.length + 12);
  const dv = new DataView(out.buffer);
  dv.setUint32(0, body.length);
  for (let i = 0; i < 4; i++) out[4 + i] = type.charCodeAt(i);
  out.set(body, 8);
  dv.setUint32(8 + body.length, crc(out.subarray(4, 8 + body.length)));
  return out;
}
