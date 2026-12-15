#!/usr/bin/env python3
"""Fail unless the app's bundled gancho-cli carries the signature the key broker accepts.

The requirement mirrors StoreKeyBroker.requirementString; --self-test checks the two
stay in step. --release adds the Developer ID marker the Release broker requires.
"""

import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

CLI_IDENTIFIER = "com.johnny4young.gancho.cli"
DEVELOPER_ID_MARKER = "certificate leaf[field.1.2.840.113635.100.6.1.13]"
RUNTIME_FLAG = 0x10000
BROKER_SOURCE = Path(__file__).resolve().parent.parent / "Packages/GanchoKit/Sources/GanchoKit/StoreKeyBroker.swift"


def cli_path(app):
    return Path(app) / "Contents/MacOS/gancho-cli"


def requirement(team, release):
    developer_id = f" and {DEVELOPER_ID_MARKER}" if release else ""
    return (f'anchor apple generic and identifier "{CLI_IDENTIFIER}"'
            f' and certificate leaf[subject.OU] = "{team}"{developer_id}')


def team_identifier(app):
    details = subprocess.run(["codesign", "-dvv", str(app)], capture_output=True, text=True)
    teams = [line.removeprefix("TeamIdentifier=") for line in details.stderr.splitlines()
             if line.startswith("TeamIdentifier=")]
    return teams[0] if teams and re.fullmatch(r"[A-Z0-9]+", teams[0]) else None


def entitlement_problems(cli, run=subprocess.run):
    result = run(["codesign", "-d", "--entitlements", "-", "--xml", str(cli)], capture_output=True)
    if result.returncode != 0:
        return [f"could not read entitlements: {result.stderr.decode(errors='replace').strip()}"]
    if not result.stdout.strip():
        return []
    try:
        values = plistlib.loads(result.stdout)
    except Exception as error:
        return [f"entitlements are not a property list: {error}"]
    if values.get("com.apple.security.get-task-allow"):
        return ["get-task-allow entitlement is present"]
    return []


def problems(app, release=False, check_anchor=True):
    cli = cli_path(app)
    if not cli.is_file():
        return [f"{cli} is missing"]
    details = subprocess.run(["codesign", "-dvv", str(cli)], capture_output=True, text=True)
    if details.returncode != 0:
        return [f"{cli} is not signed: {details.stderr.strip()}"]
    found = []
    lines = details.stderr.splitlines()
    identifiers = [line.removeprefix("Identifier=") for line in lines if line.startswith("Identifier=")]
    if identifiers != [CLI_IDENTIFIER]:
        found.append(f"identifier is {identifiers}, expected {CLI_IDENTIFIER}")
    flags = [line for line in lines if line.startswith("CodeDirectory ") and "flags=" in line]
    flag_value = int(flags[0].split("flags=")[1].split("(")[0], 16) if flags else 0
    if not flag_value & RUNTIME_FLAG:
        found.append("hardened runtime flag is missing")
    found += entitlement_problems(cli)
    if check_anchor:
        team = team_identifier(app)
        if team is None:
            found.append("the app has no signing team identifier")
        else:
            verify = subprocess.run(
                ["codesign", "--verify", f"-R={requirement(team, release)}", str(cli)],
                capture_output=True, text=True)
            if verify.returncode != 0:
                found.append(f"broker requirement not met: {verify.stderr.strip()}")
    return found


def sign(binary, identifier, runtime=True, entitlements=None):
    command = ["codesign", "--force", "--sign", "-", "--identifier", identifier]
    if runtime:
        command += ["--options", "runtime"]
    if entitlements:
        command += ["--entitlements", str(entitlements)]
    subprocess.run(command + [str(binary)], check=True, capture_output=True)


class Result:
    def __init__(self, returncode, stdout=b"", stderr=b""):
        self.returncode, self.stdout, self.stderr = returncode, stdout, stderr


def self_test():
    # Ad-hoc signatures cannot satisfy `anchor apple generic`, so the signature cases skip
    # that requirement; it is covered by the string checks and by the ad-hoc rejection below.
    source = BROKER_SOURCE.read_text()
    template = ('anchor apple generic and identifier \\"\\(cliIdentifier)\\"'
                ' and certificate leaf[subject.OU] = \\"\\(teamID)\\"\\(developerID)')
    assert template in source and f'" and {DEVELOPER_ID_MARKER}"' in source, \
        "StoreKeyBroker.requirementString drifted from check-cli-signature.py"
    assert requirement("TEAM123", False) == (
        'anchor apple generic and identifier "com.johnny4young.gancho.cli"'
        ' and certificate leaf[subject.OU] = "TEAM123"')
    assert requirement("TEAM123", True).endswith(" and " + DEVELOPER_ID_MARKER)

    assert entitlement_problems("x", lambda *a, **k: Result(1, b"", b"boom")), "codesign failure"
    assert entitlement_problems("x", lambda *a, **k: Result(0, b"not a plist")), "non-plist output"
    assert not entitlement_problems("x", lambda *a, **k: Result(0, b""))

    with tempfile.TemporaryDirectory() as root:
        app = Path(root) / "Gancho.app"
        cli = cli_path(app)
        cli.parent.mkdir(parents=True)
        debug = Path(root) / "debug.plist"
        debug.write_bytes(plistlib.dumps({"com.apple.security.get-task-allow": True}))

        if not problems(app, check_anchor=False):
            raise AssertionError("a missing gancho-cli must fail")
        cases = [
            ("wrong identifier", dict(identifier="gancho-cli"), False),
            ("no hardened runtime", dict(identifier=CLI_IDENTIFIER, runtime=False), False),
            ("get-task-allow", dict(identifier=CLI_IDENTIFIER, entitlements=debug), False),
            ("correct signature", dict(identifier=CLI_IDENTIFIER), True),
        ]
        for name, options, should_pass in cases:
            shutil.copy("/usr/bin/true", cli)
            sign(cli, **options)
            found = problems(app, check_anchor=False)
            if bool(found) == should_pass:
                raise AssertionError(f"{name}: unexpected result {found}")
        if not problems(app):
            raise AssertionError("an ad-hoc signature must fail the anchor requirement")
    print("check-cli-signature self-test passed")


def main(argv):
    if argv == ["--self-test"]:
        self_test()
        return 0
    release = "--release" in argv
    args = [arg for arg in argv if arg != "--release"]
    if len(args) != 1:
        print("usage: check-cli-signature.py [--release] <Gancho.app> | --self-test", file=sys.stderr)
        return 2
    found = problems(args[0], release=release)
    for message in found:
        print(f"error: {message}", file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
