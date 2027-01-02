#!/usr/bin/env python3
"""Check that every binary in a Mac app can load on the OS version the app declares."""

from __future__ import annotations

import os
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path

# Frameworks newer than the floor. A strong link stops the app at launch there.
NEWER_THAN_FLOOR = ("FoundationModels",)
MACH_O_MAGICS = (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf")


def version(text: str) -> tuple[int, ...]:
    parts = tuple(int(part) for part in text.split("."))
    return parts + (0,) * (3 - len(parts))


def mach_o_files(app: Path) -> list[Path]:
    found = []
    for path in sorted((app / "Contents").rglob("*")):
        if path.is_file() and not path.is_symlink():
            with path.open("rb") as file:
                if file.read(4) in MACH_O_MAGICS:
                    found.append(path)
    return found


def load_commands(binary: Path) -> tuple[str, list[str], list[str]]:
    """Return the minimum OS, the strongly linked libraries and the rpaths."""
    output = subprocess.run(
        ["otool", "-arch", "arm64", "-l", str(binary)], check=True, capture_output=True, text=True
    ).stdout
    minimum, strong, rpaths = "", [], []
    for block in output.split("Load command ")[1:]:
        command = re.search(r"cmd (\S+)", block).group(1)
        value = re.search(r"^ +(?:name|path|minos) (.+?)(?: \(offset \d+\))?$", block, re.M)
        if command == "LC_BUILD_VERSION":
            minimum = value.group(1)
        elif command in ("LC_LOAD_DYLIB", "LC_REEXPORT_DYLIB", "LC_LOAD_UPWARD_DYLIB"):
            strong.append(value.group(1))
        elif command == "LC_RPATH":
            rpaths.append(value.group(1))
    return minimum, strong, rpaths


def is_bundled(library: str, binary: Path, rpaths: list[str], app: Path) -> bool:
    names = [library]
    if library.startswith("@rpath/"):
        names = [f"{rpath}/{library[len('@rpath/'):]}" for rpath in rpaths]
    for name in names:
        name = name.replace("@loader_path", str(binary.parent))
        name = name.replace("@executable_path", str(app / "Contents/MacOS"))
        target = Path(os.path.realpath(name))
        if target.is_file() and app in target.parents:
            return True
    return False


def check(app: Path) -> list[str]:
    app = Path(os.path.realpath(app))
    with (app / "Contents/Info.plist").open("rb") as file:
        info = plistlib.load(file)
    floor = info["LSMinimumSystemVersion"]
    main = app / "Contents/MacOS" / info["CFBundleExecutable"]
    binaries = mach_o_files(app)
    if main not in binaries:
        return [f"{main} is not a Mach-O executable"]
    main_rpaths = load_commands(main)[2]

    problems = []
    for binary in binaries:
        name = binary.relative_to(app)
        minimum, strong, rpaths = load_commands(binary)
        if not minimum:
            problems.append(f"{name}: no arm64 slice with a minimum OS version")
        elif version(minimum) > version(floor):
            problems.append(f"{name}: needs macOS {minimum}, the app declares {floor}")
        for library in strong:
            if any(f"/{framework}.framework/" in library for framework in NEWER_THAN_FLOOR):
                problems.append(f"{name}: links {library} strongly; macOS {floor} does not have it")
            elif not library.startswith(("/System/Library/", "/usr/lib/")) and not is_bundled(
                library, binary, rpaths + main_rpaths, app
            ):
                problems.append(f"{name}: {library} is not in the app bundle")
    return problems


def self_test() -> None:
    def build(root: Path, *flags: str, target: str = "15.0") -> Path:
        app = root / "Fixture App.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        (app / "Contents/Frameworks").mkdir()
        with (app / "Contents/Info.plist").open("wb") as file:
            plistlib.dump({"CFBundleExecutable": "Fixture", "LSMinimumSystemVersion": "15.0"}, file)
        clang = ["xcrun", "--sdk", "macosx", "clang", "-target", f"arm64-apple-macos{target}", "-xc", "-"]
        library = app / "Contents/Frameworks/libfixture.dylib"
        subprocess.run(
            [*clang, "-dynamiclib", "-install_name", "@rpath/libfixture.dylib", "-o", str(library)],
            input="int fixture;", check=True, text=True,
        )
        subprocess.run(
            [*clang, *flags, "-o", str(app / "Contents/MacOS/Fixture"), "-Xlinker", str(library),
             "-rpath", "/usr/lib/swift", "-rpath", "@executable_path/../Frameworks"],
            input="int main(void) { return 0; }", check=True, text=True,
        )
        return app

    def expect(app: Path, *needles: str) -> None:
        problems = check(app)
        assert len(problems) == len(needles), problems
        for problem, needle in zip(problems, needles):
            assert needle in problem, problems

    with tempfile.TemporaryDirectory() as scratch:
        root = Path(scratch)
        good = build(root / "good", "-weak_framework", "FoundationModels")
        expect(good)
        expect(build(root / "strong", "-framework", "FoundationModels"), "FoundationModels strongly")
        expect(build(root / "newer", target="26.0"), "needs macOS 26.0", "needs macOS 26.0")
        (good / "Contents/Frameworks/libfixture.dylib").unlink()
        expect(good, "libfixture.dylib is not in the app bundle")
        (good / "Contents/MacOS/Fixture").write_text("#!/bin/sh\n")
        expect(good, "is not a Mach-O executable")
    print("macOS floor link check: self-test passed")


def main(arguments: list[str]) -> int:
    if arguments == ["--self-test"]:
        self_test()
        return 0
    if len(arguments) != 1 or arguments[0].startswith("-"):
        print("usage: check-macos-floor-links.py <Gancho.app> | --self-test", file=sys.stderr)
        return 2
    try:
        problems = check(Path(arguments[0]))
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError) as error:
        problems = [f"could not inspect {arguments[0]}: {error!r}"]
    for problem in problems:
        print(f"error: {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
