#!/usr/bin/env python3
"""Verify Mach-O executables and embedded frameworks meet the macOS 15.0 floor."""
from __future__ import annotations

import os
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Callable, Dict, List, Optional, Sequence, Tuple

MAX_MINOS = (15, 0)
REQUIRED_ARCH = "arm64"
WEAK_ONLY_FRAMEWORKS = ("FoundationModels",)

RunFn = Callable[..., "subprocess.CompletedProcess[str]"]

_LOAD_CMD_RE = re.compile(r"^\s*cmd\s+(\S+)\s*$")
_NAME_RE = re.compile(r"^\s*name\s+(.*?)\s+\(offset\s+\d+\)\s*$")
_PATH_RE = re.compile(r"^\s*path\s+(.*?)\s+\(offset\s+\d+\)\s*$")
_MINOS_RE = re.compile(r"^\s*minos\s+(\d+(?:\.\d+)*)\s*$")
_VERSION_RE = re.compile(r"^\s*version\s+(\d+(?:\.\d+)*)\s*$")


def _parse_version(text: str) -> Tuple[int, ...]:
    return tuple(int(part) for part in text.split("."))


def _compare_versions(lhs: Tuple[int, ...], rhs: Tuple[int, ...]) -> int:
    width = max(len(lhs), len(rhs))
    a = lhs + (0,) * (width - len(lhs))
    b = rhs + (0,) * (width - len(rhs))
    return (a > b) - (a < b)


def _is_within(candidate: str, root: str) -> bool:
    try:
        return os.path.commonpath([candidate, root]) == root
    except ValueError:
        return False


def _is_weak_only_framework(install_name: str) -> Optional[str]:
    for fw in WEAK_ONLY_FRAMEWORKS:
        if f"/{fw}.framework/" in install_name or install_name.endswith(f"/{fw}.framework"):
            return fw
    return None


def _parse_otool(output: str) -> Tuple[Optional[str], List[Tuple[str, str]], List[str]]:
    """Return (minos_str, [(cmd, install_name), ...], [rpath, ...])."""
    minos: Optional[str] = None
    fallback_version: Optional[str] = None
    dylibs: List[Tuple[str, str]] = []
    rpaths: List[str] = []
    current_cmd: Optional[str] = None

    for line in output.splitlines():
        m = _LOAD_CMD_RE.match(line)
        if m:
            current_cmd = m.group(1)
            continue
        if current_cmd == "LC_BUILD_VERSION":
            mv = _MINOS_RE.match(line)
            if mv and minos is None:
                minos = mv.group(1)
        elif current_cmd == "LC_VERSION_MIN_MACOSX":
            mv = _VERSION_RE.match(line)
            if mv and fallback_version is None:
                fallback_version = mv.group(1)
        elif current_cmd in ("LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB"):
            mn = _NAME_RE.match(line)
            if mn:
                dylibs.append((current_cmd, mn.group(1)))
                current_cmd = None
        elif current_cmd == "LC_RPATH":
            mp = _PATH_RE.match(line)
            if mp:
                rpaths.append(mp.group(1))
                current_cmd = None

    return (minos if minos is not None else fallback_version), dylibs, rpaths


def _expand_install_path(
    raw: str, executable_dir: str, loader_dir: str
) -> str:
    if raw.startswith("@executable_path"):
        return executable_dir + raw[len("@executable_path"):]
    if raw.startswith("@loader_path"):
        return loader_dir + raw[len("@loader_path"):]
    return raw


def _resolve_rpath(
    install_name: str,
    rpaths: Sequence[str],
    executable_dir: str,
    loader_dir: str,
    app_real: str,
) -> Tuple[Optional[str], Optional[str]]:
    suffix = install_name[len("@rpath/"):]
    escaped_match: Optional[str] = None
    for rp in rpaths:
        expanded_rp = _expand_install_path(rp, executable_dir, loader_dir)
        if expanded_rp.startswith("/"):
            candidate_raw = os.path.normpath(os.path.join(expanded_rp, suffix))
            candidate_real = os.path.realpath(candidate_raw)
            if os.path.isfile(candidate_real):
                if _is_within(candidate_real, app_real):
                    return candidate_real, None
                escaped_match = candidate_real
    if escaped_match is not None:
        return None, f"{install_name} resolves outside the app bundle ({escaped_match})"
    return None, f"{install_name} is not reachable via LC_RPATH inside the app bundle"


