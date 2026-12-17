#!/usr/bin/env python3
"""Keep landing-page notarized DMG sizes synced with site/appcast.xml."""

import argparse
from html.parser import HTMLParser
from pathlib import Path
import re
import sys
import tempfile
import xml.etree.ElementTree as ET

SPARKLE_NS = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
STATUS_RE = re.compile(r"^\*\*Status:\s+public\s+v([0-9]+\.[0-9]+\.[0-9]+);", re.MULTILINE)
DMG_SPAN_RE = re.compile(r"(<span\b[^>]*\bdata-dmg-size\b[^>]*>)([^<]*)(</span>)")
RELEASE_URL = "https://github.com/johnny4young/gancho/releases/latest"


class CTAPlacementParser(HTMLParser):
    """Verify hero and bottom download CTAs contain a data-dmg-size span."""

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.stack: list[tuple[str, set[str], bool]] = []
        self.hero_cta_has_size = False
        self.bottom_cta_has_size = False

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        attr_map = dict(attrs)
        classes = set((attr_map.get("class") or "").split())
        is_release_link = tag == "a" and attr_map.get("href") == RELEASE_URL
        self.stack.append((tag, classes, is_release_link))

        if tag == "span" and "data-dmg-size" in attr_map:
            in_release_link = any(entry[2] for entry in self.stack)
            if not in_release_link:
                return
            if any("hero-cta" in entry[1] for entry in self.stack):
                self.hero_cta_has_size = True
            if any("cta-actions" in entry[1] for entry in self.stack):
                self.bottom_cta_has_size = True

    def handle_endtag(self, tag: str) -> None:
        while self.stack:
            popped_tag, _, _ = self.stack.pop()
            if popped_tag == tag:
                break


