#!/usr/bin/env node
/*
 * `view-csv`'s save side, tested under Node (task 3498, second shard).
 *
 * Run: node --test tools/csv-preview/save.test.cjs
 *
 * **What is measured here is the part that can be measured without a host**:
 * the text a save would hand the core, and the rules that decide whether a
 * save may happen at all. The core's own restoration (BOM, CRLF, final
 * newline) and the host's confirmation are cited in
 * `tools/build-preview-batch2/SAVE-DESIGN.md`; the real-machine seat
 * rechecks them.
 *
 * The load-bearing criterion is "a save carries the draft, not a rewrite":
 * every record the person did not touch is its own original text, in the
 * original order, and only the records they did touch are rebuilt. The
 * quoted-newline cases below are the ones where a naive "join the fields"
 * would silently change bytes: a CRLF inside quotes is a line ending to the
 * core's `eolOf`, not merely field text.
 */
"use strict";

const test = require("node:test");
const assert = require("node:assert");
const path = require("node:path");

const DIR = path.join(__dirname, "..", "..", "plugins", "view-csv", "page");
const CSV = require(path.join(DIR, "scan.js"));
const SAVE = require(path.join(DIR, "save-model.js"));

// A file shape the page could edit: the core's capability and this file's
// own checks all say yes.
function editableInfo(extra) {
  return Object.assign({
    kind: "file",
    can_edit: true,
    editable: true,
    not_editable: null,
    size: 64,
    version: "64:1700000000:abcdef",
  }, extra || {});
}
const UTF8 = { label: "utf-8", bom: false, certain: true };

// ---- The text a save sends ------------------------------------------------

test("an untouched LF file is sent exactly as it is", () => {
  const text = "a,b\n1,2\n";
  const model = CSV.parse(text);
  assert.strictEqual(CSV.serializeLF(model), text);
  assert.strictEqual(CSV.serialize(model), text);
});

test("an untouched CRLF file is sent as LF; the core puts the CRLF back", () => {
  const text = "a,b\r\n1,2\r\n";
  const model = CSV.parse(text);
  assert.strictEqual(CSV.serializeLF(model), "a,b\n1,2\n");
  // The model itself still round-trips byte for byte.
  assert.strictEqual(CSV.serialize(model), text);
});

test("a file with no final line ending keeps that in the save text", () => {
  const text = "a,b\r\n1,2";
  const model = CSV.parse(text);
  assert.strictEqual(CSV.serializeLF(model), "a,b\n1,2");
});

test("a CRLF inside quotes is normalised too, so base and mine compare equal", () => {
  // The whole file is uniform CRLF -- the quoted newline included -- which
  // is what the core's `eolOf` calls `crlf` and allows editing.
  const text = 'a,"x\r\ny"\r\nb,c\r\n';
  const model = CSV.parse(text);
  assert.strictEqual(CSV.serialize(model), text);
  assert.strictEqual(CSV.serializeLF(model), 'a,"x\ny"\nb,c\n');
});

test("a lone CR inside quotes is content and survives the save text", () => {
  const text = 'a,"x\r"\r\nb,c\r\n';
  const model = CSV.parse(text);
  assert.strictEqual(CSV.serialize(model), text);
  assert.strictEqual(CSV.serializeLF(model), 'a,"x\r"\nb,c\n');
});

test("a changed cell rewrites only its record; every other record is its own raw", () => {
  const text = 'a, "b" ,c\r\n1,2,3\r\n4,5,6\r\n';
  const model = CSV.parse(text);
  assert.strictEqual(CSV.setField(model, 1, 1, "twenty"), true);
  assert.strictEqual(CSV.serializeLF(model), 'a, "b" ,c\n1,twenty,3\n4,5,6\n');

  const before = CSV.serialize(CSV.parse(text)).split("\r\n");
  const after = CSV.serializeLF(model).split("\n");
  assert.strictEqual(after[0], "a, \"b\" ,c");
  assert.strictEqual(after[2], "4,5,6");
  assert.notStrictEqual(before[1], after[1]);
});

test("sorting is a view, not a reorder of the file", () => {
  const text = "c,3\nb,2\na,1\n";
  const model = CSV.parse(text);
  // What the table's sort would do to its view: [2, 1, 0].
  const view = [2, 1, 0];
  // The edit addresses record 0 (the "c" row), wherever it is on screen.
  CSV.setField(model, view[2], 1, "three");
  assert.strictEqual(CSV.serializeLF(model), "c,three\nb,2\na,1\n");
});

test("editing one field beside a quoted CRLF keeps the quoted shape", () => {
  const text = 'a,"x\r\ny",c\r\n1,2,3\r\n';
  const model = CSV.parse(text);
  assert.strictEqual(CSV.setField(model, 0, 2, "C"), true);
  // The untouched quoted field keeps its own bytes (`raw`), including the
  // CRLF the save text normalises to LF for the core to put back.
  assert.strictEqual(CSV.serializeLF(model), 'a,"x\ny",C\n1,2,3\n');
  assert.strictEqual(CSV.serialize(model), 'a,"x\r\ny",C\r\n1,2,3\r\n');
});

