#!/usr/bin/env bash
# Re-sign Gancho.app inside-out without get-task-allow and verify matching TeamIdentifiers.
# Usage: scripts/finalize-app-signing.sh <app_path> <code_sign_identity> [entitlements_plist]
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
if [[ "$identity" =~ ^[[:space:]]*$ ]]; then
	echo "error: code_sign_identity must not be empty or whitespace" >&2
	exit 2
fi
if [ "$identity" = "-" ]; then
	echo "error: ad-hoc signing identity '-' is rejected; leave CODE_SIGN_IDENTITY unset for unsigned development builds" >&2
	exit 2
fi
if [[ "$identity" == -* ]]; then
	echo "error: code_sign_identity must not start with '-': $identity" >&2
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

assert_no_get_task_allow() {
	local plist="$1" label="$2"
	if ! plutil -lint "$plist" >/dev/null; then
		echo "error: entitlements are not a valid plist for $label" >&2
		exit 1
	fi
	if plutil -extract 'com\.apple\.security\.get-task-allow' xml1 -o - "$plist" >/dev/null 2>&1; then
		echo "error: com.apple.security.get-task-allow is present in entitlements for $label" >&2
		exit 1
	fi
}

if [ "$use_explicit_entitlements" -eq 1 ]; then
	assert_no_get_task_allow "$entitlements_plist" "$entitlements_plist"
fi

work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/gancho-sign.XXXXXX")"
cleanup() {
	rm -rf -- "$work_tmp"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

# `xcodebuild build` injects get-task-allow into every executable, which
# notarization rejects. Fail closed on read, lint, or removal errors rather
# than silently dropping entitlements.
strip_get_task_allow_and_resign() {
	local target="$1" ents id_args=()
	if [ "$(basename -- "$target")" = "gancho-cli" ]; then
		id_args=(--identifier com.johnny4young.gancho.cli)
	fi
	ents="$(mktemp "$work_tmp/ents.XXXXXX")"
	if ! codesign --display --entitlements - --xml "$target" >"$ents" 2>/dev/null; then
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
		# Escape dots so plutil treats get-task-allow as one key, not a key path.
		plutil -remove 'com\.apple\.security\.get-task-allow' "$ents" 2>/dev/null || true
		assert_no_get_task_allow "$ents" "$target"
		codesign --force --options runtime --timestamp ${id_args[@]+"${id_args[@]}"} \
			--entitlements "$ents" --sign "$identity" "$target"
	fi
	rm -f -- "$ents"
}

verify_signature_info() {
	local target="$1" label="$2" info meta team
	if ! info="$(codesign --display --verbose=2 "$target" 2>&1)"; then
		echo "error: could not inspect code signature for $label: $info" >&2
		exit 1
	fi
	# Scan from the last CodeDirectory line onward so newlines inside
	# Executable= cannot spoof metadata lines.
	meta="$(awk '/^CodeDirectory /{buf=""} {buf=buf $0 "\n"} END{printf "%s", buf}' <<<"$info")"
	if [ -z "$meta" ] || ! grep -q '^CodeDirectory ' <<<"$meta"; then
		echo "error: $label is missing CodeDirectory metadata" >&2
		exit 1
	fi
	if ! grep -qE '^CodeDirectory .*flags=.*\(.*runtime.*\)' <<<"$meta"; then
		echo "error: $label is missing the hardened runtime flag" >&2
		exit 1
	fi
	if grep -qE '^Signature=adhoc$' <<<"$meta"; then
		echo "error: $label carries an ad-hoc signature" >&2
		exit 1
	fi
	if grep -qE '^TeamIdentifier=not set$' <<<"$meta"; then
		echo "error: $label has TeamIdentifier=not set" >&2
		exit 1
	fi
	team="$(grep -E '^TeamIdentifier=[A-Z0-9]+$' <<<"$meta" | tail -n1 || true)"
	if [ -z "$team" ]; then
		echo "error: $label is missing a valid TeamIdentifier" >&2
		exit 1
	fi
	printf '%s\n' "$team"
}

aux_exes=()
for exe in "$app_path/Contents/MacOS/"*; do
	[ -e "$exe" ] || [ -L "$exe" ] || continue
	if [ -L "$exe" ]; then
		echo "error: unexpected symlink in Contents/MacOS: $exe" >&2
		exit 1
	fi
	[ -f "$exe" ] || continue
	[ "$(basename -- "$exe")" = "Gancho" ] && continue
	printf '==> Re-signing %s (drop get-task-allow)\n' "$(basename -- "$exe")"
	strip_get_task_allow_and_resign "$exe"
	aux_exes+=("$exe")
done

spk="$app_path/Contents/Frameworks/Sparkle.framework"
sparkle_helpers=()
if [ -L "$spk" ]; then
	echo "error: Sparkle.framework must not be a symlink: $spk" >&2
	exit 1
fi
if [ -d "$spk" ]; then
	versions_dir="$spk/Versions"
	if [ -L "$versions_dir" ] || [ ! -d "$versions_dir" ]; then
		echo "error: Sparkle Versions directory is missing or a symlink: $versions_dir" >&2
		exit 1
	fi
	current_link="$versions_dir/Current"
	if [ ! -L "$current_link" ]; then
		echo "error: Sparkle Versions/Current must be a relative symlink: $current_link" >&2
		exit 1
	fi
	current_target="$(readlink "$current_link")"
	case "$current_target" in
		""|"."|".."|*/*)
			echo "error: Sparkle Versions/Current must resolve to a single relative directory inside Versions/: $current_target" >&2
			exit 1
			;;
	esac
	if [ -L "$versions_dir/$current_target" ] || [ ! -d "$versions_dir/$current_target" ]; then
		echo "error: Sparkle Versions/Current target is not a directory: $versions_dir/$current_target" >&2
		exit 1
	fi
	for entry in "$versions_dir/"*; do
		[ -e "$entry" ] || [ -L "$entry" ] || continue
		name="$(basename -- "$entry")"
		if [ "$name" != "Current" ] && [ "$name" != "$current_target" ]; then
			echo "error: unexpected sibling entry in Sparkle Versions/: $entry" >&2
			exit 1
		fi
	done
	v="$current_link"
	real_v="$versions_dir/$current_target"
	for rel in \
		"XPCServices/Downloader.xpc" \
		"XPCServices/Installer.xpc" \
		"Autoupdate" \
		"Updater.app"; do
		if [ -L "$real_v/$rel" ]; then
			echo "error: Sparkle helper must not be a symlink: $real_v/$rel" >&2
			exit 1
		fi
		if [ ! -e "$real_v/$rel" ]; then
			echo "error: expected Sparkle helper is missing: $v/$rel" >&2
			exit 1
		fi
		sparkle_helpers+=("$v/$rel")
	done
	printf '==> Re-signing Sparkle helpers (%s)\n' "$identity"
	# Omit --preserve-metadata=entitlements on Downloader.xpc: Gancho is unsandboxed.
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
for exe in ${aux_exes[@]+"${aux_exes[@]}"}; do
	exe_team="$(verify_signature_info "$exe" "$exe")"
	if [ "$exe_team" != "$app_team" ]; then
		echo "error: $exe $exe_team does not match app $app_team" >&2
		exit 1
	fi
done
if [ -d "$spk" ]; then
	for item in "${sparkle_helpers[@]}" "$spk"; do
		item_team="$(verify_signature_info "$item" "$item")"
		if [ "$item_team" != "$app_team" ]; then
			echo "error: $item $item_team does not match app $app_team" >&2
			exit 1
		fi
	done
fi
