// The one entry file `tools/build-codemirror` bundles into the product the
// `edit-text` plugin ships (`plugins/edit-text/page/vendor/codemirror.bundle.js`).
//
// **This file is not shipped; the bundle it produces is.** Nothing in Polter's
// build compiles JavaScript (`PLAN.md` §2.2, `dev-docs/poltergeist/plugins.md`
// §四), so what the plugin loads is this file's output, committed beside the
// LICENSE. Rebuilding it is a person's step, run when CodeMirror is upgraded,
// and never part of `zig build`.
//
// What it exposes is deliberately small: an editor with the extensions the
// plugin's page actually uses, a language extension chosen by the id the page
// found in the file's name (or by the core, when it sends one), and a change
// listener. A page that wanted more would import CodeMirror itself and get a
// second copy of it.
//
// **Every language here is one the page can actually reach.** They are bundled
// eagerly rather than fetched, because the preview runs with no network: a
// language that was not in this file would simply never highlight, and the
// page would show plain text without saying why. The set is the one
// `plugins/edit-text/page/editor-model.mjs` names; a file whose language is
// not here is drawn plain and its header says so.
//
// Adding a language is three edits in this repository: the import below, the
// name in `editor-model.mjs`'s table, and a rebuild. The bundle gate pins the
// result (`tools/the-editor-bundle-is-the-pinned-one.py`), so a page that
// names a language this file does not carry is caught by the reading, not by
// a promise.

import { EditorState } from "@codemirror/state";
import {
  EditorView,
  lineNumbers,
  highlightActiveLine,
  drawSelection,
  keymap,
} from "@codemirror/view";
import { history, historyKeymap, defaultKeymap, indentWithTab } from "@codemirror/commands";
import {
  syntaxHighlighting,
  HighlightStyle,
  StreamLanguage,
  bracketMatching,
  foldGutter,
  indentUnit,
} from "@codemirror/language";
import { tags } from "@lezer/highlight";

import { javascript } from "@codemirror/lang-javascript";
import { json } from "@codemirror/lang-json";
import { css as cssLanguage } from "@codemirror/lang-css";
import { html as htmlLanguage } from "@codemirror/lang-html";
// **Markdown is deliberately not imported.** `@codemirror/lang-markdown`
// carries a regular expression that spells `https?://` in an alternation with
// `mailto:` and `xmpp:`, and the bundle gate cannot tell a regex literal from
// a loader address in minified output -- so bundling it would either fail the
// gate or force the gate to stop judging addresses. The editor's contract for
// Markdown is "edit the source", and the source is shown plain; the rendered
// page is `view-markdown`'s, which is where Markdown visuals live.

import { python } from "@codemirror/legacy-modes/mode/python";
import { rust } from "@codemirror/legacy-modes/mode/rust";
import { go } from "@codemirror/legacy-modes/mode/go";
import { shell } from "@codemirror/legacy-modes/mode/shell";
import { sql } from "@codemirror/legacy-modes/mode/sql";
import { swift } from "@codemirror/legacy-modes/mode/swift";
import { toml } from "@codemirror/legacy-modes/mode/toml";
import { yaml } from "@codemirror/legacy-modes/mode/yaml";
import { diff } from "@codemirror/legacy-modes/mode/diff";
import { properties } from "@codemirror/legacy-modes/mode/properties";
import { dockerFile } from "@codemirror/legacy-modes/mode/dockerfile";
import { powerShell } from "@codemirror/legacy-modes/mode/powershell";
import { cmake } from "@codemirror/legacy-modes/mode/cmake";
import { lua } from "@codemirror/legacy-modes/mode/lua";
import { ruby } from "@codemirror/legacy-modes/mode/ruby";
import { perl } from "@codemirror/legacy-modes/mode/perl";
import { r } from "@codemirror/legacy-modes/mode/r";
import { haskell } from "@codemirror/legacy-modes/mode/haskell";
import { xml } from "@codemirror/legacy-modes/mode/xml";
import {
  c as cLanguage,
  cpp as cppLanguage,
  java as javaLanguage,
  csharp as csharpLanguage,
  kotlin as kotlinLanguage,
  dart as dartLanguage,
  scala as scalaLanguage,
  objectiveC as objectiveCLanguage,
} from "@codemirror/legacy-modes/mode/clike";

/// The colours, aligned with the host's own token names rather than picked
/// here -- a preview that coloured a comment differently from the window
/// around it would be a second palette. The host hands the real values to the
/// page over the bridge (`look`), and this is only what a page shows before
/// the first answer arrives.
///
/// **A variable with a fixed fallback, not a fixed colour.** The page sets
/// `--cm-keyword` and its siblings from `look` when the host sends them; a
/// host that sends nothing (or a page opened with no bridge) still gets the
/// default. CodeMirror writes the string into an inline style, where a
/// `var()` is as valid as a hex triplet.
const highlight = HighlightStyle.define([
  { tag: tags.keyword, color: "var(--cm-keyword, #c678dd)" },
  { tag: [tags.string, tags.special(tags.string)], color: "var(--cm-string, #98c379)" },
  { tag: [tags.number, tags.bool, tags.null], color: "var(--cm-number, #d19a66)" },
  { tag: tags.comment, color: "var(--cm-comment, #7f848e)", fontStyle: "italic" },
  { tag: [tags.typeName, tags.className], color: "var(--cm-type, #e5c07b)" },
  { tag: tags.propertyName, color: "var(--cm-property, #61afef)" },
  { tag: tags.heading, color: "var(--cm-heading, #e06c75)", fontWeight: "600" },
  { tag: tags.link, color: "var(--cm-link, #61afef)", textDecoration: "underline" },
  { tag: tags.invalid, color: "var(--cm-invalid, #e06c75)" },
]);

