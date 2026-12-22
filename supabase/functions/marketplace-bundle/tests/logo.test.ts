import { assert, assertEquals, assertFalse } from "@std/assert";
import { cleanLogo, LogoError, MAX_LOGO_BYTES, MAX_LOGO_UPLOAD, readPng } from "../logo.ts";
import fixtures from "./fixtures/logos.json" with { type: "json" };
import { text } from "./helpers.ts";

const read = (b: Uint8Array) => new TextDecoder().decode(b);
const png = (s: string) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
function refusal(input: Uint8Array, type?: string): string {
  try {
    cleanLogo(input, type);
  } catch (e) {
    if (e instanceof LogoError) return e.code;
    throw e;
  }
  return "accepted";
}

Deno.test("SVG: a drawing is written again from scratch", () => {
  for (const f of fixtures.accepted) {
    const l = cleanLogo(text(f.svg), "image/svg+xml");
    assertEquals(read(l.bytes), f.clean, f.name);
    assertEquals(l.mono, f.mono, f.name);
    // What we write, we accept, and it does not change again.
    assertEquals(read(cleanLogo(l.bytes).bytes), f.clean, f.name);
  }
});

Deno.test("SVG: scripts, handlers, links and anything outside the file are refused", () => {
  for (const f of fixtures.refused) assertEquals(refusal(text(f.svg)), f.code, f.name);
});

Deno.test("SVG: a refusal never repeats the file", () => {
  try {
    cleanLogo(text('<svg viewBox="0 0 9 9"><path onx="secret-value" d=""/></svg>'));
  } catch (e) {
    assertFalse(String((e as Error).message).includes("secret"));
  }
});

Deno.test("SVG: size, detail and depth are bounded", () => {
  const svg = (inner: string) => text(`<svg viewBox="0 0 24 24">${inner}</svg>`);
  const path = '<path d="M0 0h1v1z"/>';
  assertEquals(refusal(svg(path.repeat(499))), "accepted");
  assertEquals(refusal(svg(path.repeat(500))), "logo_invalid");
  assertEquals(refusal(svg("<g>".repeat(40) + path + "</g>".repeat(40))), "logo_invalid");
  assertEquals(refusal(svg(`<path d="${"M0 0h1".repeat(12000)}"/>`)), "logo_too_large");
  assertEquals(refusal(new Uint8Array(MAX_LOGO_UPLOAD + 1)), "logo_too_large");
  // Nothing here may take more than linear time.
  const t = performance.now();
  for (
    const s of [
      `<path transform="${"rotate(1 ".repeat(20000)}"/>`,
      `<path stroke-dasharray="${"1 ".repeat(80000)}x"/>`,
      `<path ${" ".repeat(200000)}`,
      `<path d="${"1".repeat(200000)}x"/>`,
    ]
  ) assert(refusal(svg(s)) !== "accepted");
  assert(performance.now() - t < 2000);
});

Deno.test("PNG: the pixels are kept, everything else is gone", () => {
  for (const f of fixtures.png.accepted) {
    const l = cleanLogo(png(f.png), "image/png");
    assert(l.bytes.length <= MAX_LOGO_BYTES);
    assertEquals(l.mono, f.mono, f.name);
    assertFalse(read(l.bytes).includes("script"), f.name);
    const p = readPng(l.bytes);
    assertEquals([p.width, p.height], [f.side, f.side], f.name);
    const at = ((f.side >> 1) * f.side + (f.side >> 1)) * 4;
    assertEquals([...p.data.subarray(at, at + 4)], f.centre, f.name);
    assertEquals(read(l.bytes).match(/IHDR|IDAT|IEND|tEXt|iCCP|eXIf/g), ["IHDR", "IDAT", "IEND"]);
  }
});

Deno.test("PNG: damaged, oversized and lying files are refused", () => {
  for (const f of fixtures.png.refused) assertEquals(refusal(png(f.png)), f.code, f.name);
});

Deno.test("the file must be what it says it is", () => {
  const p = png(fixtures.png.accepted[0].png);
  assertEquals(refusal(p, "image/svg+xml"), "logo_type");
  assertEquals(refusal(text(fixtures.accepted[0].svg), "image/png"), "logo_type");
  assertEquals(refusal(Uint8Array.of(0xff, 0xd8, 0xff, 0xe0)), "logo_type");
  assertEquals(refusal(text("GIF89a")), "logo_type");
  assertEquals(refusal(new Uint8Array(0)), "logo_type");
});
