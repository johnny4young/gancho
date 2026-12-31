#!/usr/bin/env bash
# Offline unit and isolated integration tests for scripts/finalize-app-signing.sh
# and its wiring in package-macos-zip.sh and package-macos-dmg.sh.
set -euo pipefail
# shellcheck disable=SC2046
unset $(git rev-parse --local-env-vars)

root="$(cd "$(dirname "$0")/.." && pwd)"
finalizer="$root/scripts/finalize-app-signing.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/gancho-signing-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/stub" "$tmp/home" "$tmp/tmp"

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

assert_contains() {
	local haystack="$1" needle="$2" label="$3"
	if ! grep -Fq -- "$needle" <<<"$haystack"; then
		printf '%s\n' "--- output ---" >&2
		printf '%s\n' "$haystack" >&2
		fail "$label (missing: $needle)"
	fi
}

assert_not_contains() {
	local haystack="$1" needle="$2" label="$3"
	if grep -Fq -- "$needle" <<<"$haystack"; then
		printf '%s\n' "--- output ---" >&2
		printf '%s\n' "$haystack" >&2
		fail "$label (unexpected: $needle)"
	fi
}

assert_eq() {
	local expected="$1" actual="$2" label="$3"
	if [ "$expected" != "$actual" ]; then
		fail "$label (expected '$expected', got '$actual')"
	fi
}

line_of() {
	local file="$1" pattern="$2"
	grep -nF -- "$pattern" "$file" | head -n1 | cut -d: -f1 || true
}

line_of_suffix() {
	local file="$1" suffix="$2"
	awk -v s="$suffix" 'length($0) >= length(s) && substr($0, length($0) - length(s) + 1) == s { print NR; exit }' "$file"
}

assert_before_line() {
	local file="$1" first="$2" l2="$3" label="$4"
	local l1
	l1="$(line_of "$file" "$first")"
	if [ -z "$l1" ] || [ -z "$l2" ] || [ "$l1" -ge "$l2" ]; then
		printf '%s\n' "--- log ($file) ---" >&2
		cat "$file" >&2
		fail "$label (expected '$first' before line '$l2', got lines '$l1' and '$l2')"
	fi
}

assert_before() {
	local file="$1" first="$2" second="$3" label="$4"
	local l1 l2
	l1="$(line_of "$file" "$first")"
	l2="$(line_of "$file" "$second")"
	if [ -z "$l1" ] || [ -z "$l2" ] || [ "$l1" -ge "$l2" ]; then
		printf '%s\n' "--- log ($file) ---" >&2
		cat "$file" >&2
		fail "$label (expected '$first' before '$second', got lines '$l1' and '$l2')"
	fi
}

# Build stub tools in $tmp/stub. Behavior is controlled via STUB_* env vars.
cat >"$tmp/stub/codesign" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'codesign %s\n' "$*" >>"$STUB_LOG"

mode=""
target=""
prev=""
for arg in "$@"; do
	if [ "$arg" = "--display" ]; then
		mode="display"
	elif [ "$arg" = "--force" ]; then
		mode="sign"
	elif [ "$arg" = "--verify" ]; then
		mode="verify"
	fi
	prev="$arg"
done
target="$prev"

has_entitlements_flag=0
for arg in "$@"; do
	[ "$arg" = "--entitlements" ] && has_entitlements_flag=1
done

if [ "$mode" = "display" ] && [ "$has_entitlements_flag" -eq 1 ]; then
	if [ "${STUB_ENTITLEMENTS_FAIL:-0}" = "1" ]; then
		echo "codesign: entitlements read failed" >&2
		exit 1
	fi
	if [ -n "${STUB_EMPTY_ENTITLEMENTS_MATCH:-}" ] && [[ "$target" == *"$STUB_EMPTY_ENTITLEMENTS_MATCH"* ]]; then
		exit 0
	fi
	if [ "${STUB_INVALID_PLIST:-0}" = "1" ]; then
		printf 'not a valid plist\n'
		exit 0
	fi
	cat <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.get-task-allow</key>
	<true/>
	<key>com.apple.developer.icloud-services</key>
	<string>*</string>
