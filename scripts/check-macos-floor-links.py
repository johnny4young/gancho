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
from typing import Callable, Dict, List, Optional, Sequence, Set, Tuple

MAX_MINOS = (15, 0)
REQUIRED_ARCH = "arm64"
WEAK_ONLY_FRAMEWORKS = ("FoundationModels",)
DYLIB_LOAD_CMDS = (
    "LC_LOAD_DYLIB",
    "LC_LOAD_WEAK_DYLIB",
    "LC_REEXPORT_DYLIB",
    "LC_LOAD_UPWARD_DYLIB",
    "LC_LAZY_LOAD_DYLIB",
)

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


def _has_control_chars(value: str) -> bool:
    return any(ord(ch) < 32 or ord(ch) == 127 for ch in value)


def _is_weak_only_framework(install_name: str) -> Optional[str]:
    for fw in WEAK_ONLY_FRAMEWORKS:
        if f"/{fw}.framework/" in install_name or install_name.endswith(f"/{fw}.framework"):
            return fw
    return None


def _is_exempt_system_swift(install_name: str) -> bool:
    if not install_name.startswith("/usr/lib/swift/"):
        return False
    if ".." in install_name.split("/"):
        return False
    normalized = os.path.normpath(install_name)
    return normalized.startswith("/usr/lib/swift/")


def _parse_otool(output: str) -> Tuple[Optional[str], List[Tuple[str, str]], List[str], List[str]]:
    """Return (minos_str, [(cmd, install_name), ...], [rpath, ...], [parse_error, ...])."""
    minos: Optional[str] = None
    fallback_version: Optional[str] = None
    dylibs: List[Tuple[str, str]] = []
    rpaths: List[str] = []
    parse_errors: List[str] = []
    current_cmd: Optional[str] = None

    for raw_line in output.split("\n"):
        line = raw_line.rstrip("\r") if raw_line.endswith("\r") else raw_line
        m = _LOAD_CMD_RE.match(line)
        if m:
            if current_cmd in DYLIB_LOAD_CMDS:
                parse_errors.append(f"{current_cmd} missing valid name line")
            elif current_cmd == "LC_RPATH":
                parse_errors.append("LC_RPATH missing valid path line")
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
        elif current_cmd in DYLIB_LOAD_CMDS:
            mn = _NAME_RE.match(line)
            if mn:
                name = mn.group(1)
                if _has_control_chars(name):
                    parse_errors.append(f"{current_cmd} contains control characters: {name!r}")
                else:
                    dylibs.append((current_cmd, name))
                current_cmd = None
            elif line.lstrip().startswith("name "):
                parse_errors.append(f"{current_cmd} has malformed or multiline name line: {line.strip()!r}")
                current_cmd = None
        elif current_cmd == "LC_RPATH":
            mp = _PATH_RE.match(line)
            if mp:
                rp = mp.group(1)
                if _has_control_chars(rp):
                    parse_errors.append(f"LC_RPATH contains control characters: {rp!r}")
                else:
                    rpaths.append(rp)
                current_cmd = None
            elif line.lstrip().startswith("path "):
                parse_errors.append(f"LC_RPATH has malformed or multiline path line: {line.strip()!r}")
                current_cmd = None

    if current_cmd in DYLIB_LOAD_CMDS:
        parse_errors.append(f"{current_cmd} missing valid name line")
    elif current_cmd == "LC_RPATH":
        parse_errors.append("LC_RPATH missing valid path line")

    return (minos if minos is not None else fallback_version), dylibs, rpaths, parse_errors


def _expand_install_path(
    raw: str, executable_dir: str, loader_dir: str
) -> str:
    if raw == "@executable_path" or raw.startswith("@executable_path/"):
        return executable_dir + raw[len("@executable_path"):]
    if raw == "@loader_path" or raw.startswith("@loader_path/"):
        return loader_dir + raw[len("@loader_path"):]
    return raw


def _resolve_rpath(
    install_name: str,
    rpath_entries: Sequence[Tuple[str, str]],
    executable_dir: str,
    app_real: str,
) -> Tuple[Optional[str], Optional[str]]:
    suffix = install_name[len("@rpath/"):]
    if not suffix or suffix.startswith("/"):
        return None, f"{install_name} has an invalid @rpath suffix"
    for rp, base_loader_dir in rpath_entries:
        expanded_rp = _expand_install_path(rp, executable_dir, base_loader_dir)
        if expanded_rp.startswith("/"):
            candidate_raw = os.path.normpath(os.path.join(expanded_rp, suffix))
            candidate_real = os.path.realpath(candidate_raw)
            if os.path.isfile(candidate_real):
                if _is_within(candidate_real, app_real):
                    return candidate_real, None
                return None, f"{install_name} resolves outside the app bundle ({candidate_real})"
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
        proc = run(args, capture_output=True, text=True, errors="replace")
    except (OSError, UnicodeDecodeError) as exc:
        return None, f"failed to run {args[0]}: {exc}"
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip()
        return None, f"{' '.join(args)} failed (exit {proc.returncode}): {detail}"
    return proc.stdout, None


