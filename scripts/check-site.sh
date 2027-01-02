#!/usr/bin/env bash
# Lightweight structural check for the static Cloudflare Pages site.
set -euo pipefail

repo_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
cd "$repo_root"

fail() {
	printf '✗ %s\n' "$1" >&2
	exit 1
}

[ -f site/index.html ] || fail "site/index.html is missing"
[ -f site/styles.css ] || fail "site/styles.css is missing"
[ -f site/assets/gancho-mark.svg ] || fail "site/assets/gancho-mark.svg is missing"
marketing_version="$(sed -nE 's/^[[:space:]]*MARKETING_VERSION:[[:space:]]*"?([^"[:space:]]+)"?.*/\1/p' project.yml | head -1)"
[ -n "$marketing_version" ] || fail "project.yml must declare MARKETING_VERSION"
release_asset="assets/v${marketing_version}-release.png"
[ -f "site/${release_asset}" ] \
	|| fail "site/${release_asset} is missing; every release needs current product evidence"

# The site is bilingual (ES default + EN toggle); it declares a lang and the
# data-lang marker that drives the in-page switcher.
grep -qE '<html lang="(es|en)"' site/index.html || fail "site/index.html must declare a lang"
grep -q 'data-lang=' site/index.html || fail "site/index.html must carry the bilingual data-lang marker"
grep -qi '<title>gancho' site/index.html || fail "site/index.html must set a gancho title"
grep -qi 'private by design' site/index.html || fail "site/index.html must carry the privacy-first product position"
grep -q 'CHANGELOG.md' site/index.html || fail "site/index.html must link release notes/changelog"
# site/rss.xml is generated from CHANGELOG.md at deploy time (not committed);
# prove the generator still produces a feed.
rss_tmp="$(mktemp)"
trap 'rm -f "$rss_tmp"' EXIT
node scripts/generate-rss.mjs --include-untagged --output "$rss_tmp" >/dev/null || fail "scripts/generate-rss.mjs failed to build the feed from CHANGELOG.md"
grep -q '<item>' "$rss_tmp" || fail "generated RSS feed has no items"
grep -Fq 'type="application/rss+xml"' site/index.html || fail "site/index.html must declare the RSS alternate feed link"
grep -Fq 'href="/rss.xml"' site/index.html || fail "site/index.html must link /rss.xml"
grep -Fq 'data-turnstile-site-key="__TURNSTILE_SITE_KEY__"' site/index.html \
	|| fail "site/index.html must include the Turnstile site-key placeholder"
grep -Fq '<div class="updates-card" id="updates">' site/index.html \
	|| fail "site/index.html must keep the signup card markup that pages.yml strips when no Turnstile key is set"
grep -Fq '<aside class="bundle-card" data-mac-bundle-card hidden' site/index.html \
	|| fail "site/index.html must keep the Mac bundle card hidden by default until pages.yml injects the Polar URL"
grep -Fq '.bundle-card[hidden] { display: none; }' site/index.html \
	|| fail "site/index.html must enforce display: none when .bundle-card is hidden"
grep -Fq 'data-mac-bundle-cta href="__POLAR_CHECKOUT_MAC_BUNDLE__"' site/index.html \
	|| fail "site/index.html must include the Mac bundle checkout placeholder"
grep -Fq 'data-polar-checkout href="https://github.com/johnny4young/gancho/releases/latest"' site/index.html \
	|| fail "site/index.html must include the Pro checkout placeholder that pages.yml replaces"
! grep -Eiq '<script[^>]+polar' site/index.html \
	|| fail "site/index.html must use direct Polar links, not a Polar embed script"
! grep -Eiq '<script[^>]+src="https://challenges\.cloudflare\.com/turnstile' site/index.html \
	|| fail "site/index.html must lazy-load Turnstile on interaction, not eagerly in markup"
grep -q 'property="og:image"' site/index.html || fail "site/index.html must set a social preview image"
grep -q 'name="twitter:card" content="summary_large_image"' site/index.html \
	|| fail "site/index.html must opt into a large social preview"
grep -Fq "src=\"${release_asset}\"" site/index.html \
	|| fail "site/index.html must render the current release screenshot"
grep -Fq "https://gancho.app/${release_asset}" site/index.html \
	|| fail "site/index.html must use the current release screenshot in social metadata"

# Keep release storytelling scannable: the current release leads, two recent
# milestones summarize product evolution, and the full archive is progressively
# disclosed in newest-first native details elements.
latest_line="$(grep -n 'id="latest-release"' site/index.html | head -1 | cut -d: -f1 || true)"
evolution_line="$(grep -n 'id="release-evolution"' site/index.html | head -1 | cut -d: -f1 || true)"
changelog_line="$(grep -n 'id="changelog"' site/index.html | head -1 | cut -d: -f1 || true)"
[ -n "$latest_line" ] && [ -n "$evolution_line" ] && [ -n "$changelog_line" ] \
	|| fail "site/index.html must include current, recent evolution, and changelog sections"
((latest_line < evolution_line && evolution_line < changelog_line)) \
	|| fail "release story must render current, then recent evolution, then changelog"
grep -q '<details class="release-detail" id="release-0-7-0">' site/index.html \
	|| fail "the release archive must use native progressive disclosure"
! grep -q 'class="log-row"' site/index.html \
	|| fail "the release archive must not render every version expanded"

previous_line=0
for release_id in \
	release-0-15-0 release-0-14-0 release-0-13-0 release-0-12-0 release-0-11-1 release-0-11-0 release-0-10-2 release-0-10-1 release-0-10-0 release-0-9-1 release-0-9-0 release-0-8-4 release-0-8-3 release-0-8-2 release-0-8-1 release-0-8-0 \
	release-0-7-0 release-0-6-0 release-0-5-0 release-0-4-1 release-0-4-0 \
	release-0-3-2 release-0-3-1 release-0-3-0 release-0-2-0 release-0-1-0; do
	release_line="$(grep -n "id=\"${release_id}\"" site/index.html | head -1 | cut -d: -f1 || true)"
	[ -n "$release_line" ] || fail "site/index.html is missing ${release_id}"
	((release_line > previous_line)) || fail "release archive must remain newest first"
	previous_line="$release_line"
done

# Every local image, stylesheet or font reference must resolve inside site/.
# This catches renamed files before Pages deploys a broken card or fallback type.
while IFS= read -r asset; do
	[ -f "site/${asset}" ] || fail "the site references missing ${asset}"
done < <(
	{
		grep -oE '(src|href)="(assets/[^"?]+|styles\.css)"' site/index.html
		grep -oE 'url\("assets/[^"?]+"\)' site/styles.css
	} | sed -E 's/^[^"]+"([^"]+)".*$/\1/' | sort -u
)
# Spanish is the default text in the HTML; every key used by that markup must
# have an English dictionary entry for the language toggle.
for attr in data-i18n data-i18n-placeholder data-i18n-alt data-i18n-aria data-i18n-title; do
	while IFS= read -r key; do
		[ -n "$key" ] || continue
		grep -Fq "\"${key}\":" site/index.html \
			|| fail "site/index.html is missing the English translation for ${key} (${attr})"
	done < <(grep -oE "${attr}=\"[^\"]+\"" site/index.html \
		| sed -E "s/${attr}=\"([^\"]+)\"/\\1/" \
		| sort -u)
done
# XML feeds declare standard XML namespace URIs using http:// (Sparkle in
# site/appcast.xml, Atom in site/rss.xml) — namespace identifiers, not network
# fetches. Allow those two; reject any other http:// URL outside SVG namespaces.
if grep -RIn --exclude='*.svg' 'http://' site \
	| grep -Evq 'www\.andymatuschak\.org/xml-namespaces/sparkle|www\.w3\.org/2005/Atom'; then
	fail "site/ must not use insecure http:// URLs (only Sparkle and Atom XML namespaces are allowed)"
fi
! grep -RIn 'TODO' site >/dev/null || fail "site/ contains TODO markers"

security_txt="site/.well-known/security.txt"
[ -f "$security_txt" ] || fail "${security_txt} is missing"
grep -Fxq 'Contact: mailto:asesordeprogramacion@gmail.com' "$security_txt" \
	|| fail "${security_txt} is missing the expected Contact line"
grep -Fxq 'Canonical: https://gancho.app/.well-known/security.txt' "$security_txt" \
	|| fail "${security_txt} is missing the expected Canonical line"
grep -Fxq 'Policy: https://github.com/johnny4young/gancho/blob/main/SECURITY.md' "$security_txt" \
	|| fail "${security_txt} is missing the expected Policy line"
grep -Fxq 'Preferred-Languages: en, es' "$security_txt" \
	|| fail "${security_txt} is missing the expected Preferred-Languages line"
python3 - "$security_txt" <<'PY' || fail "${security_txt} has a missing, malformed, or expired Expires timestamp"
import re, sys
from datetime import datetime, timezone

with open(sys.argv[1], encoding="utf-8") as handle:
    matches = re.findall(r"^Expires: (\S+)$", handle.read(), re.MULTILINE)
if len(matches) != 1:
    sys.exit(1)
raw = matches[0]
fmt = "%Y-%m-%dT%H:%M:%S.%fZ" if "." in raw else "%Y-%m-%dT%H:%M:%SZ"
try:
    expires = datetime.strptime(raw, fmt).replace(tzinfo=timezone.utc)
except ValueError:
    sys.exit(1)
if expires <= datetime.now(timezone.utc):
    sys.exit(1)
PY

./scripts/check-product-truth.sh
node --test scripts/check-site-contrast.test.mjs >&2
node --test scripts/generate-rss.test.mjs >&2

printf '✓ site/ structural checks passed\n'