test("a changed value that gains a delimiter, quote or newline is quoted and escaped", () => {
  for (const [value, expected] of [
    ["a,b", '"a,b"'],
    ['a"b', '"a""b"'],
    ["a\nb", '"a\nb"'],
  ]) {
    const model = CSV.parse("x\n");
    CSV.setField(model, 0, 0, value);
    assert.strictEqual(CSV.serializeLF(model), expected + "\n", JSON.stringify(value));
  }
});

// ---- What may be edited ---------------------------------------------------

test("the editable case: capability, core permission, UTF-8, one ending, a version", () => {
  const text = 'a,"x\r\ny"\r\nb,c\r\n';
  const model = CSV.parse(text);
  assert.strictEqual(SAVE.editableScope(editableInfo(), UTF8, model, text), null);
});

test("every refusal is its own word, not one silence", () => {
  const lf = "a,b\n";
  const lfModel = CSV.parse(lf);
  const cases = [
    [editableInfo({ can_edit: undefined }), UTF8, lfModel, lf, "no-capability"],
    [editableInfo({ editable: false, not_editable: "too_big" }), UTF8, lfModel, lf, "too_big"],
    [editableInfo({ editable: false, not_editable: "binary" }), UTF8, lfModel, lf, "binary"],
    [editableInfo({ editable: false, not_editable: "not_utf8" }), UTF8, lfModel, lf, "not_utf8"],
    [editableInfo({ editable: false, not_editable: null }), UTF8, lfModel, lf, "not-editable"],
    [editableInfo({ size: SAVE.EDIT_LIMIT + 1 }), UTF8, lfModel, lf, "too-big"],
    [editableInfo(), { label: "utf-16le", bom: true, certain: true }, lfModel, lf, "not-utf8"],
    [editableInfo(), { label: "windows-1252", bom: false, certain: false }, lfModel, lf, "not-utf8"],
    [editableInfo({ version: "" }), UTF8, lfModel, lf, "no-version"],
  ];
  for (const [info, detection, model, text, want] of cases) {
    assert.strictEqual(SAVE.editableScope(info, detection, model, text), want, want);
  }
});

test("quoted newlines and record endings: only a uniform file may be edited", () => {
  // Uniform CRLF, CRLF in quotes: editable.
  const uniform = 'a,"x\r\ny"\r\nb,c\r\n';
  assert.strictEqual(SAVE.textEol(uniform), "crlf");
  assert.strictEqual(SAVE.editableScope(editableInfo(), UTF8, CSV.parse(uniform), uniform), null);

  // LF records with a CRLF inside quotes: the core calls it mixed.
  const lfRecords = 'a,"x\r\ny"\nb,c\n';
  assert.strictEqual(SAVE.textEol(lfRecords), "mixed");
  assert.strictEqual(SAVE.editableScope(editableInfo(), UTF8, CSV.parse(lfRecords), lfRecords), "mixed-eol");

  // CRLF records with an LF inside quotes: the same.
  const crlfRecords = 'a,"x\ny"\r\nb,c\r\n';
  assert.strictEqual(SAVE.textEol(crlfRecords), "mixed");
  assert.strictEqual(SAVE.editableScope(editableInfo(), UTF8, CSV.parse(crlfRecords), crlfRecords), "mixed-eol");

  // LF records, LF in quotes: uniform.
  const lf = 'a,"x\ny"\nb,c\n';
  assert.strictEqual(SAVE.textEol(lf), "lf");
  assert.strictEqual(SAVE.editableScope(editableInfo(), UTF8, CSV.parse(lf), lf), null);

  // A lone CR used as a record ending is not an ending the core keeps.
  const cr = "a,b\r1,2\r";
  assert.strictEqual(SAVE.editableScope(editableInfo(), UTF8, CSV.parse(cr), cr), "mixed-eol");
});

test("textEol agrees with the core's eolOf on the four shapes", () => {
  assert.strictEqual(SAVE.textEol("one line"), "none");
  assert.strictEqual(SAVE.textEol("a\nb\n"), "lf");
  assert.strictEqual(SAVE.textEol("a\r\nb\r\n"), "crlf");
  assert.strictEqual(SAVE.textEol("a\r\nb\n"), "mixed");
});

// ---- What a proposal says, and when it may be confirmed -------------------

