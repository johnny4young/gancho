#!/usr/bin/env python3
"""Validate GitHub YAML Issue Forms under .github/ISSUE_TEMPLATE/.

Uses Python 3.9+ stdlib plus system Ruby's Psych YAML.safe_load (no PyYAML required).
Pass --self-test to verify rejection of invalid templates, malformed YAML, and empty input.
"""

from __future__ import annotations

import argparse
import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any, List, Optional

VALID_FIELD_TYPES = frozenset({"markdown", "textarea", "input", "dropdown", "checkboxes"})
REQUIRED_FORMS = ("bug_report.yml", "feature_request.yml")
REQUIRED_BUG_DROPDOWNS = ("os", "chip", "install_channel")
PRIVACY_KEYWORDS = ("clipboard", "secret", "credential", "token")
DEFAULT_TEMPLATE_DIR = Path(".github/ISSUE_TEMPLATE")
MAX_TEMPLATE_BYTES = 256 * 1024
MAX_YAML_DEPTH = 32
RUBY_TIMEOUT_SECONDS = 10

_RUBY_YAML_LOADER = r"""
require "yaml"
require "json"

MAX_DEPTH = Integer(ARGV[1])

def check_ast(node, depth)
  raise "YAML nesting exceeds limit (#{MAX_DEPTH})" if depth > MAX_DEPTH
  return unless node
  case node
  when Psych::Nodes::Mapping
    seen = {}
    node.children.each_slice(2) do |key, value|
      if key.is_a?(Psych::Nodes::Scalar)
        raise "duplicate mapping key: #{key.value.inspect}" if seen.key?(key.value)
        seen[key.value] = true
      end
      check_ast(key, depth + 1)
      check_ast(value, depth + 1)
    end
  when Psych::Nodes::Sequence
    node.children.each { |child| check_ast(child, depth + 1) }
  when Psych::Nodes::Document
    node.children.each { |child| check_ast(child, depth) }
  end
end

def check_keys(obj)
  case obj
  when Hash
    obj.each do |k, v|
      raise "non-string mapping key: #{k.inspect}" unless k.is_a?(String)
      check_keys(v)
    end
  when Array
    obj.each { |item| check_keys(item) }
  end
end

raw = File.binread(ARGV[0])
raw.force_encoding(Encoding::UTF_8)
raise "invalid UTF-8 encoding" unless raw.valid_encoding?

ast = Psych.parse(raw, filename: ARGV[0])
check_ast(ast, 0)
data = YAML.safe_load(raw, permitted_classes: [], permitted_symbols: [], aliases: false)
check_keys(data)
puts JSON.generate(data)
"""


class YamlError(ValueError):
    """Raised when a template file cannot be read or fails safe YAML parsing."""