</dict>
</plist>
PLIST
	exit 0
fi

if [ "$mode" = "display" ]; then
	# Emit long verbose output to exercise SIGPIPE safety under pipefail.
	team="${STUB_APP_TEAM:-TEAM123456}"
	sig_line="Signature size=9000"
	if [ -n "${STUB_HOST_ADHOC:-}" ] && [[ "$target" == *.app ]] && [[ "$target" != *Updater.app ]]; then
		sig_line="Signature=adhoc"
		team="not set"
	elif [ -n "${STUB_HOST_MISSING_TEAM:-}" ] && [[ "$target" == *.app ]] && [[ "$target" != *Updater.app ]]; then
		team=""
	elif [ -n "${STUB_HELPER_ADHOC_MATCH:-}" ] && [[ "$target" == *"$STUB_HELPER_ADHOC_MATCH" ]]; then
		sig_line="Signature=adhoc"
		team="not set"
	elif [ -n "${STUB_HELPER_NOTSET_MATCH:-}" ] && [[ "$target" == *"$STUB_HELPER_NOTSET_MATCH" ]]; then
		team="not set"
	elif [ -n "${STUB_HELPER_BAD_TEAM_MATCH:-}" ] && [[ "$target" == *"$STUB_HELPER_BAD_TEAM_MATCH" ]]; then
		team="OTHER99999"
	fi
	printf 'Executable=%s\n' "$target"
	printf 'CodeDirectory v=20500 size=100 flags=0x10000(runtime) hashes=1+2 location=embedded\n'
	printf '%s\n' "$sig_line"
	if [ -n "$team" ]; then
		printf 'TeamIdentifier=%s\n' "$team"
	fi
	i=0
	while [ "$i" -lt 400 ]; do
		printf 'Info.plist entries=padding-%03d\n' "$i"
		i=$((i + 1))
	done
	exit 0
fi

if [ "$mode" = "sign" ] || [ "$mode" = "verify" ]; then
	exit 0
fi

exit 0
STUB
chmod +x "$tmp/stub/codesign"

cat >"$tmp/stub/plutil" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'plutil %s\n' "$*" >>"$STUB_LOG"

cmd="${1:-}"
shift || true

case "$cmd" in
	-lint)
		file="$1"
		python3 - "$file" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    plistlib.load(f)
PY
		;;
	-remove)
		key="$1"
		file="$2"
		if [ "${STUB_PLUTIL_KEEP_KEY:-0}" = "1" ]; then
			exit 0
		fi
		# Mirror BSD plutil: dots separate nested keys unless backslash-escaped.
		if [[ "$key" != *'\.'* ]] && [[ "$key" == *.* ]]; then
			exit 0
		fi
		real_key="${key//\\./.}"
		python3 - "$real_key" "$file" <<'PY'
import plistlib, sys
key, path = sys.argv[1], sys.argv[2]
with open(path, "rb") as f:
    data = plistlib.load(f)
if key not in data:
    sys.exit(1)
del data[key]
with open(path, "wb") as f:
    plistlib.dump(data, f)
PY
		;;
	-extract)
		key="$1"
		fmt="$2"
		shift 2
		if [ "${1:-}" = "-o" ]; then
			shift 2
		fi
		file="$1"
		real_key="${key//\\./.}"
		python3 - "$real_key" "$fmt" "$file" <<'PY'
import plistlib, sys
key, fmt, path = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path, "rb") as f:
    data = plistlib.load(f)
if key not in data:
    sys.exit(1)
if fmt == "xml1":
    sys.stdout.buffer.write(plistlib.dumps(data[key]))
else:
    sys.stdout.write(str(data[key]))
PY
		;;
	*)
		echo "stub plutil: unexpected command $cmd" >&2
		exit 2
		;;
esac
STUB
chmod +x "$tmp/stub/plutil"

cat >"$tmp/stub/xcrun" <<'STUB'
#!/usr/bin/env bash
printf 'error: xcrun must not be called in offline test: %s\n' "$*" >&2
exit 1
STUB
chmod +x "$tmp/stub/xcrun"

