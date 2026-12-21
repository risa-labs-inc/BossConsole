/**
 * The checks for the hand-written files a theme package may carry: its own `theme.css`, and the `scene.html` /
 * `scene.css` of its scene. A TypeScript port of boss-plugin-max themes/ThemeStyle.kt.
 *
 * Max does two things with these files: it checks them, and it rewrites what it keeps (selectors are scoped to the
 * theme's skin, keyframe names are prefixed). Only the checking half is ported here — the store never serves the
 * result, it only decides whether Max will accept the package. The grammar, the caps and the refusal messages are
 * the same, so a theme that publishes here installs there.
 *
 * As in theme.ts, Kotlin semantics are spelled out where they differ from JavaScript's: `isWhitespace` and `isBlank`
 * follow Char.isWhitespace, and strings are walked by UTF-16 unit.
 */
import { BundleError } from "./manifest.ts";

const fail = (message: string): never => {
  throw new BundleError("invalid_theme", message);
};

/** Caps, so a pathological file cannot cost much to check or to apply. */
const MAX_RULES = 600;
const MAX_DECLS = 4_000;
const MAX_DEPTH = 3;
const MAX_SELECTOR = 400;
const MAX_VALUE = 400;

export const MAX_CSS = 64 * 1024;
export const MAX_SCENE_HTML = 32 * 1024;
export const MAX_SCENE_JS = 192 * 1024;
export const MAX_SCENE_CSS = 32 * 1024;

const BANNED = [
  "@import",
  "@charset",
  "@namespace",
  "@font-face",
  "@document",
  "@page",
  "url(",
  "image-set(",
  "-webkit-image-set(",
  "element(",
  "expression(",
  "behavior:",
  "-moz-binding",
  "javascript:",
  "data:",
  "</",
  "<!--",
  "\\",
];

