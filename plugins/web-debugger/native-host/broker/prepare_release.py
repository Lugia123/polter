#!/usr/bin/env python3
"""Generate macOS release build inputs from one approved publisher policy."""
import argparse
import json
from pathlib import Path
import plistlib
import re


PREFIX = "POLTER_WEB_DEBUGGER_"
IDENTIFIER = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]*(?:\.[A-Za-z0-9][A-Za-z0-9_-]*)+")
ROLE_MACROS = {
    "app": "APP_REQUIREMENT",
    "broker": "BROKER_REQUIREMENT",
    "count": "HOST_REQUIREMENT",
    "debug": "DEBUG_HOST_REQUIREMENT",
    "attach": "ATTACH_HOST_REQUIREMENT",
}


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"Duplicate release policy field: {key}")
        result[key] = value
    return result


def identifier(value, field, limit=127):
    if not isinstance(value, str) or len(value) > limit or not IDENTIFIER.fullmatch(value):
        raise ValueError(f"Invalid {field}")
    return value


def release_inputs(policy, template):
    expected = {
        "version", "developer_id_team", "signing_identifiers", "launch_agent_label",
        "app_mach_service", "host_mach_service",
    }
    if (not isinstance(policy, dict) or policy.keys() != expected
            or type(policy["version"]) is not int or policy["version"] != 1):
        raise ValueError("Expected the complete version 1 macOS release policy")
    team = policy["developer_id_team"]
    if not isinstance(team, str) or not re.fullmatch(r"[A-Z0-9]{10}", team):
        raise ValueError("Expected the approved Developer ID Team ID")
    signers = policy["signing_identifiers"]
    if not isinstance(signers, dict) or signers.keys() != ROLE_MACROS.keys():
        raise ValueError("Expected the five signing identifiers")
    signers = {role: identifier(value, f"signing identifier for {role}", 240)
               for role, value in signers.items()}
    if len(set(signers.values())) != len(ROLE_MACROS):
        raise ValueError("Each signer must have a distinct identifier")
    label = identifier(policy["launch_agent_label"], "LaunchAgent label")
    app = identifier(policy["app_mach_service"], "App Mach service")
    host = identifier(policy["host_mach_service"], "Host Mach service")
    if app == host:
        raise ValueError("The App and Host Mach services must be distinct")

    expected_template = {
        "Label": "@LABEL@",
        "BundleProgram": "Contents/Helpers/polter-web-debugger-broker",
        "ProgramArguments": ["polter-web-debugger-broker"],
        "MachServices": {"@APP_MACH_SERVICE@": True, "@HOST_MACH_SERVICE@": True},
    }
    if template != expected_template:
        raise ValueError("The LaunchAgent template disagrees with the bundle layout")
    plist_name = label + ".plist"
    plist = template | {"Label": label, "MachServices": {app: True, host: True}}

    macros = {
        "AGENT_PLIST_NAME": plist_name,
        "APP_MACH_SERVICE": app,
        "HOST_MACH_SERVICE": host,
    }
    for role, macro in ROLE_MACROS.items():
        # Apple's Developer ID Application branch plus the exact role ID.
        macros[macro] = (
            f'anchor apple generic and identifier "{signers[role]}"'
            ' and certificate 1[field.1.2.840.113635.100.6.2.6] exists'
            ' and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
            f' and certificate leaf[subject.OU] = "{team}"'
        )
    definitions = ["/* Generated from the approved release policy. */", "#pragma once"]
    definitions.extend(f"#define {PREFIX}{key} {json.dumps(value)}"
                       for key, value in macros.items())
    return "\n".join(definitions) + "\n", plist_name, plistlib.dumps(plist)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("policy", type=Path)
    parser.add_argument("template", type=Path)
    parser.add_argument("header", type=Path)
    parser.add_argument("agents", type=Path)
    args = parser.parse_args()
    try:
        policy = json.loads(args.policy.read_text(encoding="utf-8"), object_pairs_hook=unique_object)
        template = plistlib.loads(args.template.read_bytes())
        header, name, plist = release_inputs(policy, template)
        args.agents.mkdir(exist_ok=True)
        # The generated directory is dedicated to this exact policy. Reject a
        # reused output directory with a second, differently named agent.
        if any(item.name != name for item in args.agents.iterdir()):
            raise ValueError("LaunchAgent output contains a different file")
        (args.agents / name).write_bytes(plist)
        args.header.write_text(header, encoding="ascii")
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        parser.exit(1, f"macOS release policy refused: {error}\n")


if __name__ == "__main__":
    main()
