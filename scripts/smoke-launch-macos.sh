#!/usr/bin/env bash
# Headless first-launch and CLI smoke test for a Gancho macOS app bundle or DMG.
set -euo pipefail

LAUNCHED_PID=""
MOUNT_POINT=""
TEMP_DIR=""
APP=""
HELPER=""
LAUNCH_START_MARKER=""

cleanup() {
	if [ -n "$LAUNCHED_PID" ]; then
		if kill -0 "$LAUNCHED_PID" 2>/dev/null; then
			kill -TERM "$LAUNCHED_PID" 2>/dev/null || true
			local i=0
			while [ "$i" -lt 25 ]; do
				if ! kill -0 "$LAUNCHED_PID" 2>/dev/null; then
					break
				fi
				sleep 0.2
				i=$((i + 1))
			done
			if kill -0 "$LAUNCHED_PID" 2>/dev/null; then
				kill -KILL "$LAUNCHED_PID" 2>/dev/null || true
			fi
		fi
		wait "$LAUNCHED_PID" 2>/dev/null || true
		LAUNCHED_PID=""
	fi
	if [ -n "$MOUNT_POINT" ]; then
		diskutil eject "$MOUNT_POINT" >/dev/null 2>&1 \
			|| hdiutil detach -force "$MOUNT_POINT" >/dev/null 2>&1 \
			|| true
		MOUNT_POINT=""
	fi
	if [ -n "$TEMP_DIR" ] && [ -d "$TEMP_DIR" ]; then
		rm -rf "$TEMP_DIR"
		TEMP_DIR=""
	fi
}
trap cleanup EXIT

usage() {
	echo "usage: $0 <Gancho-VERSION.dmg | Gancho.app>" >&2
	exit 1
}

[ "$#" -eq 1 ] || usage
artifact="$1"
if [ "$artifact" != "/" ]; then
	artifact="${artifact%/}"
fi
[ -e "$artifact" ] || { echo "error: artifact not found: $artifact" >&2; exit 1; }

if [ "${CI:-}" != "true" ] && [ "${ALLOW_LOCAL_SMOKE:-0}" != "1" ]; then
	echo "error: refusing to launch Release Gancho outside CI (legacy login-agent cleanup and Keychain access)." >&2
	echo "       Re-run with ALLOW_LOCAL_SMOKE=1 if you intentionally want a local smoke run." >&2
	exit 1
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
floor_check_script="$script_dir/check-macos-floor-links.py"

TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gancho-smoke.XXXXXX")"

case "$artifact" in
*.dmg)
	echo "==> Mounting DMG read-only: $artifact"
	attach_plist="$TEMP_DIR/attach.plist"
	if diskutil image attach --help >/dev/null 2>&1; then
		diskutil image attach --readOnly --mountOptions nobrowse --plist "$artifact" > "$attach_plist"
	else
		hdiutil attach -readonly -nobrowse -plist "$artifact" > "$attach_plist"
	fi
	for index in 0 1 2 3 4 5 6 7 8 9 10 11 12; do
		MOUNT_POINT="$(plutil -extract "system-entities.$index.mount-point" raw -o - \
			"$attach_plist" 2>/dev/null || true)"
		[ -z "$MOUNT_POINT" ] || break
	done
	if [ -z "$MOUNT_POINT" ]; then
		echo "error: DMG mounted without a readable volume" >&2
		exit 1
	fi
	APP="$MOUNT_POINT/Gancho.app"
	[ ! -L "$APP" ] || { echo "error: refusing symlink Gancho.app in mounted DMG" >&2; exit 1; }
	[ -d "$APP" ] || { echo "error: Gancho.app not found in mounted DMG" >&2; exit 1; }
	;;
*.app)
	[ -d "$artifact" ] || { echo "error: app bundle is not a directory: $artifact" >&2; exit 1; }
	APP="$artifact"
	;;
*)
	echo "error: artifact must be a .dmg or .app: $artifact" >&2
	exit 1
	;;
esac

INFO_PLIST="$APP/Contents/Info.plist"
[ -f "$INFO_PLIST" ] || { echo "error: missing Info.plist: $INFO_PLIST" >&2; exit 1; }

