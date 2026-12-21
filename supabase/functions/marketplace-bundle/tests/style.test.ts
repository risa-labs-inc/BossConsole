/**
 * A packaged theme's own stylesheet and its scene (style.ts, a port of boss-plugin-max ThemeStyle.kt, and the `css`
 * and `scene` sections of theme.json). These mirror boss-plugin-max ThemeBundleTest.kt: what Max refuses at install
 * is refused here at publish, so an author hears about it before anyone downloads the theme.
 */
import { assertEquals, assertStringIncludes } from "@std/assert";
import ember from "./fixtures/ember.theme.json" with { type: "json" };
import { BundleError } from "../manifest.ts";
import { parseTheme } from "../theme.ts";
import { checkSceneHtml, checkThemeCss } from "../style.ts";
import { validateBundle } from "../zip.ts";
import { bundle, text } from "./helpers.ts";

const sample = JSON.stringify(ember, null, 2);
type Json = Record<string, unknown>;
const clone = (): Json => JSON.parse(sample);

const themeManifest = (over: Record<string, unknown> = {}) => ({
  schema: 1,
  kind: "theme",
  slug: "ember",
  name: "Ember",
  summary: "Warm and dark.",
  publisher_name: "Acme",
  theme: { entry: "theme.json" },
  ...over,
});

/** The first problem with a css/scene file, as the author would be told. */
function cssRefused(css: string): string {
  try {
    checkThemeCss(css);
  } catch (e) {
    if (e instanceof BundleError) return e.message;
    throw e;
  }
  throw new Error("expected the stylesheet to be refused");
}
function htmlRefused(html: string): string {
  try {
    checkSceneHtml(html);
  } catch (e) {
    if (e instanceof BundleError) return e.message;
    throw e;
  }
  throw new Error("expected the markup to be refused");
}

const SCENE_JS = "(() => { const c = document.getElementById('sky'); })();";
const SCENE_HTML = '<canvas id="sky" aria-hidden="true"></canvas><div class="greet"></div>';
const SCENE_CSS = "#sky { position: fixed; inset: 0; } .greet { opacity: 0.9; }";

/** Ember plus a stylesheet and a scene, and the files that go with it. */
function packaged(over: Json = {}): { json: Json; files: Record<string, Uint8Array> } {
  const o = clone();
  o.css = "theme.css";
  o.scene = {
    entry: "scene.js",
    html: "scene.html",
    css: "scene.css",
    context: ["time", "weather"],
    fps: 30,
  };
  Object.assign(o, over);
  return {
    json: o,
    files: {
      "theme.css": text(".bubble { border-radius: 14px; }"),
      "scene.js": text(SCENE_JS),
      "scene.html": text(SCENE_HTML),
      "scene.css": text(SCENE_CSS),
    },
  };
}

const parse = (json: Json, files: Record<string, Uint8Array>) =>
  parseTheme(
    JSON.stringify(json),
    new Map(Object.entries(files)),
    "ember",
  );

Deno.test("a theme may bring its own stylesheet and a scene", () => {
  const { json, files } = packaged();
  const t = parse(json, files);
  assertEquals(t.css, "theme.css");
  assertEquals(t.scene?.entry, "scene.js");
  assertEquals(t.scene?.html, "scene.html");
  assertEquals(t.scene?.css, "scene.css");
  assertEquals(t.scene?.context, ["time", "weather"]);
  assertEquals(t.scene?.fps, 30);
});

Deno.test("a theme without them is unchanged", () => {
  const t = parse(clone(), {});
  assertEquals(t.css, null);
  assertEquals(t.scene, null);
});

Deno.test("the stylesheet may not reach outside the package", () => {
  assertStringIncludes(cssRefused("@import url(http://x/y.css);"), "@import");
  assertStringIncludes(cssRefused(".a { background: url(http://x/y.png); }"), "url(");
  assertStringIncludes(cssRefused("@font-face { font-family: x; }"), "@font-face");
  assertStringIncludes(cssRefused(".a { background: image-set(x); }"), "image-set(");
  assertStringIncludes(cssRefused(".a { b: \\75 rl(x); }"), "\\");
  assertStringIncludes(cssRefused(".a { background: data:image/png;base64,x }"), "data:");
});

