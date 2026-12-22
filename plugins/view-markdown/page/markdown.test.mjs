// Tests for `markdown.js`, the `view-markdown` page's pure half (task 3497).
//
//   node --test plugins/view-markdown/page/markdown.test.mjs
//
// **No DOM and no WebView.** The security renderers are exercised through the
// real marked build the page loads (from `vendor/`, the same bytes), so the
// "no `<img`" and "no `href`" readings are about the code that ships rather
// than a copy of it. The syntax contrast test reads the host's own
// `surface_row` out of `src/input/control-room-look.json`, which is the ground
// `look.colours.row` carries on both hosts.
import test from "node:test";
import assert from "node:assert/strict";
import { createRequire } from "node:module";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const require = createRequire(import.meta.url);
const PV = require("./markdown.js");
const marked = require("./vendor/marked.min.js");
const hljs = require("./vendor/highlight.min.js");

const HERE = path.dirname(fileURLToPath(import.meta.url));

function env() {
  return {
    marked,
    hljs,
    esc: function (s) {
      return String(s).replace(/[&<>"']/g, function (c) {
        return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
      });
    },
    say: function (key) {
      return key === "remote" ? "remote" : key === "image" ? "image" : key;
    }
  };
}

// ---- Contents ------------------------------------------------------------

test("slug keeps letters, digits and CJK and drops punctuation", () => {
  assert.equal(PV.slug("Hello, World!"), "hello-world");
  assert.equal(PV.slug("使用 说明"), "使用-说明");
  assert.equal(PV.slug("a <script> b"), "a-script-b");
  assert.equal(PV.slug("  --Already--  "), "already");
  assert.equal(PV.slug(""), "");
});

test("assignIds numbers duplicates and never leaves an empty id", () => {
  const ids = PV.assignIds([
    { level: 1, text: "Intro" },
    { level: 2, text: "Intro" },
    { level: 2, text: "Intro" },
    { level: 3, text: "!!!" }
  ]);
  assert.deepEqual(ids.map(function (e) { return e.id; }),
    ["intro", "intro-2", "intro-3", "section"]);
  assert.deepEqual(ids.map(function (e) { return e.level; }), [1, 2, 2, 3]);
});

test("currentIndex is the heading nearest above the reading line", () => {
  assert.equal(PV.currentIndex([], 10), -1);
  assert.equal(PV.currentIndex([-50, 0, 30], 24), 1);
  assert.equal(PV.currentIndex([10, 20, 30], 0), 0);
  assert.equal(PV.currentIndex([-10, -5], 100), 1);
});

test("a table wider than its box is the only thing that scrolls", () => {
  assert.equal(PV.isWide(400, 401), false);
  assert.equal(PV.isWide(400, 402), true);
  assert.equal(PV.isWide(400, 400), false);
});

// ---- The security renderers ---------------------------------------------

// **The renderers themselves, before `renderMarkdown`'s belt.** The belt
// turns any `<img` into text, so a floor that only looked at the parsed
// document could not tell a safe renderer from an unsafe one wearing the
// belt: the mutation that returns `<img src=...>` stayed green here until
// this test was added.
test("the renderers alone produce no <img, no href and no markup", () => {
  const r = PV.createRenderers(env());
  const image = r.image("https://example.com/x.png", "", "alt");
  assert.equal(/<img\b/i.test(image), false);
  assert.match(image, /alt/);
  assert.match(image, /https:\/\/example\.com\/x\.png/);
  const link = r.link("https://example.com/path", "", "go");
  assert.equal(/href=/i.test(link), false);
  assert.match(link, /go/);
  assert.match(link, /example\.com\/path/);
  const html = r.html("<script>alert(1)</script>");
  assert.equal(/<script/i.test(html), false);
  assert.match(html, /&lt;script&gt;/);
});

test("an image is text: the output has no <img and keeps alt and target", () => {
  const html = PV.renderMarkdown("![alt text](https://example.com/x.png)", env());
  assert.equal(/<img\b/i.test(html), false);
  assert.match(html, /pv-image/);
  assert.match(html, /alt text/);
  assert.match(html, /https:\/\/example\.com\/x\.png/);
  assert.match(html, /remote/);
});

test("a local image is text too, and has no remote badge", () => {
  const html = PV.renderMarkdown("![shot](../img/a.png)", env());
  assert.equal(/<img\b/i.test(html), false);
  assert.match(html, /\.\.\/img\/a\.png/);
  assert.equal(/remote/.test(html), false);
});

