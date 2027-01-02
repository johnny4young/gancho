#!/usr/bin/env python3
"""Check the minimum OS and the library links of every binary in a Mac app."""

from __future__ import annotations

import os
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import NamedTuple

# Frameworks newer than the floor. A strong link stops the app at launch there.
NEWER_THAN_FLOOR = ("FoundationModels",)
SYSTEM_PATHS = ("/System/Library/", "/usr/lib/")
MACH_O_MAGICS = (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf")


class Links(NamedTuple):
    minimum: str
    strong: list[str]
    rpaths: list[str]
    is_executable: bool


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


def read_links(binary: Path) -> Links:
    output = subprocess.run(
        ["otool", "-arch", "arm64", "-l", str(binary)], check=True, capture_output=True, text=True
    ).stdout
    minimum, strong, rpaths, is_executable = "", [], [], False
    for block in output.split("Load command ")[1:]:
        command = re.search(r"cmd (\S+)", block).group(1)
        value = re.search(r"^ +(?:name|path|minos) (.+?)(?: \(offset \d+\))?$", block, re.M)
        if command == "LC_BUILD_VERSION":
            minimum = value.group(1)
        elif command in ("LC_LOAD_DYLIB", "LC_REEXPORT_DYLIB", "LC_LOAD_UPWARD_DYLIB"):
            strong.append(value.group(1))
        elif command == "LC_RPATH":
            rpaths.append(value.group(1))
        elif command == "LC_MAIN":
            is_executable = True
    return Links(minimum, strong, rpaths, is_executable)


def missing_libraries(executable: Path, binaries: dict[Path, Links]) -> list[tuple[Path, str]]:
    """Follow the links like dyld: a library also searches the rpaths of whatever loaded it."""
    missing, seen, queue = [], {executable}, [(executable, [])]
    while queue:
        binary, inherited = queue.pop(0)

        def expand(path: str) -> str:
            path = path.replace("@loader_path", str(binary.parent))
            return path.replace("@executable_path", str(executable.parent))

        rpaths = inherited + [expand(rpath) for rpath in binaries[binary].rpaths]
        for library in binaries[binary].strong:
            if library.startswith(SYSTEM_PATHS):
                continue
            names = [expand(library)]
            if library.startswith("@rpath/"):
                names = [library.replace("@rpath", rpath, 1) for rpath in rpaths]
            targets = [Path(os.path.realpath(name)) for name in names]
            target = next((target for target in targets if target in binaries), None)
            if target is None:
                missing.append((binary, library))
            elif target not in seen:
                seen.add(target)
                queue.append((target, rpaths))
    return missing


def check(app: Path) -> list[str]:
    app = Path(os.path.realpath(app))
    with (app / "Contents/Info.plist").open("rb") as file:
        info = plistlib.load(file)
    floor = info["LSMinimumSystemVersion"]
    main = app / "Contents/MacOS" / info["CFBundleExecutable"]
    binaries = {binary: read_links(binary) for binary in mach_o_files(app)}
    if main not in binaries:
        return [f"{main} is not a Mach-O executable"]

    problems = []
    for binary, links in binaries.items():
        name = binary.relative_to(app)
        if not links.minimum:
            problems.append(f"{name}: no arm64 slice with a minimum OS version")
        elif version(links.minimum) > version(floor):
            problems.append(f"{name}: needs macOS {links.minimum}, the app declares {floor}")
        for library in links.strong:
            if any(f"/{framework}.framework/" in library for framework in NEWER_THAN_FLOOR):
                problems.append(f"{name}: links {library} strongly; macOS {floor} does not have it")
        if links.is_executable:
            for loader, library in missing_libraries(binary, binaries):
                problems.append(f"{name}: cannot find {library}, loaded by {loader.name}")
    return problems


def self_test() -> None:
    def clang(output: Path, source: str, *flags: str, target: str = "15.0") -> None:
        output.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            ["xcrun", "--sdk", "macosx", "clang", "-target", f"arm64-apple-macos{target}",
             "-xc", "-", "-o", str(output), *flags],
            input=source, check=True, text=True,
        )

    def build(root: Path, *flags: str, target: str = "15.0") -> Path:
        contents = root / "Fixture App.app/Contents"
        inner = contents / "Frameworks/libinner.dylib"
        outer = contents / "Frameworks/libouter.dylib"
        clang(inner, "int inner;", "-dynamiclib", "-install_name", "@rpath/libinner.dylib")
        clang(outer, "int outer;", "-dynamiclib", "-install_name", "@rpath/libouter.dylib",
              "-Xlinker", str(inner))
        clang(contents / "MacOS/Fixture", "int main(void) { return 0; }", "-Xlinker", str(outer),
              "-rpath", "@executable_path/../Frameworks", *flags, target=target)
        with (contents / "Info.plist").open("wb") as file:
            plistlib.dump({"CFBundleExecutable": "Fixture", "LSMinimumSystemVersion": "15.0"}, file)
        return contents.parent

    def expect(app: Path, *needles: str) -> None:
        problems = check(app)
        assert len(problems) == len(needles), problems
        for problem, needle in zip(problems, needles):
            assert needle in problem, problems

    with tempfile.TemporaryDirectory() as scratch:
        root = Path(scratch)
        expect(build(root / "strong", "-framework", "FoundationModels"), "FoundationModels strongly")
        expect(build(root / "newer", target="26.0"), "needs macOS 26.0")
        # The main app loads the library through its own rpath, which is no help to a tool
        # without one, or to a nested tool whose @executable_path is another folder.
        app = build(root / "app", "-weak_framework", "FoundationModels")
        expect(app)
        library = str(app / "Contents/Frameworks/libinner.dylib")
        tool, nested = app / "Contents/MacOS/tool", app / "Contents/Helpers/Nested/tool"
        clang(tool, "int main(void) { return 0; }", "-Xlinker", library)
        expect(app, "MacOS/tool: cannot find @rpath/libinner.dylib")
        tool.unlink()
        clang(nested, "int main(void) { return 0; }", "-Xlinker", library,
              "-rpath", "@executable_path/../Frameworks")
        expect(app, "Nested/tool: cannot find @rpath/libinner.dylib")
        nested.unlink()
        Path(library).unlink()
        expect(app, "cannot find @rpath/libinner.dylib, loaded by libouter.dylib")
        (app / "Contents/MacOS/Fixture").write_text("#!/bin/sh\n")
        expect(app, "is not a Mach-O executable")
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
