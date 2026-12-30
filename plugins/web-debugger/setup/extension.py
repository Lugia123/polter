#!/usr/bin/env python3
"""Prepare the Chrome extension shipped next to this helper."""
import argparse
import base64
from contextlib import contextmanager
import ctypes
import hashlib
from html.parser import HTMLParser
import json
import os
from pathlib import Path
import re
import shutil
import stat
import sys
import tempfile
import uuid

PLUGIN = "web-debugger"
NAME = "Polter Web Debugger"
# The manifest carries public DER key bytes for unpacked Chrome installs.
MAC_EXTENSION_ID = "ndopgobkodggfeacepanidgncdbbcjid"
DIRECTORY = "chrome-extension"
RECEIPT = ".polter-web-debugger.json"
CHROME_PERMISSIONS = ["activeTab", "scripting", "debugger"]
DEBUGGER_WARNING = (
    "This version requires Chrome debugger permission. Review and confirm it before installing "
    "or updating. Attaching to a tab requires a separate explicit authorization."
)
PAYLOAD = {
    "manifest.json", "popup.html", "popup.css", "popup.js", "worker.js",
    "diagnostics.js", "breakpoints.js", "debug-session.js", "debug-native.js",
}


class Refusal(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def destination():
    if sys.platform == "darwin":
        base = Path.home().resolve() / "Library" / "Application Support"
    elif sys.platform == "win32":
        root = os.environ.get("LOCALAPPDATA")
        if not root or not Path(root).is_absolute():
            raise Refusal("user_directory_unavailable", "LOCALAPPDATA is unavailable")
        base = Path(root)
    elif sys.platform.startswith("linux"):
        base = Path.home().resolve() / ".local" / "share"
    else:
        raise Refusal("unsupported_platform", "No install path for this platform")
    return base / "Polter" / "Web Debugger" / DIRECTORY


def entry(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if stat.S_ISLNK(info.st_mode) or (
        getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT
    ):
        raise Refusal("unsafe_path", f"Link or reparse point: {path}")
    return info


def directory(path):
    info = entry(path)
    if info is not None and not stat.S_ISDIR(info.st_mode):
        raise Refusal("foreign_files", f"Expected a directory: {path}")
    return info is not None


def ensure_parent(path, apply):
    for part in reversed((path, *path.parents)):
        if not directory(part) and apply:
            part.mkdir(mode=0o700, exist_ok=True)
            directory(part)


def inventory(root):
    files = {}

    def visit(folder):
        for path in folder.iterdir():
            relative = path.relative_to(root).as_posix()
            info = entry(path)
            if info is None:
                raise Refusal("files_changed", f"File disappeared: {path}")
            if stat.S_ISDIR(info.st_mode):
                files[relative + "/"] = None
                visit(path)
            elif stat.S_ISREG(info.st_mode) and info.st_nlink == 1:
                digest = hashlib.sha256()
                with path.open("rb") as source:
                    for block in iter(lambda: source.read(65536), b""):
                        digest.update(block)
                files[relative] = digest.hexdigest()
            else:
                raise Refusal("foreign_files", f"Expected a plain file: {path}")

    visit(root)
    return files


def read_object(path, code):
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (FileNotFoundError, UnicodeError, ValueError) as error:
        raise Refusal(code, f"Invalid or missing JSON: {path}") from error
    if not isinstance(value, dict):
        raise Refusal(code, f"Expected an object: {path}")
    return value


def chrome_extension_id(key):
    try:
        decoded = base64.b64decode(key, validate=True)
    except (ValueError, TypeError):
        return None
    if not decoded or base64.b64encode(decoded).decode("ascii") != key:
        return None
    return hashlib.sha256(decoded).hexdigest()[:32].translate(
        str.maketrans("0123456789abcdef", "abcdefghijklmnop")
    )


def chrome_version(value, code):
    if not isinstance(value, str) or not re.fullmatch(
        r"(?:0|[1-9][0-9]{0,4})(?:\.(?:0|[1-9][0-9]{0,4})){0,3}", value
    ):
        raise Refusal(code, f"Invalid Chrome version: {value!r}")
    parts = tuple(map(int, value.split(".")))
    if max(parts) > 65535 or not any(parts):
        raise Refusal(code, f"Invalid Chrome version: {value!r}")
    return parts + (0,) * (4 - len(parts))


class PopupAssets(HTMLParser):
    def __init__(self):
        super().__init__()
        self.script = False
        self.stylesheet = False

    def handle_starttag(self, tag, attributes):
        attrs = dict(attributes)
        if tag == "script" and attrs.get("src") == "popup.js":
            self.script = True
        if tag == "link" and attrs.get("rel") == "stylesheet" and attrs.get("href") == "popup.css":
            self.stylesheet = True


def bundle(plugin, *, macos=sys.platform == "darwin"):
    root = plugin / DIRECTORY
    if not directory(root):
        raise Refusal("invalid_bundle", f"Missing bundled extension: {root}")
    files = inventory(root)
    missing = PAYLOAD - files.keys()
    if missing:
        raise Refusal("invalid_bundle", f"Missing bundled files: {', '.join(sorted(missing))}")
    if RECEIPT in files or RECEIPT + "/" in files:
        raise Refusal("invalid_bundle", "The bundle contains the install receipt")
    manifest = read_object(root / "manifest.json", "invalid_bundle")
    release = read_object(plugin / "plugin.json", "invalid_bundle")
    version = manifest.get("version")
    chrome_version(version, "invalid_bundle")
    if (
        manifest.get("name") != NAME
        or manifest.get("manifest_version") != 3
        or release.get("key") != PLUGIN
        or release.get("version") != version
    ):
        raise Refusal("invalid_bundle", "Plugin and Chrome manifests disagree")
    if (
        manifest.get("permissions") != CHROME_PERMISSIONS
        or manifest.get("optional_permissions") != ["nativeMessaging"]
        or any(key in manifest for key in (
            "host_permissions", "optional_host_permissions", "content_scripts", "externally_connectable",
        ))
    ):
        raise Refusal("invalid_bundle", "Chrome permissions do not match the bundled extension")
    if macos and chrome_extension_id(manifest.get("key")) != MAC_EXTENSION_ID:
        raise Refusal("extension_origin_mismatch", "Chrome manifest has the wrong fixed extension ID")
    action, background = manifest.get("action"), manifest.get("background")
    if (not isinstance(action, dict) or action.get("default_popup") != "popup.html"
            or not isinstance(background, dict) or background.get("service_worker") != "worker.js"):
        raise Refusal("invalid_bundle", "Chrome entry points do not match the bundled files")
    popup = PopupAssets()
    try:
        popup.feed((root / "popup.html").read_text(encoding="utf-8"))
        popup.close()
    except UnicodeError as error:
        raise Refusal("invalid_bundle", "The popup is not UTF-8") from error
    if not popup.script or not popup.stylesheet:
        raise Refusal("invalid_bundle", "The popup does not load its bundled script and stylesheet")
    return {"format": 1, "plugin": PLUGIN, "version": version, "files": files}


def owned(root):
    if not directory(root):
        return None
    files = inventory(root)
    if files.pop(RECEIPT, None) is None:
        raise Refusal("foreign_files", f"Missing install receipt: {root}")
    receipt = read_object(root / RECEIPT, "foreign_files")
    manifest = read_object(root / "manifest.json", "foreign_files")
    if (
        receipt.get("format") != 1
        or receipt.get("plugin") != PLUGIN
        or receipt.get("files") != files
        or manifest.get("name") != NAME
        or manifest.get("manifest_version") != 3
        or manifest.get("version") != receipt.get("version")
    ):
        raise Refusal("foreign_files", f"Files differ from the install receipt: {root}")
    chrome_version(receipt.get("version"), "foreign_files")
    return receipt


@contextmanager
def install_lock(parent, name=".extension.lock"):
    path = parent / name
    info = entry(path)
    if info is not None and (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1):
        raise Refusal("foreign_files", f"Unexpected lock path: {path}")
    flags = os.O_RDONLY if os.name != "nt" else os.O_RDWR
    fd = os.open(path, flags | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0), 0o600)
    with os.fdopen(fd, "rb") as lock:
        try:
            if os.name == "nt":
                import msvcrt
                msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                import fcntl
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except (BlockingIOError, PermissionError) as error:
            raise Refusal("busy", "Another install operation holds the lock") from error
        yield


def rename(source, target, *, exchange=False):
    """Publish an entire directory. Never replace a newly occupied path."""
    if os.name == "nt":
        os.rename(source, target)
        return
    libc = ctypes.CDLL(None, use_errno=True)
    old, new = os.fsencode(source), os.fsencode(target)
    if sys.platform == "darwin":
        result = libc.renamex_np(old, new, 2 if exchange else 4)
    else:
        if not hasattr(libc, "renameat2"):
            raise Refusal("unsupported_filesystem", "Exclusive directory rename is unavailable")
        result = libc.renameat2(-100, old, -100, new, 2 if exchange else 1)
    if result != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), str(source), None, str(target))