cat >"$tmp/stub/ditto" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'ditto %s\n' "$*" >>"$STUB_LOG"
# Expect: ditto -c -k --keepParent <src> <dst>
dst="${!#}"
mkdir -p "$(dirname "$dst")"
printf 'mock-zip\n' >"$dst"
STUB
chmod +x "$tmp/stub/ditto"

cat >"$tmp/stub/shasum" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'shasum %s\n' "$*" >>"$STUB_LOG"
file="${!#}"
printf 'deadbeef00000000000000000000000000000000000000000000000000000000  %s\n' "$file"
STUB
chmod +x "$tmp/stub/shasum"

cat >"$tmp/stub/xcodegen" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'xcodegen %s\n' "$*" >>"$STUB_LOG"
STUB
chmod +x "$tmp/stub/xcodegen"

make_mock_app() {
	local app="$1" with_sparkle="${2:-1}" omit_autoupdate="${3:-0}"
	rm -rf "$app"
	mkdir -p "$app/Contents/MacOS"
	printf '#!/bin/sh\n' >"$app/Contents/MacOS/Gancho"
	printf '#!/bin/sh\n' >"$app/Contents/MacOS/gancho-cli"
	printf '#!/bin/sh\n' >"$app/Contents/MacOS/helper-bin"
	if [ "$with_sparkle" = "1" ]; then
		local v="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
		mkdir -p "$v/XPCServices/Downloader.xpc" "$v/XPCServices/Installer.xpc" "$v/Updater.app"
		if [ "$omit_autoupdate" != "1" ]; then
			printf '#!/bin/sh\n' >"$v/Autoupdate"
		fi
		ln -s B "$app/Contents/Frameworks/Sparkle.framework/Versions/Current"
	fi
}

cat >"$tmp/stub/xcodebuild" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'xcodebuild %s\n' "$*" >>"$STUB_LOG"
dd=""
cfg="Release"
prev=""
for arg in "$@"; do
	if [ "$prev" = "-derivedDataPath" ]; then dd="$arg"; fi
	if [ "$prev" = "-configuration" ]; then cfg="$arg"; fi
	prev="$arg"
done
app="$dd/Build/Products/$cfg/Gancho.app"
mkdir -p "$app/Contents/MacOS"
printf '#!/bin/sh\n' >"$app/Contents/MacOS/Gancho"
printf '#!/bin/sh\n' >"$app/Contents/MacOS/gancho-cli"
printf '#!/bin/sh\n' >"$app/Contents/MacOS/helper-bin"
v="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
mkdir -p "$v/XPCServices/Downloader.xpc" "$v/XPCServices/Installer.xpc" "$v/Updater.app"
if [ "${STUB_OMIT_AUTOUPDATE:-0}" != "1" ]; then
	printf '#!/bin/sh\n' >"$v/Autoupdate"
fi
ln -s B "$app/Contents/Frameworks/Sparkle.framework/Versions/Current"
STUB
chmod +x "$tmp/stub/xcodebuild"

explicit_ents="$tmp/explicit.plist"
cat >"$explicit_ents" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.developer.icloud-services</key>
	<string>*</string>
</dict>
</plist>
PLIST

identity="Developer ID Application: Test (TEAM123456)"
app="$tmp/Gancho.app"

# 1. Explicit entitlements mode (DMG, 3 args).
make_mock_app "$app" 1 0
log="$tmp/case1.log"
: >"$log"
env -i PATH="$tmp/stub:/usr/bin:/bin" HOME="$tmp/home" TMPDIR="$tmp/tmp" STUB_LOG="$log" \
	bash "$finalizer" "$app" "$identity" "$explicit_ents" >"$tmp/case1.out" 2>&1
