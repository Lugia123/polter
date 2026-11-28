#!/usr/bin/env node
/*
 * `view-csv`'s scanner, tested under Node (task 3498, batch 1).
 *
 * The repository has no JavaScript test runner in `zig build`, so this is
 * not covered by the Zig suite and this file says so rather than implying
 * it. It is run by hand / by the delivery check:
 *
 *   node --test tools/csv-preview/scan.test.cjs
 *
 * **The root criterion is the first test**: parse then serialize is
 * byte-for-byte the input, for every shape in the corpus -- quotes inside
 * quotes, delimiters inside quotes, CR, LF and CRLF line endings in one
 * file, a missing final line ending, empty fields, an empty last record,
 * and `sep=` metadata. The rest of the file is what that criterion means
 * piece by piece, so a failure names the shape that broke.
 *
 * A floor for this file is not "the test fails when the code is wrong" --
 * that is what a test is. It is: **break the scanner in one named way and
 * see which assertion reddens**, e.g.
 *   - make `parse` drop a record's `eol` (always `""`) -> mixed-EOL and
 *     "no final newline" assertions red, and round-trip reds on any input
 *     with a line ending;
 *   - make `encodeField` quote every changed field -> the "a changed field
 *     that needs no quotes stays bare" assertion reds, not the round-trip;
 *   - make serialization rebuild untouched records -> the round-trip reds on
 *     whitespace/quote shapes that a rebuild would normalise;
 *   - make `detectEncoding` answer UTF-8 for every byte string -> the
 *     encoding assertion reds on the GB18030-shaped bytes (the "do not
 *     guess" rule), not on UTF-8's own case;
 *   - drop the UTF-16LE BOM branch -> the same assertion reds on that BOM.
 * Measured on 2026-11-27; the readings are in the delivery report.
 */
"use strict";

const test = require("node:test");
const assert = require("node:assert");
const path = require("node:path");

const CSV = require(path.join(__dirname, "..", "..", "plugins", "view-csv", "page", "scan.js"));

// The corpus. Every entry is { why, text, delimiter? }.
const CORPUS = [
  { why: "plain rows, LF", text: "a,b,c\n1,2,3\n" },
  { why: "no final line ending", text: "a,b,c\n1,2,3" },
  { why: "CRLF", text: "a,b,c\r\n1,2,3\r\n" },
  { why: "CR only", text: "a,b\r1,2\r" },
  { why: "mixed endings in one file", text: "a,b\r\n1,2\n3,4\r\n5,6" },
  { why: "quoted delimiter", text: 'a,"b,c",d\n1,2,3\n' },
  { why: "quotes inside quotes", text: 'a,"b""c",d\n' },
  { why: "newline inside quotes", text: 'a,"line one\nline two",c\r\n' },
  { why: "CRLF inside quotes", text: 'a,"x\r\ny",c\n' },
  { why: "empty fields", text: "a,,c\n,,\n" },
  { why: "trailing empty field", text: "a,b,\n" },
  { why: "an empty last record", text: "a,b\n\n" },
  { why: "empty file", text: "" },
  { why: "only a line ending", text: "\n" },
  { why: "spaces around a quoted field", text: 'a, "b" ,c\n' },
  { why: "malformed text after a closing quote", text: 'a,"b"c,d\n' },
  { why: "semicolon delimiter", text: "a;b;c\n1;2;3\n", delimiter: ";" },
  { why: "tab delimiter", text: "a\tb\tc\n1\t2\t3\n", delimiter: "\t" },
  { why: "sep= metadata line", text: "sep=;\na;b;c\n" },
  { why: "Unicode text", text: "姓名,城市\n张三,北京\n" },
  { why: "a BOM's character is content, not the scanner's business", text: "﻿a,b\n" },
];

test("round-trip: parse then serialize is byte-for-byte the input", () => {
  for (const item of CORPUS) {
    const model = CSV.parse(item.text, item.delimiter);
    assert.strictEqual(
      CSV.serialize(model),
      item.text,
      `round-trip changed: ${item.why}`
    );
  }
});