def format_dmg_size(byte_length: int) -> str:
    """Format byte count using 1000-based SI units matching Finder and ByteSize."""
    if byte_length <= 0:
        raise ValueError(f"DMG byte length must be positive, got {byte_length}")
    if byte_length < 1_000_000:
        kb = max(1, (byte_length + 500) // 1_000)
        return f"{kb} KB"
    tenths = (byte_length * 10 + 500_000) // 1_000_000
    whole, frac = divmod(tenths, 10)
    return f"{whole} MB" if frac == 0 else f"{whole}.{frac} MB"


def read_published_version(readme_path: Path) -> str:
    text = readme_path.read_text(encoding="utf-8")
    match = STATUS_RE.search(text)
    if not match:
        raise ValueError(f"{readme_path} must declare '**Status: public vX.Y.Z;'")
    return match.group(1)


def read_appcast_dmg_bytes(appcast_path: Path, version: str) -> int:
    root = ET.parse(appcast_path).getroot()
    matches = [
        item
        for item in root.iter("item")
        if (item.findtext("sparkle:shortVersionString", namespaces=SPARKLE_NS) or "").strip() == version
    ]
    if len(matches) != 1:
        raise ValueError(
            f"{appcast_path} must contain exactly one item for v{version} (found {len(matches)})"
        )
    enclosure = matches[0].find("enclosure")
    if enclosure is None:
        raise ValueError(f"{appcast_path} item v{version} is missing <enclosure>")
    url = (enclosure.get("url") or "").strip()
    expected_suffix = f"/Gancho-{version}.dmg"
    if not url.endswith(expected_suffix):
        raise ValueError(
            f"{appcast_path} v{version} enclosure url {url!r} must end with {expected_suffix!r}"
        )
    raw_length = (enclosure.get("length") or "").strip()
    if not raw_length.isdigit():
        raise ValueError(f"{appcast_path} v{version} enclosure length must be digits, got {raw_length!r}")
    byte_length = int(raw_length)
    if byte_length <= 0:
        raise ValueError(f"{appcast_path} v{version} enclosure length must be positive, got {byte_length}")
    return byte_length


def expected_size_for_root(root: Path, version: str | None = None) -> tuple[str, str]:
    target_version = version or read_published_version(root / "README.md")
    byte_length = read_appcast_dmg_bytes(root / "site" / "appcast.xml", target_version)
    return target_version, format_dmg_size(byte_length)


def validate_cta_placement(html: str, html_path: Path) -> None:
    parser = CTAPlacementParser()
    parser.feed(html)
    parser.close()
    if not parser.hero_cta_has_size:
        raise ValueError(f"{html_path} hero primary download CTA is missing a data-dmg-size badge")
    if not parser.bottom_cta_has_size:
        raise ValueError(f"{html_path} bottom download CTA is missing a data-dmg-size badge")


def check_site(root: Path, version: str | None = None) -> str:
    target_version, expected = expected_size_for_root(root, version)
    html_path = root / "site" / "index.html"
    html = html_path.read_text(encoding="utf-8")
    validate_cta_placement(html, html_path)
    matches = list(DMG_SPAN_RE.finditer(html))
    if not matches:
        raise ValueError(f"{html_path} has no data-dmg-size elements")
    drifted = [m.group(2).strip() for m in matches if m.group(2).strip() != expected]
    if drifted:
        raise ValueError(
            f"{html_path} DMG size drifted from site/appcast.xml v{target_version} "
            f"(expected {expected!r}, found {drifted!r}); run: python3 scripts/sync-site-dmg.py --sync"
        )
    return expected


def sync_site(root: Path, version: str | None = None) -> tuple[str, int]:
    _, expected = expected_size_for_root(root, version)
    html_path = root / "site" / "index.html"
    html = html_path.read_text(encoding="utf-8")
    validate_cta_placement(html, html_path)
    updated, count = DMG_SPAN_RE.subn(rf"\g<1>{expected}\g<3>", html)
    if count == 0:
        raise ValueError(f"{html_path} has no data-dmg-size elements to update")
    if updated != html:
        html_path.write_text(updated, encoding="utf-8")
    return expected, count


def expect_error(fn, needle: str) -> None:
    try:
        fn()
    except (ValueError, ET.ParseError) as exc:
        if needle not in str(exc):
            raise AssertionError(f"Expected {needle!r} in error, got {exc!r}") from exc
    else:
        raise AssertionError(f"Expected failure containing {needle!r}, but call succeeded")


def self_test() -> None:
    assert format_dmg_size(15_103_247) == "15.1 MB"
    assert format_dmg_size(14_651_172) == "14.7 MB"
    assert format_dmg_size(13_978_896) == "14 MB"
    assert format_dmg_size(15_000_000) == "15 MB"
    assert format_dmg_size(999_499) == "999 KB"

    sample_appcast = """<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
  <channel>
    <item>
      <sparkle:shortVersionString>0.13.0</sparkle:shortVersionString>
      <enclosure url="https://github.com/johnny4young/gancho/releases/download/v0.13.0/Gancho-0.13.0.dmg" length="15103247" />
    </item>
  </channel>
</rss>
"""
    sample_html = f"""<div class="hero-cta">
  <a class="btn btn-accent btn-dl" href="{RELEASE_URL}">
    <span data-i18n="hero.cta1">Descargar</span>
    <span class="btn-meta">DMG · <span data-dmg-size>14 MB</span></span>
  </a>
</div>
<div class="cta-actions">
  <a class="btn btn-accent btn-dl" href="{RELEASE_URL}">
    <span data-i18n="cta.1">Descargar</span>
    <span class="btn-meta">DMG · <span data-dmg-size>14 MB</span></span>
  </a>
</div>
<script>const s = "<span data-dmg-size>14 MB</span>";</script>
"""

    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "site").mkdir()
        (root / "README.md").write_text("**Status: public v0.13.0; dev**\n", encoding="utf-8")
        (root / "site" / "appcast.xml").write_text(sample_appcast, encoding="utf-8")
        (root / "site" / "index.html").write_text(sample_html, encoding="utf-8")

        expect_error(lambda: check_site(root), "drifted")
        size, count = sync_site(root)
        assert size == "15.1 MB" and count == 3
        assert check_site(root) == "15.1 MB"

        # Empty / unmarked HTML must fail closed in both --check and --sync.
        (root / "site" / "index.html").write_text("", encoding="utf-8")
        expect_error(lambda: check_site(root), "missing a data-dmg-size badge")
        expect_error(lambda: sync_site(root), "missing a data-dmg-size badge")

        # Span placed outside the release link must fail placement check.
        bad_placement = f"""<div class="hero-cta"><a href="{RELEASE_URL}">Download</a></div><span data-dmg-size>15.1 MB</span>"""
        (root / "site" / "index.html").write_text(bad_placement, encoding="utf-8")
        expect_error(lambda: check_site(root), "missing a data-dmg-size badge")

        # Missing version in appcast must fail closed.
        (root / "site" / "index.html").write_text(sample_html, encoding="utf-8")
        (root / "README.md").write_text("**Status: public v9.9.9; dev**\n", encoding="utf-8")
        expect_error(lambda: check_site(root), "v9.9.9")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true", help="Fail if site/index.html drifted from site/appcast.xml")
    mode.add_argument("--sync", action="store_true", help="Update data-dmg-size spans in site/index.html from site/appcast.xml")
    mode.add_argument("--self-test", action="store_true", help="Run fixture self-tests")
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent, help="Repository root")
    parser.add_argument("--version", help="Override published version instead of reading README.md")
    args = parser.parse_args()

    try:
        if args.self_test:
            self_test()
            print("✓ sync-site-dmg self-test passed")
            return 0
        if args.check:
            size = check_site(args.root, args.version)
            print(f"✓ site/index.html DMG size matches site/appcast.xml ({size})")
            return 0
        size, count = sync_site(args.root, args.version)
        print(f"✓ synced {count} DMG size marker(s) in site/index.html ({size})")
        return 0
    except (ValueError, OSError, ET.ParseError) as exc:
        print(f"✗ {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