contents="$(cat "$log")"
assert_contains "$contents" 'plutil -remove com\.apple\.security\.get-task-allow' "case1 escaped plutil -remove"
assert_contains "$contents" "--force --options runtime --timestamp --identifier com.johnny4young.gancho.cli --entitlements" "case1 gancho-cli identifier"
assert_contains "$contents" "--force --options runtime --timestamp --entitlements $explicit_ents --sign $identity $app" "case1 explicit entitlements on main app"
spk_sign_line="$(line_of_suffix "$log" "--sign $identity $app/Contents/Frameworks/Sparkle.framework")"
main_sign_line_num="$(line_of_suffix "$log" "--entitlements $explicit_ents --sign $identity $app")"
assert_before "$log" "gancho-cli" "Downloader.xpc" "case1 aux before Sparkle"
assert_before "$log" "helper-bin" "Downloader.xpc" "case1 helper-bin before Sparkle"
assert_before_line "$log" "Downloader.xpc" "$spk_sign_line" "case1 Downloader before framework"
assert_before_line "$log" "Installer.xpc" "$spk_sign_line" "case1 Installer before framework"
assert_before_line "$log" "Autoupdate" "$spk_sign_line" "case1 Autoupdate before framework"
assert_before_line "$log" "Updater.app" "$spk_sign_line" "case1 Updater before framework"
if [ -z "$spk_sign_line" ] || [ -z "$main_sign_line_num" ] || [ "$spk_sign_line" -ge "$main_sign_line_num" ]; then
	fail "case1 framework before main app (got lines '$spk_sign_line' and '$main_sign_line_num')"
fi
assert_not_contains "$contents" "codesign --force --options runtime --timestamp --sign $identity $app/Contents/Frameworks/Sparkle.framework/Versions/Current/Downloader.xpc --entitlements" "case1 Downloader no entitlements"
echo "PASS 1: explicit entitlements mode"

# 2a. Omitted entitlements mode (ZIP, 2 args) preserves non-empty stripped entitlements.
make_mock_app "$app" 1 0
log="$tmp/case2a.log"
: >"$log"
env -i PATH="$tmp/stub:/usr/bin:/bin" HOME="$tmp/home" TMPDIR="$tmp/tmp" STUB_LOG="$log" \
	bash "$finalizer" "$app" "$identity" >"$tmp/case2a.out" 2>&1
contents="$(cat "$log")"
main_sign_line="$(grep -F -- "--sign $identity $app" "$log" | grep -F "codesign --force" | tail -n1 || true)"
assert_contains "$main_sign_line" "--entitlements " "case2a main app preserves stripped entitlements"
assert_not_contains "$main_sign_line" "$explicit_ents" "case2a does not use explicit plist"
echo "PASS 2a: ZIP mode preserves stripped entitlements"

# 2b. Omitted entitlements mode omits --entitlements ONLY when stdout is empty.
make_mock_app "$app" 1 0
log="$tmp/case2b.log"
: >"$log"
env -i PATH="$tmp/stub:/usr/bin:/bin" HOME="$tmp/home" TMPDIR="$tmp/tmp" STUB_LOG="$log" \
	STUB_EMPTY_ENTITLEMENTS_MATCH="Gancho.app" \
	bash "$finalizer" "$app" "$identity" >"$tmp/case2b.out" 2>&1
main_sign_line="$(grep -F -- "--sign $identity $app" "$log" | grep -F "codesign --force" | tail -n1 || true)"
assert_not_contains "$main_sign_line" "--entitlements" "case2b empty entitlements omits flag"
echo "PASS 2b: ZIP mode omits flag when entitlements empty"

# 3a. Fail closed on non-zero codesign --display --entitlements :-.
make_mock_app "$app" 1 0
log="$tmp/case3a.log"
: >"$log"
if env -i PATH="$tmp/stub:/usr/bin:/bin" HOME="$tmp/home" TMPDIR="$tmp/tmp" STUB_LOG="$log" \
	STUB_ENTITLEMENTS_FAIL=1 \
	bash "$finalizer" "$app" "$identity" >"$tmp/case3a.out" 2>&1; then
	fail "case3a expected non-zero exit when entitlements read fails"
fi
assert_not_contains "$(cat "$log")" "codesign --force" "case3a must not re-sign without entitlements"
echo "PASS 3a: fail closed on entitlements read error"