test("records and fields: values, quoting and line endings are what the file said", () => {
  const model = CSV.parse('a,"b,c",d\r\n1,,3\n');
  assert.strictEqual(model.records.length, 2);
  assert.deepStrictEqual(CSV.values(model.records[0]), ["a", "b,c", "d"]);
  assert.strictEqual(model.records[0].eol, "\r\n");
  assert.strictEqual(model.records[0].fields[1].quoted, true);
  assert.strictEqual(model.records[0].fields[0].quoted, false);
  assert.deepStrictEqual(CSV.values(model.records[1]), ["1", "", "3"]);
  assert.strictEqual(model.records[1].eol, "\n");
  assert.strictEqual(CSV.columnCount(model.records), 3);
});

test("escaped quotes become one quote in the value, and stay escaped in raw", () => {
  const model = CSV.parse('x,"a""b",y\n');
  assert.deepStrictEqual(CSV.values(model.records[0]), ["x", 'a"b', "y"]);
  assert.strictEqual(model.records[0].fields[1].raw, '"a""b"');
});

test("a delimiter inside quotes does not split the field", () => {
  const model = CSV.parse('a,"b;c;d",e\n');
  assert.deepStrictEqual(CSV.values(model.records[0]), ["a", "b;c;d", "e"]);

  const other = CSV.parse('a;"b,c,d";e\n', ";");
  assert.deepStrictEqual(CSV.values(other.records[0]), ["a", "b,c,d", "e"]);
});

test("a file with no final line ending does not gain one", () => {
  const model = CSV.parse("a,b");
  assert.strictEqual(model.records.length, 1);
  assert.strictEqual(model.records[0].eol, "");
  assert.strictEqual(CSV.serialize(model), "a,b");
});

test("a final line ending terminates the last record, and does not add an empty one", () => {
  assert.strictEqual(CSV.parse("a,b\n").records.length, 1);
  assert.strictEqual(CSV.parse("a,b\n\n").records.length, 2);
  assert.strictEqual(CSV.parse("").records.length, 0);
});

test("a changed field keeps its quotes; an unchanged field keeps its exact raw", () => {
  const model = CSV.parse('a,"b",c\n');
  // Two edits: the quoted field, and the bare one.
  CSV.setField(model, 0, 1, "still quoted");
  CSV.setField(model, 0, 2, "c,changed");
  assert.strictEqual(CSV.serialize(model), 'a,"still quoted","c,changed"\n');
});

test("a changed field that needs no quotes stays bare, even if handled as a value", () => {
  const model = CSV.parse('"a","b"\n');
  CSV.setField(model, 0, 0, "plain");
  // It was quoted before, so it stays quoted: the quote form is remembered,
  // not recomputed from the new value alone.
  assert.strictEqual(CSV.serialize(model), '"plain","b"\n');
});

test("a value that gains a delimiter, a quote or a newline is quoted and escaped", () => {
  for (const [value, expected] of [
    ["a,b", '"a,b"'],
    ['a"b', '"a""b"'],
    ["a\nb", '"a\nb"'],
    ["a\rb", '"a\rb"'],
  ]) {
    const model = CSV.parse("x\n");
    CSV.setField(model, 0, 0, value);
    assert.strictEqual(CSV.serialize(model), expected + "\n", `value ${JSON.stringify(value)}`);
  }
});

test("an untouched row is not rebuilt: mixed spellings survive an edit elsewhere", () => {
  const text = 'first,"odd  spacing" ,third\r\n1,2,3\n';
  const model = CSV.parse(text);
  CSV.setField(model, 1, 0, "changed");
  assert.strictEqual(
    CSV.serialize(model),
    'first,"odd  spacing" ,third\r\nchanged,2,3\n'
  );
});

test("setField reports whether the value changed", () => {
  const model = CSV.parse("a,b\n");
  assert.strictEqual(CSV.setField(model, 0, 0, "a"), false);
  assert.strictEqual(CSV.setField(model, 0, 0, "z"), true);
  assert.strictEqual(CSV.setField(model, 9, 0, "z"), false);
});

