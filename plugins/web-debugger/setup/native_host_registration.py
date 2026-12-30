#!/usr/bin/env python3
"""Plan, install or remove the verified macOS Chrome host registration."""
import sys

if __name__ == "__main__":
    sys.dont_write_bytecode = True

import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile

import extension
import native_host_preflight as preflight


OWNER_ATTRIBUTE = "com.polter.web-debugger.registration"
OWNER_VERSION = "1"


def _user_directories(home, parent):
    extension.ensure_parent(parent, apply=False)
    for path in (parent, *parent.parents):
        if path != home and home not in path.parents:
            break
        info = extension.entry(path)
        if info is None:
            continue
        if info.st_uid != os.getuid() or info.st_mode & 0o022:
            raise extension.Refusal("unsafe_path", f"Unsafe owner or permissions: {path}")


def _managed(path, payload):
    info = extension.entry(path)
    if (info is None or not stat.S_ISREG(info.st_mode) or info.st_nlink != 1
            or info.st_uid != os.getuid() or info.st_mode & 0o022
            or info.st_size != len(payload) or path.read_bytes() != payload):
        return False
    marker = subprocess.run(
        ["/usr/bin/xattr", "-p", OWNER_ATTRIBUTE, str(path)], capture_output=True, timeout=5,
    )
    return marker.returncode == 0 and marker.stdout.rstrip(b"\n") == OWNER_VERSION.encode("ascii")


def _publish(path, payload):
    # The ownership marker travels with the manifest in the same exclusive rename.
    with tempfile.TemporaryDirectory(prefix=".polter-host-", dir=path.parent) as directory:
        staged = Path(directory) / path.name
        with staged.open("xb") as file:
            file.write(payload)
            file.flush()
            os.fchmod(file.fileno(), 0o600)
            subprocess.run(
                ["/usr/bin/xattr", "-w", OWNER_ATTRIBUTE, OWNER_VERSION, str(staged)],
                check=True, capture_output=True, timeout=5,
            )
            os.fsync(file.fileno())
        extension.rename(staged, path)


def _remove_managed(path, payload):
    # Quarantine first and check the exact file moved. A concurrent
    # replacement must survive rollback even if it arrives after planning.
    work = Path(tempfile.mkdtemp(prefix=".polter-host-rollback-", dir=path.parent))
    moved = work / path.name
    try:
        extension.rename(path, moved)
        try:
            if not _managed(moved, payload):
                raise extension.Refusal("user_registration_conflict", "Registration changed during rollback")
        except (extension.Refusal, OSError, subprocess.SubprocessError):
            extension.rename(moved, path)
            raise
        moved.unlink()
    finally:
        if not moved.exists() and not moved.is_symlink():
            work.rmdir()


def _run(command, apply, app, policy, verifier, home, system_registration, role="count"):
    def plan():
        verified = preflight._verified_plan(app, policy, verifier, home, role)
        if verified["status"] != "plan":
            return verified, None, None
        path = Path(verified["registration_path"])
        _user_directories(home, path.parent)
        name = verified["manifest"]["name"]
        payload = (json.dumps(verified["manifest"], indent=2) + "\n").encode()
        if command == "register" and preflight._registration_entries(system_registration, name):
            return preflight._refused("system_registration_conflict"), None, None
        existing = preflight._registration_entries(path.parent, name)
        managed = existing == [path] and _managed(path, payload)
        if existing and not managed:
            return preflight._refused("user_registration_conflict"), None, None
        if command == "register":
            status = "already_registered" if managed else "register_available"
        else:
            status = "rollback_available" if managed else "already_absent"
        return dict(verified, status=status, changed=False), path, payload

    try:
        result, path, _ = plan()
        if not apply or result["status"] not in {"register_available", "rollback_available"}:
            return result
        if command == "register":
            extension.ensure_parent(path.parent, apply=True)
        _user_directories(home, path.parent)
        with extension.install_lock(path.parent, "." + path.stem + ".lock"):
            # Reverify the release and current registration after taking the lock.
            result, path, payload = plan()
            if result["status"] == "register_available":
                _publish(path, payload)
                return dict(result, status="registered", changed=True)
            if result["status"] == "rollback_available":
                _remove_managed(path, payload)
                return dict(result, status="rolled_back", changed=True)
            return result
    except extension.Refusal as error:
        return preflight._refused(error.code)
    except (OSError, subprocess.SubprocessError):
        return preflight._refused("unsafe_or_unreadable_registration")


def main():
    parser = extension.Parser(description=__doc__, allow_abbrev=False)
    parser.add_argument("command", choices=("register", "rollback"))
    parser.add_argument("--host", choices=preflight.HOSTS, default="count")
    parser.add_argument("--app", type=Path, help="candidate App bundle to verify")
    parser.add_argument("--apply", action="store_true", help="apply after rechecking trust")
    try:
        args = parser.parse_args()
    except extension.Refusal as error:
        print(json.dumps(preflight._refused(error.code)))
        return 2
    result = _run(args.command, args.apply, args.app, preflight._PUBLISHER_POLICY,
                  preflight._VERIFY_SIGNED_RELEASE, preflight._account_home(),
                  preflight.SYSTEM_REGISTRATION, args.host)
    print(json.dumps(result, indent=2))
    return int(result["status"] in {"blocked", "refused"})


if __name__ == "__main__":
    raise SystemExit(main())
