#!/usr/bin/env python3
r"""Every shipped page preview reaches nothing, never writes the file itself,
and puts its size limit before its first read; every vendored bundle is the
pinned one.

# Why this exists

The four page previews shipped on 2026-11-27 (`view-csv`, `view-doc`,
`view-sheet` added by task 3498, beside `view-image`/`view-markdown`/
`edit-text`) all make the same three promises, and each of the three is
invisible on screen until it is broken:

  * **no write of its own** -- a page never hands bytes to be written. The
    one editable preview (`view-csv`, second shard) may only `propose` a
    draft and ask the host to `confirmSave` it through the core; the Office
    previews declare no `edits` at all. A manifest that grows `edits: true`
    on a plugin with no bridge path looks exactly like one that did not.
  * **reaching nothing** -- `reads: file`, `network: false`, and no
    `fetch`/`XMLHttpRequest`/`WebSocket`/`sendBeacon` anywhere in the page
    or its vendored bundles. The CSP is the second line; the first is not
    asking.
  * **a bound before the bytes** -- `info.size` is compared with the page's
    own `MAX_BYTES` **before** the first `read`. A page that reads first and
    complains later has already spent the memory it is warning about, and
    the difference is one statement's position in `run()`.

Beside those, the vendored JavaScript is committed output (Polter compiles
nothing for a plugin), so what ships is whatever somebody last copied in.
The sha256 in `tools/build-<plugin>/source.json` is the pin: the bundle and
its pin have to move together, and copying a new bundle without updating it
is red here rather than a stale parser in a page nobody re-ran.

# What it checks

For every plugin `src/build/GhosttyResources.zig` ships whose `preview.render`
is `page`:

  1. **Declared bounded and offline**: `reads` is exactly `file`; `network`
     is absent or `false`; `render` is `page`; `page` is a path inside the
     plugin that exists; every extension starts with `.` and is lower case.
  2. **The three new plugins claim what they say**: `view-csv` has `.csv`
     and `.tsv`, a `priority` above the default 50 (otherwise `edit-text`
     keeps them as plain text) and **`edits: true`**; `view-sheet` has
     `.xlsx .xlsm .xlsb .xls .ods .fods`; `view-doc` has `.docx .docm` and
     **not** `.doc`. The Office two must not declare `edits` or
     `hands_edit_to`; the CSV one must not hand editing somewhere else.
  3. **The page's own code** (the html plus any `.js` beside it, not
     `vendor/`) contains no `fetch(`, `XMLHttpRequest`, `WebSocket`,
     `sendBeacon`, `importScripts`, `eval(`, `new Function`, `document.write`
     and no `innerHTML` assignment. Every one of those is a way into the
     document or out to a network that these pages have no use for.
  4. **The bound is before the read**: `MAX_BYTES` is defined as a numeric
     literal between 1 byte and 64 MiB, `READ_MAX` is the host's 4 MiB, and
     `info.size > MAX_BYTES` appears **earlier in the page's text** than
     `await readAll(`. That is a source-order check, not a runtime one; it is
     what can be measured without a host.
  5. **`view-csv` may edit only through the bridge**: the page defines
     `window.__polterSave`, calls `polter.propose` and `polter.confirmSave`,
     marks the tab with `polter.dirty`, and has **no direct-write API**
     (`showSaveFilePicker`, `createWritable`, a download, a filesystem
     handle). It checks `hasChanges()` **before** it proposes, so a table
     nobody touched makes no draft and no write. It maps the core's
     `read_only` / `not_editable` answers through `proposalFailure` and
     `confirmOutcome` (only `written` is success), and its first body paint
     goes through `PolterCSVRender`/`renderQueue.request` rather than
     depending on an animation frame a hidden web view may never get (#3502).
  5b. **`view-doc` hands its bytes, not a Blob**: the host's plugin-page
     content rule list blocks Blob/FileReader reads
     (`NotReadableError: The I/O read operation failed.`), so the page must
     call `docx.renderAsync(data, ...)`. This is about the document input;
     images inside a document still use docx-preview's own FileReader path
     and are not claimed to work under the rule list.
  6. **The vendored bundles are the pinned ones**: each `tools/build-*/source.json`
     names vendored files whose sha256 match, whose licence file exists and
     is not empty, and the SheetJS bundle has its attribution notice. The
     bundles contain none of the four network APIs.
  7. **Something was checked**: zero page plugins, zero bundles, or a shipped
     plugin whose manifest cannot be read is a FAIL, not a pass.

# What the floor is

Break one named thing and read which line reddens (measured 2026-11-27, in
the delivery report):
  * move the `info.size > MAX_BYTES` check below `await readAll(` in
    `view-csv/page/index.html` -> check 4 fails and names the file;
  * set `"network": true` in `view-sheet/plugin.json` -> check 1 fails;
  * set `"edits": true` in `view-sheet/plugin.json`, or remove it from
    `view-csv` -> check 2 fails;
  * drop `window.__polterSave`, or add `showSaveFilePicker`, to the CSV page
    -> check 5 fails;
  * move the `hasChanges()` guard below `polter.propose(` in the CSV page ->
    check 5 fails;
  * make `xlsx.full.min.js` one byte different -> check 6 fails and names
    the file and both hashes;
  * add `fetch(` to a page -> check 3 fails and names the token;
  * draw the CSV body from `requestAnimationFrame` only -> check 5 fails
    (`renderQueue.request` gone);
  * give docx-preview a `new Blob(...)` again -> check 5b fails, twice;
  * bypass `PolterCSVSave.proposalFailure` -> check 5 fails (the read-only
    mapping is what keeps a refusal from being reported as saved).
None of those is a compile error, and each is a different sentence.

# NOT CHECKED

  * That a host actually renders the page, that the CSP the host sends is
    the one assumed, or that `info.size` is what the page is told. Those are
    the tester's readings on both platforms; this file runs on a tree.
  * That the vendored bundles are *correct* -- only that they are the ones
    the pin names. A pinned bundle with a bug is a pinned bundle with a bug.
  * `view-image`/`view-markdown`/`edit-text` beyond the generic faces above;
    their own rules are theirs and this file does not duplicate them.
  * The `.mjs`/`.wasm` MIME table in the Windows settings shell, and the
    hosts' CSP strings. No host file was changed by task 3498, and this gate
    does not read them.

Run:  python3 tools/the-preview-pages-are-read-only.py
Exit: 0 when every face holds; 1 otherwise, including when nothing was
      found to check.
"""

