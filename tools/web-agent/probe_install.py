#!/usr/bin/env python3
"""Explicit, per-user macOS Google Chrome installation of the fixed local probe."""
import argparse
import ctypes
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import pwd
import stat
import subprocess
import sys
import tempfile
import unicodedata

import pack

HOST = "com.polter.gemini_web.probe"
BINARY = "chrome-gemini-web-native-host"
RECEIPT = "receipt.json"
DESCRIPTION = "Polter Web Agent fixed read-only version/status probe."


def json_bytes(value):
    return (json.dumps(value, indent=2, ensure_ascii=False) + "\n").encode()


def name_key(name):
    return unicodedata.normalize("NFC", name).casefold()


def exact_path(path, *, directory=False):
    """Reject symlinks, aliases by spelling, nonregular files and hardlinks."""
    matches = [p for p in path.parent.iterdir() if name_key(p.name) == name_key(path.name)]
    if not matches:
        return False
    if len(matches) != 1 or matches[0].name != path.name:
        raise ValueError(f"ambiguous path: {path}")
    info = path.lstat()
    if directory:
        valid = stat.S_ISDIR(info.st_mode)
    else:
        valid = stat.S_ISREG(info.st_mode) and info.st_nlink == 1
    if not valid:
        raise ValueError(f"unsafe path: {path}")
    return True


def reject_unsafe_acl(path, fd):
    """Check actual Darwin extended ACL, including inherited write grants.

    Conservatively reject a mutating allow ACE even if another ACE might
    override it. Normal deny-only ACLs (e.g. deny delete on a home) are fine.
    """
    lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    ptr = ctypes.c_void_p
    signatures = (
        ("acl_get_fd_np", [ctypes.c_int, ctypes.c_int], ptr),
        ("acl_get_entry", [ptr, ctypes.c_int, ctypes.POINTER(ptr)], ctypes.c_int),
        ("acl_get_tag_type", [ptr, ctypes.POINTER(ctypes.c_int)], ctypes.c_int),
        ("acl_get_permset_mask_np", [ptr, ctypes.POINTER(ctypes.c_uint64)], ctypes.c_int),
        ("acl_free", [ptr], ctypes.c_int),
    )
    for name, args, result in signatures:
        function = getattr(lib, name)
        function.argtypes, function.restype = args, result

    # Darwin sys/acl.h: ACL_TYPE_EXTENDED = 0x100. A missing extended ACL
    # is reported as ENOENT; the object itself is already open.
    acl = lib.acl_get_fd_np(fd, 0x100)
    if not acl:
        if ctypes.get_errno() == errno.ENOENT:
            return
        raise ValueError(f"cannot verify macOS ACL: {path}")
    try:
        # Validate all ACEs. EINVAL at NEXT_ENTRY marks the end on Darwin.
        entry = ptr()
        index = 0  # ACL_FIRST_ENTRY
        mutating = sum(1 << bit for bit in (2, 4, 5, 6, 8, 10, 12, 13))
        while True:
            if lib.acl_get_entry(acl, index, ctypes.byref(entry)) != 0:
                if ctypes.get_errno() == errno.EINVAL:
                    break
                raise ValueError(f"cannot enumerate macOS ACL: {path}")
            index = -1  # ACL_NEXT_ENTRY
            tag = ctypes.c_int()
            mask = ctypes.c_uint64()
            if (lib.acl_get_tag_type(entry, ctypes.byref(tag)) != 0 or
                    lib.acl_get_permset_mask_np(entry, ctypes.byref(mask)) != 0):
                raise ValueError(f"cannot inspect macOS ACL entry: {path}")
            if tag.value not in (1, 2) or (tag.value == 1 and mask.value & mutating):
                raise ValueError(f"unsafe macOS ACL: {path}")
    finally:
        lib.acl_free(acl)


