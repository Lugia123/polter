#!/usr/bin/env python3
"""Read-only macOS Chrome Native Messaging registration plan.

The checked-in entry has no publisher trust policy. It only reports missing
release inputs. A future publisher integration must wire a trusted, offline
verifier into this module in code. No CLI option, environment variable,
template, or install receipt can supply a policy or satisfy verification.

Run the CLI with `python3 -B native_host_preflight.py` so Python startup also
runs with bytecode cache writes disabled.
"""
import sys

if __name__ == "__main__":
    sys.dont_write_bytecode = True

import argparse
import base64
import binascii
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import unicodedata

import extension


HOST_NAME = "com.polter.web_debugger"
HOST_BINARY = "polter-web-debugger-native-host"
CHROME_REGISTRATION = Path("Google/Chrome/NativeMessagingHosts")
SYSTEM_REGISTRATION = Path("/Library") / CHROME_REGISTRATION


@dataclass(frozen=True)
class _PublisherPolicy:
    extension_id: str
    extension_key: str
    plugin_subpath: Path
    host_subpath: Path


# Both belong to an independently reviewed publisher build, never to input.
_PUBLISHER_POLICY = None
_VERIFY_SIGNED_RELEASE = None


def _extension_id(key):
    try:
        decoded = base64.b64decode(key, validate=True)
    except (ValueError, binascii.Error, TypeError):
        return None
    if not decoded or base64.b64encode(decoded).decode("ascii") != key:
        return None
    return hashlib.sha256(decoded).hexdigest()[:32].translate(
        str.maketrans("0123456789abcdef", "abcdefghijklmnop")
    )


def _blocked(*missing):
    return {"status": "blocked", "missing": list(missing)}


def _refused(reason):
    return {"status": "refused", "reason": reason}


def _registration_absent(parent):
    # Reuse the extension installer's read-only ancestor/link checks. A
    # differently spelled same-name registration is still a conflict.
    extension.ensure_parent(parent, apply=False)
    if not extension.directory(parent):
        return True
    expected = unicodedata.normalize("NFC", HOST_NAME + ".json").casefold()
    return not any(
        unicodedata.normalize("NFC", item.name).casefold() == expected
        for item in parent.iterdir()
    )


def _plan(app, policy, verify_signed_release, home, system_registration):
    """Internal test/integration boundary for publisher-owned dependencies.

    The verifier must validate the actual App and nested host offline against
    pinned release requirements and return the extension inventory independently
    bound by the verified release. It returns None on failed verification.
    A supplied App, its self-described signatures and its files alone are
    insufficient to construct the inventory used as the reference.
    """
    missing = []
    if policy is None:
        missing.extend(("authoritative_extension_origin", "approved_release_policy"))
    if verify_signed_release is None:
        missing.append("offline_release_signature_verifier")
    if missing:
        return _blocked(*missing)

    if (not re.fullmatch(r"[a-p]{32}", policy.extension_id)
            or _extension_id(policy.extension_key) != policy.extension_id):
        return _blocked("authoritative_extension_origin")
    if app is None:
        return _blocked("signed_release_app")
    if home is None:
        return _blocked("supported_macos_user_account")
    if not app.is_absolute() or ".." in app.parts or app.suffix != ".app":
        return _refused("invalid_app_path")
    if any(path.is_absolute() or ".." in path.parts
           for path in (policy.plugin_subpath, policy.host_subpath)):
        return _blocked("approved_release_layout")

    plugin = app / policy.plugin_subpath
    host = app / policy.host_subpath
    if host.name != HOST_BINARY or plugin.name != extension.PLUGIN:
        return _blocked("approved_release_layout")

    try:
        extension.ensure_parent(plugin, apply=False)
        extension.ensure_parent(host.parent, apply=False)
        host_info = extension.entry(host)
        if host_info is None:
            return _blocked("signed_native_host")
        if (not stat.S_ISREG(host_info.st_mode) or host_info.st_nlink != 1
                or not host_info.st_mode & 0o111):
            return _refused("invalid_native_host")
        expected = verify_signed_release(app, host, plugin)
        if expected is None:
            return _blocked("verified_publisher_signature")

        actual = extension.bundle(plugin)
        manifest_bytes = (plugin / extension.DIRECTORY / "manifest.json").read_bytes()
        manifest = json.loads(manifest_bytes)
        if (actual != expected or actual["version"] != "0.2.0"
                or hashlib.sha256(manifest_bytes).hexdigest() != actual["files"]["manifest.json"]
                or not isinstance(manifest, dict)
                or manifest.get("version") != actual["version"]
                or manifest.get("permissions") != ["activeTab", "scripting"]
                or manifest.get("optional_permissions") != ["nativeMessaging"]
                or any(field in manifest for field in (
                    "host_permissions", "optional_host_permissions", "content_scripts", "externally_connectable"
                ))):
            return _refused("extension_inventory_or_contract_mismatch")
        if manifest.get("key") != policy.extension_key:
            return _refused("extension_origin_mismatch")

        user_registration = home / "Library/Application Support" / CHROME_REGISTRATION
        if not _registration_absent(system_registration):
            return _refused("system_registration_conflict")
        if not _registration_absent(user_registration):
            return _refused("user_registration_conflict")
    except (extension.Refusal, OSError, ValueError):
        return _refused("unsafe_or_unreadable_release_or_registration")

    return {
        "status": "plan",
        "registration_path": str(user_registration / (HOST_NAME + ".json")),
        "manifest": {
            "name": HOST_NAME,
            "description": "Polter Web Debugger count host",
            "path": str(host),
            "type": "stdio",
            "allowed_origins": [f"chrome-extension://{policy.extension_id}/"],
        },
    }


def preflight(app=None):
    home = None
    if _PUBLISHER_POLICY is not None and _VERIFY_SIGNED_RELEASE is not None:
        if sys.platform == "darwin" and os.getuid() != 0:
            import pwd

            try:
                home = Path(pwd.getpwuid(os.getuid()).pw_dir)
            except KeyError:
                pass
    return _plan(app, _PUBLISHER_POLICY, _VERIFY_SIGNED_RELEASE, home, SYSTEM_REGISTRATION)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, help="candidate App bundle, not a trust source")
    result = preflight(parser.parse_args().app)
    print(json.dumps(result, indent=2))
    return 0 if result["status"] == "plan" else 1


if __name__ == "__main__":
    raise SystemExit(main())
