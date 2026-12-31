#!/usr/bin/env python3
"""Validate GitHub YAML Issue Forms under .github/ISSUE_TEMPLATE/.

Uses only the Python 3.9+ standard library (no PyYAML required).
Pass --self-test to verify rejection of invalid templates and empty input.
"""

from __future__ import annotations

import argparse
import re
import sys
import tempfile
from pathlib import Path
from typing import Any, List, Optional, Tuple

VALID_FIELD_TYPES = frozenset({"markdown", "textarea", "input", "dropdown", "checkboxes"})
REQUIRED_FORMS = ("bug_report.yml", "feature_request.yml")
REQUIRED_BUG_DROPDOWNS = ("os", "chip", "install_channel")
PRIVACY_KEYWORDS = ("clipboard", "secret", "credential", "token")
DEFAULT_TEMPLATE_DIR = Path(".github/ISSUE_TEMPLATE")


class YamlError(ValueError):
    """Raised when a template file uses malformed or unsupported YAML."""


def _strip_comment(line: str) -> str:
    in_single = False
    in_double = False
    escaped = False
    for index, ch in enumerate(line):
        if escaped:
            escaped = False
            continue
        if in_double:
            if ch == "\\":
                escaped = True
            elif ch == '"':
                in_double = False
        elif in_single:
            if ch == "'":
                in_single = False
        else:
            if ch == '"':
                in_double = True
            elif ch == "'":
                in_single = True
            elif ch == "#" and (index == 0 or line[index - 1].isspace()):
                return line[:index].rstrip()
    return line.rstrip()


def _parse_scalar(raw: str) -> Any:
    value = raw.strip()
    if value == "":
        return ""
    if value in ("true", "True", "TRUE"):
        return True
    if value in ("false", "False", "FALSE"):
        return False
    if value in ("null", "Null", "NULL", "~"):
        return None
    if len(value) >= 2 and value[0] == '"' and value[-1] == '"':
        inner = value[1:-1]
        inner = inner.replace('\\"', '"').replace("\\\\", "\\").replace("\\n", "\n")
        return inner
    if len(value) >= 2 and value[0] == "'" and value[-1] == "'":
        return value[1:-1].replace("''", "'")
    if value.startswith("[") and value.endswith("]"):
        return _parse_flow_list(value[1:-1])
    if value.startswith("{") and value.endswith("}"):
        return _parse_flow_dict(value[1:-1])
    if re.fullmatch(r"-?[0-9]+", value):
        return int(value)
    return value


def _split_flow_items(content: str) -> List[str]:
    items: List[str] = []
    buf: List[str] = []
    depth = 0
    in_single = False
    in_double = False
    escaped = False
    for ch in content:
        if escaped:
            buf.append(ch)
            escaped = False
            continue
        if in_double:
            buf.append(ch)
            if ch == "\\":
                escaped = True
            elif ch == '"':
                in_double = False
            continue
        if in_single:
            buf.append(ch)
            if ch == "'":
                in_single = False
            continue
        if ch == '"':
            in_double = True
            buf.append(ch)
        elif ch == "'":
            in_single = True
            buf.append(ch)
        elif ch in "[{":
            depth += 1
            buf.append(ch)
        elif ch in "]}":
            depth -= 1
            buf.append(ch)
        elif ch == "," and depth == 0:
            item = "".join(buf).strip()
            if item:
                items.append(item)
            buf = []
        else:
            buf.append(ch)
    if depth != 0 or in_single or in_double:
        raise YamlError(f"Unbalanced flow collection: {content!r}")
    tail = "".join(buf).strip()
    if tail:
        items.append(tail)
    return items


def _parse_flow_list(inner: str) -> List[Any]:
    if not inner.strip():
        return []
    return [_parse_scalar(item) for item in _split_flow_items(inner)]


def _parse_flow_dict(inner: str) -> dict[str, Any]:
    result: dict[str, Any] = {}
    if not inner.strip():
        return result
    for item in _split_flow_items(inner):
        if ":" not in item:
            raise YamlError(f"Invalid flow mapping entry: {item!r}")
        key, val = item.split(":", 1)
        result[key.strip().strip("\"'")] = _parse_scalar(val)
    return result


