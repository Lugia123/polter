#!/usr/bin/env python3
"""Exact, source-only Web Agent resource artifact. No build or installation."""
import argparse
import hashlib
import json
import shutil
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "plugins/web-agent"
MANIFEST = "PACKAGED.json"
FILES = (
    "plugin.json", "settings.json", "i18n/zh-Hans.json", "ui/index.html",
    "native-host/host-manifest.template.json", "native-host/src/main.zig",
    "chrome-extension/manifest.json", "chrome-extension/package.json",
    "chrome-extension/app.html", "chrome-extension/popup.html",
    "chrome-extension/test-page.html", "chrome-extension/workspace.html",
    "chrome-extension/src/codec.js", "chrome-extension/src/expiry-timer.js",
    "chrome-extension/src/fixture.js", "chrome-extension/src/header-view.js",
    "chrome-extension/src/page-marker.js", "chrome-extension/src/manual.js", "chrome-extension/src/model.js", "chrome-extension/src/probe.js",
    "chrome-extension/src/text-record.js", "chrome-extension/src/test-page-model.js", "chrome-extension/src/ui-store.js",
    "chrome-extension/ui/app.css", "chrome-extension/ui/app.js",
    "chrome-extension/ui/base.css", "chrome-extension/ui/popup.css", "chrome-extension/ui/popup.js",
    "chrome-extension/ui/manual.js", "chrome-extension/ui/test-page.css",
    "chrome-extension/ui/test-page.js",
)
EXTENSION_ID = "kfncngcfohmfhebnnpfickijiefheieb"


def digest(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()


def inventory(directory):
    if directory.is_symlink() or not directory.is_dir():
        raise ValueError("artifact root must be a real directory")
    files = set()
    directories = set()
    for entry in directory.rglob("*"):
        name = entry.relative_to(directory).as_posix()
        if entry.is_symlink():
            raise ValueError(f"symlink prohibited: {name}")
        if entry.is_dir():
            directories.add(name)
        elif entry.is_file():
            files.add(name)
        else:
            raise ValueError(f"not a regular file: {name}")
    expected = set(FILES) | {MANIFEST}
    expected_dirs = {p.as_posix() for f in expected for p in Path(f).parents if p != Path(".")}
    if files != expected or directories != expected_dirs:
        raise ValueError(f"unexpected/missing paths: {sorted((files ^ expected) | (directories ^ expected_dirs))}")
    return files


def metadata(directory):
    return {
        "format": 1,
        "plugin": "web-agent",
        "version": "0.1.0",
        "extension_id": EXTENSION_ID,
        "host": "source-only; not installed or built",
        "sha256": {name: digest(directory / name) for name in FILES},
    }


def verify(directory, trusted):
    inventory(directory)
    expected = json.loads(trusted.read_text(encoding="utf-8"))
    actual = json.loads((directory / MANIFEST).read_text(encoding="utf-8"))
    if actual != expected:
        raise ValueError("artifact manifest does not match trusted manifest")
    if metadata(directory) != expected:
        raise ValueError("artifact bytes do not match trusted SHA-256 inventory")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("create", "verify"))
    parser.add_argument("directory", type=Path)
    parser.add_argument("--trusted", type=Path, default=SOURCE / MANIFEST,
                        help="trusted source manifest, never take from an untrusted artifact")
    args = parser.parse_args()
    try:
        if args.command == "verify":
            # Verify the caller's actual artifact, not the source tree.
            verify(args.directory, args.trusted)
        else:
            verify(SOURCE, args.trusted)
            args.directory.mkdir(parents=True, exist_ok=False)
            for file in (*FILES, MANIFEST):
                destination = args.directory / file
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(SOURCE / file, destination)
            verify(args.directory, args.trusted)
    except (OSError, ValueError) as error:
        parser.exit(1, f"verification failed: {error}\n")
    print(f"verified {len(FILES)} SHA-256 files + manifest (source-only)")


if __name__ == "__main__":
    main()
