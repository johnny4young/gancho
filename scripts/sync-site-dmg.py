#!/usr/bin/env python3
"""Keep landing-page notarized DMG sizes synced with site/appcast.xml."""

from __future__ import annotations

import argparse
from html.parser import HTMLParser
from pathlib import Path
import re
import sys
import tempfile
import xml.etree.ElementTree as ET

SPARKLE_NS = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
STATUS_RE = re.compile(r"^\*\*Status:\s+public\s+v([0-9]+\.[0-9]+\.[0-9]+);", re.MULTILINE)
RELEASE_URL = "https://github.com/johnny4young/gancho/releases/latest"

# Match only a standalone data-dmg-size attribute on <span>, consuming quoted
# attributes so '>' inside attribute values or prefixes like data-dmg-size-unit
# cannot match.
_ATTR_TAIL = r'(?:\s+[^\s=>/"\']+(?:\s*=\s*(?:"[^"]*"|\'[^\']*\'|[^\s"\'=<>`]+))?)*'
DMG_SPAN_RE = re.compile(
    rf'(<span{_ATTR_TAIL}\s+data-dmg-size(?:\s*=\s*(?:"[^"]*"|\'[^\']*\'|[^\s"\'=<>`]+))?{_ATTR_TAIL}\s*>)([^<]*)(</span>)',
    re.IGNORECASE,
)

VOID_TAGS = frozenset({
    "area", "base", "br", "col", "embed", "hr", "img", "input",
    "link", "meta", "param", "source", "track", "wbr",
})


class CTAPlacementParser(HTMLParser):
    """Verify DMG size spans live in valid DOM markup and inside both download CTAs."""

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.stack: list[tuple[str, set[str], bool, bool]] = []
        self.hero_cta_has_size = False
        self.bottom_lede_has_size = False
        self.bottom_cta_has_size = False
        self.dmg_span_values: list[str] = []
        self.errors: list[str] = []
        self._active_dmg_text: list[str] | None = None

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        tag = tag.lower()
        attr_map = {k.lower(): v for k, v in attrs}
        classes = set((attr_map.get("class") or "").split())
        is_release_link = tag == "a" and attr_map.get("href") == RELEASE_URL
        is_dmg_span = "data-dmg-size" in attr_map

        if self._active_dmg_text is not None:
            self.errors.append(f"nested <{tag}> is not allowed inside a data-dmg-size span")

        if is_dmg_span:
            if tag != "span":
                self.errors.append(f"data-dmg-size is only allowed on <span>, found <{tag}>")
            else:
                self._active_dmg_text = []
                in_release_link = any(entry[2] for entry in self.stack)
                if in_release_link:
                    if any("hero-cta" in entry[1] for entry in self.stack):
                        self.hero_cta_has_size = True
                    if any("cta-actions" in entry[1] for entry in self.stack):
                        self.bottom_cta_has_size = True
                if any("cta-inner" in entry[1] for entry in self.stack) and any(
                    "lede" in entry[1] for entry in self.stack
                ):
                    self.bottom_lede_has_size = True

        if tag not in VOID_TAGS:
            self.stack.append((tag, classes, is_release_link, is_dmg_span and tag == "span"))

    def handle_data(self, data: str) -> None:
        if self._active_dmg_text is not None:
            self._active_dmg_text.append(data)

    def handle_comment(self, data: str) -> None:
        if self._active_dmg_text is not None:
            self.errors.append("comments are not allowed inside a data-dmg-size span")

    def handle_endtag(self, tag: str) -> None:
        tag = tag.lower()
        if not any(entry[0] == tag for entry in self.stack):
            return
        while self.stack:
            popped_tag, _, _, was_dmg_span = self.stack.pop()
            if was_dmg_span:
                if self._active_dmg_text is not None:
                    self.dmg_span_values.append("".join(self._active_dmg_text))
                    self._active_dmg_text = None
            if popped_tag == tag:
                break

    def close(self) -> None:
        super().close()
        if self._active_dmg_text is not None:
            self.errors.append("unclosed <span data-dmg-size> element")


def format_dmg_size(byte_length: int) -> str:
    """Format byte count using 1000-based SI units matching Finder and ByteSize."""
    if byte_length <= 0:
        raise ValueError(f"DMG byte length must be positive, got {byte_length}")
    if byte_length < 999_500:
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
    # Direct child <enclosure> only, ignoring any nested <sparkle:deltas><enclosure>.
    enclosures = matches[0].findall("enclosure")
    if len(enclosures) != 1:
        raise ValueError(
            f"{appcast_path} item v{version} must contain exactly one <enclosure> (found {len(enclosures)})"
        )
    enclosure = enclosures[0]
    url = (enclosure.get("url") or "").strip()
    expected_suffix = f"/Gancho-{version}.dmg"
    if not url.endswith(expected_suffix):
        raise ValueError(
            f"{appcast_path} v{version} enclosure url {url!r} must end with {expected_suffix!r}"
        )
    raw_length = (enclosure.get("length") or "").strip()
    if not (raw_length.isascii() and raw_length.isdigit()):
        raise ValueError(f"{appcast_path} v{version} enclosure length must be ASCII digits, got {raw_length!r}")
    byte_length = int(raw_length)
    if byte_length <= 0:
        raise ValueError(f"{appcast_path} v{version} enclosure length must be positive, got {byte_length}")
    return byte_length


