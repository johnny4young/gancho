#!/usr/bin/env bash
# Generate the Sparkle appcast for the direct-download channel. Signs the DMG
# in dist/ with the EdDSA key (SPARKLE_EDDSA_PRIVATE_KEY in CI, the login
# Keychain locally) and writes the feed to site/appcast.xml; release.yml deploys
# it to GitHub Pages at the app's SUFeedURL.
#
# The <enclosure> URL points at the GitHub release asset for the matching tag,
# so upload the SAME dist/*.dmg to that release: the signature is over the DMG
# bytes, and rebuilding or re-signing it would invalidate the appcast.
set -euo pipefail

repo_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
cd "$repo_root"

# Ensure generate_appcast (and the framework) are present.
./scripts/fetch-sparkle.sh >/dev/null

OUTPUT_DIR="${OUTPUT_DIR:-dist}"
SITE_DIR="${SITE_DIR:-site}"
VERSION="${VERSION:-$(sed -nE 's/^[[:space:]]*MARKETING_VERSION:[[:space:]]*"?([0-9][0-9A-Za-z.-]*)"?[[:space:]]*$/\1/p' project.yml | head -n1)}"
DMG="$OUTPUT_DIR/Gancho-$VERSION.dmg"
TAG="${TAG:-v$VERSION}"
RELEASE_BASE="${RELEASE_BASE:-https://github.com/johnny4young/gancho/releases/download/$TAG/}"
PROJECT_LINK="${PROJECT_LINK:-https://johnny4young.github.io/gancho/}"

if [ ! -f "$DMG" ]; then
	echo "error: $DMG not found — run 'make package-dmg' first" >&2
	exit 1
fi

# generate_appcast signs every archive in the folder it scans, so stage only the
# DMG (dist/ also holds the App Store ZIP, which is not a Sparkle update).
work="$(mktemp -d -t gancho-appcast)"
feed_dir="$(mktemp -d -t gancho-appcast-feed)"
trap 'rm -rf "$work" "$feed_dir"' EXIT
cp "$DMG" "$work/"

# Generate into a copy of the feed (generate_appcast keeps its existing items)
# and replace site/appcast.xml only after the new item passes the checks below.
mkdir -p "$SITE_DIR"
feed="$feed_dir/appcast.xml"
[ ! -f "$SITE_DIR/appcast.xml" ] || cp "$SITE_DIR/appcast.xml" "$feed"
printf '==> Generating EdDSA-signed appcast for %s\n' "$(basename "$DMG")"
# CI signs with the EdDSA private key from a secret, fed on stdin via
# `--ed-key-file -` so it never touches disk or the log. Locally the key is read
# from the login Keychain (no flag, no secret juggling). Same script both ways.
if [ -n "${SPARKLE_EDDSA_PRIVATE_KEY:-}" ]; then
	printf '%s' "$SPARKLE_EDDSA_PRIVATE_KEY" | Vendor/bin/generate_appcast \
		--ed-key-file - \
		--download-url-prefix "$RELEASE_BASE" \
		--link "$PROJECT_LINK" \
		-o "$feed" \
		"$work"
else
	Vendor/bin/generate_appcast \
		--download-url-prefix "$RELEASE_BASE" \
		--link "$PROJECT_LINK" \
		-o "$feed" \
		"$work"
fi

# Sparkle infers both requirements from the bundle; without them an Intel or
# pre-15 Mac would be offered an update it cannot open.
python3 - "$feed" "$VERSION" <<'PY'
import sys
import xml.etree.ElementTree as ET
ns = {'sparkle': 'http://www.andymatuschak.org/xml-namespaces/sparkle'}
feed, version = sys.argv[1], sys.argv[2]
items = [i for i in ET.parse(feed).iter('item')
         if i.findtext('sparkle:shortVersionString', namespaces=ns) == version]
if not items:
    sys.exit(f'error: no appcast item for {version}')
minimum = (items[0].findtext('sparkle:minimumSystemVersion', namespaces=ns) or '').strip()
hardware = (items[0].findtext('sparkle:hardwareRequirements', namespaces=ns) or '').strip()
if minimum != '15.0' and not minimum.startswith('15.0.'):
    sys.exit(f'error: sparkle:minimumSystemVersion is {minimum!r}, expected 15.0')
if hardware != 'arm64':
    sys.exit(f'error: sparkle:hardwareRequirements is {hardware!r}, expected arm64')
PY
cp "$feed" "$SITE_DIR/appcast.xml"

printf '✓ %s/appcast.xml\n' "$SITE_DIR"
printf '  enclosure base: %s\n' "$RELEASE_BASE"
printf '  Upload %s to release %s, then commit %s/appcast.xml.\n' \
	"$DMG" "$TAG" "$SITE_DIR"
