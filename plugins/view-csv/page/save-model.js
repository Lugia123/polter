/*
 * `view-csv`'s save-side model (task 3498, second shard).
 *
 * The rules that decide **whether** a table may be edited and **whether** a
 * proposal may be confirmed are here rather than in the page, for the same
 * reason `scan.js` is: they are pure, and `tools/csv-preview/save.test.cjs`
 * measures them without a browser. The page only draws and calls the bridge.
 *
 * # What is not here
 *
 * Nothing in this file reads, writes or reaches anything. It has no
 * `fetch`, no DOM, no `polter`. The save itself is the page's
 * `propose`/`confirmSave` calls; this file says what a safe one looks like.
 *
 * # The editable scope is the core's, not this file's invention
 *
 * `Text.zig` already refuses a file over 1 MB, a binary, one that was not
 * read whole, one that is not UTF-8, and a container. `Write.zig` refuses
 * mixed line endings at `begin`. This file does not re-decide those; it
 * gives the page a reason it can show, and it adds the one fact only the
 * page knows: what the bytes actually decoded as and whether the line
 * endings it saw are one kind. `info.editable` and `info.can_edit` from the
 * core are still the authority -- a file this file would allow but the core
 * would not never gets an edit button, because both are required.
 */
(function (root, factory) {
  if (typeof module === "object" && module.exports) module.exports = factory();
  else root.PolterCSVSave = factory();
})(typeof self !== "undefined" ? self : this, function () {
  "use strict";

  /// `Text.edit_limit`: the most an editor may be handed.
  var EDIT_LIMIT = 1024 * 1024;

  /// The reason words the page maps to sentences.
  ///
  /// The first five are `Text.NotEditable`'s. **`read_only` is not one of
  /// those**: it is the answer for a file whose own permission says no
  /// (`0444`, Windows' `FILE_ATTRIBUTE_READONLY`), which task 3493 reports as
  /// `not_editable: "read_only"` on open and `failure: "read_only"` on
  /// propose/commit. It is listed here so the page gives that reason a
  /// sentence instead of "the core will not edit it".
  var NOT_EDITABLE = ["too_big", "binary", "not_whole", "not_utf8", "container", "read_only"];

  /// The line endings of `text`, judged the way the core judges them:
  /// **every `\n` in the whole file**, whether it is a record separator or
  /// inside a quoted field (`Text.zig`'s `eolOf`). A CSV with LF records and
  /// a quoted field carrying CRLF is `mixed` to the core, and it must be
  /// `mixed` here too -- judging only record separators would call it LF and
  /// let a save rewrite the quoted bytes.
  function textEol(text) {
    var crlf = 0, lf = 0;
    for (var i = 0; i < text.length; i++) {
      if (text.charAt(i) !== "\n") continue;
      if (i > 0 && text.charAt(i - 1) === "\r") crlf += 1;
      else lf += 1;
    }
    if (crlf === 0 && lf === 0) return "none";
    if (crlf === 0) return "lf";
    if (lf === 0) return "crlf";
    return "mixed";
  }

  /// Whether the model's records use more than one line ending, or a lone
  /// CR, which is not an ending the core keeps and which saving would
  /// therefore change. **This is the record view; `textEol` is the whole
  /// text's**, and both are required: a field's own CRLF is not a record
  /// separator but is still a byte the save must not silently move.
  function mixedEol(model) {
    if (!model || !model.records) return false;
    var seen = null;
    for (var i = 0; i < model.records.length; i++) {
      var eol = model.records[i].eol;
      if (!eol) continue;              // the last line may have none
      if (eol === "\r") return true;   // not an ending the core keeps
      if (seen === null) seen = eol;
      else if (seen !== eol) return true;
    }
    return false;
  }

  /// Why this table may not be edited, or null when it may.
  ///
  /// The order is the order a person can act on: no capability (a host
  /// without the save chain, or a manifest that did not ask for `edits`) is
  /// said first; then the two facts the page knows; then the core's own
  /// refusal. **Every branch is a different word**, so "not editable because
  /// it is GB18030" and "not editable because I do not know what it is" are
  /// not the same silence.
  function editableScope(info, detection, model, text) {
    if (!info || info.kind !== "file") return "no-file";
    if (info.can_edit !== true) return "no-capability";
    // **Both views of the line endings, before anything else that could be
    // acted on.** `textEol` catches a CRLF inside a quoted field next to LF
    // records (the core's `eolOf` refuses it); `mixedEol` catches a lone CR
    // that the core does not even call an ending, and which the scanner
    // would otherwise turn into a separator on save.
    if (textEol(text || "") === "mixed" || mixedEol(model)) return "mixed-eol";
    if (info.editable !== true) {
      var why = info.not_editable;
      if (typeof why === "string" && NOT_EDITABLE.indexOf(why) >= 0) return why;
      return "not-editable";
    }
    if (typeof info.size === "number" && info.size > EDIT_LIMIT) return "too-big";
    if (!detection || detection.certain !== true || detection.label !== "utf-8") return "not-utf8";
    if (typeof info.version !== "string" || info.version === "") return "no-version";
    return null;
  }

  /// What a proposal would change, from the core's segment table.
  ///
  /// The same reading `edit-text`'s `editor-model.mjs` makes (task 3493), so
  /// the two editors say the same thing about the same JSON. A CSV edit that
  /// touches one cell is one `mine_only` segment whose `base` and `mine`
  /// lengths are equal -- `changed`, not a whole-file rewrite.
  function proposalSummary(proposal) {
    var out = { added: 0, removed: 0, changed: 0, conflicts: 0, diskChanged: false, wholeFile: false };
    if (!proposal || typeof proposal !== "object") return out;
    out.diskChanged = proposal.disk_changed === true;
    out.wholeFile = proposal.whole_file === true;
    for (var i = 0; i < (proposal.segments || []).length; i++) {
      var segment = proposal.segments[i];
      if (!segment || typeof segment !== "object") continue;
      if (segment.kind === "conflict") { out.conflicts += 1; continue; }
      if (segment.kind !== "mine_only") continue;
      var base = Array.isArray(segment.base) ? segment.base.length : 0;
      var mine = Array.isArray(segment.mine) ? segment.mine.length : 0;
      if (base === 0) out.added += mine;
      else if (mine === 0) out.removed += base;
      else out.changed += Math.max(base, mine);
    }
    return out;
  }

  /// Why a proposal must not be handed to the host's confirmation, or null.
  ///
  /// **A conflict and a disk that moved are refused before the question is
  /// asked.** The person would otherwise be agreeing to text the page has
  /// not shown them; the page cannot draw a per-segment merge yet.
  function saveBlocked(summary) {
    if (!summary) return "nothing";
    if (summary.conflicts > 0) return "conflicts";
    if (summary.diskChanged) return "disk_changed";
    return null;
  }

  /// Why a `propose` answer cannot be used, or null when it is a proposal.
  ///
  /// **`read_only` and `not_editable` are their own answers**, not a generic
  /// failure: the person can act on "read-only" (change the permission or
  /// stop trying), and the page must not dress it as a conflict or a success.
  /// The core can say it two ways: `refused: "read_only"` when the ticket is
  /// not an editor, and `status: "failed", failure: "read_only"` when the
  /// file's own attribute says no (task 3493).
  function proposalFailure(proposal) {
    if (!proposal || typeof proposal !== "object") return "failed";
    if (proposal.refused === "read_only" || proposal.failure === "read_only") return "read_only";
    if (proposal.refused === "not_editable" || proposal.failure === "not_editable") return "not_editable";
    if (proposal.refused || proposal.status === "failed" || proposal.status === "bad_choices") return "failed";
    return null;
  }

  /// What a `confirmSave` answer means. **Only `written` is success**; the
  /// read-only answers are named so the page can say why, and a page that
  /// returned true for any other value would be lying about a write that
  /// did not happen.
  function confirmOutcome(answer) {
    if (!answer || typeof answer !== "object") return "failed";
    if (answer.refused === "read_only" || answer.failure === "read_only") return "read_only";
    if (answer.refused === "not_editable" || answer.failure === "not_editable") return "not_editable";
    switch (answer.status) {
      case "written": return "written";
      case "cancelled": return "cancelled";
      case "changed": return "changed";
      case "blocked": return "blocked";
      default: return "failed";
    }
  }

  /// How many records and fields a person has actually changed. The table
  /// uses it for its own "unsaved" marker; it is never what decides whether
  /// a save happens (that is `serializeLF` differing from the base text).
  function changeCount(model) {
    var out = { records: 0, fields: 0 };
    if (!model || !model.records) return out;
    for (var r = 0; r < model.records.length; r++) {
      if (!model.records[r].dirty) continue;
      out.records += 1;
      var fields = model.records[r].fields || [];
      for (var c = 0; c < fields.length; c++) if (fields[c].dirty) out.fields += 1;
    }
    return out;
  }

  /// Whether a save would carry a draft at all. **The page's first guard**:
  /// a table nobody touched must not even ask the core for a proposal, so
  /// "save with no change" is no write rather than a rewrite that happens to
  /// produce the same bytes.
  function hasChanges(model) {
    return changeCount(model).records > 0;
  }

  return {
    EDIT_LIMIT: EDIT_LIMIT,
    NOT_EDITABLE: NOT_EDITABLE,
    textEol: textEol,
    mixedEol: mixedEol,
    editableScope: editableScope,
    proposalSummary: proposalSummary,
    saveBlocked: saveBlocked,
    proposalFailure: proposalFailure,
    confirmOutcome: confirmOutcome,
    changeCount: changeCount,
    hasChanges: hasChanges
  };
});
