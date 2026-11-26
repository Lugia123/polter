/*
 * The `view-csv` plugin's lossless CSV/TSV scanner (task 3498, batch 1).
 *
 * **A pure module, on purpose.** It runs inside the preview page
 * (`<script src="scan.js">` defines `window.PolterCSV`) and it is the same
 * file `tools/csv-preview/scan.test.cjs` loads under Node. There is no DOM
 * here, no network, no `fetch`, no `eval`: what it does is turn a decoded
 * string into records and back, and every judgement below is one the test
 * file can make without a browser.
 *
 * # What "lossless" means here
 *
 * A record keeps `raw` -- its own text, without the line ending -- and
 * `eol` -- the line ending it actually had. A field keeps `raw` and whether
 * it was quoted. Serialising a record nobody touched emits `raw + eol`
 * verbatim, so parse-then-serialize is byte-for-byte the input, mixed line
 * endings and all.
 *
 * A record that *was* touched is rebuilt: a field nobody changed still emits
 * its own `raw`, and only a changed field is re-quoted -- and then only if
 * its value needs it (a delimiter, a quote, CR or LF in it), keeping the
 * quotes it had if it had them. That is the whole of the later save path's
 * promise (W5 is a separate task; this half is frozen now so that promise is
 * measured before anything depends on it).
 *
 * # Not checked here
 *
 * What the bytes are encoded as. Decoding happens in the page with the
 * engine's own `TextDecoder`; this module only sees the decoded string.
 * Whether a value is a date, a number or a formula, likewise, is a table's
 * question, not a scanner's.
 */