def _resolve_direct_relative(
    install_name: str,
    executable_dir: str,
    loader_dir: str,
    app_real: str,
) -> Optional[str]:
    expanded = _expand_install_path(install_name, executable_dir, loader_dir)
    real = os.path.realpath(os.path.normpath(expanded))
    if not os.path.isfile(real):
        return f"{install_name} does not resolve to a file inside the app bundle"
    if not _is_within(real, app_real):
        return f"{install_name} resolves outside the app bundle ({real})"
    return None


def _main_executable_name(app: Path) -> str:
    info_plist = app / "Contents" / "Info.plist"
    if info_plist.is_file():
        try:
            with info_plist.open("rb") as handle:
                data = plistlib.load(handle)
            name = data.get("CFBundleExecutable")
            if isinstance(name, str) and name and "/" not in name and name not in (".", ".."):
                return name
        except Exception:
            pass
    return "Gancho"


def _run_tool(run: RunFn, args: List[str]) -> Tuple[Optional[str], Optional[str]]:
    try:
        proc = run(args, capture_output=True, text=True)
    except OSError as exc:
        return None, f"failed to run {args[0]}: {exc}"
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip()
        return None, f"{' '.join(args)} failed (exit {proc.returncode}): {detail}"
    return proc.stdout, None


def _collect_binaries(app: Path) -> Tuple[List[Path], List[Path], List[str]]:
    errors: List[str] = []
    macos_dir = app / "Contents" / "MacOS"
    if not macos_dir.is_dir():
        return [], [], [f"missing directory: {macos_dir}"]

    executables: List[Path] = []
    for entry in sorted(macos_dir.iterdir()):
        if entry.is_symlink() and not entry.exists():
            errors.append(f"broken symlink in Contents/MacOS: {entry.name}")
            continue
        if entry.is_symlink() or entry.is_file():
            if os.access(entry, os.X_OK):
                executables.append(entry)
    if not executables:
        errors.append(f"no executables found in {macos_dir}")

    frameworks: List[Path] = []
    fw_root = app / "Contents" / "Frameworks"
    if fw_root.is_dir():
        for entry in sorted(fw_root.iterdir()):
            if not entry.name.endswith(".framework") or not entry.is_dir():
                continue
            fw_name = entry.name[:-len(".framework")]
            candidate = entry / fw_name
            if not candidate.is_file():
                errors.append(f"missing framework binary: {candidate}")
                continue
            frameworks.append(candidate)

    return executables, frameworks, errors