bundle_id="$(plutil -extract CFBundleIdentifier raw -o - "$INFO_PLIST")"
executable="$(plutil -extract CFBundleExecutable raw -o - "$INFO_PLIST")"
[ -n "$bundle_id" ] || { echo "error: CFBundleIdentifier is empty" >&2; exit 1; }
case "$executable" in
	""|*/*|.|..)
		echo "error: invalid CFBundleExecutable: $executable" >&2
		exit 1
		;;
esac
exe_path="$APP/Contents/MacOS/$executable"
[ -x "$exe_path" ] || { echo "error: main executable missing or not executable: $exe_path" >&2; exit 1; }

echo "==> Checking macOS 15.0 deployment-floor linkage"
/usr/bin/python3 "$floor_check_script" "$APP"

cli_path="$APP/Contents/MacOS/gancho-cli"
[ -x "$cli_path" ] || { echo "error: embedded CLI missing or not executable: $cli_path" >&2; exit 1; }
echo "==> Smoke-checking gancho-cli --help"
perl -e 'alarm 10; exec @ARGV' -- "$cli_path" --help >/dev/null
echo "✓ gancho-cli --help exited 0"

echo "==> Checking GUI session"
if ! launchctl print "gui/$(id -u)" >/dev/null 2>&1; then
	echo "error: no active GUI launchd session for uid $(id -u)" >&2
	exit 1
fi

echo "==> Compiling window inspection helper"
helper_src="$TEMP_DIR/check-window.swift"
HELPER="$TEMP_DIR/check-window"
cat > "$helper_src" <<'SWIFT'
import AppKit
import CoreGraphics
import Foundation

let args = CommandLine.arguments
guard args.count == 3 else {
    fputs("usage: check-window <--running-pids|--terminate-bundle|--check-window> <value>\n", stderr)
    exit(2)
}

switch args[1] {
case "--running-pids":
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: args[2])
    for app in apps {
        print(app.processIdentifier)
    }
    exit(0)
case "--terminate-bundle":
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: args[2])
    for app in apps {
        _ = app.terminate()
    }
    exit(0)
case "--check-window":
    guard let targetPID = Int32(args[2]) else {
        fputs("error: invalid pid \(args[2])\n", stderr)
        exit(2)
    }
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
        fputs("error: CGWindowListCopyWindowInfo returned nil\n", stderr)
        exit(1)
    }
    var matched = false
    var seen: [String] = []
    for entry in infoList {
        guard let ownerPID = entry[kCGWindowOwnerPID as String] as? Int32, ownerPID == targetPID else {
            continue
        }
        let layer = entry[kCGWindowLayer as String] as? Int ?? -1
        guard layer == 0 else {
            continue
        }
        guard let boundsDict = entry[kCGWindowBounds as String] as? [String: Any] else {
            continue
        }
        let width = (boundsDict["Width"] as? NSNumber)?.doubleValue ?? 0
        let height = (boundsDict["Height"] as? NSNumber)?.doubleValue ?? 0
        seen.append("width=\(Int(width.rounded())) height=\(Int(height.rounded()))")
        if width >= 480 && width <= 560 && height >= 380 && height <= 460 {
            matched = true
        }
    }
    if seen.isEmpty {
        print("layer-0 windows: none")
    } else {
        print("layer-0 windows: \(seen.joined(separator: ", "))")
    }
    exit(matched ? 0 : 1)
default:
    fputs("error: unknown mode \(args[1])\n", stderr)
    exit(2)
}
SWIFT
xcrun swiftc -O -o "$HELPER" "$helper_src"

existing_pids="$("$HELPER" --running-pids "$bundle_id")"
if [ -n "$existing_pids" ]; then
	if [ "${CI:-}" = "true" ]; then
		echo "==> Terminating existing CI instance(s) of $bundle_id: $existing_pids"
		"$HELPER" --terminate-bundle "$bundle_id"
		wait_count=0
		while [ "$wait_count" -lt 25 ]; do
			still="$("$HELPER" --running-pids "$bundle_id")"
			[ -z "$still" ] && break
			sleep 0.2
			wait_count=$((wait_count + 1))
		done
		still="$("$HELPER" --running-pids "$bundle_id")"
		if [ -n "$still" ]; then
			for pid in $still; do
				kill -KILL "$pid" 2>/dev/null || true
			done
		fi
	else
		echo "error: $bundle_id is already running (PID(s): $existing_pids). Quit it before running local smoke." >&2
		exit 1
	fi
fi

dump_diagnostics() {
	local reason="$1"
	local app_log="$TEMP_DIR/app.log"
	local last_bounds="$TEMP_DIR/last-bounds.txt"
	echo "error: $reason" >&2
	if [ -f "$last_bounds" ]; then
		echo "--- Last measured windows ---" >&2
		cat "$last_bounds" >&2 || true
	fi
	if [ -s "$app_log" ]; then
		echo "--- App stdout/stderr ---" >&2
		tail -n 120 "$app_log" >&2 || true
	fi
	local reports_dir="$HOME/Library/Logs/DiagnosticReports"
	if [ -d "$reports_dir" ]; then
		local found_report=0
		local report
		for report in "$reports_dir"/Gancho*; do
			[ -e "$report" ] || continue
			if [ -n "$LAUNCH_START_MARKER" ] && [ -e "$LAUNCH_START_MARKER" ] && [ ! "$report" -nt "$LAUNCH_START_MARKER" ]; then
				continue
			fi
			found_report=1
			echo "--- DiagnosticReport: $report ---" >&2
			head -n 120 "$report" >&2 || true
		done
		if [ "$found_report" -eq 0 ]; then
			echo "--- No new DiagnosticReports matching Gancho* ---" >&2
		fi
	fi
}

LAUNCH_START_MARKER="$TEMP_DIR/launch-marker"
: > "$LAUNCH_START_MARKER"

echo "==> Launching $bundle_id with throwaway store and welcome window"
"$exe_path" -use-temp-durable-store -has-seen-welcome NO -force-free-tier >"$TEMP_DIR/app.log" 2>&1 &
LAUNCHED_PID=$!

window_found=0
elapsed=0
while [ "$elapsed" -lt 45 ]; do
	if ! kill -0 "$LAUNCHED_PID" 2>/dev/null; then
		dump_diagnostics "Gancho exited prematurely after ${elapsed}s (PID $LAUNCHED_PID)"
		exit 1
	fi
	if "$HELPER" --check-window "$LAUNCHED_PID" >"$TEMP_DIR/last-bounds.txt" 2>&1; then
		window_found=1
		break
	fi
	sleep 1
	elapsed=$((elapsed + 1))
done

if [ "$window_found" -ne 1 ]; then
	dump_diagnostics "Timed out after 45s waiting for Gancho welcome window (expected 480..560 x 380..460)"
	exit 1
fi

echo "✓ Welcome window detected after ${elapsed}s ($(cat "$TEMP_DIR/last-bounds.txt"))"
sleep 3
if ! kill -0 "$LAUNCHED_PID" 2>/dev/null; then
	dump_diagnostics "Gancho exited during 3s post-window stability check (PID $LAUNCHED_PID)"
	exit 1
fi
echo "✓ Gancho stayed alive 3s after welcome window appeared"
