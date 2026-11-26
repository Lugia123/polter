// The pure half of the `edit-text` plugin's page (task 3493).
//
// **No DOM, no bridge, no CodeMirror.** These are the three questions the page
// asks of a file before it draws anything -- what language its name says it
// is, how it indents, and what a proposal would change -- and they live in
// their own module so `node --test editor-model.test.mjs` can answer them
// without a window. A page tested by opening it is a page nobody tests.

/// What a file's name says it is, by the extension the name ends in.
///
/// **The id is a name, not a promise of colour.** `zig` is here because a
/// person should read "Zig" in the header; the bundle's `languages()` decides
/// whether anything can be coloured, and the page intersects the two rather
/// than colouring a file in the wrong grammar. Markdown is here for the same
/// reason: this page edits its source, and the rendered document is
/// `view-markdown`'s.
const BY_EXTENSION = {
  txt: "text", text: "text", log: "text", csv: "text", tsv: "text", rst: "text",
  md: "markdown", markdown: "markdown", mdown: "markdown", mkd: "markdown",
  js: "javascript", mjs: "javascript", cjs: "javascript", jsx: "jsx",
  ts: "typescript", mts: "typescript", cts: "typescript", tsx: "tsx",
  json: "json", jsonc: "json", json5: "json",
  css: "css", scss: "css", sass: "css", less: "css",
  html: "html", htm: "html", xhtml: "html",
  xml: "xml", svg: "xml", plist: "xml",
  py: "python", pyw: "python", pyi: "python",
  rs: "rust",
  go: "go",
  sh: "shell", bash: "shell", zsh: "shell", fish: "shell", ksh: "shell",
  sql: "sql",
  swift: "swift",
  toml: "toml",
  yml: "yaml", yaml: "yaml",
  diff: "diff", patch: "diff",
  ini: "properties", cfg: "properties", conf: "properties", env: "properties",
  properties: "properties", editorconfig: "properties",
  ps1: "powershell", psm1: "powershell",
  cmake: "cmake",
  lua: "lua",
  rb: "ruby", rake: "ruby", gemspec: "ruby",
  pl: "perl", pm: "perl",
  r: "r",
  hs: "haskell",
  c: "c", h: "c",
  cc: "cpp", cpp: "cpp", cxx: "cpp", hpp: "cpp", hh: "cpp", hxx: "cpp",
  m: "objectivec", mm: "objectivec",
  java: "java",
  cs: "csharp",
  kt: "kotlin", kts: "kotlin",
  dart: "dart",
  scala: "scala",
  zig: "zig",
  // A language the page names but this bundle cannot colour is still worth
  // naming: the header says what the file is and the body is plain.
  vue: "vue", svelte: "svelte", ex: "elixir", exs: "elixir", erl: "erlang",
  clj: "clojure", cljs: "clojure", groovy: "groovy", gradle: "groovy",
  jl: "julia", nim: "nim", v: "v", proto: "protobuf", tf: "terraform",
  hcl: "hcl", nix: "nix", d: "d", pas: "pascal", f: "fortran", f90: "fortran",
  ml: "ocaml", fs: "fsharp", fsx: "fsharp", vb: "vb", asm: "assembly", s: "assembly",
  twig: "twig", liquid: "liquid", hbs: "handlebars", mustache: "handlebars",
  ejs: "ejs", pug: "pug", jade: "pug",
};

/// Names without an extension that still say what they are. **The basename
/// is compared without case**, and a dotfile is not an extension: `.gitignore`
/// has no `gitignore` type.
const BY_NAME = {
  makefile: "makefile", gnumakefile: "makefile", "cmakelists.txt": "cmake",
  dockerfile: "dockerfile", containerfile: "dockerfile",
  gemfile: "ruby", rakefile: "ruby", "guardfile": "ruby",
  "package.json": "json", "package-lock.json": "json",
  "tsconfig.json": "json", "composer.json": "json",
  license: "text", licence: "text", notice: "text", readme: "text",
  authors: "text", changelog: "text", copying: "text",
};

/// The label a person reads in the header. **English ids are the page's
/// vocabulary**; the page translates the label it shows, and this table is
/// only the fallback when a language has no translated name yet.
const LABELS = {
  text: "Plain text", markdown: "Markdown", javascript: "JavaScript",
  typescript: "TypeScript", jsx: "JavaScript JSX", tsx: "TypeScript JSX",
  json: "JSON", css: "CSS", html: "HTML", xml: "XML", python: "Python",
  rust: "Rust", go: "Go", shell: "Shell", sql: "SQL", swift: "Swift",
  toml: "TOML", yaml: "YAML", diff: "Diff", properties: "Properties",
  powershell: "PowerShell", cmake: "CMake", lua: "Lua", ruby: "Ruby",
  perl: "Perl", r: "R", haskell: "Haskell", c: "C", cpp: "C++",
  objectivec: "Objective-C", java: "Java", csharp: "C#", kotlin: "Kotlin",
  dart: "Dart", scala: "Scala", zig: "Zig", vue: "Vue", svelte: "Svelte",
  elixir: "Elixir", erlang: "Erlang", clojure: "Clojure", groovy: "Groovy",
  julia: "Julia", nim: "Nim", v: "V", protobuf: "Protocol Buffers",
  terraform: "Terraform", hcl: "HCL", nix: "Nix", d: "D", pascal: "Pascal",
  fortran: "Fortran", ocaml: "OCaml", fsharp: "F#", vb: "Visual Basic",
  assembly: "Assembly", twig: "Twig", liquid: "Liquid",
  handlebars: "Handlebars", ejs: "EJS", pug: "Pug", makefile: "Makefile",
  dockerfile: "Dockerfile",
};