def _read_and_parse_yaml(path: Path, resolved_root: Path) -> Any:
    try:
        resolved = path.resolve(strict=True)
    except OSError as exc:
        raise YamlError(f"cannot resolve path: {exc}") from exc

    try:
        resolved.relative_to(resolved_root)
    except ValueError as exc:
        raise YamlError("symlink escapes template directory") from exc

    if not resolved.is_file():
        raise YamlError("not a regular file")

    size = resolved.stat().st_size
    if size > MAX_TEMPLATE_BYTES:
        raise YamlError(f"file exceeds {MAX_TEMPLATE_BYTES} bytes ({size} bytes)")

    try:
        raw_bytes = resolved.read_bytes()
        raw_bytes.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise YamlError(f"invalid UTF-8 encoding: {exc}") from exc
    except OSError as exc:
        raise YamlError(f"cannot read file: {exc}") from exc

    ruby = shutil.which("ruby")
    if not ruby:
        raise YamlError("ruby is required to validate YAML templates but was not found on PATH")

    try:
        proc = subprocess.run(
            [ruby, "-e", _RUBY_YAML_LOADER, str(resolved), str(MAX_YAML_DEPTH)],
            capture_output=True,
            text=True,
            timeout=RUBY_TIMEOUT_SECONDS,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        raise YamlError(f"YAML parse timed out after {RUBY_TIMEOUT_SECONDS}s") from exc

    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip().splitlines()
        summary = detail[0] if detail else f"ruby exited with status {proc.returncode}"
        raise YamlError(summary)

    try:
        return json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        raise YamlError(f"failed to decode parsed YAML JSON: {exc}") from exc


def _is_nonempty_str(value: Any) -> bool:
    return isinstance(value, str) and bool(value.strip())


def _is_valid_dropdown_option(value: Any) -> bool:
    if isinstance(value, str):
        return bool(value.strip())
    return isinstance(value, (bool, int, float))


def _validate_config(path: Path, resolved_root: Path) -> List[str]:
    try:
        data = _read_and_parse_yaml(path, resolved_root)
    except YamlError as exc:
        return [f"{path.name}: {exc}"]
    if not isinstance(data, dict):
        return [f"{path.name}: root must be a YAML mapping"]

    errors: List[str] = []
    if "blank_issues_enabled" in data and not isinstance(data["blank_issues_enabled"], bool):
        errors.append(f"{path.name}: blank_issues_enabled must be a boolean")
    links = data.get("contact_links")
    if links is not None:
        if not isinstance(links, list):
            errors.append(f"{path.name}: contact_links must be a list")
        else:
            for idx, link in enumerate(links):
                if not isinstance(link, dict):
                    errors.append(f"{path.name}: contact_links[{idx}] must be a mapping")
                    continue
                for key in ("name", "url", "about"):
                    if not _is_nonempty_str(link.get(key)):
                        errors.append(
                            f"{path.name}: contact_links[{idx}].{key} must be a non-empty string"
                        )
    return errors


def _validate_form(path: Path, resolved_root: Path) -> List[str]:
    try:
        data = _read_and_parse_yaml(path, resolved_root)
    except YamlError as exc:
        return [f"{path.name}: {exc}"]
    if not isinstance(data, dict):
        return [f"{path.name}: root must be a YAML mapping"]

    errors: List[str] = []
    for key in ("name", "description"):
        if not _is_nonempty_str(data.get(key)):
            errors.append(f"{path.name}: missing or empty top-level '{key}'")

    body = data.get("body")
    if not isinstance(body, list) or not body:
        errors.append(f"{path.name}: top-level 'body' must be a non-empty list")
        return errors

    seen_ids: set[str] = set()
    dropdowns: dict[str, dict[str, Any]] = {}
    has_required_privacy_checkbox = False

    for idx, field in enumerate(body):
        prefix = f"{path.name}: body[{idx}]"
        if not isinstance(field, dict):
            errors.append(f"{prefix} must be a mapping")
            continue
        field_type = field.get("type")
        if field_type not in VALID_FIELD_TYPES:
            errors.append(f"{prefix} has invalid type {field_type!r}")
            continue
        attrs = field.get("attributes")
        if not isinstance(attrs, dict):
            errors.append(f"{prefix} must have an 'attributes' mapping")
            continue

        field_id = field.get("id")
        if field_id is not None:
            if not _is_nonempty_str(field_id):
                errors.append(f"{prefix} has empty 'id'")
            elif field_id in seen_ids:
                errors.append(f"{prefix} duplicates id {field_id!r}")
            else:
                seen_ids.add(field_id)

        validations = field.get("validations")
        if validations is not None and not isinstance(validations, dict):
            errors.append(f"{prefix}.validations must be a mapping")

        if field_type == "markdown":
            if not _is_nonempty_str(attrs.get("value")):
                errors.append(f"{prefix} (markdown) requires non-empty attributes.value")
        elif field_type in ("input", "textarea"):
            if not _is_nonempty_str(attrs.get("label")):
                errors.append(f"{prefix} ({field_type}) requires non-empty attributes.label")
        elif field_type == "dropdown":
            if not _is_nonempty_str(attrs.get("label")):
                errors.append(f"{prefix} (dropdown) requires non-empty attributes.label")
            options = attrs.get("options")
            if (
                not isinstance(options, list)
                or not options
                or not all(_is_valid_dropdown_option(opt) for opt in options)
            ):
                errors.append(f"{prefix} (dropdown) requires non-empty scalar attributes.options")
            if _is_nonempty_str(field_id):
                dropdowns[field_id] = field
        elif field_type == "checkboxes":
            if isinstance(validations, dict) and "required" in validations:
                errors.append(
                    f"{prefix} (checkboxes) must not use top-level validations.required; "
                    "set required: true on individual options instead"
                )
            options = attrs.get("options")
            if not isinstance(options, list) or not options:
                errors.append(f"{prefix} (checkboxes) requires non-empty attributes.options")
                continue
            for opt_idx, opt in enumerate(options):
                if not isinstance(opt, dict):
                    errors.append(f"{prefix}.options[{opt_idx}] must be a mapping")
                    continue
                label = opt.get("label")
                if not _is_nonempty_str(label):
                    errors.append(f"{prefix}.options[{opt_idx}] requires non-empty 'label'")
                    continue
                req = opt.get("required")
                if req is not None and not isinstance(req, bool):
                    errors.append(f"{prefix}.options[{opt_idx}].required must be a boolean")
                if req is True and any(word in label.lower() for word in PRIVACY_KEYWORDS):
                    has_required_privacy_checkbox = True

    if path.name in REQUIRED_FORMS and not has_required_privacy_checkbox:
        errors.append(
            f"{path.name}: missing option-level required: true privacy confirmation checkbox"
        )

    if path.name == "bug_report.yml":
        for req_id in REQUIRED_BUG_DROPDOWNS:
            field = dropdowns.get(req_id)
            if field is None:
                errors.append(f"{path.name}: missing required dropdown '{req_id}'")
                continue
            validations = field.get("validations")
            if not isinstance(validations, dict) or validations.get("required") is not True:
                errors.append(
                    f"{path.name}: dropdown '{req_id}' must set validations.required: true"
                )

    return errors


def validate_directory(template_dir: Path) -> List[str]:
    if not template_dir.exists():
        return [f"Template directory does not exist: {template_dir}"]
    if not template_dir.is_dir():
        return [f"Template path is not a directory: {template_dir}"]

    resolved_root = template_dir.resolve(strict=True)
    errors: List[str] = []
    entries = sorted(template_dir.iterdir())
    md_files = [p for p in entries if p.suffix.lower() in (".md", ".markdown")]
    for md_file in md_files:
        errors.append(f"{md_file.name}: legacy Markdown template must be removed")

    yaml_files = [p for p in entries if p.suffix.lower() in (".yml", ".yaml")]
    form_files = [p for p in yaml_files if p.name not in ("config.yml", "config.yaml")]

    if not form_files:
        errors.append(f"No YAML Issue Forms found in {template_dir}")
        return errors

    present_names = {p.name for p in form_files}
    for required in REQUIRED_FORMS:
        if required not in present_names:
            errors.append(f"Missing required Issue Form: {required}")

    for yaml_file in yaml_files:
        if yaml_file.name in ("config.yml", "config.yaml"):
            errors.extend(_validate_config(yaml_file, resolved_root))
        else:
            errors.extend(_validate_form(yaml_file, resolved_root))

    return errors


def _write_valid_fixture(root: Path) -> None:
    root.mkdir(parents=True, exist_ok=True)
    (root / "config.yml").write_text(
        "---\n"
        "blank_issues_enabled: false\n"
        "contact_links:\n"
        "  - name: Security vulnerability\n"
        "    url: https://example.com/security\n"
        "    about: Report privately.\n",
        encoding="utf-8",
    )
    (root / "bug_report.yml").write_text(
        "---\n"
        "name: Bug report\n"
        "description: Report a problem\n"
        'labels: ["bug"]\n'
        "body:\n"
        "  - type: markdown\n"
        "    attributes:\n"
        "      value: |\n"
        "        Do not paste secrets.\n"
        "  - type: textarea\n"
        "    id: notes\n"
        "    attributes:\n"
        "      label: Notes\n"
        "      description: First line\n"
        "        second line\n"
        '      placeholder: "hello\\\\nworld\n'
        '        line two"\n'
        "  - type: dropdown\n"
        "    id: os\n"
        "    attributes:\n"
        "      label: OS\n"
        "      options:\n"
        "        - macOS 26 (Tahoe)\n"
        "        - 26\n"
        "    validations:\n"
        "      required: true\n"
        "  - type: dropdown\n"
        "    id: chip\n"
        "    attributes:\n"
        "      label: Chip\n"
        "      options:\n"
        "        - Apple Silicon M4\n"
        "    validations:\n"
        "      required: true\n"
        "  - type: dropdown\n"
        "    id: install_channel\n"
        "    attributes:\n"
        "      label: Install channel\n"
        "      options:\n"
        "        - Direct DMG\n"
        "    validations:\n"
        "      required: true\n"
        "  - type: checkboxes\n"
        "    id: privacy_confirm\n"
        "    attributes:\n"
        "      label: Privacy\n"
        "      options:\n"
        "        - label: No real clipboard contents or tokens.\n"
        "          required: true\n",
        encoding="utf-8",
    )
    (root / "feature_request.yml").write_text(
        "name: Feature request\n"
        "description: Suggest an improvement\n"
        'labels: ["enhancement"]\n'
        "body:\n"
        "  - type: textarea\n"
        "    id: problem\n"
        "    attributes:\n"
        "      label: Problem\n"
        "    validations:\n"
        "      required: true\n"
        "  - type: checkboxes\n"
        "    id: privacy_confirm\n"
        "    attributes:\n"
        "      label: Privacy\n"
        "      options:\n"
        "        - label: No real clipboard contents or secrets.\n"
        "          required: true\n",
        encoding="utf-8",
    )


def self_test() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)

        valid_dir = base / "valid"
        _write_valid_fixture(valid_dir)
        errs = validate_directory(valid_dir)
        assert not errs, f"valid fixture failed: {errs}"

        parsed_bug = _read_and_parse_yaml(valid_dir / "bug_report.yml", valid_dir.resolve())
        notes_attrs = parsed_bug["body"][1]["attributes"]
        assert notes_attrs["description"] == "First line second line", notes_attrs
        assert notes_attrs["placeholder"] == "hello\\nworld line two", notes_attrs

        assert validate_directory(base / "missing"), "missing directory must fail"

        empty_dir = base / "empty"
        empty_dir.mkdir()
        assert validate_directory(empty_dir), "empty directory must fail"

        leftover_md = base / "leftover-md"
        _write_valid_fixture(leftover_md)
        (leftover_md / "bug_report.md").write_text("# old\n", encoding="utf-8")
        assert any("Markdown" in e for e in validate_directory(leftover_md))

        bad_checkbox = base / "bad-checkbox"
        _write_valid_fixture(bad_checkbox)
        feature = bad_checkbox / "feature_request.yml"
        feature.write_text(
            feature.read_text(encoding="utf-8").replace(
                "    id: privacy_confirm\n",
                "    id: privacy_confirm\n    validations:\n      required: true\n",
            ),
            encoding="utf-8",
        )
        assert any("validations.required" in e for e in validate_directory(bad_checkbox))

        missing_privacy = base / "missing-privacy"
        _write_valid_fixture(missing_privacy)
        feat = missing_privacy / "feature_request.yml"
        feat.write_text(
            feat.read_text(encoding="utf-8").replace(
                "          required: true\n", "          required: false\n"
            ),
            encoding="utf-8",
        )
        assert any("privacy" in e.lower() for e in validate_directory(missing_privacy))

        missing_dropdown = base / "missing-dropdown"
        _write_valid_fixture(missing_dropdown)
        bug = missing_dropdown / "bug_report.yml"
        bug.write_text(
            bug.read_text(encoding="utf-8").replace("id: install_channel", "id: other_field"),
            encoding="utf-8",
        )
        assert any("install_channel" in e for e in validate_directory(missing_dropdown))

        bad_dropdown = base / "bad-dropdown"
        _write_valid_fixture(bad_dropdown)
        bug_opt = bad_dropdown / "bug_report.yml"
        bug_opt.write_text(
            bug_opt.read_text(encoding="utf-8").replace("        - 26\n", "        - null\n"),
            encoding="utf-8",
        )
        assert any("options" in e for e in validate_directory(bad_dropdown))

        bad_utf8 = base / "bad-utf8"
        _write_valid_fixture(bad_utf8)
        (bad_utf8 / "config.yml").write_bytes(b"\xff\xfeinvalid")
        assert any("utf-8" in e.lower() for e in validate_directory(bad_utf8))

        oversized = base / "oversized"
        _write_valid_fixture(oversized)
        (oversized / "config.yml").write_text(
            "blank_issues_enabled: false\n#" + ("a" * (MAX_TEMPLATE_BYTES + 1)) + "\n",
            encoding="utf-8",
        )
        assert any("exceeds" in e for e in validate_directory(oversized))

        outside = base / "outside.yml"
        outside.write_text("blank_issues_enabled: false\n", encoding="utf-8")
        symlink_dir = base / "symlink-escape"
        _write_valid_fixture(symlink_dir)
        (symlink_dir / "config.yml").unlink()
        (symlink_dir / "config.yml").symlink_to(outside)
        assert any("symlink" in e.lower() for e in validate_directory(symlink_dir))

        dup_key = base / "dup-key"
        _write_valid_fixture(dup_key)
        (dup_key / "config.yml").write_text(
            "blank_issues_enabled: false\nblank_issues_enabled: true\n",
            encoding="utf-8",
        )
        assert any("duplicate" in e.lower() for e in validate_directory(dup_key))

        alias_dir = base / "alias"
        _write_valid_fixture(alias_dir)
        (alias_dir / "config.yml").write_text(
            "anchor: &a false\nblank_issues_enabled: *a\n",
            encoding="utf-8",
        )
        assert any("alias" in e.lower() for e in validate_directory(alias_dir))

    print("check-issue-templates self-test passed (14/14 cases)")
    return 0


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "template_dir",
        nargs="?",
        type=Path,
        default=DEFAULT_TEMPLATE_DIR,
        help="Path to the .github/ISSUE_TEMPLATE directory",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="Run built-in validator regression checks",
    )
    args = parser.parse_args(argv)

    if args.self_test:
        return self_test()

    errors = validate_directory(args.template_dir)
    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1
    print(f"Issue template check passed for {args.template_dir}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