# 3b. Fail closed on invalid plist.
make_mock_app "$app" 1 0
log="$tmp/case3b.log"
: >"$log"
if env -i PATH="$tmp/stub:/usr/bin:/bin" HOME="$tmp/home" TMPDIR="$tmp/tmp" STUB_LOG="$log" \
	STUB_INVALID_PLIST=1 \
	bash "$finalizer" "$app" "$identity" >"$tmp/case3b.out" 2>&1; then
	fail "case3b expected non-zero exit on invalid plist"
fi
assert_not_contains "$(cat "$log")" "codesign --force" "case3b must not re-sign without entitlements"
echo "PASS 3b: fail closed on invalid plist"

# 3c. Fail closed when plutil -remove leaves get-task-allow in place.
make_mock_app "$app" 1 0
log="$tmp/case3c.log"
: >"$log"
if env -i PATH="$tmp/stub:/usr/bin:/bin" HOME="$tmp/home" TMPDIR="$tmp/tmp" STUB_LOG="$log" \
	STUB_PLUTIL_KEEP_KEY=1 \
	bash "$finalizer" "$app" "$identity" >"$tmp/case3c.out" 2>&1; then
	fail "case3c expected non-zero exit when get-task-allow survives plutil -remove"
fi
assert_contains "$(cat "$tmp/case3c.out")" "get-task-allow" "case3c diagnostic mentions get-task-allow"
assert_not_contains "$(cat "$log")" "codesign --force" "case3c must not re-sign with get-task-allow present"
echo "PASS 3c: fail closed when get-task-allow remains"

# 4. Input validation (exit 2).
expect_exit_2() {
	local label="$1"
	shift
	local ec=0
	env -i PATH="$tmp/stub:/usr/bin:/bin" HOME="$tmp/home" TMPDIR="$tmp/tmp" STUB_LOG="$tmp/case4.log" \
		bash "$finalizer" "$@" >"$tmp/case4.out" 2>&1 || ec=$?
	assert_eq "2" "$ec" "$label"
}
: >"$tmp/case4.log"
expect_exit_2 "case4 no args"
expect_exit_2 "case4 one arg" "$app"
expect_exit_2 "case4 four args" "$app" "$identity" "$explicit_ents" "extra"
expect_exit_2 "case4 missing app dir" "$tmp/does-not-exist.app" "$identity"
expect_exit_2 "case4 empty identity" "$app" ""
expect_exit_2 "case4 ad-hoc identity" "$app" "-"
expect_exit_2 "case4 empty entitlements arg" "$app" "$identity" ""
expect_exit_2 "case4 missing entitlements file" "$app" "$identity" "$tmp/missing.plist"
echo "PASS 4: input validation (exit 2)"

# 5. Missing Sparkle helper fails closed.
make_mock_app "$app" 1 1
log="$tmp/case5.log"
: >"$log"
if env -i PATH="$tmp/stub:/usr/bin:/bin" HOME="$tmp/home" TMPDIR="$tmp/tmp" STUB_LOG="$log" \
	bash "$finalizer" "$app" "$identity" >"$tmp/case5.out" 2>&1; then
	fail "case5 expected non-zero exit when Autoupdate is missing"
fi
assert_contains "$(cat "$tmp/case5.out")" "Autoupdate" "case5 mentions missing Autoupdate"
echo "PASS 5: missing Sparkle helper fails closed"

# 6. Post-sign verification failures with explicit diagnostics.
make_mock_app "$app" 1 0
expect_verify_fail() {
	local label="$1" env_pair="$2" needle="$3"
	log="$tmp/case6.log"
	: >"$log"
	if env -i PATH="$tmp/stub:/usr/bin:/bin" HOME="$tmp/home" TMPDIR="$tmp/tmp" STUB_LOG="$log" \
		"$env_pair" bash "$finalizer" "$app" "$identity" >"$tmp/case6.out" 2>&1; then
		fail "$label expected failure"
	fi
	assert_contains "$(cat "$tmp/case6.out")" "$needle" "$label diagnostic"
}
expect_verify_fail "case6a host missing TeamIdentifier" "STUB_HOST_MISSING_TEAM=1" "TeamIdentifier"
expect_verify_fail "case6b host ad-hoc" "STUB_HOST_ADHOC=1" "ad-hoc"
expect_verify_fail "case6c helper ad-hoc" "STUB_HELPER_ADHOC_MATCH=Autoupdate" "ad-hoc"
expect_verify_fail "case6d helper not set" "STUB_HELPER_NOTSET_MATCH=Installer.xpc" "not set"
expect_verify_fail "case6e helper team mismatch" "STUB_HELPER_BAD_TEAM_MATCH=Updater.app" "TeamIdentifier"
expect_verify_fail "case6f framework team mismatch" "STUB_HELPER_BAD_TEAM_MATCH=Sparkle.framework" "TeamIdentifier"
echo "PASS 6: post-sign verification failures"