def check_app(app_path: Path, run: RunFn = subprocess.run) -> List[str]:
    if not app_path.exists():
        return [f"app bundle not found: {app_path}"]
    if not app_path.is_dir():
        return [f"app bundle is not a directory: {app_path}"]

    app_real = os.path.realpath(str(app_path))
    executables, frameworks, errors = _collect_binaries(app_path)
    if errors and not executables:
        return errors

    executable_dir = os.path.realpath(str(app_path / "Contents" / "MacOS"))
    main_name = _main_executable_name(app_path)
    main_rpaths: List[str] = []
    parsed: Dict[Path, Tuple[Optional[str], List[Tuple[str, str]], List[str]]] = {}

    all_binaries = executables + frameworks
    for binary in all_binaries:
        label = str(binary.relative_to(app_path))
        bin_real = os.path.realpath(str(binary))
        if not _is_within(bin_real, app_real):
            errors.append(f"{label}: resolves outside app bundle ({bin_real})")
            continue

        archs_out, archs_err = _run_tool(run, ["lipo", "-archs", str(binary)])
        if archs_err is not None or archs_out is None:
            errors.append(f"{label}: not a valid Mach-O binary ({archs_err})")
            continue
        archs = archs_out.split()
        if REQUIRED_ARCH not in archs:
            errors.append(f"{label}: missing required {REQUIRED_ARCH} slice (found: {archs_out.strip()})")
            continue

        otool_out, otool_err = _run_tool(run, ["otool", "-arch", REQUIRED_ARCH, "-l", str(binary)])
        if otool_err is not None or otool_out is None:
            errors.append(f"{label}: failed to read load commands ({otool_err})")
            continue

        minos, dylibs, rpaths = _parse_otool(otool_out)
        parsed[binary] = (minos, dylibs, rpaths)
        if binary in executables and binary.name == main_name:
            main_rpaths = rpaths

    fw_set = set(frameworks)
    for binary in all_binaries:
        if binary not in parsed:
            continue
        label = str(binary.relative_to(app_path))
        minos, dylibs, rpaths = parsed[binary]
        loader_dir = os.path.dirname(os.path.realpath(str(binary)))

        if minos is None:
            errors.append(f"{label}: missing LC_BUILD_VERSION minos")
        elif _compare_versions(_parse_version(minos), MAX_MINOS) > 0:
            errors.append(f"{label}: minos {minos} exceeds macOS 15.0 deployment floor")

        search_rpaths = list(rpaths)
        if binary in fw_set:
            for rp in main_rpaths:
                if rp not in search_rpaths:
                    search_rpaths.append(rp)

        for cmd, install_name in dylibs:
            if install_name.startswith("/usr/lib/swift/"):
                continue

            weak_only = _is_weak_only_framework(install_name)
            if weak_only is not None and cmd == "LC_LOAD_DYLIB":
                errors.append(
                    f"{label}: {weak_only}.framework must be weakly linked "
                    f"(LC_LOAD_WEAK_DYLIB), found LC_LOAD_DYLIB ({install_name})"
                )

            if install_name.startswith("@rpath/"):
                _, rpath_err = _resolve_rpath(
                    install_name, search_rpaths, executable_dir, loader_dir, app_real
                )
                if rpath_err is not None:
                    errors.append(f"{label}: {rpath_err}")
            elif install_name.startswith(("@executable_path/", "@loader_path/")):
                rel_err = _resolve_direct_relative(
                    install_name, executable_dir, loader_dir, app_real
                )
                if rel_err is not None:
                    errors.append(f"{label}: {rel_err}")

    return errors


def _make_fake_otool(
    minos: str,
    dylibs: Sequence[Tuple[str, str]],
    rpaths: Sequence[str],
) -> str:
    lines = ["Mach header", "Load command 0", "      cmd LC_BUILD_VERSION", f"    minos {minos}"]
    idx = 1
    for cmd, name in dylibs:
        lines += [f"Load command {idx}", f"          cmd {cmd}", f"         name {name} (offset 24)"]
        idx += 1
    for rp in rpaths:
        lines += [f"Load command {idx}", "          cmd LC_RPATH", f"         path {rp} (offset 12)"]
        idx += 1
    return "\n".join(lines) + "\n"


def _make_mock_runner(
    table: Dict[str, Tuple[str, str]]
) -> RunFn:
    def _run(args: List[str], capture_output: bool = True, text: bool = True) -> subprocess.CompletedProcess[str]:
        if args[0] == "lipo":
            target = args[2]
            if target not in table:
                return subprocess.CompletedProcess(args, 1, "", "not an object file")
            return subprocess.CompletedProcess(args, 0, table[target][0] + "\n", "")
        if args[0] == "otool":
            target = args[4]
            if target not in table:
                return subprocess.CompletedProcess(args, 1, "", "not an object file")
            return subprocess.CompletedProcess(args, 0, table[target][1], "")
        raise AssertionError(f"unexpected command: {args}")

    return _run


def _create_mock_app(root: Path, with_exe: bool = True, with_fw: bool = True) -> Path:
    app = root / "Gancho.app"
    macos = app / "Contents" / "MacOS"
    macos.mkdir(parents=True)
    if with_exe:
        exe = macos / "Gancho"
        exe.write_bytes(b"")
        os.chmod(exe, 0o755)
    info = app / "Contents" / "Info.plist"
    with info.open("wb") as handle:
        plistlib.dump({"CFBundleExecutable": "Gancho"}, handle)
    if with_fw:
        fw_ver = app / "Contents" / "Frameworks" / "Helper.framework" / "Versions" / "A"
        fw_ver.mkdir(parents=True)
        fw_bin = fw_ver / "Helper"
        fw_bin.write_bytes(b"")
        os.symlink("A", app / "Contents" / "Frameworks" / "Helper.framework" / "Versions" / "Current")
        os.symlink("Versions/Current/Helper", app / "Contents" / "Frameworks" / "Helper.framework" / "Helper")
    return app


