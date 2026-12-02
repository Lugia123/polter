#!/usr/bin/env python3
"""Offline byte inventory for the fixed host. Not a signature verifier."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import stat

HOST_FILE = "chrome-gemini-web-native-host"
MAX_MANIFEST = 16384


def open_regular(directory_fd, name):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                 dir_fd=directory_fd)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError("expected a single-link regular file")
        return os.fdopen(fd, "rb")
    except BaseException:
        os.close(fd)
        raise


def fingerprint(info):
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns,
            info.st_ctime_ns, info.st_nlink, info.st_mode)


def inventory(directory):
    # The explicit candidate root must itself be a directory, not a link.
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        if os.listdir(fd) != [HOST_FILE]:
            raise ValueError("candidate must contain exactly the fixed host file")
        with open_regular(fd, HOST_FILE) as stream:
            before = os.fstat(stream.fileno())
            digest = hashlib.sha256()
            size = 0
            while chunk := stream.read(1024 * 1024):
                digest.update(chunk)
                size += len(chunk)
            after = os.fstat(stream.fileno())
            entry = os.stat(HOST_FILE, dir_fd=fd, follow_symlinks=False)
            if (fingerprint(before) != fingerprint(after) or
                    fingerprint(after) != fingerprint(entry) or
                    size != before.st_size or size == 0 or
                    os.listdir(fd) != [HOST_FILE]):
                raise ValueError("empty or changing candidate")
        return {
            "format": 1,
            "kind": "fixed-host-byte-inventory",
            "host": "com.polter.gemini_web.probe",
            "component_version": "0.1.0",
            "protocol": 1,
            "file": HOST_FILE,
            "size": size,
            "sha256": digest.hexdigest(),
        }
    finally:
        os.close(fd)


def encode(value):
    return json.dumps(value, sort_keys=True, indent=2) + "\n"


def no_duplicates(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate manifest key")
        result[key] = value
    return result


def read_trusted(path, directory):
    # The caller supplies an independently reviewed/pinned inventory.
    # A candidate's own metadata is never the reference.
    if path.resolve().is_relative_to(directory.resolve()):
        raise ValueError("trusted manifest must be outside candidate")
    parent = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        with open_regular(parent, path.name) as stream:
            before = os.fstat(stream.fileno())
            raw = stream.read(MAX_MANIFEST + 1)
            after = os.fstat(stream.fileno())
            if (len(raw) > MAX_MANIFEST or len(raw) != before.st_size or
                    fingerprint(before) != fingerprint(after)):
                raise ValueError("oversized or changing trusted manifest")
    finally:
        os.close(parent)
    result = json.loads(raw, object_pairs_hook=no_duplicates)
    if not isinstance(result, dict):
        raise ValueError("trusted manifest must be an object")
    return result


def verify(directory, trusted):
    expected = read_trusted(trusted, directory)
    actual = inventory(directory)
    # Canonical JSON comparison also distinguishes bool/float from integer.
    if encode(actual) != encode(expected):
        raise ValueError("candidate differs from trusted byte inventory")
    return actual


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    generate = commands.add_parser("inventory", help="print unapproved inventory")
    generate.add_argument("candidate", type=Path)
    check = commands.add_parser("verify", help="compare bytes; does not verify signatures")
    check.add_argument("candidate", type=Path)
    check.add_argument("trusted", type=Path)
    args = parser.parse_args()
    try:
        if args.action == "inventory":
            print(encode(inventory(args.candidate)), end="")
        else:
            verify(args.candidate, args.trusted)
            print("Byte inventory matches external reference; signature and publisher NOT verified.")
    except (OSError, ValueError) as error:
        parser.exit(1, f"inventory refused: {error}\n")


if __name__ == "__main__":
    main()
