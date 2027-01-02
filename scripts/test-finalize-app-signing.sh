#!/usr/bin/env bash
# macOS self-test for finalize-app-signing.sh and the signed ZIP path that calls it.
# Real codesign and plutil run on a throwaway bundle; the shim only swaps the identity
# for an ad-hoc one and reports TESTTEAM for what was signed with that identity.
set -euo pipefail
# Start over without the caller's build, signing and git variables.
[ "${CLEAN_ENV:-}" = 1 ] \
	|| exec env -i CLEAN_ENV=1 PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="${TMPDIR:-/tmp}" /bin/bash "$0"

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/gancho-signing-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/tmpdir" "$tmp/repo/scripts"
export FIXTURE="$tmp/Fixture.app" SIGNED="$tmp/signed" IDENTITY="Test Identity" PATH="$tmp/bin:$PATH"

fail() { echo "test-finalize-app-signing: $*" >&2; [ ! -s "$tmp/out" ] || cat "$tmp/out" >&2; exit 1; }

cat >"$tmp/bin/codesign" <<'SHIM'
#!/bin/bash
set -o pipefail
args=() signing=0
for arg in "$@"; do
	case "$arg" in
		"$IDENTITY") args+=(-); signing=1 ;;
		--timestamp) ;;
		*) args+=("$arg") ;;
	esac
done
if [ "$signing" = 1 ]; then
	/usr/bin/codesign "${args[@]}" || exit
	# A code object's hash identifies it however its path is spelled.
	/usr/bin/codesign -d --verbose=3 "$arg" 2>&1 | grep '^CDHash=' >>"$SIGNED"
elif [[ " $* " == *" --verbose=2 "* && " $* " == *" --display "* ]]; then
	hash="$(/usr/bin/codesign -d --verbose=3 "$arg" 2>&1 | grep '^CDHash=')"
	team="not set"
	grep -qx "$hash" "$SIGNED" && team=TESTTEAM
	[ "$(basename "$arg")" != "${OTHER_TEAM_FOR:-}" ] || team=OTHERTEAM
	/usr/bin/codesign "$@" 2>&1 | sed "s/^TeamIdentifier=.*/TeamIdentifier=$team/"
else
	/usr/bin/codesign "$@"
fi
SHIM
chmod +x "$tmp/bin/codesign"

# A bundle as `xcodebuild build` leaves it: get-task-allow everywhere, ad-hoc Sparkle helpers.
ents() {
	printf '<plist version="1.0"><dict><key>com.apple.security.get-task-allow</key><true/>'
	printf '<key>com.example.keep</key><true/></dict></plist>'
}
ents >"$tmp/debug.plist"
bundle() { # <bundle> <contents dir> <executable>
	mkdir -p "$1/$2"
	cp /usr/bin/true "$1/$2/$3"
}
info_plist() { # <path> <executable> <package type>
	plutil -create xml1 "$1"
	plutil -insert CFBundleExecutable -string "$2" "$1"
	plutil -insert CFBundleIdentifier -string "com.example.$2" "$1"
	plutil -insert CFBundlePackageType -string "$3" "$1"
}
sparkle="$FIXTURE/Contents/Frameworks/Sparkle.framework"
version="$sparkle/Versions/B"
bundle "$FIXTURE" Contents/MacOS Gancho
info_plist "$FIXTURE/Contents/Info.plist" Gancho APPL
cp /usr/bin/true "$FIXTURE/Contents/MacOS/gancho-cli"
mkdir -p "$version/Resources"
cp /usr/bin/true "$version/Sparkle"
cp /usr/bin/true "$version/Autoupdate"
info_plist "$version/Resources/Info.plist" Sparkle FMWK
for helper in Updater.app XPCServices/Downloader.xpc XPCServices/Installer.xpc; do
	name="$(basename "${helper%.*}")"
	bundle "$version/$helper" Contents/MacOS "$name"
	info_plist "$version/$helper/Contents/Info.plist" "$name" APPL
done
ln -s B "$sparkle/Versions/Current"
for link in Autoupdate Resources Sparkle Updater.app XPCServices; do
	ln -s "Versions/Current/$link" "$sparkle/$link"