def _is_nested_code_file(path: Path, fw_root: Path) -> bool:
    rel = path.relative_to(fw_root)
    parts = rel.parts
    if "Resources" in parts or "_CodeSignature" in parts:
        return False
    if path.name.endswith(".dylib"):
        return True
    if len(parts) >= 4 and parts[-3] == "Contents" and parts[-2] == "MacOS":
        if parts[-4].endswith((".app", ".xpc")):
            return True
    if len(parts) >= 2 and parts[-2].endswith(".framework"):
        if path.name == parts[-2][:-len(".framework")]:
            return True
    if len(parts) >= 4 and parts[-4].endswith(".framework") and parts[-3] == "Versions":
        if (path.is_symlink() and not path.exists()) or (path.is_file() and os.access(path, os.X_OK)):
            return True
    return False


def _is_standalone_bundle_executable(path: Path, fw_root: Path) -> bool:
    rel = path.relative_to(fw_root)
    parts = rel.parts
    return (
        len(parts) >= 4
        and parts[-3] == "Contents"
        and parts[-2] == "MacOS"
        and parts[-4].endswith((".app", ".xpc"))
    )


def _collect_binaries(app: Path) -> Tuple[List[Path], List[Path], Set[Path], List[str]]:
    errors: List[str] = []
    macos_dir = app / "Contents" / "MacOS"
    if not macos_dir.is_dir():
        return [], [], set(), [f"missing directory: {macos_dir}"]

    executables: List[Path] = []
    for entry in sorted(macos_dir.iterdir()):
        if entry.is_symlink() and not entry.exists():
            errors.append(f"broken symlink in Contents/MacOS: {entry.name}")
            continue
        if entry.is_symlink() and entry.is_dir():
            errors.append(f"unexpected directory symlink in Contents/MacOS: {entry.name}")
            continue
        if entry.is_file() and os.access(entry, os.X_OK):
            executables.append(entry)
    if not executables:
        errors.append(f"no executables found in {macos_dir}")

    frameworks: List[Path] = []
    inherit_main_rpaths: Set[Path] = set()
    seen_real: Set[str] = set()
    fw_root = app / "Contents" / "Frameworks"
    if fw_root.is_dir():
        app_real = os.path.realpath(str(app))
        for entry in sorted(fw_root.iterdir()):
            if not entry.name.endswith(".framework") or not entry.is_dir():
                continue
            fw_name = entry.name[:-len(".framework")]
            candidate = entry / fw_name
            if not candidate.is_file():
                errors.append(f"missing framework binary: {candidate}")

        for dirpath, dirnames, filenames in os.walk(str(fw_root), followlinks=False):
            dirnames.sort()
            filenames.sort()
            # Prune non-code bundle directories quickly.
            dirnames[:] = [d for d in dirnames if d not in ("Resources", "_CodeSignature", "Headers", "Modules")]
            base = Path(dirpath)
            for name in filenames:
                path = base / name
                if not _is_nested_code_file(path, fw_root):
                    continue
                if path.is_symlink() and not path.exists():
                    errors.append(f"broken symlink: {path.relative_to(app)}")
                    continue
                if not path.is_file():
                    continue
                real = os.path.realpath(str(path))
                if not _is_within(real, app_real):
                    errors.append(f"{path.relative_to(app)}: resolves outside app bundle ({real})")
                    continue
                if real in seen_real:
                    continue
                seen_real.add(real)
                canonical = app / os.path.relpath(real, app_real)
                frameworks.append(canonical)
                if not _is_standalone_bundle_executable(canonical, fw_root):
                    inherit_main_rpaths.add(canonical)

    return executables, frameworks, inherit_main_rpaths, errors