import hashlib
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RESOURCES = ROOT / "src/build/GhosttyResources.zig"
PLUGINS = ROOT / "plugins"

NEW_PLUGINS = ("view-csv", "view-doc", "view-sheet")

# The read APIs a page has no use for, and the eval-shaped APIs that would
# let a document's own text become code. Checked in page code, not vendor.
FORBIDDEN_PAGE = [
    "fetch(", "XMLHttpRequest", "WebSocket", "sendBeacon",
    "importScripts", "eval(", "new Function", "document.write",
]

# The network APIs, checked in vendored bundles too. JSZip carries
# `importScripts`/`new Function` only as a `setImmediate` feature probe, so
# those two are page-code-only above.
FORBIDDEN_VENDOR = ["fetch(", "XMLHttpRequest", "WebSocket", "sendBeacon"]

# A page that edits still does not write a file. These are the ways a web
# page would reach a disk itself; the bridge's propose/confirmSave is the
# only path this repository gives a preview, and the page must not have a
# second one.
FORBIDDEN_WRITE = [
    "showSaveFilePicker",
    "createWritable",
    "FileSystemWritableFileStream",
    "FileSystemFileHandle",
    ".download",
    "navigator.clipboard.write",
]

# The host's own read ceiling (`PreviewRoutes.readMax`, both hosts), and the
# most a page may choose as its whole-file bound.
READ_MAX = 4 * 1024 * 1024
MAX_BOUND = 64 * 1024 * 1024

