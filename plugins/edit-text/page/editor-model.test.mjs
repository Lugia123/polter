// The page's pure half, tested without a window or a bridge (task 3493).
//
//   node --test plugins/edit-text/page/editor-model.test.mjs
//
// **A page that is only tested by opening it is not tested.** The three
// questions here -- what the name says the language is, how the text indents,
// and what a proposal changes -- are the ones a mistake looks plausible in:
// "Zig" drawn as plain text, a four-space file shown as two, a proposal that
// counts segments where a person counts lines. Each case below is one of
// those readings, and the failure names it.

import test from "node:test";
import assert from "node:assert/strict";

import {
  extensionOf,
  languageForName,
  labelForLanguage,
  indentOf,
  proposalSummary,
  saveBlocked,
} from "./editor-model.mjs";

test("the extension is after the last dot, and a dotfile has none", () => {
  assert.equal(extensionOf("main.zig"), "zig");
  assert.equal(extensionOf("a/b/MAIN.ZIG"), "zig");
  assert.equal(extensionOf("archive.tar.gz"), "gz");
  assert.equal(extensionOf(".gitignore"), "");
  assert.equal(extensionOf("file."), "");
  assert.equal(extensionOf("no-dot"), "");
  assert.equal(extensionOf(""), "");
  assert.equal(extensionOf(null), "");
});

test("a name says what language it is, and says nothing when it does not", () => {
  assert.equal(languageForName("main.zig"), "zig");
  assert.equal(languageForName("src/lib.rs"), "rust");
  assert.equal(languageForName("README.MD"), "markdown");
  assert.equal(languageForName("a.ts"), "typescript");
  assert.equal(languageForName("a.tsx"), "tsx");
  assert.equal(languageForName("Dockerfile"), "dockerfile");
  assert.equal(languageForName("Makefile"), "makefile");
  assert.equal(languageForName("CMakeLists.txt"), "cmake");
  assert.equal(languageForName("LICENSE"), "text");
  assert.equal(languageForName(".gitignore"), null);
  assert.equal(languageForName("no-dot"), null);
  assert.equal(languageForName("unknown.weird"), null);
  assert.equal(languageForName(""), null);
  // The label is the id's, and an id nobody named has none -- the page shows
  // the id rather than inventing a sentence.
  assert.equal(labelForLanguage("zig"), "Zig");
  assert.equal(labelForLanguage("markdown"), "Markdown");
  assert.equal(labelForLanguage(null), null);
  assert.equal(labelForLanguage("not-a-language"), null);
});

test("indentation is read off every line, not off the first one", () => {
  // Four spaces, with a two-space continuation line: the GCD is 2, so the
  // step is 2 rather than the first indented line's 4. A rule that took the
  // first line would call this file 4 and put every Tab at the wrong column.
  assert.deepEqual(indentOf("a\n    b\n  c\n"), { kind: "spaces", width: 2 });
  assert.deepEqual(indentOf("a\n    b\n        c\n"), { kind: "spaces", width: 4 });
  assert.deepEqual(indentOf("a\n\tb\n\t\tc\n"), { kind: "tabs", width: 4 });
  // A tab followed by alignment spaces is still a tab-indented line.
  assert.deepEqual(indentOf("a\n\t b\n\t\tc\n"), { kind: "tabs", width: 4 });
  // Both kinds is mixed, and it is not normalised into one of them.
  assert.deepEqual(indentOf("a\n\tb\n  c\n"), { kind: "mixed", width: 4 });
  // Blank lines carry no evidence.
  assert.deepEqual(indentOf("\n   \n\t\n"), { kind: "none", width: 4 });
  assert.deepEqual(indentOf("one\n two\n"), { kind: "spaces", width: 4 });
  assert.deepEqual(indentOf("no indentation\n"), { kind: "none", width: 4 });
  assert.deepEqual(indentOf(""), { kind: "none", width: 4 });
});

test("a proposal is counted in lines, and only in what this side changed", () => {
  const proposal = {
    disk_changed: false,
    whole_file: false,
    segments: [
      { kind: "same", base: ["a"], mine: ["a"], theirs: ["a"] },
      { kind: "mine_only", base: [], mine: ["added one", "added two"], theirs: [] },
      { kind: "mine_only", base: ["old"], mine: ["new", "newer"], theirs: [] },
      { kind: "mine_only", base: ["gone"], mine: [], theirs: [] },
      { kind: "theirs_only", base: [], mine: [], theirs: ["not mine"] },
      { kind: "conflict", base: ["x"], mine: ["y"], theirs: ["z"] },
    ],
  };
  assert.deepEqual(proposalSummary(proposal), {
    added: 2, removed: 1, changed: 2, conflicts: 1, diskChanged: false, wholeFile: false,
  });
  assert.equal(proposalSummary(null).conflicts, 0);
  // A disk that moved is carried through even with no segment to look at.
  assert.equal(proposalSummary({ disk_changed: true, segments: [] }).diskChanged, true);
});

test("a proposal is blocked for exactly the two reasons the host refuses", () => {
  assert.equal(saveBlocked(null), "nothing to save");
  assert.equal(saveBlocked({ conflicts: 1, diskChanged: false }), "conflicts");
  assert.equal(saveBlocked({ conflicts: 0, diskChanged: true }), "disk_changed");
  assert.equal(saveBlocked({ conflicts: 0, diskChanged: false }), null);
});