test("a link is text: the output has no href", () => {
  const html = PV.renderMarkdown("[go](https://example.com/path)", env());
  assert.equal(/href=/i.test(html), false);
  assert.match(html, /pv-link/);
  assert.match(html, /example\.com\/path/);
});

test("a javascript: link is text and still no href", () => {
  const html = PV.renderMarkdown("[x](javascript:alert(1))", env());
  assert.equal(/href=/i.test(html), false);
  assert.equal(/<script/i.test(html), false);
});

test("raw HTML is escaped, including img and iframe", () => {
  const html = PV.renderMarkdown(
    "<img src=\"https://example.com/a.png\">\n\n<iframe src=\"https://example.com\"></iframe>",
    env()
  );
  assert.equal(/<img\b/i.test(html), false);
  assert.equal(/<iframe\b/i.test(html), false);
  assert.match(html, /&lt;img/);
  assert.match(html, /&lt;iframe/);
});

test("a task list is a drawn box, not an <input>", () => {
  const html = PV.renderMarkdown("- [x] done\n- [ ] todo", env());
  assert.equal(/<input\b/i.test(html), false);
  assert.match(html, /pv-task on/);
  assert.match(html, /aria-checked="true"/);
  assert.match(html, /aria-checked="false"/);
});

test("a link keeps the rendering of its label, and raw HTML inside it stays text", () => {
  const bold = PV.renderMarkdown("[**go**](https://example.com)", env());
  assert.match(bold, /<strong>go<\/strong>/);
  assert.equal(/href=/i.test(bold), false);
  const raw = PV.renderMarkdown("[<script>alert(1)</script>](https://example.com)", env());
  assert.equal(/<script/i.test(raw), false);
  assert.match(raw, /&lt;script&gt;/);
  assert.equal(/href=/i.test(raw), false);
  const picture = PV.renderMarkdown("[![alt](https://example.com/x.png)](https://example.com)", env());
  assert.equal(/<img\b/i.test(picture), false);
  assert.match(picture, /pv-image/);
});

test("a fenced block with a known language is highlighted; an unknown one is plain", () => {
  const known = PV.renderMarkdown("```js\nconst a = 1;\n```", env());
  assert.match(known, /pv-code-lang/);
  assert.match(known, /hljs-keyword/);
  const unknown = PV.renderMarkdown("```not-a-language\nx\n```", env());
  assert.equal(/hljs-/.test(unknown), false);
  assert.match(unknown, /not-a-language/);
});

// **The fixture is the shared one** (`test/fixtures/`), not strings repeated
// here: the host-side tests can point at the same file, and a case added for
// one is a case the other sees.
test("the security fixture renders as text with nothing loadable", () => {
  const fixture = fs.readFileSync(
    path.join(HERE, "..", "..", "..", "test", "fixtures", "markdown-preview-security.md"),
    "utf8"
  );
  const html = PV.renderMarkdown(fixture, env());
  assert.equal(/<img\b/i.test(html), false, "a live <img>");
  assert.equal(/<script\b/i.test(html), false, "a live <script>");
  assert.equal(/<iframe\b/i.test(html), false, "a live <iframe>");
  assert.equal(/<svg\b/i.test(html), false, "a live <svg>");
  assert.equal(/<[a-z][^>]*\bhref\s*=/i.test(html), false, "a live href");
  assert.match(html, /pv-image/, "every image is a chip");
  assert.match(html, /&lt;script/, "raw HTML is escaped text");
  assert.match(html, /pv-code/, "the code block that mentions tags is still a code block");
});

// ---- The look ------------------------------------------------------------

test("the body size is the host's floor, never the fallback", () => {
  const below = PV.cssTokens({ size: { body: 12, min: 16, line_height: 20 } });
  assert.equal(below["--pv-size"], "16px");
  const above = PV.cssTokens({ size: { body: 18, min: 13 } });
  assert.equal(above["--pv-size"], "18px");
});

function shared() {
  return JSON.parse(fs.readFileSync(
    path.join(HERE, "..", "..", "..", "src", "input", "control-room-look.json"),
    "utf8"
  ));
}