BUNDLE_TOOLS = ["tools/build-view-sheet", "tools/build-view-doc"]


def shasum(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 16), b""):
            h.update(chunk)
    return h.hexdigest()


def shipped_keys():
    try:
        text = RESOURCES.read_text(encoding="utf-8")
    except OSError:
        return None
    m = re.search(r"const shipped = \[_\]\[\]const u8\{(.*?)\};", text, re.S)
    if not m:
        return None
    return [k for k in re.findall(r'"([^"]+)"', m.group(1)) if not k.startswith("_")]


def strip_comments(text):
    """Remove HTML and JS/CSS comments, leaving string contents alone.

    The pages say why they do not use `fetch` or `innerHTML` in their own
    comments, and a gate that failed on the explanation would be a gate
    everybody deletes the explanation to pass. What is scanned is code.
    """
    out = []
    i, n = 0, len(text)
    while i < n:
        if text.startswith("<!--", i):
            j = text.find("-->", i + 4)
            i = n if j < 0 else j + 3
            continue
        c = text[i]
        if c in "\"'`":
            quote = c
            out.append(c)
            i += 1
            while i < n:
                out.append(text[i])
                if text[i] == "\\" and i + 1 < n:
                    out.append(text[i + 1])
                    i += 2
                    continue
                if text[i] == quote:
                    i += 1
                    break
                i += 1
            continue
        if text.startswith("//", i):
            j = text.find("\n", i + 2)
            i = n if j < 0 else j
            continue
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            i = n if j < 0 else j + 2
            continue
        out.append(c)
        i += 1
    return "".join(out)


def page_source(key, manifest):
    """The page html plus the .js files beside it, vendor excluded."""
    page = manifest.get("preview", {}).get("page") or ""
    page_path = PLUGINS / key / page
    if not page_path.is_file():
        return None, f"{key}: preview.page {page!r} is not a file"
    chunks = [page_path.read_text(encoding="utf-8", errors="replace")]
    for js in sorted(page_path.parent.glob("*.js")):
        chunks.append(js.read_text(encoding="utf-8", errors="replace"))
    return "\n".join(chunks), None


def check_manifest(key, manifest, problems):
    """Return whether the plugin is a page preview, after checking faces 1-2."""
    preview = manifest.get("preview")
    if not isinstance(preview, dict):
        return False
    if preview.get("render") != "page":
        return False  # a `browser` plugin is not this gate's subject

    reads = preview.get("reads")
    if reads != "file":
        problems.append(f"{key}: preview.reads is {reads!r}, not \"file\"")
    if preview.get("network") is True:
        problems.append(f"{key}: preview.network is true -- a preview page must not reach the network")
    page = preview.get("page")
    if not isinstance(page, str) or not page:
        problems.append(f"{key}: preview.page is missing")
    elif ".." in Path(page).parts or Path(page).is_absolute():
        problems.append(f"{key}: preview.page {page!r} leaves the plugin directory")
    exts = preview.get("extensions")
    if not isinstance(exts, list) or not exts:
        problems.append(f"{key}: preview.extensions is missing or empty")
        exts = []
    for e in exts:
        # `""` is the empty extension -- a file with no dotted name -- and is
        # deliberate (task 3146's rule); it is not a spelling of a dot.
        if e == "":
            continue
        if not isinstance(e, str) or not e.startswith(".") or e != e.lower():
            problems.append(f"{key}: extension {e!r} is not a lower-case dotted name")

    if key == "view-csv":
        # The one editable preview (task 3498's second shard). Its write is
        # the bridge's propose/confirmSave, never a page-side file write.
        if preview.get("edits") is not True:
            problems.append("view-csv: preview.edits is not true, so the core never grants the editable ticket")
        if preview.get("hands_edit_to"):
            problems.append("view-csv: preview.hands_edit_to is set; this page edits its own file")
    elif key in NEW_PLUGINS:
        if preview.get("edits") is True:
            problems.append(f"{key}: preview.edits is true, but only view-csv ships an edit path")
        if preview.get("hands_edit_to"):
            problems.append(f"{key}: preview.hands_edit_to is {preview.get('hands_edit_to')!r}, but this page does not edit")
    return True