def check_app(app_path: Path, run: RunFn = subprocess.run) -> List[str]:
    if not app_path.exists():
        return [f"app bundle not found: {app_path}"]
    if not app_path.is_dir():
        return [f"app bundle is not a directory: {app_path}"]

    app_real = os.path.realpath(str(app_path))
    executables, frameworks, inherit_main_rpaths, errors = _collect_binaries(app_path)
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

        minos, dylibs, rpaths, parse_errors = _parse_otool(otool_out)
        for pe in parse_errors:
            errors.append(f"{label}: {pe}")
        parsed[binary] = (minos, dylibs, rpaths)
        if binary in executables and binary.name == main_name:
            main_rpaths = rpaths

    for binary in all_binaries:
        if binary not in parsed:
            continue
        label = str(binary.relative_to(app_path))
        minos, dylibs, rpaths = parsed[binary]
        loader_dir = os.path.dirname(os.path.realpath(str(binary)))
        bin_exec_dir = (
            loader_dir
            if binary not in executables
            and _is_standalone_bundle_executable(binary, app_path / "Contents" / "Frameworks")
            else executable_dir
        )

        if minos is None:
            errors.append(f"{label}: missing LC_BUILD_VERSION minos")
        elif _compare_versions(_parse_version(minos), MAX_MINOS) > 0:
            errors.append(f"{label}: minos {minos} exceeds macOS 15.0 deployment floor")

        search_rpaths: List[Tuple[str, str]] = [(rp, loader_dir) for rp in rpaths]
        if binary in inherit_main_rpaths:
            for rp in main_rpaths:
                entry = (rp, executable_dir)
                if entry not in search_rpaths:
                    search_rpaths.append(entry)

        for cmd, install_name in dylibs:
            if _is_exempt_system_swift(install_name):
                continue

            weak_only = _is_weak_only_framework(install_name)
            if weak_only is not None and cmd != "LC_LOAD_WEAK_DYLIB":
                errors.append(
                    f"{label}: {weak_only}.framework must be weakly linked "
                    f"(LC_LOAD_WEAK_DYLIB), found {cmd} ({install_name})"
                )

            if install_name.startswith("@rpath/"):
                _, rpath_err = _resolve_rpath(
                    install_name, search_rpaths, bin_exec_dir, app_real
                )
                if rpath_err is not None:
                    errors.append(f"{label}: {rpath_err}")
            elif install_name.startswith(("@executable_path/", "@loader_path/")):
                rel_err = _resolve_direct_relative(
                    install_name, bin_exec_dir, loader_dir, app_real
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
    def _run(
        args: List[str],
        capture_output: bool = True,
        text: bool = True,
        errors: str = "replace",
    ) -> subprocess.CompletedProcess[str]:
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
        good_fw = str(good_app / "Contents/Frameworks/Helper.framework/Versions/A/Helper")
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

        # 3. All non-weak dylib load commands reject FoundationModels and resolve @rpath.
        for bad_cmd in ("LC_LOAD_DYLIB", "LC_REEXPORT_DYLIB", "LC_LOAD_UPWARD_DYLIB", "LC_LAZY_LOAD_DYLIB"):
            table[good_exe] = (
                "arm64",
                _make_fake_otool(
                    "15.0",
                    [
                        (bad_cmd, "/System/Library/Frameworks/FoundationModels.framework/Versions/A/FoundationModels"),
                        (bad_cmd, "@rpath/Missing.dylib"),
                    ],
                    ["/usr/lib/swift", "@executable_path/../Frameworks"],
                ),
            )
            errs = check_app(good_app, run=_make_mock_runner(table))
            expect(any("FoundationModels" in e and bad_cmd in e for e in errs),
                   f"{bad_cmd} FoundationModels must fail, got: {errs}")
            expect(any("Missing.dylib" in e for e in errs),
                   f"{bad_cmd} missing @rpath must fail, got: {errs}")

        # 4. minos 26.0 fails on executable and embedded framework.
        table[good_exe] = ("arm64", _make_fake_otool("26.0", [], []))
        table[good_fw] = ("arm64", _make_fake_otool("26.0", [], []))
        errs = check_app(good_app, run=_make_mock_runner(table))
        expect(any("Contents/MacOS/Gancho: minos 26.0" in e for e in errs),
               f"exe minos 26.0 must fail, got: {errs}")
        expect(any("Helper.framework/Versions/A/Helper: minos 26.0" in e for e in errs),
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
        sub_bin = sub_dir / "Sub"
        sub_bin.write_bytes(b"")
        os.symlink("Versions/A/Sub", str(good_app / "Contents" / "Frameworks" / "Sub.framework" / "Sub"))
        table[good_exe] = ("arm64", _make_fake_otool("15.0", [], ["@loader_path/../Frameworks"]))
        table[good_fw] = ("arm64", _make_fake_otool("15.0", [("LC_LOAD_DYLIB", "@rpath/Sub.framework/Versions/A/Sub")], []))
        table[str(sub_bin)] = ("arm64", _make_fake_otool("15.0", [], []))
        errs = check_app(good_app, run=_make_mock_runner(table))
        expect(not errs, f"framework inheriting main exe @loader_path LC_RPATH should pass, got: {errs}")

        # 8. Non-Mach-O binary fails closed.
        errs = check_app(good_app, run=_make_mock_runner({}))
        expect(any("not a valid Mach-O" in e for e in errs), f"non-Mach-O must fail, got: {errs}")

        # 9. First LC_RPATH matching outside bundle fails even if second matches inside.
        rpath_app = _create_mock_app(tmp / "rpath-order", with_fw=False)
        out_dir = tmp / "outside-dir"
        out_dir.mkdir()
        (out_dir / "Shared.dylib").write_bytes(b"")
        rfw = rpath_app / "Contents" / "Frameworks"
        rfw.mkdir(parents=True)
        (rfw / "Shared.dylib").write_bytes(b"")
        rp_exe = str(rpath_app / "Contents/MacOS/Gancho")
        rp_table = {
            rp_exe: (
                "arm64",
                _make_fake_otool(
                    "15.0",
                    [("LC_LOAD_DYLIB", "@rpath/Shared.dylib")],
                    [str(out_dir), "@executable_path/../Frameworks"],
                ),
            ),
            str(rfw / "Shared.dylib"): ("arm64", _make_fake_otool("15.0", [], [])),
        }
        errs = check_app(rpath_app, run=_make_mock_runner(rp_table))
        expect(any("outside the app bundle" in e for e in errs),
               f"first out-of-bundle @rpath match must fail, got: {errs}")

        # 10. @rpath//abs/path suffix must be rejected.
        abs_target = str(rfw / "Shared.dylib")
        rp_table[rp_exe] = (
            "arm64",
            _make_fake_otool("15.0", [("LC_LOAD_DYLIB", f"@rpath/{abs_target}")], ["@executable_path/../Frameworks"]),
        )
        errs = check_app(rpath_app, run=_make_mock_runner(rp_table))
        expect(any("invalid @rpath suffix" in e for e in errs),
               f"@rpath//abs suffix must fail, got: {errs}")

        # 11. Standalone .dylib and nested Sparkle-style helpers are scanned.
        nested_app = _create_mock_app(tmp / "nested", with_fw=False)
        nfw = nested_app / "Contents" / "Frameworks"
        nfw.mkdir(parents=True)
        extra_dylib = nfw / "Extra.dylib"
        extra_dylib.write_bytes(b"")
        spk_ver = nfw / "Sparkle.framework" / "Versions" / "B"
        spk_bin = spk_ver / "Sparkle"
        spk_auto = spk_ver / "Autoupdate"
        updater_bin = spk_ver / "Updater.app" / "Contents" / "MacOS" / "Updater"
        xpc_bin = spk_ver / "XPCServices" / "Downloader.xpc" / "Contents" / "MacOS" / "Downloader"
        for target in (spk_bin, spk_auto, updater_bin, xpc_bin):
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(b"")
            os.chmod(target, 0o755)
        os.symlink("B", str(nfw / "Sparkle.framework" / "Versions" / "Current"))
        os.symlink("Versions/Current/Sparkle", str(nfw / "Sparkle.framework" / "Sparkle"))
        nested_table = {
            str(nested_app / "Contents/MacOS/Gancho"): ("arm64", _make_fake_otool("15.0", [], [])),
            str(extra_dylib): ("arm64", _make_fake_otool("26.0", [], [])),
            str(spk_bin): ("arm64", _make_fake_otool("12.0", [], [])),
            str(spk_auto): ("arm64", _make_fake_otool("26.0", [], [])),
            str(updater_bin): ("arm64", _make_fake_otool("26.0", [], [])),
            str(xpc_bin): ("arm64", _make_fake_otool("26.0", [], [])),
        }
        errs = check_app(nested_app, run=_make_mock_runner(nested_table))
        for expected in ("Extra.dylib", "Autoupdate", "Updater", "Downloader"):
            expect(any(expected in e and "minos 26.0" in e for e in errs),
                   f"nested binary {expected} must be scanned, got: {errs}")

        # 12. Symlink-to-directory in Contents/MacOS fails closed.
        symdir_app = _create_mock_app(tmp / "symdir", with_fw=False)
        (symdir_app / "Contents" / "MacOS" / "RealDir").mkdir()
        os.symlink("RealDir", str(symdir_app / "Contents" / "MacOS" / "LinkDir"))
        errs = check_app(
            symdir_app,
            run=_make_mock_runner({str(symdir_app / "Contents/MacOS/Gancho"): ("arm64", _make_fake_otool("15.0", [], []))}),
        )
        expect(any("directory symlink" in e for e in errs),
               f"symlink-to-dir in Contents/MacOS must fail, got: {errs}")

        # 13. Path edge cases: @executable_path_evil, /usr/lib/swift/../.., control chars, decode error.
        edge_app = _create_mock_app(tmp / "edge", with_fw=False)
        edge_exe = str(edge_app / "Contents/MacOS/Gancho")
        expect(_expand_install_path("@executable_path_evil/a", "/app/MacOS", "/app/FW") == "@executable_path_evil/a",
               "@executable_path without / boundary must not expand")
        expect(_expand_install_path("@loader_path_evil/a", "/app/MacOS", "/app/FW") == "@loader_path_evil/a",
               "@loader_path without / boundary must not expand")
        edge_table = {
            edge_exe: (
                "arm64",
                _make_fake_otool(
                    "15.0",
                    [("LC_LOAD_DYLIB", "/usr/lib/swift/../../tmp/FoundationModels.framework/Versions/A/FoundationModels")],
                    [],
                ),
            )
        }
        errs = check_app(edge_app, run=_make_mock_runner(edge_table))
        expect(any("FoundationModels" in e for e in errs),
               f"/usr/lib/swift/.. traversal must not be exempt, got: {errs}")

        bad_ctrl_otool = (
            "Load command 0\n      cmd LC_BUILD_VERSION\n    minos 15.0\n"
            "Load command 1\n          cmd LC_LOAD_DYLIB\n         name /tmp/a\rb.dylib (offset 24)\n"
        )
        errs = check_app(edge_app, run=_make_mock_runner({edge_exe: ("arm64", bad_ctrl_otool)}))
        expect(any("control characters" in e for e in errs),
               f"control characters in install name must fail, got: {errs}")

        bad_nl_otool = (
            "Load command 0\n      cmd LC_BUILD_VERSION\n    minos 15.0\n"
            "Load command 1\n          cmd LC_LOAD_DYLIB\n         name /tmp/a\nb.dylib (offset 24)\n"
        )
        errs = check_app(edge_app, run=_make_mock_runner({edge_exe: ("arm64", bad_nl_otool)}))
        expect(any("malformed or multiline name line" in e for e in errs),
               f"embedded newline in install name must fail, got: {errs}")

        eof_rpath_otool = (
            "Load command 0\n      cmd LC_BUILD_VERSION\n    minos 15.0\n"
            "Load command 1\n          cmd LC_RPATH\n"
        )
        errs = check_app(edge_app, run=_make_mock_runner({edge_exe: ("arm64", eof_rpath_otool)}))
        expect(any("LC_RPATH missing valid path line" in e for e in errs),
               f"truncated LC_RPATH must fail, got: {errs}")

        broken_fw_app = _create_mock_app(tmp / "broken-fw", with_fw=False)
        bfw_ver = broken_fw_app / "Contents" / "Frameworks" / "Sparkle.framework" / "Versions" / "B"
        bfw_ver.mkdir(parents=True)
        (bfw_ver / "Sparkle").write_bytes(b"")
        os.symlink("/nonexistent/Autoupdate", str(bfw_ver / "Autoupdate"))
        os.symlink("B", str(broken_fw_app / "Contents" / "Frameworks" / "Sparkle.framework" / "Versions" / "Current"))
        os.symlink("Versions/Current/Sparkle", str(broken_fw_app / "Contents" / "Frameworks" / "Sparkle.framework" / "Sparkle"))
        bfw_table = {
            str(broken_fw_app / "Contents/MacOS/Gancho"): ("arm64", _make_fake_otool("15.0", [], [])),
            str(bfw_ver / "Sparkle"): ("arm64", _make_fake_otool("12.0", [], [])),
        }
        errs = check_app(broken_fw_app, run=_make_mock_runner(bfw_table))
        expect(any("broken symlink" in e and "Autoupdate" in e for e in errs),
               f"broken symlink in Versions/<V>/ must fail, got: {errs}")

        def _raising_run(*args, **kwargs):
            raise UnicodeDecodeError("utf-8", b"\xff", 0, 1, "invalid")

        errs = check_app(edge_app, run=_raising_run)
        expect(any("not a valid Mach-O" in e for e in errs),
               f"UnicodeDecodeError must be caught cleanly, got: {errs}")

        # 14. Spaces in @rpath / LC_RPATH path handled cleanly.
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

        # 15. Missing LC_BUILD_VERSION minos fails closed.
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
