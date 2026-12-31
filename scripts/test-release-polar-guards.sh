#!/usr/bin/env bash
# Regression tests for Polar configuration guards in package-macos-dmg.sh and qa-release.sh.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/gancho-polar-guards.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fail() {
	printf '✗ %s\n' "$1" >&2
	exit 1
}

pass() {
	printf '✓ %s\n' "$1"
}

run_dmg_guard() {
	local org="$1"
	local benefit="$2"
	local url="$3"
	local out_file="$4"
	local status=0
	env \
		REQUIRE_PRODUCTION_RELEASE=1 \
		CODE_SIGN_IDENTITY="Developer ID Application: Test (TEAM123456)" \
		MACOS_SIGN_TEAM_ID="TEAM123456" \
		MACOS_PROVISIONING_PROFILE="$tmp/missing.provisionprofile" \
		GANCHO_LICENSE_SIGNING_KEY="" \
		GANCHO_POLAR_ORGANIZATION_ID="$org" \
		GANCHO_POLAR_BENEFIT_ID="$benefit" \
		GANCHO_POLAR_CHECKOUT_URL="$url" \
		/bin/bash "$repo_root/scripts/package-macos-dmg.sh" >"$out_file" 2>&1 || status=$?
	return "$status"
}

expect_dmg_reject() {
	local label="$1"
	local org="$2"
	local benefit="$3"
	local url="$4"
	local expected_error="$5"
	local out="$tmp/dmg.out"
	if run_dmg_guard "$org" "$benefit" "$url" "$out"; then
		cat "$out" >&2
		fail "package-macos-dmg.sh unexpectedly passed: $label"
	fi
	if ! grep -Fq -- "$expected_error" "$out"; then
		cat "$out" >&2
		fail "package-macos-dmg.sh ($label) did not emit '$expected_error'"
	fi
	pass "package-macos-dmg.sh rejects $label"
}

expect_dmg_reject \
	"missing organization id" \
	"" "benefit-123" "https://buy.polar.sh/polar_cl_test" \
	"production release requires GANCHO_POLAR_ORGANIZATION_ID"

expect_dmg_reject \
	"whitespace-only organization id" \
	"   " "benefit-123" "https://buy.polar.sh/polar_cl_test" \
	"production release requires GANCHO_POLAR_ORGANIZATION_ID"

expect_dmg_reject \
	"missing benefit id" \
	"org-123" "" "https://buy.polar.sh/polar_cl_test" \
	"production release requires GANCHO_POLAR_BENEFIT_ID"

expect_dmg_reject \
	"missing checkout url" \
	"org-123" "benefit-123" "" \
	"production release requires GANCHO_POLAR_CHECKOUT_URL"

expect_dmg_reject \
	"unexpanded \$(...) organization id" \
	"\$(GANCHO_POLAR_ORGANIZATION_ID)" "benefit-123" "https://buy.polar.sh/polar_cl_test" \
	"GANCHO_POLAR_ORGANIZATION_ID contains unexpanded build setting syntax"

expect_dmg_reject \
	"unexpanded \${...} benefit id" \
	"org-123" "\${GANCHO_POLAR_BENEFIT_ID}" "https://buy.polar.sh/polar_cl_test" \
	"GANCHO_POLAR_BENEFIT_ID contains unexpanded build setting syntax"

expect_dmg_reject \
	"unexpanded checkout url" \
	"org-123" "benefit-123" "https://buy.polar.sh/\${CHECKOUT_SLUG}" \
	"GANCHO_POLAR_CHECKOUT_URL contains unexpanded build setting syntax"

expect_dmg_reject \
	"http checkout url" \
	"org-123" "benefit-123" "http://buy.polar.sh/polar_cl_test" \
	"GANCHO_POLAR_CHECKOUT_URL must start with https://"

expect_dmg_reject \
	"hostless https checkout url" \
	"org-123" "benefit-123" "https://" \
	"GANCHO_POLAR_CHECKOUT_URL must include a host"

# Valid Polar vars should pass the Polar guard and reach the provisioning profile check.
expect_dmg_reject \
	"reaches profile check once Polar vars are valid" \
	"org-123" "benefit-123" "https://buy.polar.sh/polar_cl_test" \
	"provisioning profile not found"

make_mock_app() {
	local dir="$1"
	local org="$2"
	local benefit="$3"
	local url="$4"
	local include_polar="$5"
	local app="$dir/Gancho.app"
	rm -rf "$app"
	mkdir -p "$app/Contents/MacOS"
	printf '#!/bin/sh\nexit 0\n' >"$app/Contents/MacOS/Gancho"
	chmod +x "$app/Contents/MacOS/Gancho"

	local polar_xml=""
	if [ "$include_polar" = "1" ]; then
		polar_xml="
	<key>GanchoPolarOrganizationID</key>
	<string>${org}</string>
	<key>GanchoPolarBenefitID</key>
	<string>${benefit}</string>
	<key>GanchoPolarCheckoutURL</key>
	<string>${url}</string>"
	fi

	cat >"$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key>
	<string>Gancho</string>
	<key>CFBundleIdentifier</key>
	<string>com.johnny4young.gancho</string>
	<key>CFBundleShortVersionString</key>
	<string>0.12.0</string>
	<key>CFBundleVersion</key>
	<string>24</string>
	<key>LSUIElement</key>
	<true/>${polar_xml}
</dict>
</plist>
EOF
	printf '%s' "$app"
}