def check_claims(key, manifest, problems):
    preview = manifest.get("preview") or {}
    exts = set(preview.get("extensions") or [])
    priority = preview.get("priority")
    if key == "view-csv":
        for want in (".csv", ".tsv"):
            if want not in exts:
                problems.append(f"view-csv: {want} is not claimed")
        if not isinstance(priority, int) or priority <= 50:
            problems.append(f"view-csv: priority is {priority!r}; it must exceed edit-text's default 50")
    elif key == "view-sheet":
        for want in (".xlsx", ".xlsm", ".xlsb", ".xls", ".ods", ".fods"):
            if want not in exts:
                problems.append(f"view-sheet: {want} is not claimed")
    elif key == "view-doc":
        for want in (".docx", ".docm"):
            if want not in exts:
                problems.append(f"view-doc: {want} is not claimed")
        if ".doc" in exts:
            problems.append("view-doc: .doc is claimed, but no free JS renderer reads the old binary format")


def check_page(key, source, problems):
    code = strip_comments(source)
    for token in FORBIDDEN_PAGE:
        if token in code:
            problems.append(f"{key}: page code contains {token!r}")
    if "innerHTML" in code:
        problems.append(f"{key}: page code contains 'innerHTML'; file text must reach the DOM as text")

    m = re.search(r"\bMAX_BYTES\s*=\s*([0-9*() +]+);", source)
    if not m:
        problems.append(f"{key}: no numeric MAX_BYTES bound")
    else:
        # The expression is digits, `*`, `+` and parentheses -- the shape a
        # byte count is written in. It is multiplied out by hand rather than
        # handed to `eval`: a gate that executes what it reads is a gate.
        factors = [int(x) for x in re.findall(r"\d+", m.group(1))]
        value = 1
        for f in factors:
            value *= f
        if not factors or not (0 < value <= MAX_BOUND):
            problems.append(f"{key}: MAX_BYTES is {m.group(1).strip()!r}, not a bound within 64 MiB")

    if not re.search(r"\bREAD_MAX\s*=\s*4\s*\*\s*1024\s*\*\s*1024", source):
        problems.append(f"{key}: READ_MAX is not the host's 4 MiB ceiling")

    gate = source.find("info.size > MAX_BYTES")
    # The first read of the ticket's own file. A page may read again after a
    # save (`readAll(size)`), and that later read is not this bound's
    # subject; what must be before it is the first one.
    read = source.find("await readAll(info.size)")
    if gate < 0:
        problems.append(f"{key}: no `info.size > MAX_BYTES` check")
    if read < 0:
        problems.append(f"{key}: no `await readAll(info.size)` read")
    if gate >= 0 and read >= 0 and gate > read:
        problems.append(f"{key}: the size check comes after the read in the page's source")


def check_editable_page(key, source, problems):
    """The CSV page's save path: the bridge's calls, and nothing else.

    **Static, because the alternative is a host.** What a real save does is
    the tester's reading; what can be measured here is that the page has one
    path and that it asks before it proposes.
    """
    code = strip_comments(source)
    for token in (
        "window.__polterSave = runSave",
        "polter.propose(",
        "polter.confirmSave(",
        "polter.dirty(",
        "serializeLF(",
        # The first body paint must not depend on a frame the web view may
        # never deliver (#3502), and the core's read-only/not-editable
        # refusals must go through the named mapping, not a generic failure.
        "window.PolterCSVRender",
        "renderQueue.request",
        "PolterCSVSave.proposalFailure",
        "PolterCSVSave.confirmOutcome",
    ):
        if token not in code:
            problems.append(f"{key}: the editable page never uses {token!r}")
    for token in FORBIDDEN_WRITE:
        if token in code:
            problems.append(f"{key}: page reaches a disk itself with {token!r}")

    guard = code.find("if (!hasChanges())")
    propose = code.find("polter.propose(")
    if guard < 0:
        problems.append(f"{key}: no `if (!hasChanges())` guard, so a table nobody touched could still propose")
    elif propose >= 0 and guard > propose:
        problems.append(f"{key}: the hasChanges guard comes after polter.propose in the page's source")