done
for item in "$version"/XPCServices/*.xpc "$version/Autoupdate" "$version/Updater.app" "$sparkle" \
	"$FIXTURE/Contents/MacOS/gancho-cli" "$FIXTURE"; do
	/usr/bin/codesign --force --sign - --entitlements "$tmp/debug.plist" "$item" 2>/dev/null
done

app="$tmp/Gancho.app"
finalize() {
	TMPDIR="$tmp/tmpdir" "$root/scripts/finalize-app-signing.sh" "$@" >"$tmp/out" 2>&1
}
reset_app() {
	rm -rf "$app"
	cp -R "$FIXTURE" "$app"
	: >"$SIGNED"
}
expect_failure() { # <message> <command...>
	local message="$1"
	shift
	if "$@"; then fail "expected a failure: $message"; fi
	grep -qF -- "$message" "$tmp/out" || fail "expected the error: $message"
	[ -z "$(ls -A "$tmp/tmpdir")" ] || fail "temporary files left behind after: $message"
}
entitlements_of() { /usr/bin/codesign -d --entitlements - --xml "$1" 2>/dev/null; }

for explicit in "" "$tmp/app.plist"; do
	reset_app
	printf '<plist version="1.0"><dict><key>com.example.explicit</key><true/></dict></plist>' >"$tmp/app.plist"
	# A profile is data even when it was downloaded with an executable mode.
	install -m 755 /dev/null "$app/Contents/embedded.provisionprofile"
	finalize "$app" "$IDENTITY" ${explicit:+"$explicit"} || fail "a complete bundle must sign"
	/usr/bin/codesign --verify --deep --strict "$app" || fail "the bundle was not sealed inside-out"
	expected=com.example.keep
	[ -z "$explicit" ] || expected=com.example.explicit
	grep -q "$expected" <<<"$(entitlements_of "$app")" || fail "the app lost $expected"
	grep -q com.example.keep <<<"$(entitlements_of "$app/Contents/MacOS/gancho-cli")" \
		|| fail "the CLI lost its entitlements"
	grep -qx 'Identifier=com.johnny4young.gancho.cli' \
		<<<"$(/usr/bin/codesign -dv "$app/Contents/MacOS/gancho-cli" 2>&1)" || fail "the CLI identifier is wrong"
	[ -z "$(ls -A "$tmp/tmpdir")" ] || fail "temporary files left behind after success"
done

expect_failure "usage:" finalize
expect_failure "usage:" finalize "$app" ""
expect_failure "usage:" finalize "$app" -
expect_failure "usage:" finalize "$tmp/Missing.app" "$IDENTITY"
: >"$tmp/empty.plist"
expect_failure "usage:" finalize "$app" "$IDENTITY" "$tmp/empty.plist"

reset_app
expect_failure "still has get-task-allow" finalize "$app" "$IDENTITY" "$tmp/debug.plist"
reset_app
/usr/bin/codesign --remove-signature "$app/Contents/MacOS/gancho-cli"
expect_failure "could not read entitlements" finalize "$app" "$IDENTITY"
reset_app
rm -rf "$app/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate"
expect_failure "Autoupdate: No such file" finalize "$app" "$IDENTITY"
reset_app
cp "$version/Autoupdate" "$app/Contents/Frameworks/Sparkle.framework/Versions/B/NewHelper"
expect_failure "NewHelper has team 'not set'" finalize "$app" "$IDENTITY"
reset_app
install -m 644 "$version/Autoupdate" "$app/Contents/Frameworks/libExtra.dylib"
expect_failure "libExtra.dylib has team 'not set'" finalize "$app" "$IDENTITY"
reset_app
rm -rf "$app/Contents/Frameworks" "$app/Contents/MacOS/gancho-cli"
printf '#!/bin/sh\n' >"$app/Contents/MacOS/Gancho"
/usr/bin/codesign --force --sign - "$app" 2>/dev/null
expect_failure "no Mach-O file found" finalize "$app" "$IDENTITY"
reset_app
expect_failure "Updater has team 'OTHERTEAM'" env OTHER_TEAM_FOR=Updater bash -c \
	'TMPDIR="$1" "$2" "$3" "$IDENTITY" >"$4" 2>&1' _ "$tmp/tmpdir" "$root/scripts/finalize-app-signing.sh" "$app" "$tmp/out"

# The signed ZIP path, with the build, the download and notarization stubbed.
git init -q "$tmp/repo"
cp "$root/scripts/package-macos-zip.sh" "$root/scripts/finalize-app-signing.sh" "$tmp/repo/scripts"
printf '#!/bin/sh\n' | tee "$tmp/repo/scripts/fetch-sparkle.sh" >"$tmp/bin/xcodegen"
printf '' >"$tmp/repo/scripts/check-cli-signature.py"
printf '#!/bin/sh\necho "notary unavailable" >&2\nexit 1\n' >"$tmp/bin/xcrun"
cat >"$tmp/bin/xcodebuild" <<'SHIM'
#!/bin/sh
mkdir -p dd/Build/Products/Release
cp -R "$FIXTURE" dd/Build/Products/Release/Gancho.app
SHIM
chmod +x "$tmp"/bin/* "$tmp/repo/scripts/fetch-sparkle.sh"
package_zip() { # [NAME=value...]
	: >"$SIGNED"
	(cd "$tmp/repo" && env TMPDIR="$tmp/tmpdir" VERSION=1 DERIVED_DATA=dd "$@" \
		CODE_SIGN_IDENTITY="$IDENTITY" bash scripts/package-macos-zip.sh) >"$tmp/out" 2>&1
}
package_zip UNUSED= || fail "a signed ZIP must package"
grep -q "signed by team TESTTEAM" "$tmp/out" || fail "the signed ZIP skipped the finalizer"
[ -s "$tmp/repo/dist/Gancho-1.zip" ] || fail "the ZIP is missing"
expect_failure "notary unavailable" package_zip MACOS_NOTARY_KEYCHAIN_PROFILE=test
[ ! -e "$tmp/repo/dist/Gancho-1.zip" ] || fail "a rejected app must not be packaged"

echo "finalize-app-signing self-test passed"