run_qa() {
	local app="$1"
	local req_polar="$2"
	local req_prod="$3"
	local out_file="$4"
	local status=0
	env \
		REQUIRE_POLAR_CONFIG="$req_polar" \
		REQUIRE_PRODUCTION_RELEASE="$req_prod" \
		REQUIRE_SYNC_ENTITLEMENTS=0 \
		SKIP_FLOOR_LINK_CHECK=1 \
		/bin/bash "$repo_root/scripts/qa-release.sh" "$app" >"$out_file" 2>&1 || status=$?
	return "$status"
}

expect_qa_fail() {
	local label="$1"
	local app="$2"
	local req_polar="$3"
	local req_prod="$4"
	local expected_text="$5"
	local out="$tmp/qa.out"
	local status=0
	run_qa "$app" "$req_polar" "$req_prod" "$out" || status=$?
	if [ "$status" -ne 3 ]; then
		cat "$out" >&2
		fail "qa-release.sh ($label) expected exit 3, got $status"
	fi
	if ! grep -Fq -- "$expected_text" "$out"; then
		cat "$out" >&2
		fail "qa-release.sh ($label) missing '$expected_text'"
	fi
	pass "qa-release.sh fails on $label"
}

expect_qa_pass() {
	local label="$1"
	local app="$2"
	local req_polar="$3"
	local req_prod="$4"
	local expected_text="$5"
	local out="$tmp/qa.out"
	if ! run_qa "$app" "$req_polar" "$req_prod" "$out"; then
		cat "$out" >&2
		fail "qa-release.sh ($label) unexpectedly failed"
	fi
	if ! grep -Fq -- "$expected_text" "$out"; then
		cat "$out" >&2
		fail "qa-release.sh ($label) missing '$expected_text'"
	fi
	pass "qa-release.sh passes for $label"
}

app_missing="$(make_mock_app "$tmp/missing" "" "" "" 0)"
expect_qa_fail "missing Polar keys (REQUIRE_POLAR_CONFIG=1)" "$app_missing" 1 0 \
	"GanchoPolarOrganizationID is missing or empty in Info.plist"

app_empty="$(make_mock_app "$tmp/empty" "" "" "" 1)"
expect_qa_fail "empty Polar keys (REQUIRE_POLAR_CONFIG=1)" "$app_empty" 1 0 \
	"GanchoPolarOrganizationID is missing or empty in Info.plist"
expect_qa_fail "empty Polar keys (REQUIRE_PRODUCTION_RELEASE=1)" "$app_empty" 0 1 \
	"GanchoPolarBenefitID is missing or empty in Info.plist"
if command -v otool >/dev/null 2>&1 && command -v lipo >/dev/null 2>&1; then
	expected_floor_msg="Mach-O linkage violates the macOS 15.0 floor"
else
	expected_floor_msg="otool and lipo are required to verify deployment-floor linkage"
fi
expect_qa_fail "floor-link check still runs when REQUIRE_PRODUCTION_RELEASE=1 despite SKIP_FLOOR_LINK_CHECK=1" "$app_empty" 0 1 \
	"$expected_floor_msg"
expect_qa_pass "unsigned dev app with empty Polar keys emits warning only" "$app_empty" 0 0 \
	"GanchoPolarOrganizationID is missing or empty in Info.plist (development artifact only)"

app_unexpanded="$(make_mock_app "$tmp/unexpanded" "\${GANCHO_POLAR_ORGANIZATION_ID}" "\$(GANCHO_POLAR_BENEFIT_ID)" "https://buy.polar.sh/polar_cl_test" 1)"
expect_qa_fail "unexpanded Polar keys" "$app_unexpanded" 1 0 \
	"GanchoPolarOrganizationID contains unexpanded build setting syntax"

app_http="$(make_mock_app "$tmp/http" "org-123" "benefit-123" "http://buy.polar.sh/polar_cl_test" 1)"
expect_qa_fail "non-https checkout url" "$app_http" 1 0 \
	"GanchoPolarCheckoutURL must start with https://"

app_valid="$(make_mock_app "$tmp/valid" "org-123" "benefit-123" "https://buy.polar.sh/polar_cl_test" 1)"
expect_qa_pass "valid Polar keys (REQUIRE_POLAR_CONFIG=1)" "$app_valid" 1 0 \
	"GanchoPolarCheckoutURL is configured"

printf '✓ release Polar guard tests passed\n'