def version_of(receipt):
    return chrome_version(receipt["version"], "invalid_version")


def previous_copies(live, current):
    if not current:
        return None, None
    older = []
    for path in live.parent.glob(".backup-*"):
        receipt = owned(path)
        if receipt and path.name == ".backup-" + receipt["version"]:
            if version_of(receipt) < version_of(current):
                older.append((version_of(receipt), path, receipt))
    if not older:
        return None, None
    _, path, receipt = max(older)
    return path, receipt


def require_owned(path, expected):
    if owned(path) != expected:
        raise Refusal("files_changed", f"Files changed during the operation: {path}")


def preserve_backup(live, before, work):
    path = live.with_name(".backup-" + before["version"])
    if directory(path):
        require_owned(path, before)
        return
    copy = work / "backup"
    shutil.copytree(live, copy, symlinks=True)
    require_owned(copy, before)
    require_owned(live, before)
    rename(copy, path)
    require_owned(path, before)


def read_intent(transaction):
    if not directory(transaction):
        return None
    journal = transaction / "intent.json"
    info = entry(journal)
    if info is None or not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise Refusal("foreign_files", f"Missing plain transaction record: {journal}")
    intent = read_object(journal, "foreign_files")
    before, after = intent.get("before"), intent.get("after")
    if (intent.get("operation") not in {"prepare", "update", "rollback"}
            or "before" not in intent or not isinstance(after, dict)
            or (before is not None and not isinstance(before, dict))
            or before == after):
        raise Refusal("foreign_files", f"Unexpected transaction record: {journal}")
    for receipt in (before, after):
        if receipt is not None:
            chrome_version(receipt.get("version"), "foreign_files")
    if any(path.name not in {"intent.json", "staged", "displaced"}
           for path in transaction.iterdir()):
        raise Refusal("foreign_files", f"Unexpected files in transaction: {transaction}")
    return intent