def check_doc_page(key, source, problems):
    """The document page hands its bytes to JSZip and keeps its Blobs local.

    **The host's content rule list blocks Blob/FileReader reads** (#3502):
    in the app's own WKWebView, `new Blob([data]).arrayBuffer()` rejects with
    `NotReadableError: The I/O read operation failed.` under the rule list and
    works without it. So the page must not give docx-preview a Blob for the
    document, and the only Blob reading it does -- docx-preview's own picture
    path -- must be the page's local `local-blob.js`, which answers an
    ArrayBuffer or a `data:` URL and never a `blob:` URL.
    """
    code = strip_comments(source)
    if "new Blob(" in code:
        problems.append(f"{key}: the page gives docx-preview a Blob; the content rule list makes Blob/FileReader reads fail")
    if "renderAsync(data" not in code:
        problems.append(f"{key}: the page does not hand its bytes straight to docx.renderAsync")
    if "local-blob.js" not in code:
        problems.append(f"{key}: the page does not load local-blob.js, so an embedded picture would stay empty")
    if "__localBlob" not in code:
        problems.append(f"{key}: local-blob.js is not the local byte holder this check expects")
    if "blob:" in code:
        problems.append(f"{key}: page code builds a blob: URL; the CSP must keep naming data: only")


def check_no_blob_permission(problems):
    """The host's two doors stayed shut while the page fixed itself.

    **This patch changes no host file and no CSP.** The content rule list
    still blocks every scheme but the page's own, the plugin-page CSP still
    names `data:` as the only image/font shape and `connect-src 'none'`, and
    neither policy mentions `blob:`. A future change that opens either door
    has to come past this check and say why.
    """
    mac = ROOT / "macos/Sources/Features/Preview/PreviewPluginPage.swift"
    win = ROOT / "windows/host/src/preview_page.rs"
    rules = ROOT / "macos/Sources/Features/Preview/PluginWebView.swift"
    try:
        mac_text = mac.read_text(encoding="utf-8")
        win_text = win.read_text(encoding="utf-8")
        rules_text = rules.read_text(encoding="utf-8")
    except OSError as e:
        problems.append(f"host policy files unreadable ({e})")
        return
    for name, text, needle in (
        ("macOS", mac_text, "static let policy = ["),
        ("Windows", win_text, "fn page_csp("),
    ):
        at = text.find(needle)
        if at < 0:
            problems.append(f"{name}: could not find the plugin-page policy")
            continue
        end = text.find("\n}", at)
        block = text[at:end if end > 0 else at + 2000]
        for required in ("img-src 'self' data:", "font-src 'self' data:", "connect-src 'none'"):
            if required not in block:
                problems.append(f"{name}: plugin-page policy lost {required!r}")
        if "blob:" in block:
            problems.append(f"{name}: plugin-page policy now mentions blob: -- the CSP must keep naming data: only")
    at = rules_text.find("private static func blockEverythingElse")
    if at < 0:
        problems.append("macOS: could not find blockEverythingElse")
    elif "^blob:" in rules_text[at:at + 1200]:
        problems.append("macOS: the content rule list now lets blob: through; this patch must not widen it")


