#!/usr/bin/env bash
# Fail when public product claims drift from source-controlled contracts.
set -euo pipefail

repo_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
cd "$repo_root"

fail() {
	printf '✗ %s\n' "$1" >&2
	exit 1
}

require_literal() {
	local file="$1"
	local literal="$2"
	grep -Fq -- "$literal" "$file" || fail "$file is missing required claim: $literal"
}

require_literal_count() {
	local file="$1"
	local literal="$2"
	local expected="$3"
	local actual
	actual="$(grep -Fc -- "$literal" "$file" || true)"
	[[ "$actual" == "$expected" ]] \
		|| fail "$file must contain '$literal' on exactly $expected lines (found $actual)"
}

forbid_regex() {
	local file="$1"
	local pattern="$2"
	if grep -Eiq -- "$pattern" "$file"; then
		fail "$file contains a forbidden or stale claim matching: $pattern"
	fi
}

require_literal project.yml 'macOS: "15.0"'
require_literal project.yml 'iOS: "26.0"'
# Publication is independent of MARKETING_VERSION. The README names the verified
# public tag; its retained release notes define that download's supported floor.
published_version="$(sed -nE 's/^\*\*Status: public v([0-9]+\.[0-9]+\.[0-9]+);.*/\1/p' README.md)"
[[ -n "$published_version" ]] || fail "README must name the verified published version"
published_notes="docs/releases/v${published_version}.md"
[[ -f "$published_notes" ]] || fail "published release notes are missing"
published_floor="$(sed -nE 's/^Gancho requires macOS ([0-9.]+) or later.*/\1/p' "$published_notes")"
[[ -n "$published_floor" ]] || fail "published release notes must state their macOS floor"
require_literal site/index.html "data-i18n=\"hero.f1\">macOS ${published_floor}+ · iOS/iPadOS: aún no disponible"
require_literal site/index.html "\"hero.f1\": \"macOS ${published_floor}+ · iOS/iPadOS: not yet available\""
require_literal_count site/index.html '$19.99' 2
require_literal site/index.html 'data-i18n="pro.regular">$25'
require_literal site/index.html '"pro.regular": "$25"'
require_literal site/index.html '15 de marzo de 2027'
require_literal site/index.html 'March 15, 2027'
require_literal site/index.html 'Licencia Pro perpetua + 1 año de actualizaciones incluidas'
require_literal site/index.html 'Perpetual Pro license + 1 year of included updates'
require_literal Apps/GanchoMac/PaywallView.swift 'Perpetual Pro license + 1 year of included updates.'
require_literal Apps/GanchoMac/PaywallView.swift 'Renewing after 12 months is optional; Pro and iCloud sync keep working.'
require_literal Apps/GanchoMac/PaywallView.swift 'Early Adopter price through March 15, 2027.'
require_literal site/index.html 'Renovar después de 12 meses es opcional: Pro y la sincronización iCloud siguen funcionando sin renovar.'
require_literal site/index.html 'Renewing after 12 months is optional: Pro and iCloud sync keep working without it.'
require_literal site/index.html 'las apps de iOS/iPadOS sin costo extra al salir'
require_literal site/index.html 'upcoming iOS/iPadOS apps at no extra cost'
# The offer copy must come down once the Early Adopter window has closed.
require_literal Packages/GanchoKit/Sources/GanchoKit/EarlyAdopterOffer.swift 'year: 2027, month: 3, day: 15'
offer_last_day="2027-03-15"
today="${GANCHO_TODAY:-$(date -u +%F)}"
if [[ "$today" > "$offer_last_day" ]]; then
	if grep -Fq 'data-i18n="pro.badge"' site/index.html \
		|| grep -Fq 'March 15, 2027' site/index.html \
		|| grep -Fq '15 de marzo de 2027' site/index.html; then
		fail "site/index.html still shows the Early Adopter offer after $offer_last_day"
	fi