def transaction_state(transaction, live, intent):
    if read_intent(transaction) != intent:
        raise Refusal("files_changed", f"Transaction record changed: {transaction}")
    staged, displaced = transaction / "staged", transaction / "displaced"
    observed = (owned(live), owned(staged), owned(displaced))
    before, after = intent["before"], intent["after"]
    if observed == (before, after, None):
        return "ready"
    if before is not None and os.name == "nt":
        if observed == (None, after, before):
            return "displaced"
        if observed == (after, None, before):
            return "published"
    elif observed == (after, before, None):
        return "published"
    raise Refusal("files_changed", f"Transaction contents differ from the record: {transaction}")


def finish_transaction(transaction, live, intent, expected):
    if transaction_state(transaction, live, intent) != expected:
        raise Refusal("files_changed", f"Transaction changed before cleanup: {transaction}")
    # Move known contents aside so a crash during deletion cannot make the
    # next invocation mistake a half-deleted directory for a transaction.
    completed = transaction.with_name(".extension-complete-" + uuid.uuid4().hex)
    rename(transaction, completed)
    if transaction_state(completed, live, intent) != expected:
        raise Refusal("files_changed", f"Transaction changed during cleanup: {completed}")
    shutil.rmtree(completed)


def finish_change(transaction, live, intent, cancel):
    staged, displaced = transaction / "staged", transaction / "displaced"
    state = transaction_state(transaction, live, intent)
    before = intent["before"]

    if cancel:
        restored = state != "ready"
        if state == "published":
            if before and os.name != "nt":
                rename(live, staged, exchange=True)
            else:
                rename(live, staged)
            state = transaction_state(transaction, live, intent)
        if state == "displaced":
            rename(displaced, live)
        finish_transaction(transaction, live, intent, "ready")
        return "rolled_back" if restored else "interrupted_update_cleared"

    if state == "ready":
        if before and os.name == "nt":
            rename(live, displaced)
            try:
                state = transaction_state(transaction, live, intent)
            except (OSError, Refusal):
                rename(displaced, live)
                raise
        else:
            rename(staged, live, exchange=before is not None)
            try:
                state = transaction_state(transaction, live, intent)
            except (OSError, Refusal):
                rename(live, staged, exchange=before is not None)
                raise

    if state == "displaced":
        try:
            rename(staged, live)
        except OSError:
            rename(displaced, live)
            raise
    finish_transaction(transaction, live, intent, "published")
    return {"prepare": "prepared", "update": "updated", "rollback": "rolled_back"}[
        intent["operation"]
    ]