Deno.test("the stylesheet's grammar: at-rules, selectors, properties, values, nesting", () => {
  assertStringIncludes(cssRefused("@layer base { .a { color: red; } }"), "not an allowed at-rule");
  assertStringIncludes(cssRefused(".a { .b { color: red; } }"), "a rule inside a rule");
  assertStringIncludes(cssRefused(".a { color red; }"), "is not a declaration");
  assertStringIncludes(cssRefused(".a { 9prop: red; }"), "is not a CSS property");
  assertStringIncludes(cssRefused(".a { color: red"), "is not closed");
  assertStringIncludes(cssRefused(".a { color: rgb(1,2,3; }"), "unbalanced");
  assertStringIncludes(cssRefused("/* open .a { color: red; }"), "comment is not closed");
  assertStringIncludes(cssRefused("@keyframes 9bad { from { opacity: 0; } }"), "keyframes name");
  assertStringIncludes(
    cssRefused("@keyframes ok { sideways { opacity: 0; } }"),
    "is not a keyframe step",
  );
  // What a theme is actually for still passes.
  checkThemeCss(
    "@media (prefers-reduced-motion: no-preference) { .bubble { animation: glow 2s infinite; } }\n" +
      "@keyframes glow { from { opacity: .4 } to { opacity: 1 } }\n" +
      ":root { --accent: #c0392b; }",
  );
});

Deno.test("scene.html is drawing elements and nothing else", () => {
  checkSceneHtml(SCENE_HTML);
  assertStringIncludes(htmlRefused("<script>x()</script>"), "<script");
  assertStringIncludes(htmlRefused("<img src='x.png'>"), "<img");
  assertStringIncludes(htmlRefused("<iframe></iframe>"), "<iframe");
  assertStringIncludes(htmlRefused("<div onclick='x()'></div>"), "event handler");
  assertStringIncludes(htmlRefused("<svg><use href='#x'/></svg>"), "<use");
  assertStringIncludes(htmlRefused("<a href='http://x'>x</a>"), "links are not allowed");
  assertStringIncludes(htmlRefused("<marquee></marquee>"), "is not allowed in scene.html");
  // An inline style attribute would not be covered by the document's style hashes.
  assertStringIncludes(htmlRefused('<div style="color:red"></div>'), "the attribute `style`");
});

Deno.test("the scene section: names, context and fps", () => {
  const refuse = (over: Json, files?: Record<string, Uint8Array>): string => {
    const p = packaged(over);
    try {
      parse(p.json, files ?? p.files);
    } catch (e) {
      if (e instanceof BundleError) return e.message;
      throw e;
    }
    throw new Error("expected the theme to be refused");
  };
  assertStringIncludes(refuse({ scene: { entry: "other.js" } }), "the only script is scene.js");
  assertStringIncludes(refuse({ scene: { entry: "scene.js", extra: 1 } }), "is not allowed");
  assertStringIncludes(
    refuse({ scene: { entry: "scene.js", context: ["messages"] } }),
    "scene.context",
  );
  assertStringIncludes(refuse({ scene: { entry: "scene.js", fps: 0 } }), "scene.fps");
  assertStringIncludes(refuse({ scene: { entry: "scene.js", fps: 61 } }), "scene.fps");
  assertStringIncludes(refuse({ css: "other.css" }), "the only stylesheet is theme.css");
  // A file the package names but does not carry.
  assertStringIncludes(
    refuse({}, { "theme.css": text(".a { color: red; }") }),
    "is not in the theme",
  );
  // A script that could close the element it is served in.
  assertStringIncludes(
    refuse({}, {
      "theme.css": text(".a { color: red; }"),
      "scene.js": text("x = '</script><script>evil()'"),
      "scene.html": text(SCENE_HTML),
      "scene.css": text(SCENE_CSS),
    }),
    "</script",
  );
});

Deno.test("theme bundles carry the new files, and only the ones theme.json names", () => {
  const code = (f: () => unknown): string => {
    try {
      f();
      return "ok";
    } catch (e) {
      return e instanceof BundleError ? e.code : "other";
    }
  };
  const { json, files } = packaged();
  assertEquals(
    code(() =>
      validateBundle(
        bundle(themeManifest(), { "theme.json": text(JSON.stringify(json)), ...files }),
      )
    ),
    "ok",
  );
  // scene.css in the zip that theme.json does not mention.
  const plain = clone();
  assertEquals(
    code(() =>
      validateBundle(bundle(themeManifest(), {
        "theme.json": text(JSON.stringify(plain)),
        "scene.css": text(SCENE_CSS),
      }))
    ),
    "invalid_bundle",
  );
  // And a file that is not one of a theme's files at all.
  assertEquals(
    code(() =>
      validateBundle(bundle(themeManifest(), {
        "theme.json": text(JSON.stringify(json)),
        ...files,
        "extra.js": text("x"),
      }))
    ),
    "invalid_bundle",
  );
});