def check_bundles(problems):
    verified = 0
    for tool in BUNDLE_TOOLS:
        source_path = ROOT / tool / "source.json"
        try:
            spec = json.loads(source_path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as e:
            problems.append(f"{tool}/source.json: unreadable ({e})")
            continue
        extra = spec.get("bundled_mit_notices")
        if isinstance(extra, dict) and extra.get("file"):
            notice_path = ROOT / extra["file"]
            if not notice_path.is_file() or notice_path.stat().st_size == 0:
                problems.append(f"{extra['file']}: bundled-licence notice is missing or empty")
        items = spec.get("files")
        if not isinstance(items, list):
            items = [spec]
        for item in items:
            if not isinstance(item, dict) or "vendored_file" not in item:
                problems.append(f"{tool}/source.json: a file entry names no vendored_file")
                continue
            vendored = ROOT / item["vendored_file"]
            if not vendored.is_file():
                problems.append(f"{item['vendored_file']}: missing")
                continue
            got = shasum(vendored)
            if got != item.get("vendored_sha256"):
                problems.append(
                    f"{item['vendored_file']}: sha256 {got}, pinned {item.get('vendored_sha256')}"
                )
            licence = ROOT / item.get("vendored_license", "")
            if not item.get("vendored_license") or not licence.is_file() or licence.stat().st_size == 0:
                problems.append(f"{item['vendored_file']}: licence {item.get('vendored_license')!r} is missing or empty")
            data = vendored.read_bytes()
            for token in FORBIDDEN_VENDOR:
                if token.encode() in data:
                    problems.append(f"{item['vendored_file']}: contains {token!r}")
            verified += 1
    # SheetJS asks for an attribution notice, not just the licence text.
    notice = PLUGINS / "view-sheet" / "page" / "vendor" / "NOTICE-sheetjs.txt"
    if not notice.is_file() or notice.stat().st_size == 0:
        problems.append("view-sheet: NOTICE-sheetjs.txt is missing or empty")
    return verified


def main():
    keys = shipped_keys()
    if keys is None:
        print(f"FAIL: could not read the shipped plugin list from {RESOURCES.relative_to(ROOT)}")
        return 1
    if not keys:
        print("FAIL: the shipped plugin list is empty -- nothing was checked")
        return 1

    problems = []
    pages = 0
    for key in keys:
        path = PLUGINS / key / "plugin.json"
        try:
            manifest = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as e:
            problems.append(f"{key}: plugin.json unreadable ({e})")
            continue
        if not check_manifest(key, manifest, problems):
            continue
        pages += 1
        # Faces 3-4 are the rule task 3498's three pages are held to; the
        # older page previews have their own rules and this file does not
        # pretend to restate them.
        if key not in NEW_PLUGINS:
            continue
        check_claims(key, manifest, problems)
        source, why = page_source(key, manifest)
        if why:
            problems.append(why)
            continue
        check_page(key, source, problems)
        if key == "view-csv":
            check_editable_page(key, source, problems)
        elif key == "view-doc":
            check_doc_page(key, source, problems)

    # The local Blob reader is view-doc's alone; every other page must not
    # have it, and the host's doors must stay where they were.
    for key in keys:
        path = PLUGINS / key / "plugin.json"
        try:
            manifest = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if (manifest.get("preview") or {}).get("render") != "page":
            continue
        if key == "view-doc":
            continue
        src, why = page_source(key, manifest)
        if not why and "local-blob" in src:
            problems.append(f"{key}: loads view-doc's local Blob reader; it is that page's alone")
    check_no_blob_permission(problems)

    bundles = check_bundles(problems)

    for p in problems:
        print(f"  {p}")
    print(f"scanned {pages} page preview(s), {bundles} vendored bundle(s)")
    if pages == 0:
        print("FAIL: no page preview was found -- nothing was checked")
        return 1
    if bundles == 0:
        print("FAIL: no vendored bundle was found -- nothing was checked")
        return 1
    if problems:
        print(f"FAIL: {len(problems)} problem(s)")
        return 1
    print("ok: every page preview is offline, bounded before its read, and writes only through the bridge")
    return 0


if __name__ == "__main__":
    sys.exit(main())