def begin_change(command, plugin, live, transaction, before, after, backup_path):
    with tempfile.TemporaryDirectory(prefix=".extension-stage-", dir=live.parent) as temp:
        work = Path(temp)
        draft = work / "transaction"
        draft.mkdir()
        staged = draft / "staged"
        source = backup_path if command == "rollback" else plugin / DIRECTORY
        shutil.copytree(source, staged, symlinks=True)
        if command != "rollback":
            with (staged / RECEIPT).open("x", encoding="utf-8") as marker:
                json.dump(after, marker, sort_keys=True)
        require_owned(staged, after)
        require_owned(live, before)
        if command == "update":
            preserve_backup(live, before, work)
        intent = {"operation": command, "before": before, "after": after}
        (draft / "intent.json").write_text(json.dumps(intent), encoding="utf-8")
        require_owned(live, before)
        rename(draft, transaction)
        return intent


def run(command, apply, plugin, live, result, *, accept_debugger=False):
    ensure_parent(live.parent, False)
    bundled = bundle(plugin) if command != "rollback" else None
    transaction = live.with_name(".extension-transaction")

    def plan():
        intent = read_intent(transaction)
        current = owned(live)
        backup_path, backup = previous_copies(live, current)
        result.update(
            bundled_version=bundled["version"] if bundled else None,
            installed_version=current["version"] if current else None,
            previous_version=backup["version"] if backup else None,
            pending_version=intent["after"]["version"] if intent else None,
            pending_operation=intent["operation"] if intent else None,
        )
        if intent:
            transaction_state(transaction, live, intent)
            if command == "rollback":
                return "rollback_available", current, backup_path, backup, intent
            if command == intent["operation"] and bundled == intent["after"]:
                return "resume_available", current, backup_path, backup, intent
            raise Refusal("recovery_required", "Inspect with rollback before continuing")
        if command == "rollback":
            if not backup:
                raise Refusal("no_backup", "No older extension is available")
            status = "rollback_available"
        elif not current:
            status = "prepare_available"
        elif version_of(bundled) > version_of(current):
            status = "update_available"
        elif version_of(bundled) < version_of(current):
            status = "installed_newer"
        elif bundled == current:
            status = "up_to_date"
        else:
            raise Refusal("same_version_different_files", "Bundled files need a version bump")
        if command == "update" and not current:
            raise Refusal("not_prepared", "Prepare the extension before updating")
        if command == "prepare" and status == "update_available":
            raise Refusal("update_required", "Use update for an existing extension")
        return status, current, backup_path, backup, intent

    if bundled:
        result["debugger_permission_notice"] = DEBUGGER_WARNING
    status, current, _, _, _ = plan()
    if not apply or status in {"installed_newer", "up_to_date"}:
        if current:
            result["chrome_step"] = "load_or_reload"
        return status

    if command != "rollback" and not accept_debugger:
        raise Refusal("debugger_confirmation_required", DEBUGGER_WARNING)
    ensure_parent(live.parent, True)
    with install_lock(live.parent):
        status, before, backup_path, backup, intent = plan()
        if status in {"installed_newer", "up_to_date"}:
            result["chrome_step"] = "load_or_reload"
            return status
        cancel = bool(intent and command == "rollback" and intent["operation"] != "rollback")
        if not intent:
            after = backup if command == "rollback" else bundled
            intent = begin_change(command, plugin, live, transaction, before, after, backup_path)
        status = finish_change(transaction, live, intent, cancel)
        result["changed"] = True
        current = owned(live)
        _, previous = previous_copies(live, current)
        result.update(
            installed_version=current["version"] if current else None,
            previous_version=previous["version"] if previous else None,
            pending_version=None,
            pending_operation=None,
            chrome_step=(
                {"prepared": "load_unpacked", "updated": "reload"}.get(status, "load_or_reload")
                if current else None
            ),
        )
        return status


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise Refusal("invalid_arguments", message)