test("a one-cell edit is one changed segment, not a whole-file rewrite", () => {
  const summary = SAVE.proposalSummary({
    disk_changed: false,
    segments: [
      { kind: "same", base: ["a,b"], mine: ["a,b"], theirs: ["a,b"] },
      { kind: "mine_only", base: ["1,2"], mine: ["1,twenty"], theirs: ["1,2"] },
    ],
  });
  assert.deepStrictEqual(summary, {
    added: 0, removed: 0, changed: 1, conflicts: 0, diskChanged: false, wholeFile: false,
  });
});

test("conflicts and a moved disk block the confirmation; a clean proposal does not", () => {
  assert.strictEqual(SAVE.saveBlocked({ conflicts: 1, diskChanged: false }), "conflicts");
  assert.strictEqual(SAVE.saveBlocked({ conflicts: 0, diskChanged: true }), "disk_changed");
  assert.strictEqual(SAVE.saveBlocked({ conflicts: 0, diskChanged: false }), null);
});

test("read-only is its own refusal on open, propose and commit", () => {
  // On open: the core reports the file's own attribute as the reason.
  const info = editableInfo({ editable: false, not_editable: "read_only" });
  assert.strictEqual(SAVE.editableScope(info, UTF8, CSV.parse("a,b\n"), "a,b\n"), "read_only");

  // On propose: a ticket that is not an editor, and a file whose bit says no.
  assert.strictEqual(SAVE.proposalFailure({ refused: "read_only", why: "not an editor" }), "read_only");
  assert.strictEqual(
    SAVE.proposalFailure({ status: "failed", failure: "read_only", why: "read-only" }),
    "read_only"
  );
  assert.strictEqual(
    SAVE.proposalFailure({ status: "failed", failure: "not_editable", why: "it is read-only" }),
    "not_editable"
  );
  assert.strictEqual(SAVE.proposalFailure({ status: "failed", failure: "mixed_eol" }), "failed");
  assert.strictEqual(SAVE.proposalFailure({ proposal_id: "p", segments: [] }), null);

  // On commit: the read-only answers are named, and **only written is a
  // success**.
  assert.strictEqual(SAVE.confirmOutcome({ status: "written" }), "written");
  assert.strictEqual(SAVE.confirmOutcome({ status: "cancelled" }), "cancelled");
  assert.strictEqual(SAVE.confirmOutcome({ status: "blocked", why: "conflicts" }), "blocked");
  assert.strictEqual(SAVE.confirmOutcome({ status: "failed", failure: "read_only" }), "read_only");
  assert.strictEqual(SAVE.confirmOutcome({ status: "failed", failure: "not_editable" }), "not_editable");
  assert.strictEqual(SAVE.confirmOutcome({ refusal: "read_only" }), "failed", "an unknown shape is not presumed safe");
  for (const answer of [
    { status: "failed", failure: "read_only" },
    { status: "failed", failure: "not_editable" },
    { refused: "read_only" },
  ]) {
    assert.notStrictEqual(SAVE.confirmOutcome(answer), "written", JSON.stringify(answer));
  }
});

test("no change means no draft: hasChanges is false and nothing is proposed", () => {
  const model = CSV.parse("a,b\r\nc,d\r\n");
  assert.strictEqual(SAVE.hasChanges(model), false);
  assert.deepStrictEqual(SAVE.changeCount(model), { records: 0, fields: 0 });
  // And the text a save would send is the normalised original, so even a
  // mistaken proposal would be the same bytes after the core's restore.
  assert.strictEqual(CSV.serializeLF(model), "a,b\nc,d\n");
});

test("a cell put back to its original leaves no draft and no rewrite", () => {
  const text = 'a,"b",c\r\n1,2,3\r\n';
  const model = CSV.parse(text);
  CSV.setField(model, 0, 1, "changed");
  assert.strictEqual(SAVE.hasChanges(model), true);
  CSV.setField(model, 0, 1, "b");
  assert.strictEqual(SAVE.hasChanges(model), false);
  assert.deepStrictEqual(SAVE.changeCount(model), { records: 0, fields: 0 });
  assert.strictEqual(CSV.serialize(model), text);
  assert.strictEqual(CSV.serializeLF(model), 'a,"b",c\n1,2,3\n');
});

test("a record stays dirty while any of its fields is changed", () => {
  const model = CSV.parse("a,b\n");
  CSV.setField(model, 0, 0, "A");
  CSV.setField(model, 0, 1, "B");
  CSV.setField(model, 0, 0, "a");   // back to original
  assert.deepStrictEqual(SAVE.changeCount(model), { records: 1, fields: 1 });
  assert.strictEqual(CSV.serializeLF(model), "a,B\n");
});

test("a change is counted by record and field", () => {
  const model = CSV.parse("a,b\nc,d\n");
  CSV.setField(model, 1, 0, "C");
  CSV.setField(model, 1, 1, "D");
  assert.strictEqual(SAVE.hasChanges(model), true);
  assert.deepStrictEqual(SAVE.changeCount(model), { records: 1, fields: 2 });
});