/// The extension after the **last** dot, lowercased, or `""` when the name
/// has none. A dotfile (`.gitignore`) and a trailing dot (`file.`) have none;
/// that is the same rule `test/fixtures/preview-types.tsv` pins for the two
/// hosts' Content-Type table.
export function extensionOf(name) {
  if (typeof name !== "string") return "";
  const base = name.split(/[\\/]/).pop() || "";
  const at = base.lastIndexOf(".");
  if (at <= 0 || at === base.length - 1) return "";
  return base.slice(at + 1).toLowerCase();
}

/// The language id for a file's own name, or null when nothing says.
export function languageForName(name) {
  if (typeof name !== "string" || name.length === 0) return null;
  const base = (name.split(/[\\/]/).pop() || "").toLowerCase();
  const named = BY_NAME[base];
  if (named) return named;
  const ext = extensionOf(base);
  if (!ext) return null;
  return BY_EXTENSION[ext] || null;
}

/// The label to show for an id; `null` is not a language and has no label.
export function labelForLanguage(id) {
  return (id && LABELS[id]) || null;
}

function gcd(a, b) {
  while (b) { const t = a % b; a = b; b = t; }
  return a;
}

/// How a text indents, for the footer and for the editor's Tab width.
///
/// **Read off the leading whitespace of every non-blank line**, not off the
/// first indented line: one continuation line with two extra spaces would
/// otherwise decide a four-space file's Tab. Lines whose leading whitespace
/// holds a tab are "tab-indented" even when spaces follow the tab (alignment),
/// and a file with both kinds is `mixed` -- the same distinction the footer
/// shows, not a normalisation this page invents.
///
/// The width for spaces is the greatest common divisor of the leading-space
/// counts, kept inside 2..8; a GCD of 1 (a one-space file, or inconsistent
/// alignment) is reported as the common default 4 rather than 1, because a
/// Tab of one column helps nobody. No indentation at all is `none` with the
/// same default width: the file did not answer, and the editor needs a number.
export function indentOf(text) {
  const counts = [];
  let tabs = 0;
  let spaces = 0;
  const lines = String(text == null ? "" : text).split(/\r\n|\r|\n/);
  for (const line of lines) {
    // A line with nothing but whitespace is blank; its indentation says
    // nothing about the file's habit.
    if (line.trim() === "") continue;
    const lead = /^[ \t]+/.exec(line);
    if (!lead) continue;
    if (lead[0].includes("\t")) tabs++;
    else { spaces++; counts.push(lead[0].length); }
  }
  if (tabs && spaces) return { kind: "mixed", width: 4 };
  if (tabs) return { kind: "tabs", width: 4 };
  if (!counts.length) return { kind: "none", width: 4 };
  let g = counts[0];
  for (const n of counts) g = gcd(g, n);
  const width = g >= 2 && g <= 8 ? g : 4;
  return { kind: "spaces", width };
}

/// What a proposal would change, from the core's own segment table.
///
/// **The count is lines, not segments**: a segment is "one place", and a
/// person deciding whether to write wants to know how much text moves. Only
/// `mine_only` is counted -- `theirs_only` is somebody else's change already
/// on disk, and `same` is no change at all. A `conflict` is counted apart,
/// because it is the one kind the page must refuse to write through.
export function proposalSummary(proposal) {
  const out = { added: 0, removed: 0, changed: 0, conflicts: 0, diskChanged: false, wholeFile: false };
  if (!proposal || typeof proposal !== "object") return out;
  out.diskChanged = proposal.disk_changed === true;
  out.wholeFile = proposal.whole_file === true;
  for (const segment of proposal.segments || []) {
    if (!segment || typeof segment !== "object") continue;
    if (segment.kind === "conflict") { out.conflicts++; continue; }
    if (segment.kind !== "mine_only") continue;
    const base = Array.isArray(segment.base) ? segment.base.length : 0;
    const mine = Array.isArray(segment.mine) ? segment.mine.length : 0;
    if (base === 0) out.added += mine;
    else if (mine === 0) out.removed += base;
    else out.changed += Math.max(base, mine);
  }
  return out;
}

/// Whether a proposal may be handed to the host's confirmation.
///
/// **The page can only ask; the host decides and the person confirms.** This
/// is the page's own half of that rule and says the same thing the host says:
/// a disk that moved and a place both sides changed are not written through,
/// so a Save with either one must ask the person to look again rather than
/// offer a Write button that would be refused.
export function saveBlocked(summary) {
  if (!summary) return "nothing to save";
  if (summary.conflicts > 0) return "conflicts";
  if (summary.diskChanged) return "disk_changed";
  return null;
}
