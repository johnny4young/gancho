#!/usr/bin/env bash
# Re-sign Gancho.app inside-out for notarization, then check every executable in it.
# Without an entitlements plist, the app keeps its own entitlements minus get-task-allow.
set -euo pipefail

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ] || [ ! -d "$1" ] || [ -z "$2" ] || [ "$2" = "-" ] \
	|| { [ "$#" -eq 3 ] && [ ! -s "$3" ]; }; then
	echo "usage: $0 <Gancho.app> <team signing identity> [entitlements.plist]" >&2
	exit 2
fi

app="$1"
identity="$2"
app_entitlements="${3:-}"
# Escape the dots: plutil treats "." in a key path as a level separator.
get_task_allow='com\.apple\.security\.get-task-allow'
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/gancho-sign.XXXXXX")"
trap 'rm -rf "$work_tmp"' EXIT

resign() {
	local target="$1"
	shift
	printf '==> Re-signing %s\n' "${target#"$app"/}"
	codesign --force --options runtime --timestamp "$@" --sign "$identity" "$target"
}

# Write the target's entitlements to a file, which stays empty when it has none.
read_entitlements() {
	codesign --display --entitlements - --xml "$1" >"$2" 2>/dev/null \
		|| { echo "error: could not read entitlements of $1" >&2; exit 1; }
	[ ! -s "$2" ] || plutil -lint "$2" >/dev/null \
		|| { echo "error: entitlements of $1 are not a valid plist" >&2; exit 1; }
}

# `xcodebuild build` (unlike `archive`) injects get-task-allow into every
# executable, and notarization rejects it. Keep any other entitlement.
resign_without_get_task_allow() {
	local target="$1" ents="$work_tmp/entitlements.plist"
	shift
	read_entitlements "$target" "$ents"
	if [ -s "$ents" ]; then
		plutil -remove "$get_task_allow" "$ents" >/dev/null 2>&1 || true
		set -- "$@" --entitlements "$ents"
	fi
	resign "$target" "$@"
}

for exe in "$app/Contents/MacOS/"*; do
	case "$(basename "$exe")" in
		Gancho) ;;
		gancho-cli) resign_without_get_task_allow "$exe" --identifier com.johnny4young.gancho.cli ;;
		*) resign_without_get_task_allow "$exe" ;;
	esac
done

# Sparkle ships its helpers ad-hoc signed and Xcode's Embed & Sign leaves them
# that way. The app is not sandboxed, so they need no entitlements.
sparkle="$app/Contents/Frameworks/Sparkle.framework"
if [ -d "$sparkle" ]; then
	for item in XPCServices/Downloader.xpc XPCServices/Installer.xpc Autoupdate Updater.app; do
		resign "$sparkle/Versions/Current/$item"
	done
	resign "$sparkle"
fi

if [ -n "$app_entitlements" ]; then
	resign "$app" --entitlements "$app_entitlements"
else
	resign_without_get_task_allow "$app"
fi

printf '%s\n' "$app/Contents/MacOS/Gancho" >"$work_tmp/executables"
find "$app/Contents" -type f -perm -u+x >>"$work_tmp/executables"

# `codesign --verify --deep` accepts ad-hoc nested code, so check each executable,
# including any helper a later Sparkle adds.
app_team=""
while IFS= read -r exe; do
	info="$(codesign --display --verbose=2 "$exe" 2>&1)" \
		|| { echo "error: $exe is not signed" >&2; exit 1; }
	team="$(sed -n 's/^TeamIdentifier=//p' <<<"$info")"
	app_team="${app_team:-$team}"
	if [[ ! "$team" =~ ^[A-Z0-9]+$ ]] || [ "$team" != "$app_team" ]; then
		echo "error: $exe has team '$team', expected the app's team '$app_team'" >&2
		exit 1
	fi
	grep -qE '^CodeDirectory .*flags=[^ ]*runtime' <<<"$info" \
		|| { echo "error: $exe is missing the hardened runtime" >&2; exit 1; }
	read_entitlements "$exe" "$work_tmp/signed.plist"
	if plutil -extract "$get_task_allow" raw -o /dev/null "$work_tmp/signed.plist" >/dev/null 2>&1; then
		echo "error: $exe still has get-task-allow" >&2
		exit 1
	fi
done <"$work_tmp/executables"
printf '✓ Every executable is signed by team %s with the hardened runtime\n' "$app_team"