fi
require_literal site/index.html 'data-i18n="pro.cta">Obtener Gancho Pro en Polar'
require_literal site/index.html 'data-polar-checkout href='
forbid_regex site/index.html 'lemonsqueezy\.com'
forbid_regex site/index.html 'pro.availability.*(Desde la app|In the app)|Check the current price in Settings'
require_literal docs/PRODUCT-TRUTH.md "GitHub release \`v${published_version}\`"
published_sha="$(sed -nE 's/^SHA-256: `([a-f0-9]{64})`.*/\1/p' "$published_notes")"
[[ -n "$published_sha" ]] || fail "published release notes must state the DMG checksum"
require_literal packaging/Casks/gancho.rb "version \"${published_version}\""
require_literal packaging/Casks/gancho.rb "sha256 \"${published_sha}\""
# A tag regenerates the tap cask from this template, changing only version and
# checksum, so its requirements must already describe the source version.
source_version="$(sed -nE 's/^[[:space:]]*MARKETING_VERSION:[[:space:]]*"?([0-9.]+)"?.*/\1/p' project.yml | head -1)"
source_notes="docs/releases/v${source_version}.md"
[[ -f "$source_notes" ]] || fail "source version release notes are missing"
source_floor="$(sed -nE 's/^Gancho requires macOS ([0-9.]+) or later.*/\1/p' "$source_notes")"
[[ -n "$source_floor" ]] || fail "source version release notes must state their macOS floor"
if [[ "$source_floor" == "15" || "$source_floor" == 15.* ]]; then
	require_literal packaging/Casks/gancho.rb 'depends_on macos: :sequoia'
	require_literal packaging/Casks/gancho.rb 'depends_on arch: :arm64'
	if [[ "$source_floor" == 15.[1-9]* ]]; then
		require_literal packaging/Casks/gancho.rb "Gancho requires macOS ${source_floor} or later."
	fi
else
	require_literal packaging/Casks/gancho.rb 'depends_on macos: :tahoe'
	require_literal packaging/Casks/gancho.rb 'depends_on arch: :arm64'
	forbid_regex packaging/Casks/gancho.rb 'macOS 15|:sequoia'
fi

require_literal README.md 'seven library products + a CLI'
require_literal README.md 'No analytics SDK and no usage events'
require_literal README.md 'short-prefix indexes'
require_literal docs/SECURITY-MODEL.md 'Gancho links no analytics SDK'
require_literal docs/PRODUCT-TRUTH.md '# Product truth contract'
require_literal docs/INTEGRATIONS.md '**Homebrew cask — published.**'
require_literal docs/INTEGRATIONS.md 'brew install --cask gancho'
require_literal docs/INTEGRATIONS.md '**VS Code Marketplace — not published.**'
require_literal docs/INTEGRATIONS.md '[gancho.app](https://gancho.app)'
require_literal site/index.html 'releases/latest'
require_literal site/index.html 'Boards with their own color and emoji'

library_count="$(grep -Ec '^[[:space:]]*\.library\(name:' Packages/GanchoKit/Package.swift)"
[[ "$library_count" == 7 ]] || fail "GanchoKit must expose exactly seven library products"
executable_count="$(grep -Ec '^[[:space:]]*\.executable\(name:' Packages/GanchoKit/Package.swift)"
[[ "$executable_count" == 1 ]] || fail "GanchoKit must expose exactly one executable product"

marketing_version="$({
	grep -E '^[[:space:]]*MARKETING_VERSION:' project.yml | head -1
} | sed -E 's/.*"?([0-9]+\.[0-9]+\.[0-9]+)"?.*/\1/')"
[[ -n "$marketing_version" ]] || fail "could not read MARKETING_VERSION"
release_series="${published_version%.*}"
require_literal README.md "**Source version: v${marketing_version}"
require_literal docs/PRODUCT-TRUTH.md "v${marketing_version}"
require_literal site/index.html "v${marketing_version}"
if [[ "$published_version" != "$marketing_version" ]]; then
	require_literal README.md "(unreleased)"
	require_literal "docs/releases/v${marketing_version}.md" '## Release verification'
	require_literal site/index.html "data-i18n=\"rel.kicker\">En preparación · v${marketing_version}"
	require_literal site/index.html "\"rel.kicker\": \"In preparation · v${marketing_version}\""
	forbid_regex README.md "published v${marketing_version//./\\.} DMG"