def expected_size_for_root(root: Path, version: str | None = None) -> tuple[str, str]:
    if version is not None:
        if not VERSION_RE.fullmatch(version):
            raise ValueError(f"--version must be X.Y.Z, got {version!r}")
        target_version = version
    else:
        target_version = read_published_version(root / "README.md")
    byte_length = read_appcast_dmg_bytes(root / "site" / "appcast.xml", target_version)
    return target_version, format_dmg_size(byte_length)


def validate_html_spans(html: str, html_path: Path) -> tuple[CTAPlacementParser, list[re.Match[str]]]:
    parser = CTAPlacementParser()
    parser.feed(html)
    parser.close()
    if parser.errors:
        raise ValueError(f"{html_path} has invalid data-dmg-size markup: {'; '.join(parser.errors)}")
    if not parser.hero_cta_has_size:
        raise ValueError(f"{html_path} hero primary download CTA is missing a data-dmg-size badge")
    if not parser.bottom_lede_has_size:
        raise ValueError(f"{html_path} bottom CTA lede is missing a data-dmg-size marker")
    if not parser.bottom_cta_has_size:
        raise ValueError(f"{html_path} bottom download CTA is missing a data-dmg-size badge")
    matches = list(DMG_SPAN_RE.finditer(html))
    if len(matches) != len(parser.dmg_span_values):
        raise ValueError(
            f"{html_path} data-dmg-size count mismatch between HTML parser ({len(parser.dmg_span_values)}) "
            f"and sync matcher ({len(matches)}); keep data-dmg-size spans in plain DOM markup only"
        )
    return parser, matches


