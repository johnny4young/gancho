#!/usr/bin/env bash
# Re-sign Gancho.app inside-out with hardened runtime, timestamp, and no
# get-task-allow entitlement, then verify the host app and any bundled Sparkle
# helpers share the same non-adhoc TeamIdentifier.
#
# Usage:
#   scripts/finalize-app-signing.sh <app_path> <code_sign_identity> [entitlements_plist]
set -euo pipefail

usage() {
	echo "usage: $0 <app_path> <code_sign_identity> [entitlements_plist]" >&2
	exit 2
}

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
	usage
fi

app_path="$1"
identity="$2"
use_explicit_entitlements=0
entitlements_plist=""

if [ ! -d "$app_path" ]; then
	echo "error: app bundle directory not found: $app_path" >&2
	exit 2
fi
if [ -z "$identity" ]; then
	echo "error: code_sign_identity must not be empty" >&2
	exit 2
fi
if [ "$identity" = "-" ]; then
	echo "error: ad-hoc signing identity '-' is rejected; leave CODE_SIGN_IDENTITY unset for unsigned development builds" >&2
	exit 2
fi
if [ "$#" -eq 3 ]; then
	entitlements_plist="$3"
	if [ -z "$entitlements_plist" ] || [ ! -f "$entitlements_plist" ]; then
		echo "error: entitlements plist not found: ${entitlements_plist:-<empty>}" >&2
		exit 2
	fi
	use_explicit_entitlements=1
fi

work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/gancho-sign.XXXXXX")"
trap 'rm -rf "$work_tmp"' EXIT

# Strip com.apple.security.get-task-allow from an already-signed binary and
# re-sign it. `xcodebuild build` (unlike `archive`) injects that debugging
# entitlement into every executable, and notarization rejects it. Fail closed
# on read, lint, or removal errors rather than silently dropping entitlements.
strip_get_task_allow_and_resign() {
	local target="$1" ents id_args=()
	if [ "$(basename "$target")" = "gancho-cli" ]; then
		id_args=(--identifier com.johnny4young.gancho.cli)
	fi
	ents="$(mktemp "$work_tmp/ents.XXXXXX")"
	if ! codesign --display --entitlements :- "$target" >"$ents" 2>/dev/null; then
		echo "error: could not read entitlements for $target" >&2
		exit 1
	fi
	if [ ! -s "$ents" ]; then
		codesign --force --options runtime --timestamp ${id_args[@]+"${id_args[@]}"} \
			--sign "$identity" "$target"
	else
		if ! plutil -lint "$ents" >/dev/null; then
			echo "error: extracted entitlements are not a valid plist for $target" >&2
			exit 1
		fi
		# Escape the dots: plutil treats "." in a key path as a level separator.
		plutil -remove 'com\.apple\.security\.get-task-allow' "$ents" 2>/dev/null || true
		if plutil -extract 'com\.apple\.security\.get-task-allow' xml1 -o - "$ents" >/dev/null 2>&1; then
			echo "error: com.apple.security.get-task-allow could not be removed from $target" >&2
			exit 1
		fi
		codesign --force --options runtime --timestamp ${id_args[@]+"${id_args[@]}"} \
			--entitlements "$ents" --sign "$identity" "$target"
	fi
	rm -f "$ents"
}

verify_signature_info() {
	local target="$1" label="$2" info team
	if ! info="$(codesign --display --verbose=2 "$target" 2>&1)"; then
		echo "error: could not inspect code signature for $label: $info" >&2
		exit 1
	fi
	if grep -q 'Signature=adhoc' <<<"$info"; then
		echo "error: $label carries an ad-hoc signature" >&2
		exit 1
	fi
	if grep -q '^TeamIdentifier=not set$' <<<"$info"; then
		echo "error: $label has TeamIdentifier=not set" >&2
		exit 1
	fi
	team="$(grep -E '^TeamIdentifier=[A-Z0-9]+$' <<<"$info" | head -n1 || true)"
	if [ -z "$team" ]; then
		echo "error: $label is missing a valid TeamIdentifier" >&2
		exit 1
	fi
	printf '%s\n' "$team"
}

# Re-sign inside-out: auxiliary executables first, then Sparkle's nested
# helpers and framework, then the main app bundle last.
for exe in "$app_path/Contents/MacOS/"*; do
	[ -f "$exe" ] || continue
	[ "$(basename "$exe")" = "Gancho" ] && continue
	printf '==> Re-signing %s (drop get-task-allow)\n' "$(basename "$exe")"
	strip_get_task_allow_and_resign "$exe"
done

spk="$app_path/Contents/Frameworks/Sparkle.framework"
sparkle_helpers=()
if [ -d "$spk" ]; then
	v="$spk/Versions/Current"
	sparkle_helpers=(
		"$v/XPCServices/Downloader.xpc"
		"$v/XPCServices/Installer.xpc"
		"$v/Autoupdate"
		"$v/Updater.app"
	)
	for helper in "${sparkle_helpers[@]}"; do
		if [ ! -e "$helper" ]; then
			echo "error: expected Sparkle helper is missing: $helper" >&2
			exit 1
		fi
	done
	printf '==> Re-signing Sparkle helpers (%s)\n' "$identity"
	# Omit --preserve-metadata=entitlements on Downloader.xpc: Gancho is not
	# sandboxed, so the helpers require no sandbox/network entitlements.
	for item in "${sparkle_helpers[@]}" "$spk"; do
		codesign --force --options runtime --timestamp --sign "$identity" "$item"
	done
fi

if [ "$use_explicit_entitlements" -eq 1 ]; then
	codesign --force --options runtime --timestamp \
		--entitlements "$entitlements_plist" \
		--sign "$identity" "$app_path"
else
	strip_get_task_allow_and_resign "$app_path"
fi

app_team="$(verify_signature_info "$app_path" "$app_path")"
if [ -d "$spk" ]; then
	for item in "${sparkle_helpers[@]}" "$spk"; do
		item_team="$(verify_signature_info "$item" "$item")"
		if [ "$item_team" != "$app_team" ]; then
			echo "error: $item $item_team does not match app $app_team" >&2
			exit 1
		fi
	done
fi