def _split_key_value(text: str, line_no: int) -> Tuple[str, str]:
    in_single = False
    in_double = False
    escaped = False
    for index, ch in enumerate(text):
        if escaped:
            escaped = False
            continue
        if in_double:
            if ch == "\\":
                escaped = True
            elif ch == '"':
                in_double = False
            continue
        if in_single:
            if ch == "'":
                in_single = False
            continue
        if ch == '"':
            in_double = True
        elif ch == "'":
            in_single = True
        elif ch == ":" and (index + 1 == len(text) or text[index + 1].isspace()):
            key = text[:index].strip()
            if not key:
                raise YamlError(f"Line {line_no}: empty mapping key")
            if len(key) >= 2 and key[0] == key[-1] and key[0] in ("'", '"'):
                key = key[1:-1]
            return key, text[index + 1 :].strip()
    raise YamlError(f"Line {line_no}: expected 'key: value', got {text!r}")


class _YamlParser:
    def __init__(self, text: str) -> None:
        self.lines: List[Tuple[int, int, str]] = []
        self.raw_lines = text.splitlines()
        for line_no, raw in enumerate(self.raw_lines, start=1):
            if "\t" in raw[: len(raw) - len(raw.lstrip(" \t"))]:
                raise YamlError(f"Line {line_no}: tabs are not allowed for YAML indentation")
            stripped = _strip_comment(raw)
            if not stripped.strip():
                continue
            indent = len(stripped) - len(stripped.lstrip(" "))
            self.lines.append((line_no, indent, stripped.lstrip(" ")))
        self.pos = 0

    def parse(self) -> Any:
        if not self.lines:
            return None
        value = self._parse_node(self.lines[0][1])
        if self.pos < len(self.lines):
            line_no, _, content = self.lines[self.pos]
            raise YamlError(f"Line {line_no}: unexpected trailing content {content!r}")
        return value

    def _consume_block_scalar(self, parent_indent: int, style: str, start_line: int) -> str:
        fold = style.startswith(">")
        chomp = "-" if style.endswith("-") else ("+" if style.endswith("+") else "clip")
        raw_index = start_line
        collected: List[str] = []
        block_indent: Optional[int] = None

        while raw_index < len(self.raw_lines):
            raw = self.raw_lines[raw_index]
            if not raw.strip():
                collected.append("")
                raw_index += 1
                continue
            leading = len(raw) - len(raw.lstrip(" "))
            if leading <= parent_indent:
                break
            if block_indent is None:
                block_indent = leading
            collected.append(raw[min(leading, block_indent) :])
            raw_index += 1

        while self.pos < len(self.lines) and self.lines[self.pos][0] <= raw_index:
            self.pos += 1

        if fold:
            paragraphs: List[str] = []
            current: List[str] = []
            for entry in collected:
                if entry == "":
                    if current:
                        paragraphs.append(" ".join(current))
                        current = []
                    paragraphs.append("")
                else:
                    current.append(entry)
            if current:
                paragraphs.append(" ".join(current))
            text = "\n".join(paragraphs)
        else:
            text = "\n".join(collected)

        if chomp == "-":
            return text.rstrip("\n")
        if chomp == "+":
            return text + "\n"
        return text.rstrip("\n") + ("\n" if text.strip() else "")

    def _is_sequence_item(self, content: str) -> bool:
        return content == "-" or content.startswith("- ")

    def _parse_node(self, expected_indent: int) -> Any:
        line_no, indent, content = self.lines[self.pos]
        if indent != expected_indent:
            raise YamlError(
                f"Line {line_no}: expected indent {expected_indent}, got {indent}"
            )
        if self._is_sequence_item(content):
            return self._parse_sequence(expected_indent)
        return self._parse_mapping(expected_indent)

    def _parse_mapping(self, indent: int) -> dict[str, Any]:
        result: dict[str, Any] = {}
        while self.pos < len(self.lines):
            line_no, cur_indent, content = self.lines[self.pos]
            if cur_indent < indent:
                break
            if cur_indent > indent:
                raise YamlError(
                    f"Line {line_no}: unexpected indentation {cur_indent} (expected {indent})"
                )
            if self._is_sequence_item(content):
                break
            key, rest = _split_key_value(content, line_no)
            if key in result:
                raise YamlError(f"Line {line_no}: duplicate mapping key {key!r}")
            self.pos += 1
            if rest in ("|", "|-", "|+", ">", ">-", ">+"):
                result[key] = self._consume_block_scalar(indent, rest, line_no)
            elif rest == "":
                if self.pos < len(self.lines) and (
                    self.lines[self.pos][1] > indent
                    or (
                        self.lines[self.pos][1] == indent
                        and self._is_sequence_item(self.lines[self.pos][2])
                    )
                ):
                    result[key] = self._parse_node(self.lines[self.pos][1])
                else:
                    result[key] = None
            else:
                result[key] = _parse_scalar(rest)
        return result

    def _parse_sequence(self, indent: int) -> List[Any]:
        items: List[Any] = []
        while self.pos < len(self.lines):
            line_no, cur_indent, content = self.lines[self.pos]
            if cur_indent < indent:
                break
            if cur_indent > indent:
                raise YamlError(
                    f"Line {line_no}: unexpected sequence indentation {cur_indent}"
                )
            if not self._is_sequence_item(content):
                break
            after_dash = content[1:].lstrip(" ")
            item_indent = indent + (len(content) - len(after_dash))
            self.pos += 1
            if after_dash == "":
                if self.pos < len(self.lines) and self.lines[self.pos][1] > indent:
                    items.append(self._parse_node(self.lines[self.pos][1]))
                else:
                    items.append(None)
                continue
            if after_dash in ("|", "|-", "|+", ">", ">-", ">+"):
                items.append(self._consume_block_scalar(indent, after_dash, line_no))
                continue
            if _looks_like_mapping(after_dash):
                key, rest = _split_key_value(after_dash, line_no)
                entry: dict[str, Any] = {}
                if rest in ("|", "|-", "|+", ">", ">-", ">+"):
                    entry[key] = self._consume_block_scalar(item_indent, rest, line_no)
                elif rest == "":
                    if self.pos < len(self.lines) and self.lines[self.pos][1] > item_indent:
                        entry[key] = self._parse_node(self.lines[self.pos][1])
                    elif (
                        self.pos < len(self.lines)
                        and self.lines[self.pos][1] == item_indent
                        and self._is_sequence_item(self.lines[self.pos][2])
                    ):
                        entry[key] = self._parse_node(item_indent)
                    else:
                        entry[key] = None
                else:
                    entry[key] = _parse_scalar(rest)
                if self.pos < len(self.lines) and self.lines[self.pos][1] == item_indent:
                    if not self._is_sequence_item(self.lines[self.pos][2]):
                        extra = self._parse_mapping(item_indent)
                        for extra_key, extra_val in extra.items():
                            if extra_key in entry:
                                raise YamlError(
                                    f"Line {line_no}: duplicate mapping key {extra_key!r}"
                                )
                            entry[extra_key] = extra_val
                elif self.pos < len(self.lines) and self.lines[self.pos][1] > item_indent:
                    raise YamlError(
                        f"Line {self.lines[self.pos][0]}: unexpected indentation"
                    )
                items.append(entry)
            else:
                items.append(_parse_scalar(after_dash))
        return items