# 7. Missing Sparkle.framework still signs aux + main app and verifies host.
make_mock_app "$app" 0 0
log="$tmp/case7.log"
: >"$log"
env -i PATH="$tmp/stub:/usr/bin:/bin" HOME="$tmp/home" TMPDIR="$tmp/tmp" STUB_LOG="$log" \
	bash "$finalizer" "$app" "$identity" >"$tmp/case7.out" 2>&1
assert_contains "$(cat "$log")" "gancho-cli" "case7 signs gancho-cli"
assert_contains "$(cat "$log")" "--sign $identity $app" "case7 signs main app"
assert_not_contains "$(cat "$log")" "Sparkle.framework" "case7 skips Sparkle when absent"
echo "PASS 7: missing Sparkle.framework"

# 8. Isolated temp-repo integration tests for scripts/package-macos-zip.sh.
repo="$tmp/repo"
mkdir -p "$repo/scripts"
git init -q "$repo"
cp "$root/scripts/package-macos-zip.sh" "$repo/scripts/"
cp "$root/scripts/finalize-app-signing.sh" "$repo/scripts/"
chmod +x "$repo/scripts/package-macos-zip.sh" "$repo/scripts/finalize-app-signing.sh"

cat >"$repo/scripts/fetch-sparkle.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'fetch-sparkle.sh\n' >>"$STUB_LOG"
STUB
chmod +x "$repo/scripts/fetch-sparkle.sh"

cat >"$repo/scripts/check-cli-signature.py" <<'STUB'
#!/usr/bin/env python3
import os, sys
with open(os.environ["STUB_LOG"], "a", encoding="utf-8") as f:
    f.write("check-cli-signature.py " + " ".join(sys.argv[1:]) + "\n")
STUB
chmod +x "$repo/scripts/check-cli-signature.py"

# 8a. Signed ZIP run: strict execution order, no xcrun, ZIP + .sha256 created.
log="$tmp/case8a.log"
: >"$log"
(
	cd "$repo"
	env -i PATH="$tmp/stub:/usr/bin:/bin" HOME="$tmp/home" TMPDIR="$tmp/tmp" \
		STUB_LOG="$log" \
		VERSION=1.0.0 \
		OUTPUT_DIR="$repo/dist" \
		DERIVED_DATA="$repo/build/release-macos" \
		RESULT_BUNDLE="$repo/build/release-macos.xcresult" \
		CODE_SIGN_IDENTITY="$identity" \
		bash scripts/package-macos-zip.sh >"$tmp/case8a.out" 2>&1
)
assert_before "$log" "codesign --force --options runtime --timestamp --identifier com.johnny4young.gancho.cli" "check-cli-signature.py" "case8a finalizer before check-cli-signature"
assert_before "$log" "check-cli-signature.py" "codesign --verify --deep --strict" "case8a check-cli-signature before verify"
verify_line="$(line_of "$log" "codesign --verify --deep --strict")"
zip_display_line="$(grep -nF -- "codesign --display --verbose=2" "$log" | tail -n1 | cut -d: -f1 || true)"
ditto_line="$(line_of "$log" "ditto -c -k --keepParent")"
if [ -z "$verify_line" ] || [ -z "$zip_display_line" ] || [ "$verify_line" -ge "$zip_display_line" ]; then
	fail "case8a verify before zip display (got lines '$verify_line' and '$zip_display_line')"
fi
if [ -z "$zip_display_line" ] || [ -z "$ditto_line" ] || [ "$zip_display_line" -ge "$ditto_line" ]; then
	fail "case8a zip display before ditto (got lines '$zip_display_line' and '$ditto_line')"