(function (root, factory) {
  if (typeof module === "object" && module.exports) module.exports = factory();
  else root.PolterCSV = factory();
})(typeof self !== "undefined" ? self : this, function () {
  "use strict";

  var QUOTE = '"';

  /// The delimiter candidates `sep=` may name, and that detection counts.
  var CANDIDATES = [",", ";", "\t", "|"];

  /// How many characters of the file are looked at to guess the delimiter.
  /// A big header is not a table, and a file whose first row is prose should
  /// not decide the shape of the whole file.
  var SAMPLE = 8192;

  /// Count `ch` outside quoted fields in `s`.
  function countOutsideQuotes(s, ch) {
    var count = 0, quoted = false;
    for (var i = 0; i < s.length; i++) {
      var c = s.charAt(i);
      if (c === QUOTE) {
        if (quoted && s.charAt(i + 1) === QUOTE) { i += 1; continue; }
        quoted = !quoted;
        continue;
      }
      if (!quoted && c === ch) count += 1;
    }
    return count;
  }

  /// The delimiter a spreadsheet tool writes on its own first line
  /// (`sep=;`), or null. Case-insensitive, and the line has to be exactly
  /// that: a first data row whose only field happens to read `sep=x` is not
  /// a declaration.
  function declaredDelimiter(text) {
    var m = /^sep=(.)\r?\n/i.exec(text);
    if (!m) return null;
    var ch = m[1];
    if (ch === "\r" || ch === "\n") return null;
    return ch;
  }

  /// The delimiter to use. An explicit `sep=` wins, then a `.tsv`/`.tab`
  /// name, then the candidate that appears most often outside quotes in the
  /// sample. A file with none of them is comma-delimited, which is the name
  /// the extension gave it.
  function delimiterFor(text, extension) {
    var declared = declaredDelimiter(text);
    if (declared) return declared;
    var ext = String(extension || "").toLowerCase();
    var sample = text.slice(0, SAMPLE);
    // A `.tsv` name is a strong hint, not a fact: a file renamed `.tsv`
    // whose rows are comma-separated is still shown as its delimiter.
    if ((ext === ".tsv" || ext === ".tab") && countOutsideQuotes(sample, "\t") > 0) return "\t";
    var best = ",", bestCount = 0;
    for (var i = 0; i < CANDIDATES.length; i++) {
      var n = countOutsideQuotes(sample, CANDIDATES[i]);
      if (n > bestCount) { best = CANDIDATES[i]; bestCount = n; }
    }
    return best;
  }

  /// Parse `text` into `{ delimiter, records }`.
  ///
  /// A record is `{ raw, eol, fields, dirty }`; a field is
  /// `{ value, quoted, raw, dirty }`. A final line ending terminates the
  /// last record rather than adding an empty one, and a file that does not
  /// end in one keeps `eol === ""`.
  function parse(text, delimiter) {
    var src = text == null ? "" : String(text);
    var delim = typeof delimiter === "string" && delimiter.length === 1 ? delimiter : ",";
    var records = [];
    var i = 0, n = src.length;

    while (i < n) {
      var recordStart = i;
      var fields = [];

      // Fields, one at a time, until the record's line ending.
      for (;;) {
        var fieldStart = i;
        var value = "";
        var quoted = false;

        if (src.charAt(i) === QUOTE) {
          quoted = true;
          var j = i + 1;
          var parts = [];
          while (j < n) {
            var c = src.charAt(j);
            if (c === QUOTE) {
              if (src.charAt(j + 1) === QUOTE) { parts.push(QUOTE); j += 2; continue; }
              j += 1;
              break;
            }
            parts.push(c);
            j += 1;
          }
          value = parts.join("");
          i = j;
          // A closing quote must be followed by the delimiter or the line
          // ending. Anything else is malformed; it is kept in `raw` (so the
          // file still round-trips) and appended to the value so the table
          // shows what is there rather than silently dropping it.
          var tail = i;
          while (i < n) {
            var t = src.charAt(i);
            if (t === delim || t === "\n" || t === "\r") break;
            i += 1;
          }
          if (i > tail) value += src.slice(tail, i);
        } else {
          while (i < n) {
            var d = src.charAt(i);
            if (d === delim || d === "\n" || d === "\r") break;
            i += 1;
          }
          value = src.slice(fieldStart, i);
        }

        fields.push({
          value: value,
          // What the file's own text holds. A value changed back to this is
          // **not** a change, and a record with no field left changed is
          // emitted as its original `raw` again -- which is what makes
          // "edited and then put back" save nothing at all.
          original: value,
          quoted: quoted,
          raw: src.slice(fieldStart, i),
          dirty: false
        });

        if (i < n && src.charAt(i) === delim) { i += 1; continue; }
        break;
      }

      // The line ending belongs to this record, and is remembered exactly.
      var eol = "";
      if (i < n) {
        if (src.charAt(i) === "\r" && src.charAt(i + 1) === "\n") { eol = "\r\n"; i += 2; }
        else if (src.charAt(i) === "\n") { eol = "\n"; i += 1; }
        else if (src.charAt(i) === "\r") { eol = "\r"; i += 1; }
      }

      records.push({
        raw: src.slice(recordStart, i - eol.length),
        eol: eol,
        fields: fields,
        dirty: false
      });
      if (!eol) break;
    }

    return { delimiter: delim, records: records };
  }

  /// One field as it should be written: unchanged fields are their own
  /// `raw`; a changed one keeps the quotes it had and gains quotes only when
  /// its value needs them.
  function encodeField(field, delimiter) {
    if (!field.dirty) return field.raw;
    var value = field.value == null ? "" : String(field.value);
    var needs = field.quoted ||
      value.indexOf(delimiter) >= 0 ||
      value.indexOf(QUOTE) >= 0 ||
      value.indexOf("\n") >= 0 ||
      value.indexOf("\r") >= 0;
    if (!needs) return value;
    return QUOTE + value.split(QUOTE).join(QUOTE + QUOTE) + QUOTE;
  }

  /// One record's text: its own `raw` when nobody touched it, or its fields
  /// joined when somebody did. The line ending is the caller's.
  function recordText(record, delimiter) {
    if (!record.dirty) return record.raw;
    var cells = [];
    for (var c = 0; c < record.fields.length; c++) {
      cells.push(encodeField(record.fields[c], delimiter));
    }
    return cells.join(delimiter);
  }

  /// `model` back to text. A record nobody touched is its own `raw + eol`;
  /// only a touched one is rebuilt from its fields.
  function serialize(model) {
    if (!model || !model.records) return "";
    var out = [];
    for (var r = 0; r < model.records.length; r++) {
      var record = model.records[r];
      out.push(recordText(record, model.delimiter) + record.eol);
    }
    return out.join("");
  }

  /// The text the **save path** sends: the same records, in the same order,
  /// with every CRLF turned into LF and no byte order mark.
  ///
  /// **This is the core's own form, not a normalisation of its own.** The
  /// editor deals in LF text with no BOM (`Write.zig`: "the editor deals in
  /// LF text with no BOM; the file on disk may be neither"), and `commit`
  /// gives back the disk's CRLF, BOM and final-newline habit. A CRLF file is
  /// therefore saved by sending LF and letting the core put the CRLF back --
  /// which is why "save with no change" is byte-identical even though this
  /// string is not.
  ///
  /// **Every CRLF, including one inside a quoted field**, is converted, for
  /// the same reason: `Write.bodyOfMine` converts all of them before the
  /// merge, so sending the same shape is what makes base and mine compare
  /// equal on every untouched line. A file where that matters and is *not*
  /// uniform (LF records with a CRLF in a quoted field) is refused by
  /// `save-model.js` before this function is ever called.
  ///
  /// A record's own `eol` decides only whether there is a line ending: a
  /// file whose last line has none keeps that, and every other line gets
  /// `\n`.
  function serializeLF(model) {
    if (!model || !model.records) return "";
    var out = [];
    for (var r = 0; r < model.records.length; r++) {
      var record = model.records[r];
      // Normalised **inside the record, before the separator is added**, so
      // the `\n` this function writes can never combine with a trailing CR
      // in the record's own bytes into a CRLF the core would then eat. The
      // separator is always this function's own `\n`.
      out.push(recordText(record, model.delimiter).split("\r\n").join("\n"));
      if (record.eol) out.push("\n");
    }
    return out.join("");
  }

  /// Change one field, and mark the record as the one that has to be
  /// rebuilt. Returns whether the value actually changed.
  function setField(model, recordIndex, fieldIndex, value) {
    var record = model && model.records ? model.records[recordIndex] : null;
    if (!record) return false;
    while (record.fields.length <= fieldIndex) {
      record.fields.push({ value: "", original: "", quoted: false, raw: "", dirty: false });
    }
    var field = record.fields[fieldIndex];
    var next = value == null ? "" : String(value);
    if (field.value === next) return false;
    field.value = next;
    // **Back to the original is not a change.** A record with no field left
    // changed emits its own `raw` again, so "edit and put it back" is no
    // draft and no proposal.
    field.dirty = next !== field.original;
    record.dirty = false;
    for (var c = 0; c < record.fields.length; c++) {
      if (record.fields[c].dirty) { record.dirty = true; break; }
    }
    return true;
  }

  /// Whether `bytes` decode as UTF-8 with no replacement. `fatal: true` is
  /// the whole test: a decoder without it answers something for every byte
  /// string, which is exactly the "guess" this is avoiding.
  function validUtf8(bytes) {
    try { new TextDecoder("utf-8", { fatal: true }).decode(bytes); return true; }
    catch (e) { return false; }
  }

  /// What the bytes say they are, and whether that is a fact or a guess.
  ///
  /// **Only a BOM or valid UTF-8 is a fact.** Everything else comes back as
  /// windows-1252 with `certain: false`, which the page shows as "unknown,
  /// choose one" -- because GB18030 and Big5 overlap byte for byte on many
  /// sequences, and a wrong guess is a file shown wrong *and* (in the later
  /// save path) written wrong.
  function detectEncoding(bytes) {
    var b = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes || []);
    if (b.length >= 3 && b[0] === 0xef && b[1] === 0xbb && b[2] === 0xbf) {
      return { label: "utf-8", bom: true, certain: true };
    }
    if (b.length >= 2 && b[0] === 0xff && b[1] === 0xfe) {
      return { label: "utf-16le", bom: true, certain: true };
    }
    if (b.length >= 2 && b[0] === 0xfe && b[1] === 0xff) {
      return { label: "utf-16be", bom: true, certain: true };
    }
    if (validUtf8(b)) return { label: "utf-8", bom: false, certain: true };
    return { label: "windows-1252", bom: false, certain: false };
  }

  /// The record's values, for a table to draw.
  function values(record) {
    var out = [];
    for (var i = 0; i < record.fields.length; i++) out.push(record.fields[i].value);
    return out;
  }

  /// The widest record. A CSV is ragged by nature; the table draws the
  /// widest shape so a short row does not silently shift the columns of the
  /// rows after it.
  function columnCount(records) {
    var width = 0;
    for (var i = 0; i < (records ? records.length : 0); i++) {
      if (records[i].fields.length > width) width = records[i].fields.length;
    }
    return width;
  }

  return {
    parse: parse,
    serialize: serialize,
    serializeLF: serializeLF,
    setField: setField,
    values: values,
    columnCount: columnCount,
    delimiterFor: delimiterFor,
    declaredDelimiter: declaredDelimiter,
    countOutsideQuotes: countOutsideQuotes,
    detectEncoding: detectEncoding,
    validUtf8: validUtf8
  };
});