test("the shared Markdown numbers become the page's tokens", () => {
  const m = shared().numbers.markdown;
  const t = PV.cssTokens({
    size: { body: 13, min: 13, line_height: 20 },
    markdown: {
      body_line_height: m.body_line_height.v,
      code_line_height: m.code_line_height.v,
      measure_ch: m.measure_ch.v,
      heading_1: m.heading_1.v,
      heading_2: m.heading_2.v
    }
  });
  assert.ok(Number(t["--pv-line-body"]) < 4,
    "the body line height is a CSS multiplier, not a point size");
  assert.ok(Number(t["--pv-line-code"]) < 4,
    "the code line height is a CSS multiplier, not a point size");
  assert.equal(t["--pv-measure"], "70ch");
  assert.equal(t["--pv-h1"], "17px");
  assert.equal(t["--pv-h2"], "15px");
  assert.equal(t["--pv-source-line"], "20px",
    "the source view's line height is the host's point size with px on it");
});

test("the host's colours, font, radius and syntax colours become tokens", () => {
  const t = PV.cssTokens({
    dark: true,
    colours: {
      text: "#111111", text_secondary: "#222222", text_tertiary: "#333333",
      well: "#444444", row: "#555555", line: "#666666", line_faint: "#777777",
      attention: "#888888", problem: "#999999", syntax_keyword: "#AABBCC"
    },
    font: { ui: "UI Face", mono: "Mono Face" },
    radius: { card: 6 }
  });
  assert.equal(t["--pv-text"], "#111111");
  assert.equal(t["--pv-row"], "#555555");
  assert.equal(t["--pv-accent"], "#888888");
  assert.equal(t["--pv-font-ui"], '"UI Face", system-ui, sans-serif');
  assert.equal(t["--pv-font-mono"], '"Mono Face", monospace');
  assert.equal(t["--pv-radius"], "6px");
  assert.equal(t["--pv-syn-keyword"], "#AABBCC");
});

test("a host that answers none of the new keys leaves fallbacks, not a palette", () => {
  const t = PV.cssTokens({});
  assert.equal(t["--pv-syn-keyword"], undefined);
  assert.equal(t["--pv-line-body"], undefined);
  assert.equal(t["--pv-line-code"], undefined);
  assert.equal(t["--pv-measure"], undefined);
  assert.equal(t["--pv-h1"], undefined);
});

test("markdown.js keeps no colour palette of its own", () => {
  // The seven colours live once, in `control-room-look.json`. A hex value in
  // this file is a second palette even before a host answers, which is the
  // thing this task moved out.
  const js = fs.readFileSync(path.join(HERE, "markdown.js"), "utf8");
  const hex = js.match(/#(?:[0-9a-fA-F]{8}|[0-9a-fA-F]{6}|[0-9a-fA-F]{3})\b/g) || [];
  assert.deepEqual(hex, []);
});

test("the shared look data is the one source of the palette and the numbers", () => {
  const look = shared();
  for (const token of PV.SYNTAX_TOKENS) {
    const entry = look.colors["syntax_" + token];
    assert.ok(entry && entry.light && entry.dark, "colors.syntax_" + token);
  }
  const m = look.numbers.markdown;
  assert.deepEqual([1, 2, 3, 4, 5, 6].map((n) => m["heading_" + n].v),
    [17, 15, 13, 13, 13, 13]);
  assert.equal(m.body_line_height.v, 1.65);
  assert.equal(m.code_line_height.v, 1.45);
  assert.equal(m.measure_ch.v, 70);
  const row = look.contrast.pairs.find((p) => p.on === "surface_row");
  for (const token of PV.SYNTAX_TOKENS) {
    assert.ok(row.text.includes("syntax_" + token),
      "contrast.pairs has no surface_row check for syntax_" + token);
  }
});

// The accepted design's floor: every syntax token reaches 4.5:1 against the
// code block's ground. The ground is the host's `surface_row` from the data
// both hosts are generated from -- not a colour this page chose.
function channel(v) {
  v /= 255;
  return v <= 0.04045 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
}

function luminance(hex) {
  const h = hex.replace("#", "");
  const r = parseInt(h.slice(0, 2), 16);
  const g = parseInt(h.slice(2, 4), 16);
  const b = parseInt(h.slice(4, 6), 16);
  return 0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b);
}

function contrast(a, b) {
  const la = luminance(a);
  const lb = luminance(b);
  const hi = Math.max(la, lb);
  const lo = Math.min(la, lb);
  return (hi + 0.05) / (lo + 0.05);
}