def _looks_like_mapping(text: str) -> bool:
    if text.startswith(("{", "[")):
        return False
    in_single = False
    in_double = False
    escaped = False
    for index, ch in enumerate(text):
        if escaped:
            escaped = False
            continue
        if in_double:
            if ch == "\\":
                escaped = True
            elif ch == '"':
                in_double = False
            continue
        if in_single:
            if ch == "'":
                in_single = False
            continue
        if ch == '"':
            in_double = True
        elif ch == "'":
            in_single = True
        elif ch == ":" and (index + 1 == len(text) or text[index + 1].isspace()):
            return True
    return False


def parse_yaml(text: str) -> Any:
    return _YamlParser(text).parse()


def _is_nonempty_str(value: Any) -> bool:
    return isinstance(value, str) and bool(value.strip())


def _validate_config(path: Path) -> List[str]:
    errors: List[str] = []
    try:
        data = parse_yaml(path.read_text(encoding="utf-8"))
    except YamlError as exc:
        return [f"{path.name}: {exc}"]
    if not isinstance(data, dict):
        return [f"{path.name}: root must be a YAML mapping"]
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


def _validate_form(path: Path) -> List[str]:
    errors: List[str] = []
    try:
        data = parse_yaml(path.read_text(encoding="utf-8"))
    except YamlError as exc:
        return [f"{path.name}: {exc}"]
    if not isinstance(data, dict):
        return [f"{path.name}: root must be a YAML mapping"]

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
                or not all(_is_nonempty_str(opt) for opt in options)
            ):
                errors.append(f"{prefix} (dropdown) requires non-empty string attributes.options")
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
                    errors.append(
                        f"{prefix}.options[{opt_idx}] requires non-empty 'label'"
                    )
                    continue
                req = opt.get("required")
                if req is not None and not isinstance(req, bool):
                    errors.append(
                        f"{prefix}.options[{opt_idx}].required must be a boolean"
                    )
                lower_label = label.lower()
                if req is True and any(word in lower_label for word in PRIVACY_KEYWORDS):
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

    errors: List[str] = []
    md_files = sorted(
        p for p in template_dir.iterdir() if p.is_file() and p.suffix.lower() in (".md", ".markdown")
    )
    for md_file in md_files:
        errors.append(f"{md_file.name}: legacy Markdown template must be removed")

    yaml_files = sorted(
        p for p in template_dir.iterdir() if p.is_file() and p.suffix.lower() in (".yml", ".yaml")
    )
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
            errors.extend(_validate_config(yaml_file))
        else:
            errors.extend(_validate_form(yaml_file))

    return errors