def checked_security(path, owners, *, directory, read=False):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    if directory:
        flags |= os.O_DIRECTORY
    fd = os.open(path, flags)
    try:
        info = os.fstat(fd)
        if (info.st_uid not in owners or info.st_mode & 0o022 or
                not (stat.S_ISDIR(info.st_mode) if directory else
                     stat.S_ISREG(info.st_mode) and info.st_nlink == 1)):
            raise ValueError(f"unsafe ownership or permissions: {path}")
        reject_unsafe_acl(path, fd)
        if read:
            with os.fdopen(os.dup(fd), "rb") as stream:
                return stream.read(), stat.S_IMODE(info.st_mode)
    finally:
        os.close(fd)


def checked_directory(path, *, home=None, create=False, created=None):
    """Check every ancestor top-down before looking inside it or creating."""
    if not path.is_absolute() or ".." in path.parts:
        raise ValueError("directory must be absolute and unambiguous")
    if home is not None and (path == home or home in path.parents):
        owners = {os.getuid()}
    else:
        owners = {0, os.getuid()} if home is not None else {0}
    if path == path.parent:
        checked_security(path, owners, directory=True)
        return True
    if not checked_directory(path.parent, home=home, create=create, created=created):
        return False
    if not exact_path(path, directory=True):
        if not create:
            return False
        # Never create or repair a missing ancestor or account home.
        if home is None or home not in path.parents:
            raise ValueError(f"missing trusted directory: {path}")
        path.mkdir(mode=0o700)
        if created is not None:
            created.append(path)
    checked_security(path, owners, directory=True)
    return True


def atomic_write(path, data, mode, *, replace=True, published=None, temporary=None):
    """Publish atomically; record the side effect before fallible cleanup."""
    fd, temp_name = tempfile.mkstemp(prefix=".polter-probe-", dir=path.parent)
    temp = Path(temp_name)
    if temporary is not None:
        temporary.append(temp)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
            os.fchmod(stream.fileno(), mode)
            stream.flush()
            os.fsync(stream.fileno())
            reject_unsafe_acl(temp, stream.fileno())
        if replace:
            os.replace(temp, path)
        else:
            # Atomic no-clobber publication on the same filesystem.
            os.link(temp, path)
        if published is not None:
            published.append(path)
        if replace:
            # Rename consumed the temporary path.
            if temporary is not None:
                temporary.remove(temp)
            temp = None
    finally:
        if temp is not None:
            temp.unlink(missing_ok=True)
            if temporary is not None:
                temporary.remove(temp)


class Installation:
    def __init__(self, home):
        self.home = home
        support = home / "Library/Application Support"
        self.directory = support / "Polter Web Agent Probe"
        self.registration = support / "Google/Chrome/NativeMessagingHosts"
        self.binary = self.directory / BINARY
        self.receipt = self.directory / RECEIPT
        self.manifest = self.registration / (HOST + ".json")
        self.manifest_data = json_bytes({
            "name": HOST, "description": DESCRIPTION, "path": str(self.binary),
            "type": "stdio", "allowed_origins": [f"chrome-extension://{pack.EXTENSION_ID}/"],
        })

    def receipt_data(self, payload):
        return json_bytes({"format": 1, "host": HOST, "sha256": hashlib.sha256(payload).hexdigest()})

    def inspect(self):
        """An install must be complete and byte-for-byte self-consistent."""
        if not checked_directory(self.home, home=self.home):
            raise ValueError("missing account home")
        directory_exists = checked_directory(self.directory, home=self.home)
        registration_exists = checked_directory(self.registration, home=self.home)
        has_manifest = registration_exists and exact_path(self.manifest)
        if not directory_exists and not has_manifest:
            return None
        if not directory_exists or not has_manifest:
            raise ValueError("partial or foreign installation; no changes made")
        if set(p.name for p in self.directory.iterdir()) != {BINARY, RECEIPT}:
            raise ValueError("foreign or ambiguous probe directory")
        snapshot = {}
        for path in (self.binary, self.receipt, self.manifest):
            if not exact_path(path):
                raise ValueError(f"missing owned file: {path}")
            snapshot[path] = checked_security(path, {os.getuid()}, directory=False, read=True)
        payload, mode = snapshot[self.binary]
        if (snapshot[self.manifest][0] != self.manifest_data or
                snapshot[self.receipt][0] != self.receipt_data(payload) or
                not mode & stat.S_IXUSR):
            raise ValueError("foreign or modified probe files; no changes made")
        return payload

    def change(self, payload):
        old = self.inspect()
        if old == payload:
            return
        paths = (self.binary, self.receipt, self.manifest)
        original = {} if old is None else {
            p: checked_security(p, {os.getuid()}, directory=False, read=True) for p in paths
        }
        created = []
        changed = []
        temporary = []
        try:
            if payload is None:
                # Unregister first, then remove only the exact owned files.
                for p in reversed(paths):
                    p.unlink()
                    changed.append(p)
                self.directory.rmdir()
            else:
                checked_directory(self.directory, home=self.home, create=True, created=created)
                checked_directory(self.registration, home=self.home, create=True, created=created)
                for p, data, mode in zip(paths, (payload, self.receipt_data(payload), self.manifest_data),
                                         (0o700, 0o600, 0o600)):
                    atomic_write(p, data, mode, replace=old is not None,
                                 published=changed, temporary=temporary)
        except Exception as failure:
            # These are separate filesystem operations, not a global
            # transaction. Try every restoration/cleanup even if one fails.
            errors = []

            def attempt(path, action):
                try:
                    action()
                except Exception as error:
                    errors.append(f"{path}: {error}")

            for p in reversed(changed):
                if p in original:
                    attempt(p, lambda: atomic_write(p, *original[p], temporary=temporary))
                else:
                    attempt(p, lambda: p.unlink(missing_ok=True))
            for temp in reversed(temporary[:]):
                attempt(temp, lambda: temp.unlink(missing_ok=True))
            for directory in reversed(created):
                attempt(directory, directory.rmdir)
            if errors:
                raise OSError(f"{failure}; rollback incomplete: {'; '.join(errors)}") from failure
            raise