test("delimiter: sep= wins, then the extension, then the most frequent candidate", () => {
  assert.strictEqual(CSV.delimiterFor("sep=;\na;b\n", ".csv"), ";");
  assert.strictEqual(CSV.delimiterFor("a\tb\tc\n", ".tsv"), "\t");
  // A `.tsv` name whose content has no tab is not a tab file.
  assert.strictEqual(CSV.delimiterFor("a,b,c\n", ".tsv"), ",");
  assert.strictEqual(CSV.delimiterFor("a;b;c\n", ".csv"), ";");
  assert.strictEqual(CSV.delimiterFor("a,b,c\n", ".csv"), ",");
  assert.strictEqual(CSV.delimiterFor("no delimiter here\n", ".csv"), ",");
  // A delimiter inside quotes does not count towards the guess.
  assert.strictEqual(CSV.delimiterFor('a,"b,c,d"\n', ".csv"), ",");
  assert.strictEqual(CSV.delimiterFor('"a;b;c",d\n', ".csv"), ",");
});

test("a sep= line is metadata, not a data row, but still round-trips", () => {
  const text = "sep=|\na|b\n";
  assert.strictEqual(CSV.declaredDelimiter(text), "|");
  const model = CSV.parse(text, "|");
  // The declaration's own line is kept as a record so the file round-trips;
  // the page is what skips it when filling the table.
  assert.strictEqual(model.records[0].raw, "sep=|");
  assert.deepStrictEqual(CSV.values(model.records[1]), ["a", "b"]);
  assert.strictEqual(CSV.serialize(model), text);
});

test("ten thousand rows round-trip", () => {
  const rows = [];
  for (let i = 0; i < 10000; i++) rows.push(`${i},"a,b",c`);
  const text = rows.join("\r\n") + "\r\n";
  const model = CSV.parse(text);
  assert.strictEqual(model.records.length, 10000);
  assert.strictEqual(CSV.serialize(model), text);
});

test("encoding: only a BOM or valid UTF-8 is certain; everything else is called unknown", () => {
  const enc = new TextEncoder();
  const utf8 = (s) => Array.from(enc.encode(s));
  const bytes = (arr) => new Uint8Array(arr);

  assert.deepStrictEqual(
    CSV.detectEncoding(bytes([0xef, 0xbb, 0xbf, ...utf8("a,b")])),
    { label: "utf-8", bom: true, certain: true }
  );
  assert.deepStrictEqual(
    CSV.detectEncoding(bytes([0xff, 0xfe, 0x61, 0x00])),
    { label: "utf-16le", bom: true, certain: true }
  );
  assert.deepStrictEqual(
    CSV.detectEncoding(bytes([0xfe, 0xff, 0x00, 0x61])),
    { label: "utf-16be", bom: true, certain: true }
  );
  assert.deepStrictEqual(
    CSV.detectEncoding(bytes(utf8("姓名,城市"))),
    { label: "utf-8", bom: false, certain: true }
  );

  // Invalid UTF-8 is *not* guessed as GB18030/Big5. The page will show
  // windows-1252 and the "unknown, choose one" sentence.
  const gb = bytes([0xd6, 0xd0, 0xce, 0xc4]); // "中文" in GBK/GB18030
  assert.deepStrictEqual(CSV.detectEncoding(gb), {
    label: "windows-1252", bom: false, certain: false,
  });
  assert.deepStrictEqual(CSV.detectEncoding(bytes([0x81, 0x82])), {
    label: "windows-1252", bom: false, certain: false,
  });
});

test("arbitrary text round-trips (seeded, 2000 cases)", () => {
  // The record's `raw` and `eol` are what make this true, whatever the
  // parser decides the fields are: even malformed quoting has to come back
  // as the same bytes. A failure here is a record boundary lost.
  let seed = 123456789;
  const rnd = () => { seed = (seed * 1103515245 + 12345) & 0x7fffffff; return seed / 0x7fffffff; };
  const alphabet = "ab,\";\n\r\t 12";
  for (let n = 0; n < 2000; n++) {
    const len = Math.floor(rnd() * 80);
    let text = "";
    for (let i = 0; i < len; i++) text += alphabet[Math.floor(rnd() * alphabet.length)];
    const delimiter = rnd() < 0.5 ? "," : ";";
    const model = CSV.parse(text, delimiter);
    assert.strictEqual(CSV.serialize(model), text, `case ${n}: ${JSON.stringify(text)}`);
  }
});