def _self_test() -> int:
    failures: List[str] = []

    def expect(cond: bool, msg: str) -> None:
        if not cond:
            failures.append(msg)

    with tempfile.TemporaryDirectory() as tmpdir:
        tmp = Path(tmpdir)

        # 1. Missing path / non-directory / empty Contents/MacOS fail closed.
        expect(bool(check_app(tmp / "missing.app")), "missing path must fail")
        plain = tmp / "file.app"
        plain.write_text("x", encoding="utf-8")
        expect(bool(check_app(plain)), "non-directory must fail")
        empty_app = _create_mock_app(tmp / "empty", with_exe=False, with_fw=False)
        expect(bool(check_app(empty_app)), "empty Contents/MacOS must fail")

        # 2. Weak FoundationModels + strong Translation passes.
        good_app = _create_mock_app(tmp / "good")
        good_exe = str(good_app / "Contents/MacOS/Gancho")
        good_fw = str(good_app / "Contents/Frameworks/Helper.framework/Helper")
        table = {
            good_exe: (
                "arm64",
                _make_fake_otool(
                    "15.0",
                    [
                        ("LC_LOAD_WEAK_DYLIB", "/System/Library/Frameworks/FoundationModels.framework/Versions/A/FoundationModels"),
                        ("LC_LOAD_DYLIB", "/System/Library/Frameworks/Translation.framework/Versions/A/Translation"),
                        ("LC_LOAD_DYLIB", "@rpath/Helper.framework/Versions/A/Helper"),
                        ("LC_LOAD_DYLIB", "/usr/lib/swift/libswiftCore.dylib"),
                    ],
                    ["/usr/lib/swift", "@executable_path/../Frameworks"],
                ),
            ),
            good_fw: (
                "x86_64 arm64",
                _make_fake_otool("12.0", [("LC_LOAD_DYLIB", "/usr/lib/swift/libswiftCore.dylib")], []),
            ),
        }
        errs = check_app(good_app, run=_make_mock_runner(table))
        expect(not errs, f"valid app should pass, got: {errs}")

        # 3. Strong FoundationModels fails.
        table[good_exe] = (
            "arm64",
            _make_fake_otool(
                "15.0",
                [("LC_LOAD_DYLIB", "/System/Library/Frameworks/FoundationModels.framework/Versions/A/FoundationModels")],
                ["/usr/lib/swift", "@executable_path/../Frameworks"],
            ),
        )
        errs = check_app(good_app, run=_make_mock_runner(table))
        expect(any("FoundationModels" in e and "LC_LOAD_WEAK_DYLIB" in e for e in errs),
               f"strong FoundationModels must fail, got: {errs}")

        # 4. minos 26.0 fails on executable and embedded framework.
        table[good_exe] = ("arm64", _make_fake_otool("26.0", [], []))
        table[good_fw] = ("arm64", _make_fake_otool("26.0", [], []))
        errs = check_app(good_app, run=_make_mock_runner(table))
        expect(any("Contents/MacOS/Gancho: minos 26.0" in e for e in errs),
               f"exe minos 26.0 must fail, got: {errs}")
        expect(any("Helper.framework/Helper: minos 26.0" in e for e in errs),
               f"fw minos 26.0 must fail, got: {errs}")

        # 5. @rpath present in bundle but unreachable via LC_RPATH fails.
        table[good_exe] = (
            "arm64",
            _make_fake_otool("15.0", [("LC_LOAD_DYLIB", "@rpath/Helper.framework/Versions/A/Helper")], ["/usr/lib/swift"]),
        )
        table[good_fw] = ("arm64", _make_fake_otool("15.0", [], []))
        errs = check_app(good_app, run=_make_mock_runner(table))
        expect(any("@rpath/Helper.framework/Versions/A/Helper" in e for e in errs),
               f"unreachable @rpath must fail, got: {errs}")

        # 6. Missing @rpath/libswiftCompatibilitySpan.dylib fails even with /usr/lib/swift in LC_RPATH.
        table[good_exe] = (
            "arm64",
            _make_fake_otool(
                "15.0",
                [("LC_LOAD_DYLIB", "@rpath/libswiftCompatibilitySpan.dylib")],
                ["/usr/lib/swift", "@executable_path/../Frameworks"],
            ),
        )
        errs = check_app(good_app, run=_make_mock_runner(table))
        expect(any("libswiftCompatibilitySpan.dylib" in e for e in errs),
               f"missing @rpath swift compat dylib must fail, got: {errs}")

        # 7. Embedded framework resolving @rpath via main executable's LC_RPATH passes.
        sub_dir = good_app / "Contents" / "Frameworks" / "Sub.framework" / "Versions" / "A"
        sub_dir.mkdir(parents=True)
        (sub_dir / "Sub").write_bytes(b"")
        sub_fw = str(good_app / "Contents" / "Frameworks" / "Sub.framework" / "Sub")
        os.symlink("Versions/A/Sub", sub_fw)
        table[good_exe] = ("arm64", _make_fake_otool("15.0", [], ["@executable_path/../Frameworks"]))
        table[good_fw] = ("arm64", _make_fake_otool("15.0", [("LC_LOAD_DYLIB", "@rpath/Sub.framework/Versions/A/Sub")], []))
        table[sub_fw] = ("arm64", _make_fake_otool("15.0", [], []))
        errs = check_app(good_app, run=_make_mock_runner(table))
        expect(not errs, f"framework using main exe LC_RPATH should pass, got: {errs}")

        # 8. Non-Mach-O binary fails closed.
        errs = check_app(good_app, run=_make_mock_runner({}))
        expect(any("not a valid Mach-O" in e for e in errs), f"non-Mach-O must fail, got: {errs}")

        # 9. Symlink escaping app bundle fails closed.
        escape_app = _create_mock_app(tmp / "escape", with_fw=False)
        outside = tmp / "outside.dylib"
        outside.write_bytes(b"")
        fw_dir = escape_app / "Contents" / "Frameworks"
        fw_dir.mkdir(parents=True)
        os.symlink(str(outside), str(fw_dir / "Escape.dylib"))
        esc_exe = str(escape_app / "Contents/MacOS/Gancho")
        esc_table = {
            esc_exe: (
                "arm64",
                _make_fake_otool("15.0", [("LC_LOAD_DYLIB", "@rpath/Escape.dylib")], ["@executable_path/../Frameworks"]),
            )
        }
        errs = check_app(escape_app, run=_make_mock_runner(esc_table))
        expect(any("outside the app bundle" in e for e in errs),
               f"bundle-escaping symlink must fail, got: {errs}")

        # 10. Spaces in @rpath / LC_RPATH path handled cleanly.
        space_app = _create_mock_app(tmp / "space", with_fw=False)
        space_dir = space_app / "Contents" / "My Libs"
        space_dir.mkdir(parents=True)
        (space_dir / "Lib One.dylib").write_bytes(b"")
        sp_exe = str(space_app / "Contents/MacOS/Gancho")
        sp_table = {
            sp_exe: (
                "arm64",
                _make_fake_otool("15.0", [("LC_LOAD_DYLIB", "@rpath/Lib One.dylib")], ["@executable_path/../My Libs"]),
            )
        }
        errs = check_app(space_app, run=_make_mock_runner(sp_table))
        expect(not errs, f"spaces in @rpath/LC_RPATH should pass, got: {errs}")

        # 11. Missing LC_BUILD_VERSION minos fails closed.
        no_minos = "Load command 0\n          cmd LC_LOAD_DYLIB\n         name /usr/lib/libSystem.B.dylib (offset 24)\n"
        errs = check_app(space_app, run=_make_mock_runner({sp_exe: ("arm64", no_minos)}))
        expect(any("missing LC_BUILD_VERSION minos" in e for e in errs),
               f"missing minos must fail, got: {errs}")

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}", file=sys.stderr)
        return 1
    print("✓ check-macos-floor-links self-tests passed")
    return 0


def main(argv: Sequence[str]) -> int:
    if len(argv) == 2 and argv[1] == "--self-test":
        return _self_test()
    if len(argv) != 2 or argv[1].startswith("-"):
        print(f"usage: {argv[0]} <Gancho.app | --self-test>", file=sys.stderr)
        return 1

    errors = check_app(Path(argv[1]))
    if errors:
        for error in errors:
            print(f"error: {error}", file=sys.stderr)
        return 1
    print(f"✓ {argv[1]} passes macOS 15.0 deployment-floor linkage checks")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