/// The language side of one editor, by the id the page found.
///
/// **An id this build does not know is plain text, not a guess.** Returning
/// `null` is what lets the page say "no highlighting for this kind" rather
/// than colouring Zig as JavaScript because both looked close enough.
function languageExtension(id) {
  if (!id) return null;
  switch (id) {
    case "javascript": return javascript();
    case "typescript": return javascript({ typescript: true });
    case "jsx": return javascript({ jsx: true });
    case "tsx": return javascript({ typescript: true, jsx: true });
    case "json": return json();
    case "css": return cssLanguage();
    case "html": return htmlLanguage();
    case "xml": return StreamLanguage.define(xml);
    case "python": return StreamLanguage.define(python);
    case "rust": return StreamLanguage.define(rust);
    case "go": return StreamLanguage.define(go);
    case "shell": return StreamLanguage.define(shell);
    case "sql": return StreamLanguage.define(sql);
    case "swift": return StreamLanguage.define(swift);
    case "toml": return StreamLanguage.define(toml);
    case "yaml": return StreamLanguage.define(yaml);
    case "diff": return StreamLanguage.define(diff);
    case "properties": return StreamLanguage.define(properties);
    case "dockerfile": return StreamLanguage.define(dockerFile);
    case "powershell": return StreamLanguage.define(powerShell);
    case "cmake": return StreamLanguage.define(cmake);
    case "lua": return StreamLanguage.define(lua);
    case "ruby": return StreamLanguage.define(ruby);
    case "perl": return StreamLanguage.define(perl);
    case "r": return StreamLanguage.define(r);
    case "haskell": return StreamLanguage.define(haskell);
    case "c": return StreamLanguage.define(cLanguage);
    case "cpp": return StreamLanguage.define(cppLanguage);
    case "java": return StreamLanguage.define(javaLanguage);
    case "csharp": return StreamLanguage.define(csharpLanguage);
    case "kotlin": return StreamLanguage.define(kotlinLanguage);
    case "dart": return StreamLanguage.define(dartLanguage);
    case "scala": return StreamLanguage.define(scalaLanguage);
    case "objectivec": return StreamLanguage.define(objectiveCLanguage);
    default: return null;
  }
}

/// **The ids this build can colour.** The page reads it to decide whether to
/// promise highlighting in the header: a language name it can show but not
/// colour is a sentence it should not say.
export function languages() {
  return [
    "javascript", "typescript", "jsx", "tsx", "json", "css", "html", "xml", "python", "rust", "go", "shell", "sql", "swift",
    "toml", "yaml", "diff", "properties", "dockerfile", "powershell",
    "cmake", "lua", "ruby", "perl", "r", "haskell", "c", "cpp", "java",
    "csharp", "kotlin", "dart", "scala", "objectivec",
  ];
}

/// CodeMirror 6, arranged the way the plugin's page uses it.
///
/// `options` is an object:
///   readOnly   the preview half of the plugin: no typing, no key that edits
///   language   an id from `languages()`, or null for plain text
///   indent     `{ kind: "spaces"|"tabs"|"none", width }` from the page
///   tabSize    how wide a tab is drawn
///   onChange   called with the whole document after every change
///
/// **The whole document after every change**, which includes the commit a
/// composition ends with: a page that wanted only the committed text should
/// compare against `view.composing` rather than keep a second copy of the
/// composition rules.
export function makeEditor(parent, text, options) {
  // The old call shape was `(parent, text, readOnly, onChange)`. It is kept
  // here because a bundle and a page are two files that can be copied apart;
  // a page from before this build must not call a function that silently
  // reads its boolean as an options object.
  if (typeof options === "boolean" || typeof options === "function") {
    options = { readOnly: !!options, onChange: arguments[3] };
  }
  options = options || {};
  const readOnly = !!options.readOnly;
  const indent = options.indent || { kind: "none", width: 4 };
  const tabSize = Math.max(1, Math.min(16, Number(options.tabSize || indent.width || 4)));
  const unit = indent.kind === "tabs" ? "\t" : " ".repeat(Math.max(1, Number(indent.width || 4)));
  const lang = languageExtension(options.language);
  const extensions = [
    lineNumbers(),
    foldGutter(),
    history(),
    drawSelection(),
    highlightActiveLine(),
    bracketMatching(),
    keymap.of([...defaultKeymap, ...historyKeymap, indentWithTab]),
    syntaxHighlighting(highlight),
    EditorState.readOnly.of(readOnly),
    // **`readOnly` alone, not `editable: false`.** A preview must still take
    // a selection so its text can be copied; `editable: false` takes the
    // caret and the selection with it in WebKit. The read-only facet is what
    // refuses every transaction that would change the document.
    EditorState.tabSize.of(tabSize),
    indentUnit.of(unit),
    EditorView.theme({
      "&": { height: "100%" },
      ".cm-scroller": { overflow: "auto", fontFamily: "inherit", fontSize: "inherit", lineHeight: "inherit" },
      ".cm-content": { padding: "10px 0" },
      ".cm-gutters": { border: "0", background: "transparent" },
    }),
  ];
  if (lang) extensions.push(lang);
  extensions.push(EditorView.updateListener.of((update) => {
    if (!update.docChanged || !options.onChange) return;
    options.onChange(update.state.doc.toString());
  }));
  return new EditorView({
    state: EditorState.create({ doc: text || "", extensions }),
    parent,
  });
}

export { EditorView, EditorState, languageExtension };