def _write_valid_fixture(root: Path) -> None:
    root.mkdir(parents=True, exist_ok=True)
    (root / "config.yml").write_text(
        "blank_issues_enabled: false\n"
        "contact_links:\n"
        "  - name: Security vulnerability\n"
        "    url: https://example.com/security\n"
        "    about: Report privately.\n",
        encoding="utf-8",
    )
    (root / "bug_report.yml").write_text(
        "name: Bug report\n"
        "description: Report a problem\n"
        'labels: ["bug"]\n'
        "body:\n"
        "  - type: markdown\n"
        "    attributes:\n"
        "      value: |\n"
        "        Do not paste secrets.\n"
        "  - type: dropdown\n"
        "    id: os\n"
        "    attributes:\n"
        "      label: OS\n"
        "      options:\n"
        "        - macOS 26 (Tahoe)\n"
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

        missing_dir = base / "missing"
        assert validate_directory(missing_dir), "missing directory must fail"

        empty_dir = base / "empty"
        empty_dir.mkdir()
        assert validate_directory(empty_dir), "empty directory must fail"

        leftover_md = base / "leftover-md"
        _write_valid_fixture(leftover_md)
        (leftover_md / "bug_report.md").write_text("# old\n", encoding="utf-8")
        assert any("Markdown" in e for e in validate_directory(leftover_md)), (
            "leftover .md template must fail"
        )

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
        assert any("validations.required" in e for e in validate_directory(bad_checkbox)), (
            "checkboxes with top-level validations.required must fail"
        )

        missing_privacy = base / "missing-privacy"
        _write_valid_fixture(missing_privacy)
        feat = missing_privacy / "feature_request.yml"
        feat.write_text(
            feat.read_text(encoding="utf-8").replace(
                "          required: true\n",
                "          required: false\n",
            ),
            encoding="utf-8",
        )
        assert any("privacy" in e.lower() for e in validate_directory(missing_privacy)), (
            "missing required privacy checkbox must fail"
        )

        missing_dropdown = base / "missing-dropdown"
        _write_valid_fixture(missing_dropdown)
        bug = missing_dropdown / "bug_report.yml"
        bug.write_text(
            bug.read_text(encoding="utf-8").replace("id: install_channel", "id: other_field"),
            encoding="utf-8",
        )
        assert any("install_channel" in e for e in validate_directory(missing_dropdown)), (
            "bug_report.yml missing install_channel dropdown must fail"
        )

        missing_meta = base / "missing-meta"
        _write_valid_fixture(missing_meta)
        feat_meta = missing_meta / "feature_request.yml"
        feat_meta.write_text(
            feat_meta.read_text(encoding="utf-8").replace("description: Suggest an improvement\n", ""),
            encoding="utf-8",
        )
        assert any("description" in e for e in validate_directory(missing_meta)), (
            "missing top-level description must fail"
        )

        bad_indent = base / "bad-indent"
        _write_valid_fixture(bad_indent)
        (bad_indent / "config.yml").write_text("\tblank_issues_enabled: false\n", encoding="utf-8")
        assert any("tabs" in e.lower() for e in validate_directory(bad_indent)), (
            "tab indentation must fail"
        )

    print("check-issue-templates self-test passed (9/9 cases)")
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