/** Property names a theme may set: custom properties, or a plain CSS property name. */
const PROP = /^(--[a-zA-Z0-9_-]{1,60}|-?[a-z][a-z0-9-]{0,40})$/;
const SELECTOR_OK = /^[A-Za-z0-9 \t\n\r.#_,>+~*\[\]="':()$^|%-]*$/;
const VALUE_OK = /^[^;{}<>@\\]*$/;
const AT_PRELUDE = /^[A-Za-z0-9 \t\n\r():,.%/*+<>=&|'"_-]*$/;
const KEYFRAME_NAME = /^-?[A-Za-z][A-Za-z0-9_-]{0,48}$/;
const STEP = /^(from|to|\d{1,3}(\.\d+)?%)(\s*,\s*(from|to|\d{1,3}(\.\d+)?%))*$/i;

/** Kotlin's Char.isWhitespace. */
function isWs(ch: string): boolean {
  const c = ch.charCodeAt(0);
  if (c === 0x20 || (c >= 0x09 && c <= 0x0d) || (c >= 0x1c && c <= 0x1f)) return true;
  if (c === 0xa0 || c === 0x2007 || c === 0x202f) return false; // non-breaking: not whitespace in Kotlin
  return /[\u1680\u2000-\u2006\u2008-\u200a\u2028\u2029\u205f\u3000]/.test(ch);
}
const isBlankText = (s: string): boolean => {
  for (const ch of s) if (!isWs(ch)) return false;
  return true;
};
function ktTrimText(s: string): string {
  let a = 0;
  let b = s.length;
  while (a < b && isWs(s[a]!)) a++;
  while (b > a && isWs(s[b - 1]!)) b--;
  return s.slice(a, b);
}
const isControl = (ch: string): boolean => {
  const c = ch.charCodeAt(0);
  return c <= 0x1f || (c >= 0x7f && c <= 0x9f);
};
function hasControl(s: string): boolean {
  for (const ch of s) {
    if (isControl(ch) && ch !== "\n" && ch !== "\t" && ch !== "\r") return true;
  }
  return false;
}
const take = (s: string, n: number): string => (s.length <= n ? s : s.slice(0, n));

interface State {
  rules: number;
  decls: number;
}

/** Checks a theme's own stylesheet (ThemeStyle.scope, without the scoping). */
export function checkThemeCss(css: string): void {
  check(css, MAX_CSS);
}

/** Checks a scene's own stylesheet (ThemeStyle.sceneCss); the same grammar, and it is not scoped in Max either. */
export function checkSceneCss(css: string): void {
  check(css, MAX_SCENE_CSS);
}

function check(css: string, max: number): void {
  if (css.length > max) fail("it is too long.");
  const text = strip(css);
  const lower = text.toLowerCase();
  for (const bad of BANNED) {
    if (lower.includes(bad)) fail(`\`${bad}\` is not allowed in a theme's CSS.`);
  }
  if (hasControl(text)) fail("it has control characters.");
  names(text);
  block({ s: text, i: 0 }, { rules: 0, decls: 0 }, 0);
}

/** Takes the comments out, leaving no half-open comment behind. */
function strip(css: string): string {
  let out = "";
  let i = 0;
  while (i < css.length) {
    if (css.startsWith("/*", i)) {
      const end = css.indexOf("*/", i + 2);
      if (end < 0) fail("a comment is not closed.");
      i = end + 2;
      out += " ";
    } else {
      out += css[i];
      i++;
    }
  }
  return out;
}

/** Every @keyframes name has to be a name, whether or not anything refers to it. */
function names(text: string): void {
  for (const m of text.matchAll(/@keyframes[ \t\n\x0B\f\r]+([^{\s]+)/gi)) {
    const n = trimQuotes(ktTrimText(m[1]!));
    if (!KEYFRAME_NAME.test(n)) fail(`\`${take(n, 30)}\` is not a keyframes name.`);
  }
}

const trimQuotes = (s: string): string => {
  let a = 0;
  let b = s.length;
  while (a < b && (s[a] === '"' || s[a] === "'")) a++;
  while (b > a && (s[b - 1] === '"' || s[b - 1] === "'")) b--;
  return s.slice(a, b);
};

interface Cursor {
  s: string;
  i: number;
}
const done = (c: Cursor): boolean => c.i >= c.s.length;

/** One rule list, up to the closing brace of the block it is in (or the end of the file at depth 0). */
function block(c: Cursor, st: State, depth: number): void {
  if (depth > MAX_DEPTH) fail("the rules are nested too deeply.");
  while (!done(c)) {
    while (!done(c) && isWs(c.s[c.i]!)) c.i++;
    if (done(c)) return;
    if (c.s[c.i] === "}") {
      c.i++;
      return;
    }
    const open = c.s.indexOf("{", c.i);
    const semi = c.s.indexOf(";", c.i);
    if (open < 0) {
      if (isBlankText(c.s.slice(c.i))) return;
      fail("a rule has no `{`.");
    }
    if (semi >= 0 && semi < open) {
      fail(`\`${take(ktTrimText(c.s.slice(c.i, semi)), 40)}\` is not a rule.`);
    }
    const prelude = ktTrimText(c.s.slice(c.i, open));
    c.i = open + 1;
    if (++st.rules > MAX_RULES) fail(`there are more than ${MAX_RULES} rules.`);
    if (prelude.startsWith("@")) atRule(prelude, c, st, depth);
    else styleRule(prelude, c, st);
  }
  // Running out of text is the end of the file at the top level, and a missing `}` anywhere else.
  if (depth > 0) fail("a block is not closed.");
}

function atRule(prelude: string, c: Cursor, st: State, depth: number): void {
  const head = prelude.split(" ")[0]!.split("(")[0]!;
  const name = head.toLowerCase();
  const rest = ktTrimText(prelude.slice(head.length));
  if (name === "@media" || name === "@supports") {
    if (!AT_PRELUDE.test(rest) || rest.length > MAX_SELECTOR) {
      fail(`\`${take(prelude, 40)}\` is not an allowed ${name} query.`);
    }
    block(c, st, depth + 1);
    return;
  }
  if (name === "@keyframes") {
    const n = trimQuotes(ktTrimText(rest));
    if (!KEYFRAME_NAME.test(n)) fail(`\`${take(n, 30)}\` is not a keyframes name.`);
    keyframeBlock(c, st);
    return;
  }
  fail(`\`${name}\` is not an allowed at-rule (only @media, @supports and @keyframes).`);
}

/** Keyframe steps: selectors are only `from`, `to` and percentages. */
function keyframeBlock(c: Cursor, st: State): void {
  while (!done(c)) {
    while (!done(c) && isWs(c.s[c.i]!)) c.i++;
    if (done(c)) break;
    if (c.s[c.i] === "}") {
      c.i++;
      return;
    }
    const open = c.s.indexOf("{", c.i);
    if (open < 0) fail("a keyframe step has no `{`.");
    const step = ktTrimText(c.s.slice(c.i, open));
    c.i = open + 1;
    if (!STEP.test(step)) {
      fail(`\`${take(step, 30)}\` is not a keyframe step (from, to or a percentage).`);
    }
    declarations(c, st);
  }
  fail("a @keyframes block is not closed.");
}

function styleRule(prelude: string, c: Cursor, st: State): void {
  if (prelude.length === 0) fail("a rule has no selector.");
  if (prelude.length > MAX_SELECTOR) fail(`a selector is longer than ${MAX_SELECTOR} characters.`);
  if (!SELECTOR_OK.test(prelude)) {
    fail(`\`${take(prelude, 40)}\` has characters a selector may not use.`);
  }
  splitSelectors(prelude);
  declarations(c, st);
}

function splitSelectors(s: string): string[] {
  const out: string[] = [];
  let depth = 0;
  let start = 0;
  for (let i = 0; i < s.length; i++) {
    const ch = s[i];
    if (ch === "(" || ch === "[") depth++;
    else if (ch === ")" || ch === "]") {
      depth--;
      if (depth < 0) fail("a selector's brackets do not match.");
    } else if (ch === "," && depth === 0) {
      out.push(s.slice(start, i));
      start = i + 1;
    }
  }
  if (depth !== 0) fail("a selector's brackets do not match.");
  out.push(s.slice(start));
  return out.map((sel) => {
    const t = ktTrimText(sel);
    if (t.length === 0) fail("a selector is empty.");
    return t;
  });
}

/** The declarations up to the closing brace, property by property. */
function declarations(c: Cursor, st: State): void {
  while (!done(c)) {
    let stop = -1;
    for (let i = c.i; i < c.s.length; i++) {
      const ch = c.s[i];
      if (ch === ";" || ch === "}" || ch === "{") {
        stop = i;
        break;
      }
    }
    if (stop < 0) fail("a rule is not closed.");
    const piece = c.s.slice(c.i, stop);
    if (c.s[stop] === "{") fail("a rule inside a rule is not allowed.");
    c.i = stop + 1;
    decl(piece, st);
    if (c.s[stop] === "}") return;
  }
  fail("a rule is not closed.");
}

function decl(piece: string, st: State): void {
  const text = ktTrimText(piece);
  if (text.length === 0) return;
  if (++st.decls > MAX_DECLS) fail(`there are more than ${MAX_DECLS} declarations.`);
  const colon = text.indexOf(":");
  if (colon <= 0) fail(`\`${take(text, 40)}\` is not a declaration.`);
  const prop = ktTrimText(text.slice(0, colon));
  const value = ktTrimText(text.slice(colon + 1));
  if (!PROP.test(prop)) fail(`\`${take(prop, 40)}\` is not a CSS property.`);
  if (value.length === 0) fail(`\`${prop}\` has no value.`);
  if (value.length > MAX_VALUE) fail(`the value of \`${prop}\` is too long.`);
  if (!VALUE_OK.test(value)) fail(`the value of \`${prop}\` has characters a value may not use.`);
  const open = (value.match(/\(/g) ?? []).length;
  const close = (value.match(/\)/g) ?? []).length;
  if (open !== close) fail(`the value of \`${prop}\` has unbalanced brackets.`);
}

// --- scene.html -------------------------------------------------------------------------------------------

const TAGS = new Set([
  "div",
  "span",
  "p",
  "section",
  "canvas",
  "br",
  "svg",
  "g",
  "defs",
  "path",
  "circle",
  "ellipse",
  "rect",
  "line",
  "polygon",
  "polyline",
  "lineargradient",
  "radialgradient",
  "stop",
  "filter",
  "fegaussianblur",
  "femerge",
  "femergenode",
  "clippath",
  "mask",
  "text",
  "tspan",
]);
// No `style`: the scene document's policy allows only the stylesheets it shipped, by hash, and an inline style
// attribute is not covered by a hash. A scene styles itself from scene.css.
const ATTRS =
  /^(class|id|width|height|viewbox|preserveaspectratio|xmlns|fill|fill-opacity|fill-rule|stroke|stroke-width|stroke-opacity|stroke-linecap|stroke-linejoin|stroke-dasharray|opacity|transform|d|cx|cy|r|rx|ry|x|y|x1|y1|x2|y2|points|offset|stop-color|stop-opacity|gradientunits|gradienttransform|clip-path|mask|filter|stddeviation|in|result|text-anchor|font-size|font-weight|font-family|aria-hidden|data-[a-z0-9-]{1,32})$/;

const HTML_BANNED = [
  "<script",
  "<iframe",
  "<object",
  "<embed",
  "<link",
  "<meta",
  "<base",
  "<style",
  "<img",
  "<video",
  "<audio",
  "<source",
  "<form",
  "<input",
  "<foreignobject",
  "<use",
  "<image",
  "<!doctype",
  "<!entity",
  "javascript:",
  "&#",
  "<!--",
];

/**
 * A scene's markup: a fragment of plain drawing elements. No script, no frame, no element that loads anything, no
 * event handlers, no outside references and no character references.
 */
export function checkSceneHtml(html: string): void {
  if (html.length > MAX_SCENE_HTML) fail("it is too long.");
  const lower = html.toLowerCase();
  for (const bad of HTML_BANNED) {
    if (lower.includes(bad)) fail(`\`${bad}\` is not allowed in scene.html.`);
  }
  if (/\son[a-z]+\s*=/.test(lower)) fail("event handler attributes are not allowed.");
  if (/(?:xlink:)?href\s*=/.test(lower) || /\ssrc\s*=/.test(lower)) {
    fail("links are not allowed in scene.html.");
  }
  if (hasControl(html)) fail("it has control characters.");
  let count = 0;
  for (const m of html.matchAll(/<\s*\/?\s*([A-Za-z0-9:_.-]+)([^>]*)>/g)) {
    if (++count > 400) fail("scene.html has more than 400 elements.");
    const tag = m[1]!.toLowerCase();
    if (!TAGS.has(tag)) fail(`\`<${tag}>\` is not allowed in scene.html.`);
    for (const a of m[2]!.matchAll(/([A-Za-z0-9:_.-]+)\s*=/g)) {
      const attr = a[1]!.toLowerCase();
      if (!ATTRS.test(attr)) fail(`the attribute \`${attr}\` is not allowed in scene.html.`);
    }
  }
  // Nothing outside a tag may look like one.
  if (/<[^A-Za-z/]/.test(html)) fail("scene.html has stray `<`.");
}

/** The scene's script is served inline in a document Max generates, so it may not close that element. */
export function checkSceneJs(js: string): void {
  if (js.length > MAX_SCENE_JS) fail("it is too long.");
  if (isBlankText(js)) fail("scene.js is empty.");
  const lower = js.toLowerCase();
  for (const bad of ["</script", "<!--", "<script"]) {
    if (lower.includes(bad)) fail(`scene.js may not contain \`${bad}\`.`);
  }
  if (hasControl(js)) fail("scene.js has control characters.");
}