fi
assert_not_contains "$(cat "$tmp/case8a.out")" "xcrun must not be called" "case8a xcrun not called"
[ -f "$repo/dist/Gancho-1.0.0.zip" ] || fail "case8a missing ZIP"
[ -f "$repo/dist/Gancho-1.0.0.zip.sha256" ] || fail "case8a missing ZIP sha256"
echo "PASS 8a: signed package-macos-zip.sh integration"

# 8b. Finalizer failure prevents ZIP creation.
log="$tmp/case8b.log"
: >"$log"
rm -rf "$repo/dist"
if (
	cd "$repo"
	env -i PATH="$tmp/stub:/usr/bin:/bin" HOME="$tmp/home" TMPDIR="$tmp/tmp" \
		STUB_LOG="$log" \
		STUB_OMIT_AUTOUPDATE=1 \
		VERSION=1.0.0 \
		OUTPUT_DIR="$repo/dist" \
		DERIVED_DATA="$repo/build/release-macos" \
		RESULT_BUNDLE="$repo/build/release-macos.xcresult" \
		CODE_SIGN_IDENTITY="$identity" \
		bash scripts/package-macos-zip.sh >"$tmp/case8b.out" 2>&1
); then
	fail "case8b expected non-zero exit when Autoupdate is omitted"
fi
[ ! -e "$repo/dist/Gancho-1.0.0.zip" ] || fail "case8b must not create ZIP on failure"
echo "PASS 8b: signed package-macos-zip.sh fails closed"

# 8c. Unsigned ZIP run under poisoned parent environment.
log="$tmp/case8c.log"
: >"$log"
rm -rf "$repo/dist" "$tmp/do-not-touch-out" "$tmp/do-not-touch-dd"
(
	export MACOS_NOTARY_KEYCHAIN_PROFILE="fake"
	export MACOS_NOTARY_KEY_P8="/nonexistent"
	export CODE_SIGN_IDENTITY="Developer ID Application: Leaked (LEAK123456)"
	export OUTPUT_DIR="$tmp/do-not-touch-out"
	export DERIVED_DATA="$tmp/do-not-touch-dd"
	cd "$repo"
	env -i PATH="$tmp/stub:/usr/bin:/bin" HOME="$tmp/home" TMPDIR="$tmp/tmp" \
		STUB_LOG="$log" \
		VERSION=1.0.0 \
		OUTPUT_DIR="$repo/dist" \
		DERIVED_DATA="$repo/build/release-macos" \
		RESULT_BUNDLE="$repo/build/release-macos.xcresult" \
		bash scripts/package-macos-zip.sh >"$tmp/case8c.out" 2>&1
)
assert_not_contains "$(cat "$log")" "codesign --force" "case8c unsigned must not run finalizer"
assert_not_contains "$(cat "$log")" "check-cli-signature.py" "case8c unsigned must not run check-cli-signature"
assert_not_contains "$(cat "$tmp/case8c.out")" "xcrun must not be called" "case8c unsigned must not call xcrun"
[ ! -e "$tmp/do-not-touch-out" ] || fail "case8c touched poisoned OUTPUT_DIR"
[ ! -e "$tmp/do-not-touch-dd" ] || fail "case8c touched poisoned DERIVED_DATA"
[ -f "$repo/dist/Gancho-1.0.0.zip" ] || fail "case8c missing unsigned ZIP"
echo "PASS 8c: unsigned package-macos-zip.sh isolated"

# 9. package-macos-dmg.sh wiring check.
# shellcheck disable=SC2016
dmg_call='./scripts/finalize-app-signing.sh "$APP_PATH" "$CODE_SIGN_IDENTITY" "$RESOLVED_ENTITLEMENTS"'
if ! grep -Fq -- "$dmg_call" "$root/scripts/package-macos-dmg.sh"; then
	fail "case9 package-macos-dmg.sh must invoke: $dmg_call"
fi
echo "PASS 9: package-macos-dmg.sh wiring"

printf 'PASS: all finalize-app-signing tests passed\n'