else
	forbid_regex README.md '\(unreleased\)'
	require_literal site/index.html "data-i18n=\"rel.kicker\">Disponible · v${published_version}"
	require_literal site/index.html "\"rel.kicker\": \"Available now · v${published_version}\""
fi
require_literal site/index.html "data-i18n=\"hero.badge\">Privado por diseño · versión pública ${release_series}"
require_literal site/index.html "\"hero.badge\": \"Private by design · public v${release_series}\""
require_literal site/index.html "Código fuente disponible bajo FSL-1.1-MIT · versión pública ${release_series}."
require_literal site/index.html "Source-available under FSL-1.1-MIT · public v${release_series}."
require_literal site/index.html "data-i18n=\"pro.free\">El DMG v${published_version} "
require_literal site/index.html "\"pro.free\": \"The v${published_version} DMG "
# The landing DMG size badges mirror the published appcast enclosure (decimal MB).
dmg_bytes="$(sed -nE "s|.*/v${published_version}/Gancho-${published_version}\.dmg\" length=\"([0-9]+)\".*|\1|p" site/appcast.xml)"
[[ "$dmg_bytes" =~ ^[0-9]+$ ]] || fail "site/appcast.xml must have one DMG length for v${published_version}"
dmg_size="$(awk -v b="$dmg_bytes" 'BEGIN { printf "%.1f MB", b / 1000000 }')"
require_literal_count site/index.html "<span data-dmg-size>${dmg_size}</span>" 3

# The app embeds Sparkle (Objective-C) and SQLCipher (C), so it is not pure Swift.
forbid_regex site/index.html '100 ?% (swift nativo|native swift)'
forbid_regex README.md 'eight library products'
forbid_regex README.md 'Status:.*pre-release'
forbid_regex docs/INTEGRATIONS.md 'publisher.*placeholder|confirming/registering that domain'
forbid_regex site/index.html 'macOS 14\+|iOS 17\+'
forbid_regex site/index.html 'Content never leaves your devices|El contenido nunca sale de tus dispositivos'
forbid_regex site/index.html 'floating HUD|HUD flotante|each ⌘V|cada ⌘V'
require_literal site/index.html '<h3 data-i18n="priv.c3.t">Sin analítica</h3>'
require_literal site/index.html '"priv.c3.t": "No analytics"'
forbid_regex site/index.html 'optional anonymous app diagnostics|diagnósticos anónimos de la app|>Diagnósticos opcionales<|>Optional diagnostics<|"Optional diagnostics"|"Diagnósticos opcionales"'
require_literal site/privacy/index.html 'Sin analítica'
require_literal site/privacy/index.html 'No analytics'
require_literal site/privacy/index.html 'LegacyAnalyticsCleanup'
forbid_regex site/privacy/index.html 'optional anonymous app diagnostics|diagnósticos anónimos de la app|>Diagnósticos opcionales<|>Optional diagnostics<|"Optional diagnostics"|"Diagnósticos opcionales"'
forbid_regex site/privacy/index.html 'Content never leaves your devices|El contenido nunca sale de tus dispositivos|100 ?% (swift nativo|native swift)|lemonsqueezy\.com'

# Internal planning labels are private and become stale quickly. Scan every
# tracked file; git grep skips binary payloads and the regex itself contains no
# concrete identifier.
private_id_pattern='(MKT|DB|UX|TRU|DOC|QLT|BUG|PERF|REL|ARC|SYNC|DEP|SEC|A11Y|IOS|MAC|DATA|AI|SYS|HAB|TEST)-[[:digit:]]{2}'
private_id_report="$(mktemp -t gancho-private-ids.XXXXXX)"
trap 'rm -f "$private_id_report"' EXIT
if git grep -nEI "$private_id_pattern" >"$private_id_report"; then
	cat "$private_id_report" >&2
	fail "tracked project prose contains private planning identifiers"
fi

printf '✓ product truth contract passed\n'
