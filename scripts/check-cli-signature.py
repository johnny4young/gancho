#!/usr/bin/env python3
"""Fail unless the app's bundled gancho-cli carries the signature the key broker accepts."""

import plistlib
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

CLI_IDENTIFIER = "com.johnny4young.gancho.cli"
RUNTIME_FLAG = 0x10000


def cli_path(app):
    return Path(app) / "Contents/MacOS/gancho-cli"


def problems(app):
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
    entitlements = subprocess.run(
        ["codesign", "-d", "--entitlements", "-", "--xml", str(cli)], capture_output=True)
    if entitlements.stdout.strip():
        values = plistlib.loads(entitlements.stdout)
        if values.get("com.apple.security.get-task-allow"):
            found.append("get-task-allow entitlement is present")
    return found


def sign(binary, identifier, runtime=True, entitlements=None):
    command = ["codesign", "--force", "--sign", "-", "--identifier", identifier]
    if runtime:
        command += ["--options", "runtime"]
    if entitlements:
        command += ["--entitlements", str(entitlements)]
    subprocess.run(command + [str(binary)], check=True, capture_output=True)


def self_test():
    with tempfile.TemporaryDirectory() as root:
        app = Path(root) / "Gancho.app"
        cli = cli_path(app)
        cli.parent.mkdir(parents=True)
        debug = Path(root) / "debug.plist"
        debug.write_bytes(plistlib.dumps({"com.apple.security.get-task-allow": True}))

        if not problems(app):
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
            found = problems(app)
            if bool(found) == should_pass:
                raise AssertionError(f"{name}: unexpected result {found}")
    print("check-cli-signature self-test passed")


def main(argv):
    if argv == ["--self-test"]:
        self_test()
        return 0
    if len(argv) != 1:
        print("usage: check-cli-signature.py <Gancho.app> | --self-test", file=sys.stderr)
        return 2
    found = problems(argv[0])
    for message in found:
        print(f"error: {message}", file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