def main():
    result = {
        "schema": 1, "ok": False, "command": None, "status": None,
        "apply": False, "changed": False, "extension_path": None,
        "bundled_version": None, "installed_version": None, "previous_version": None,
        "pending_version": None, "pending_operation": None,
        "chrome_state": "unknown", "chrome_step": None,
        "bundled_extension_id": MAC_EXTENSION_ID if sys.platform == "darwin" else None,
        "chrome_id_migration": (
            "If the existing unpacked extension has a different ID, remove it in chrome://extensions "
            "and load this folder as unpacked. Verify the ID shown by Chrome."
            if sys.platform == "darwin" else None
        ),
    }
    parser = Parser(description=__doc__, allow_abbrev=False)
    parser.add_argument("command", choices=("check", "prepare", "update", "rollback"))
    parser.add_argument("--apply", action="store_true", help="Apply a planned change")
    parser.add_argument("--accept-debugger", action="store_true",
                        help="confirm the required Chrome debugger permission after review")
    try:
        args = parser.parse_args()
        result.update(command=args.command, apply=args.apply)
        if args.command == "check" and args.apply:
            raise Refusal("invalid_arguments", "check is read-only")
        if args.accept_debugger and (not args.apply or args.command not in {"prepare", "update"}):
            raise Refusal("invalid_arguments", "--accept-debugger requires prepare or update with --apply")
        live = destination()
        result["extension_path"] = str(live)
        result["status"] = run(args.command, args.apply, Path(__file__).resolve().parents[1],
                               live, result, accept_debugger=args.accept_debugger)
        result["ok"] = True
    except Refusal as error:
        result.update(status=error.code, message=str(error))
    except OSError as error:
        result.update(status="io_error", message=str(error))
    print(json.dumps(result))
    if result["ok"]:
        return 0
    return 2 if result["status"] == "invalid_arguments" else 1


if __name__ == "__main__":
    sys.exit(main())
