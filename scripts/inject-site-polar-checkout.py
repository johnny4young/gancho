#!/usr/bin/env python3
"""Validate PUBLIC_POLAR_CHECKOUT_PRO and inject it into the staged landing HTML."""

from __future__ import annotations

import html
import os
import pathlib
import sys
import tempfile
import unicodedata
import urllib.parse

ENV_VAR = "PUBLIC_POLAR_CHECKOUT_PRO"
PLACEHOLDER = 'data-polar-checkout href="https://github.com/johnny4young/gancho/releases/latest"'


def validate_checkout_url(raw: str | None) -> str:
    if raw is None:
        raise ValueError(f"{ENV_VAR} is required and must be set to an https:// URL")
    trimmed = raw.strip()
    if not trimmed:
        raise ValueError(f"{ENV_VAR} must not be empty")
    if "$(" in trimmed or "${" in trimmed:
        raise ValueError(f"{ENV_VAR} must not contain unexpanded variable syntax")
    if any(ch.isspace() or unicodedata.category(ch).startswith("C") for ch in trimmed):
        raise ValueError(f"{ENV_VAR} must not contain whitespace or control characters")
    try:
        parsed = urllib.parse.urlparse(trimmed)
        hostname = parsed.hostname
        port = parsed.port
        username = parsed.username
        password = parsed.password
    except ValueError as error:
        raise ValueError(f"{ENV_VAR} is not a valid URL: {error}") from error
    if parsed.scheme != "https":
        raise ValueError(f"{ENV_VAR} must use the https:// scheme")
    if not hostname:
        raise ValueError(f"{ENV_VAR} must include a non-empty host")
    if username is not None or password is not None:
        raise ValueError(f"{ENV_VAR} must not include userinfo")
    # Handle IPv6 brackets like https://[::1]:/x or https://[::1]:443/x cleanly.
    hostport = parsed.netloc.rsplit("@", 1)[-1]
    after_host = hostport.rsplit("]", 1)[-1] if "]" in hostport else hostport
    if after_host.endswith(":"):
        raise ValueError(f"{ENV_VAR} must not include an empty port")
    if port == 0:
        raise ValueError(f"{ENV_VAR} must not use port 0")
    return trimmed


def inject_checkout_url(target: pathlib.Path, raw_url: str | None) -> None:
    url = validate_checkout_url(raw_url)
    src = target.read_text(encoding="utf-8")
    count = src.count(PLACEHOLDER)
    if count != 1:
        raise ValueError(
            f"Expected exactly 1 Polar checkout placeholder in {target}, found {count}"
        )
    escaped = html.escape(url, quote=True)
    updated = src.replace(PLACEHOLDER, f'data-polar-checkout href="{escaped}"', 1)
    if PLACEHOLDER in updated:
        raise ValueError(f"Unreplaced Polar checkout placeholder remains in {target}")
    target.write_text(updated, encoding="utf-8")


def _expect_rejected(value: str | None, target: pathlib.Path, original: bytes) -> None:
    try:
        inject_checkout_url(target, value)
    except ValueError:
        assert target.read_bytes() == original, f"File modified on rejected value: {value!r}"
        return
    raise AssertionError(f"Expected rejection for value: {value!r}")


def self_test() -> None:
    invalid_values: list[str | None] = [
        None,
        "",
        "   \t\n ",
        "http://buy.polar.sh/polar_cl_test",
        "https://",
        "https:///path",
        "https://buy.polar.sh/a b",
        "https://buy.polar.sh/a\nb",
        "$(PUBLIC_POLAR_CHECKOUT_PRO)",
        "${PUBLIC_POLAR_CHECKOUT_PRO}",
        "https://buy.polar.sh/$(x)",
        "https://buy.polar.sh/${x}",
        "https://" + "user" + ":" + "pass" + "@buy.polar.sh/x",
        "https://@buy.polar.sh/x",
        "https://[bad",
        "https://buy.polar.sh:abc",
        "https://buy.polar.sh:99999",
        "https://buy.polar.sh:/x",
        "https://[::1]:/x",
        "https://buy.polar.sh:0/x",
        "https://buy.polar.sh/a\x00b",
        "https://buy.polar.sh/a\x07b",
        "https://buy.polar.sh/a\x1bb",
        "https://buy.polar.sh/a\x7fb",
        "https://buy.polar.sh/a\x85b",
        "https://buy.polar.sh/a\u200bb",
        "https://buy.polar.sh/a\u202eb",
    ]
    sample_html = f'<a class="btn" {PLACEHOLDER}>Get Pro</a>\n'
    with tempfile.TemporaryDirectory() as root:
        root_path = pathlib.Path(root)

        valid_file = root_path / "index.html"
        valid_file.write_text(sample_html, encoding="utf-8")
        original = valid_file.read_bytes()
        for value in invalid_values:
            _expect_rejected(value, valid_file, original)

        missing_file = root_path / "missing.html"
        missing_file.write_text('<a href="https://example.com">Get Pro</a>\n', encoding="utf-8")
        missing_bytes = missing_file.read_bytes()
        _expect_rejected("https://buy.polar.sh/polar_cl_test", missing_file, missing_bytes)

        dup_file = root_path / "dup.html"
        dup_file.write_text(sample_html + sample_html, encoding="utf-8")
        dup_bytes = dup_file.read_bytes()
        _expect_rejected("https://buy.polar.sh/polar_cl_test", dup_file, dup_bytes)

        inject_checkout_url(valid_file, "  https://buy.polar.sh/polar_cl_test?a=1&b=2  ")
        rendered = valid_file.read_text(encoding="utf-8")
        assert 'data-polar-checkout href="https://buy.polar.sh/polar_cl_test?a=1&amp;b=2"' in rendered
        assert PLACEHOLDER not in rendered

        custom_file = root_path / "custom.html"
        custom_file.write_text(sample_html, encoding="utf-8")
        inject_checkout_url(custom_file, "https://checkout.gancho.app/pro")
        assert 'data-polar-checkout href="https://checkout.gancho.app/pro"' in custom_file.read_text(
            encoding="utf-8"
        )

        ipv6_file = root_path / "ipv6.html"
        ipv6_file.write_text(sample_html, encoding="utf-8")
        inject_checkout_url(ipv6_file, "https://[::1]:443/pro")
        assert 'data-polar-checkout href="https://[::1]:443/pro"' in ipv6_file.read_text(
            encoding="utf-8"
        )

        ipv6_bare = root_path / "ipv6_bare.html"
        ipv6_bare.write_text(sample_html, encoding="utf-8")
        inject_checkout_url(ipv6_bare, "https://[::1]/pro")
        assert 'data-polar-checkout href="https://[::1]/pro"' in ipv6_bare.read_text(
            encoding="utf-8"
        )

    print("inject-site-polar-checkout.py: self-test passed")


def main(argv: list[str]) -> int:
    if argv == ["--self-test"]:
        self_test()
        return 0
    if len(argv) != 1 or argv[0].startswith("-"):
        print(
            "usage: inject-site-polar-checkout.py <html-path> | --self-test",
            file=sys.stderr,
        )
        return 2
    try:
        inject_checkout_url(pathlib.Path(argv[0]), os.environ.get(ENV_VAR))
    except ValueError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
