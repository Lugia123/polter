#!/usr/bin/env python3
"""Read-only preflight for a temporary macOS Web Debugger development bundle."""

import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
from xml.parsers.expat import ExpatError

# Import the publisher's schema and layout checks without creating bytecode files.
sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[2] /
                       "plugins/web-debugger/native-host/broker"))
import prepare_release as release

HELPERS = {
    "broker": "polter-web-debugger-broker",
    "count": "polter-web-debugger-native-host",
    "debug": "polter-web-debugger-debug-native-host",
    "attach": "polter-web-debugger-attach-native-host",
}
SERVICES = ("launch_agent_label", "app_mach_service", "host_mach_service")
POLICY_FIELDS = {"version", "signing_identifiers", *SERVICES}
FINGERPRINT = re.compile(r"[0-9a-fA-F]{40}")
MACHO = {
    bytes.fromhex(magic) for magic in (
        "feedface", "cefaedfe", "feedfacf", "cffaedfe",
        "cafebabe", "bebafeca", "cafebabf", "bfbafeca",
    )
}


def read_policy(path):
    return json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=release.unique_object)


def identity_status(fingerprint):
    if sys.platform != "darwin":
        return "requires macOS"
    try:
        result = subprocess.run(
            ["/usr/bin/sandbox-exec", "-p", "(version 1) (allow default) (deny network*)",
             "/usr/bin/security", "find-identity", "-v", "-p", "codesigning"],
            capture_output=True, text=True, errors="replace", timeout=15, check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return "unable to query the local keychain"
    if result.returncode:
        return "local keychain query failed"
    candidates = re.findall(
        r'^\s*\d+\)\s+([0-9A-Fa-f]{40})\s+"Apple Development:[^"\r\n]+"\s*$',
        result.stdout, re.MULTILINE,
    )
    if not candidates:
        return "no valid Apple Development identity visible in the current keychain search list"
    if fingerprint and fingerprint.upper() not in {value.upper() for value in candidates}:
        return "pinned Apple Development identity is unavailable"
    return None


def development_layout(policy, template):
    # Reuse the exact role/identifier and plist template validation. Discard
    # the production requirements returned by this schema check.
    layout = {key: policy[key] for key in POLICY_FIELDS}
    layout["developer_id_team"] = policy["development_team"]
    _, plist_name, plist = release.release_inputs(layout, template)
    names = [policy[key].lower() for key in SERVICES]
    if len(set(names)) != len(names):
        raise ValueError("duplicate service identifiers")
    fingerprint = policy["identity_sha1"].upper()
    values = {
        "AGENT_PLIST_NAME": plist_name,
        "APP_MACH_SERVICE": policy["app_mach_service"],
        "HOST_MACH_SERVICE": policy["host_mach_service"],
    }
    for role, macro in release.ROLE_MACROS.items():
        role_id = policy["signing_identifiers"][role]
        team = policy["development_team"]
        values[macro] = (
            f'anchor apple generic and identifier "{role_id}"'
            ' and certificate 1[field.1.2.840.113635.100.6.2.1] exists'
            f' and certificate leaf[subject.OU] = "{team}"'
            f' and certificate leaf = H"{fingerprint}"'
        )
    return plist_name, plistlib.loads(plist), values


def header_matches(path, expected):
    macros = {}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line == "#pragma once" or (
                line.startswith("/*") and line.endswith("*/") and line.count("*/") == 1):
            continue
        match = re.fullmatch(r'#define[ \t]+(\w+)[ \t]+(".*")', line)
        if not match or match[1] in macros:
            return False
        macros[match[1]] = json.loads(match[2])
    return macros == {release.PREFIX + name: value for name, value in expected.items()}


def temporary_app(path):
    path = path.resolve()
    roots = {Path("/tmp").resolve()}
    if tmpdir := os.environ.get("TMPDIR"):
        candidate = Path(tmpdir).resolve()
        if candidate.parts[:4] == ("/", "private", "var", "folders") and candidate.name == "T":
            roots.add(candidate)
    return path if path.suffix == ".app" and any(path.is_relative_to(root) for root in roots) else None


def bundle_file(bundle, *parts):
    candidate = bundle.joinpath(*parts)
    if candidate.resolve() != candidate or not candidate.is_file():
        raise ValueError("missing or linked bundle file")
    return candidate


def check_bundle(app, policy, layout, missing):
    bundle = temporary_app(app)
    if bundle is None:
        missing.append("staged app must be inside the macOS temporary directory")
        return
    paths = {role: ("Contents", "Helpers", name) for role, name in HELPERS.items()}
    try:
        info = plistlib.loads(bundle_file(bundle, "Contents", "Info.plist").read_bytes())
        executable = info["CFBundleExecutable"]
        if not isinstance(executable, str) or not re.fullmatch(r"[A-Za-z0-9_.-]+", executable) or executable in {".", ".."}:
            raise ValueError("invalid executable")
        if policy and info["CFBundleIdentifier"] != policy["signing_identifiers"]["app"]:
            missing.append("app bundle identifier does not match the development role")
        paths["app"] = ("Contents", "MacOS", executable)
    except (OSError, ValueError, TypeError, KeyError, plistlib.InvalidFileException, ExpatError):
        missing.append("app role requires valid bundle metadata")
    for role, parts in paths.items():
        try:
            file = bundle_file(bundle, *parts)
            with file.open("rb") as binary:
                if not os.access(file, os.X_OK) or binary.read(4) not in MACHO:
                    raise ValueError("not an executable Mach-O")
        except (OSError, ValueError):
            missing.append(f"{role} role requires a staged Mach-O executable")
    if layout:
        name, expected, _ = layout
        agents = bundle / "Contents/Library/LaunchAgents"
        try:
            plist = plistlib.loads(bundle_file(bundle, "Contents", "Library", "LaunchAgents", name).read_bytes())
            if plist != expected or {entry.name for entry in agents.iterdir()} != {name}:
                raise ValueError("unexpected agent layout")
        except (OSError, ValueError, plistlib.InvalidFileException, ExpatError):
            missing.append("bundled LaunchAgent must match the isolated label, Mach services and broker path")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--policy", type=Path, help="version 1 development JSON policy")
    parser.add_argument("--production-policy", type=Path, help="approved release JSON used only for collision checks")
    parser.add_argument("--header", type=Path, help="temporary development policy C header shared by all targets")
    parser.add_argument("--app", type=Path, help="staged .app inside the macOS temporary directory")
    args = parser.parse_args()
    missing = []
    template = plistlib.loads(Path(release.__file__).with_name("LaunchAgent.plist.in").read_bytes())
    policy = layout = fingerprint = None
    if args.policy:
        try:
            candidate = read_policy(args.policy)
            if not isinstance(candidate, dict):
                raise ValueError("expected object")
            roles = candidate.get("signing_identifiers")
            for role in release.ROLE_MACROS:
                if not isinstance(roles, dict) or role not in roles:
                    missing.append(f"development signing identifier missing for {role}")
            if candidate.keys() != POLICY_FIELDS | {"development_team", "identity_sha1"}:
                raise ValueError("unexpected policy fields")
            fingerprint = candidate["identity_sha1"]
            if not isinstance(fingerprint, str) or not FINGERPRINT.fullmatch(fingerprint):
                fingerprint = None
                raise ValueError("invalid identity fingerprint")
            layout = development_layout(candidate, template)
            policy = candidate
        except (OSError, TypeError, ValueError, KeyError):
            missing.append("development policy requires valid v1 fields, five distinct role identifiers, team, identity pin and distinct services")
    else:
        missing.append("development policy (--policy)")
    if args.production_policy:
        try:
            production = read_policy(args.production_policy)
            release.release_inputs(production, template)
            if policy:
                production_names = {production[key].lower() for key in SERVICES}
                production_roles = {name.lower() for name in production["signing_identifiers"].values()}
                if production_names.intersection(policy[key].lower() for key in SERVICES):
                    missing.append("development agent or Mach service collides with production")
                for role, name in policy["signing_identifiers"].items():
                    if name.lower() in production_roles:
                        missing.append(f"development {role} signing identifier collides with production")
        except (OSError, TypeError, ValueError, KeyError):
            missing.append("approved production policy is unreadable or invalid")
    else:
        missing.append("approved production policy for collision checks (--production-policy)")
    if problem := identity_status(fingerprint):
        missing.append(problem)
    if not args.header:
        missing.append("shared development requirements header (--header)")
    elif layout:
        try:
            if not header_matches(args.header, layout[2]):
                raise ValueError("unexpected requirements")
        except (OSError, ValueError):
            missing.append("shared header does not match the isolated services and five pinned development role requirements")
    if args.app:
        check_bundle(args.app, policy, layout, missing)
    else:
        missing.append("temporary staged app (--app)")
    if missing:
        for issue in missing:
            print(f"BLOCKED: {issue}")
        return 1
    print("OK: local identity listed and isolated development inputs match.")
    print("Pending: key use/access, certificate team match, and verification of the eventual signed artifacts.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