def check_site(root: Path, version: str | None = None) -> str:
    target_version, expected = expected_size_for_root(root, version)
    html_path = root / "site" / "index.html"
    html = html_path.read_text(encoding="utf-8")
    parser, matches = validate_html_spans(html, html_path)
    if not matches:
        raise ValueError(f"{html_path} has no data-dmg-size elements")
    raw_values = [match.group(2) for match in matches]
    drifted = [val for val in raw_values if val != expected]
    if not drifted:
        drifted = [val for val in parser.dmg_span_values if val != expected]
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
    validate_html_spans(html, html_path)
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
    assert format_dmg_size(999_500) == "1 MB"
    assert format_dmg_size(999_499) == "999 KB"
    expect_error(lambda: format_dmg_size(0), "must be positive")

    sample_appcast = """<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
  <channel>
    <item>
      <sparkle:shortVersionString>0.13.0</sparkle:shortVersionString>
      <sparkle:deltas>
        <enclosure url="https://github.com/johnny4young/gancho/releases/download/v0.13.0/Gancho25-24.delta" length="420000" />
      </sparkle:deltas>
      <enclosure url="https://github.com/johnny4young/gancho/releases/download/v0.13.0/Gancho-0.13.0.dmg" length="15103247" />
    </item>
  </channel>
</rss>
"""
    sample_html = f"""<div class="hero-cta">
  <br><img src="assets/gancho-mark.svg" alt="">
  <a class="btn btn-accent btn-dl" href="{RELEASE_URL}">
    <span data-i18n="hero.cta1">Descargar</span>
    <span class="btn-meta">DMG · <span data-dmg-size>14 MB</span></span>
  </a>
</div>
</div>
<span data-dmg-size-unit>keep-me</span>
<span class="a data-dmg-size b">keep-me-too</span>
<div class="cta-inner">
  <p class="lede"><span>A </span><span data-dmg-size>14 MB</span><span> DMG.</span></p>
  <div class="cta-actions">
    <a class="btn btn-accent btn-dl" href="{RELEASE_URL}">
      <span data-i18n="cta.1">Descargar</span>
      <span class="btn-meta">DMG · <span data-dmg-size>14 MB</span></span>
    </a>
  </div>
</div>
"""

    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "site").mkdir()
        readme = root / "README.md"
        appcast = root / "site" / "appcast.xml"
        index = root / "site" / "index.html"

        readme.write_text("**Status: public v0.13.0; dev**\n", encoding="utf-8")
        appcast.write_text(sample_appcast, encoding="utf-8")
        index.write_text(sample_html, encoding="utf-8")

        # Drift is rejected, sync repairs only true data-dmg-size spans, deltas are ignored.
        expect_error(lambda: check_site(root), "drifted")
        size, count = sync_site(root)
        assert size == "15.1 MB" and count == 3
        assert check_site(root) == "15.1 MB"
        synced = index.read_text(encoding="utf-8")
        assert "<span data-dmg-size-unit>keep-me</span>" in synced
        assert '<span class="a data-dmg-size b">keep-me-too</span>' in synced

        # Empty or malformed --version must fail closed rather than falling back to README.md.
        expect_error(lambda: check_site(root, ""), "--version must be X.Y.Z")
        expect_error(lambda: sync_site(root, ""), "--version must be X.Y.Z")
        expect_error(lambda: check_site(root, "v0.13.0"), "--version must be X.Y.Z")

        # Surrounding whitespace or entities inside a span must fail --check instead of silently stripping.
        index.write_text(synced.replace("<span data-dmg-size>15.1 MB</span>", "<span data-dmg-size> 15.1 MB </span>", 1), encoding="utf-8")
        expect_error(lambda: check_site(root), "drifted")

        # Missing bottom CTA lede marker must fail closed.
        index.write_text(synced.replace('<p class="lede"><span>A </span><span data-dmg-size>15.1 MB</span><span> DMG.</span></p>', '<p class="lede">A DMG.</p>'), encoding="utf-8")
        expect_error(lambda: check_site(root), "bottom CTA lede is missing a data-dmg-size marker")

        # Empty / unmarked HTML must fail closed in both --check and --sync.
        index.write_text("", encoding="utf-8")
        expect_error(lambda: check_site(root), "missing a data-dmg-size badge")
        expect_error(lambda: sync_site(root), "missing a data-dmg-size badge")

        # Span outside the release link or nested markup or <script> span must fail closed.
        index.write_text(
            f'<div class="hero-cta"><a href="{RELEASE_URL}">Download</a></div><span data-dmg-size>15.1 MB</span>',
            encoding="utf-8",
        )
        expect_error(lambda: check_site(root), "missing a data-dmg-size badge")

        index.write_text(
            sample_html.replace("<span data-dmg-size>14 MB</span>", "<span data-dmg-size><b>15.1 MB</b></span>", 1),
            encoding="utf-8",
        )
        expect_error(lambda: check_site(root), "nested <b>")

        index.write_text(
            synced + '<script>const s = "<span data-dmg-size>14 MB</span>";</script>',
            encoding="utf-8",
        )
        expect_error(lambda: check_site(root), "count mismatch")

        # Appcast and README fail-closed branches.
        index.write_text(synced, encoding="utf-8")
        readme.write_text("no status header\n", encoding="utf-8")
        expect_error(lambda: check_site(root), "must declare")

        readme.write_text("**Status: public v9.9.9; dev**\n", encoding="utf-8")
        expect_error(lambda: check_site(root), "v9.9.9")

        readme.write_text("**Status: public v0.13.0; dev**\n", encoding="utf-8")
        item_block = sample_appcast[sample_appcast.index("<item>") : sample_appcast.index("</item>") + len("</item>")]
        dup_item = sample_appcast.replace("</channel>", f"    {item_block}\n  </channel>")
        appcast.write_text(dup_item, encoding="utf-8")
        expect_error(lambda: check_site(root), "found 2")

        no_enclosure = re.sub(r"<enclosure\b[^>]*/>", "", sample_appcast)
        appcast.write_text(no_enclosure, encoding="utf-8")
        expect_error(lambda: check_site(root), "exactly one <enclosure> (found 0)")

        dup_enclosure = sample_appcast.replace(
            "</item>",
            '<enclosure url="https://github.com/johnny4young/gancho/releases/download/v0.13.0/Gancho-0.13.0.dmg" length="15103247" /></item>',
        )
        appcast.write_text(dup_enclosure, encoding="utf-8")
        expect_error(lambda: check_site(root), "exactly one <enclosure> (found 2)")

        wrong_url = sample_appcast.replace("Gancho-0.13.0.dmg", "Gancho-0.13.0.zip")
        appcast.write_text(wrong_url, encoding="utf-8")
        expect_error(lambda: check_site(root), "must end with")

        non_ascii_len = sample_appcast.replace('length="15103247"', 'length="١٥١٠٣٢٤٧"')
        appcast.write_text(non_ascii_len, encoding="utf-8")
        expect_error(lambda: check_site(root), "ASCII digits")

        zero_len = sample_appcast.replace('length="15103247"', 'length="0"')
        appcast.write_text(zero_len, encoding="utf-8")
        expect_error(lambda: check_site(root), "must be positive")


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