def build_verified():
    """Build only reviewed local source, never accept an arbitrary executable."""
    pack.verify(pack.SOURCE, pack.SOURCE / pack.MANIFEST)
    with tempfile.TemporaryDirectory(prefix="polter-probe-build-") as temp:
        output = Path(temp) / "bin" / BINARY
        subprocess.run(["/usr/sbin/taskpolicy", "-b", "/usr/bin/nice", "-n", "19",
                        "zig", "build", "-Doptimize=ReleaseSafe", "-j4", "--summary", "all",
                        "--prefix", temp], cwd=Path(__file__).resolve().parent, check=True)
        pack.verify(pack.SOURCE, pack.SOURCE / pack.MANIFEST)
        return output.read_bytes()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("install", "update", "status", "uninstall"))
    parser.add_argument("--confirm", action="store_true", help="explicitly approve the displayed per-user changes")
    args = parser.parse_args()
    if sys.platform != "darwin" or os.getuid() == 0:
        parser.error("requires macOS and a regular user (no sudo)")
    home = Path(pwd.getpwuid(os.getuid()).pw_dir)
    target = Installation(home)
    print(f"Google Chrome default user data directory; all its profiles.\n"
          f"Registration: {target.manifest}\nProbe: {target.binary}", flush=True)
    if args.action != "status" and not args.confirm:
        parser.error("review the paths above, then explicitly repeat with --confirm")
    try:
        # Do not shadow a separately installed system host with the same name.
        system = Path("/Library/Google/Chrome/NativeMessagingHosts")
        if checked_directory(system) and exact_path(system / (HOST + ".json")):
            raise ValueError("same-name system-wide Chrome host exists; no changes made")
        if not checked_directory(home, home=home):
            raise ValueError("missing account home")
        # Serialize cooperating installer invocations without leaving a lock file.
        lock = os.open(home, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            if args.action == "status":
                print("Local registration verified" if target.inspect() is not None else "Not installed")
            elif args.action == "uninstall":
                target.change(None)
                print("Local probe uninstalled")
            else:
                target.inspect()  # refuse conflicts before compiling
                target.change(build_verified())
                print("Local probe registered")
        finally:
            os.close(lock)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"probe operation failed: {error}\n")
    print("This is registration status only; Gemini / Polter CLI are not connected.")


if __name__ == "__main__":
    main()