test("every syntax token keeps 4.5:1 against the host's row", () => {
  const look = shared();
  const grounds = {
    light: look.colors.surface_row.light,
    dark: look.colors.surface_row.dark
  };
  for (const theme of ["light", "dark"]) {
    for (const token of PV.SYNTAX_TOKENS) {
      const colour = look.colors["syntax_" + token][theme];
      const ratio = contrast(colour, grounds[theme]);
      assert.ok(ratio >= 4.5,
        theme + " " + token + " " + colour +
        " on " + grounds[theme] + " is " + ratio.toFixed(2) + ": under 4.5");
    }
  }
});

// ---- The page itself -----------------------------------------------------

test("the page asks the host for its look and loads the pure half", () => {
  const page = fs.readFileSync(path.join(HERE, "index.html"), "utf8");
  // The call, not just the word: the page still mentions "look" in prose.
  assert.match(page, /await\s+window\.polter\.look\(\)/);
  assert.match(page, /src="markdown\.js"/);
  assert.match(page, /article\s*\{\s*width:\s*100%/);
  assert.match(page, /line-height:\s*var\(--pv-line-body\b/);
  assert.match(page, /var\(--pv-h1\b/);
  assert.match(page, /line-height:\s*var\(--pv-source-line\)/);
});

test("no literal font size in the page is below the 13 pt floor", () => {
  const page = fs.readFileSync(path.join(HERE, "index.html"), "utf8");
  const sizes = [...page.matchAll(/font-size\s*:\s*([0-9.]+)px/g)];
  for (const m of sizes) {
    assert.ok(Number(m[1]) >= 13,
      "index.html sets font-size: " + m[1] + "px, below the 13 pt floor");
  }
});

test("the page paints no hex colour outside a var() fallback", () => {
  const page = fs.readFileSync(path.join(HERE, "index.html"), "utf8");
  // Fallbacks are the page's defaults until the host answers; a hex anywhere
  // else is the page inventing a palette, which is the gap this task closes.
  const withoutFallbacks = page.replace(/var\([^)]*\)/g, "");
  const hex = withoutFallbacks.match(/#(?:[0-9a-fA-F]{8}|[0-9a-fA-F]{6}|[0-9a-fA-F]{3})\b/g) || [];
  assert.deepEqual(hex, []);
});

// Exercise the actual page's visibility routine and layout declaration.
test("outline preference controls both layouts and the rendered pane fills its width", () => {
  const html = fs.readFileSync(path.join(HERE, "index.html"), "utf8");
  const showToc = html.match(/function showToc\(\) \{[\s\S]*?\n  \}/)[0];
  const el = {
    btnToc: { hidden: false, setAttribute() {}, classList: { toggle() {} } },
    tocWide: {}, tocNarrow: {}
  };
  const render = new Function("el", "view", "tocCount", "outlineVisible",
    showToc + "\nshowToc();");
  render(el, "render", 2, false);
  assert.equal(el.tocWide.hidden, true);
  assert.equal(el.tocNarrow.hidden, true);
  assert.equal(el.btnToc.hidden, false);
  render(el, "render", 2, true);
  assert.equal(el.tocWide.hidden, false);
  assert.equal(el.tocNarrow.hidden, false);
  render(el, "source", 2, true);
  assert.equal(el.btnToc.hidden, true);
  assert.equal(el.tocWide.hidden, true);
  render(el, "render", 1, true);
  assert.equal(el.btnToc.hidden, true);
  const article = html.match(/\n  article \{([^}]+)\}/)[1];
  assert.match(article, /width:\s*100%/);
  assert.doesNotMatch(article, /max-width:/);
});

test("outline toggle sends the new preference to the host and stores a browser fallback", async () => {
  const html = fs.readFileSync(path.join(HERE, "index.html"), "utf8");
  const listener = html.match(/el\.btnToc\.addEventListener\("click", function \(\) \{[\s\S]*?\n  \}\);/)[0];
  let click, saved, hostChoice, shown;
  const el = { btnToc: { addEventListener(_event, callback) { click = callback; } } };
  const localStorage = { setItem(key, value) { saved = [key, value]; } };
  const window = { polter: { async look(options) { hostChoice = options.markdownOutlineVisible; } } };
  new Function("el", "localStorage", "window", "showToc", "requestAnimationFrame",
    "var outlineVisible = true;\n" + listener)(el, localStorage, window, () => { shown = true; }, () => {});
  click();
  assert.deepEqual(saved, ["markdownOutlineVisible", "false"]);
  assert.equal(hostChoice, false);
  assert.equal(shown, true);
  click();
  assert.deepEqual(saved, ["markdownOutlineVisible", "true"]);
  assert.equal(hostChoice, true);
});
