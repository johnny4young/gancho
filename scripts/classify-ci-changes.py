#!/usr/bin/env python3
"""Classify changed paths and decide whether the macOS Swift suite must run."""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

DOCS_ONLY_EXACT = frozenset({
    "LICENSE",
    ".nvmrc",
    ".github/centinela.json",
})

CONTRACT_DOCS_EXACT = frozenset({
    "docs/ARCHITECTURE.md",
    "docs/DEPLOYMENT-FLOOR.md",
    "docs/PRODUCT-TRUTH.md",
    "docs/SECURITY-MODEL.md",
})

CONTRACT_ROOT_MD = frozenset({
    "README.md",
    "CHANGELOG.md",
})

MANIFEST_PATHS = frozenset({
    "Packages/GanchoKit/Package.swift",
    "Packages/GanchoKit/Package.resolved",
    "Dependencies/Package.resolved",
    "project.yml",
})

SWIFT_EXACT = frozenset({
    "project.yml",
    "Makefile",
    ".swiftlint.yml",
    ".swift-format",
})

SWIFT_PREFIXES = (
    "Packages/",
    "Apps/",
    "Tests/",
)

CONTRACT_PREFIXES = (
    ".github/",
    "docs/",
    "site/",
    "packaging/",
    "scripts/",
    "Resources/",
)


def normalize_path(raw: str) -> str:
    path = raw.strip()
    while path.startswith("./"):
        path = path[2:]
    return path


def classify_path(raw: str) -> str:
    """Return 'docs_only', 'contract', or 'swift' (fail-open for unknown paths)."""
    path = normalize_path(raw)
    if not path:
        return "swift"

    # Strict allowlist for docs_only; everything else runs tests.
    if path in DOCS_ONLY_EXACT:
        return "docs_only"
    if (
        path.startswith("docs/")
        and path.endswith(".md")
        and not path.startswith("docs/releases/")
        and path not in CONTRACT_DOCS_EXACT
    ):
        return "docs_only"
    if "/" not in path and path.endswith(".md") and path not in CONTRACT_ROOT_MD:
        return "docs_only"

    if path in SWIFT_EXACT or path.endswith(".swift") or path.endswith(".xcstrings"):
        return "swift"
    if path.startswith(SWIFT_PREFIXES):
        return "swift"

    if path in CONTRACT_ROOT_MD or path.startswith(CONTRACT_PREFIXES):
        return "contract"

    return "swift"


def evaluate(
    files: list[str],
    *,
    event: str,
    repo: str = "",
    head_repo: str = "",
    author: str = "",
    commit_authors: list[str] | None = None,
    owner: str = "",
    labels: list[str] | None = None,
) -> dict[str, bool]:
    normalized = [normalize_path(item) for item in files if item.strip()]
    label_set = {item.strip() for item in (labels or []) if item.strip()}
    commits = commit_authors if commit_authors is not None else []

    if event == "workflow_dispatch":
        return {"swift": True, "contract": True, "run_macos": True}

    if not normalized:
        # Fail open when the diff is unexpectedly empty.
        return {"swift": True, "contract": False, "run_macos": True}

    kinds = {classify_path(path) for path in normalized}
    has_swift = "swift" in kinds
    has_contract = "contract" in kinds
    touches_manifest = any(path in MANIFEST_PATHS for path in normalized)

    if event == "push":
        run_macos = has_swift or has_contract
    elif event == "pull_request":
        is_fork = not repo or not head_repo or head_repo.lower() != repo.lower()
        non_owner_pr = not owner or not author or author.lower() != owner.lower()
        non_owner_commit = not commits or any(
            not commit_author.strip() or commit_author.strip().lower() != owner.lower()
            for commit_author in commits
        )
        labeled_macos = "ci: macos" in label_set
        run_macos = (
            is_fork
            or non_owner_pr
            or non_owner_commit
            or labeled_macos
            or touches_manifest
        )
    else:
        run_macos = True

    return {
        "swift": has_swift,
        "contract": has_contract,
        "run_macos": run_macos,
    }


def _assert_equal(actual: object, expected: object, label: str) -> None:
    if actual != expected:
        raise AssertionError(f"{label}: expected {expected!r}, got {actual!r}")


def run_self_test() -> None:
    owner = "johnny4young"
    repo = "johnny4young/gancho"

    # Path taxonomy checks
    _assert_equal(classify_path("LICENSE"), "docs_only", "LICENSE")
    _assert_equal(classify_path(".nvmrc"), "docs_only", ".nvmrc")
    _assert_equal(classify_path(".github/centinela.json"), "docs_only", "centinela.json")
    _assert_equal(classify_path("CONTRIBUTING.md"), "docs_only", "CONTRIBUTING.md")
    _assert_equal(classify_path("docs/ACCESSIBILITY.md"), "docs_only", "docs/ACCESSIBILITY.md")
    _assert_equal(classify_path("docs/DEPLOYMENT-FLOOR.md"), "contract", "DEPLOYMENT-FLOOR")
    _assert_equal(classify_path("docs/PRODUCT-TRUTH.md"), "contract", "PRODUCT-TRUTH")
    _assert_equal(classify_path("docs/SECURITY-MODEL.md"), "contract", "SECURITY-MODEL")
    _assert_equal(classify_path("docs/ARCHITECTURE.md"), "contract", "ARCHITECTURE")
    _assert_equal(classify_path("docs/releases/v0.15.0.md"), "contract", "release notes")
    _assert_equal(classify_path("README.md"), "contract", "README.md")
    _assert_equal(classify_path("CHANGELOG.md"), "contract", "CHANGELOG.md")
    _assert_equal(classify_path(".github/workflows/ui-tests.yml"), "contract", "ui-tests.yml")
    _assert_equal(classify_path(".github/workflows/ui-test-focus.yml"), "contract", "ui-test-focus")
    _assert_equal(classify_path("site/appcast.xml"), "contract", "site/appcast.xml")
    _assert_equal(classify_path("site/assets/gancho-mark.svg"), "contract", "site asset")
    _assert_equal(classify_path("Resources/Brand/gancho-mark.svg"), "contract", "Resources/Brand")
    _assert_equal(classify_path("packaging/Casks/gancho.rb"), "contract", "cask")
    _assert_equal(classify_path("scripts/check-coverage.sh"), "contract", "shell script")
    _assert_equal(classify_path("scripts/check-dependency-resolution.swift"), "swift", "swift script")
    _assert_equal(classify_path("Packages/GanchoKit/Sources/Foo.swift"), "swift", "package swift")
    _assert_equal(classify_path("Packages/GanchoKit/README.txt"), "swift", "non-swift in Packages")
    _assert_equal(classify_path("Apps/GanchoMac/App.swift"), "swift", "app swift")
    _assert_equal(classify_path("unknown-top-level.cfg"), "swift", "unknown path fail-open")

    # Push matrix
    _assert_equal(
        evaluate(["CONTRIBUTING.md"], event="push"),
        {"swift": False, "contract": False, "run_macos": False},
        "push docs_only",
    )
    _assert_equal(
        evaluate(["docs/PRODUCT-TRUTH.md"], event="push"),
        {"swift": False, "contract": True, "run_macos": True},
        "push contract",
    )
    _assert_equal(
        evaluate(["Packages/GanchoKit/Sources/Foo.swift"], event="push"),
        {"swift": True, "contract": False, "run_macos": True},
        "push swift",
    )

    # Pull request matrix
    base_pr = {
        "event": "pull_request",
        "repo": repo,
        "head_repo": repo,
        "author": owner,
        "commit_authors": [owner],
        "owner": owner,
        "labels": [],
    }
    _assert_equal(
        evaluate(["CONTRIBUTING.md"], **base_pr),
        {"swift": False, "contract": False, "run_macos": False},
        "pr owner docs_only",
    )
    _assert_equal(
        evaluate(["Packages/GanchoKit/Sources/Foo.swift"], **base_pr),
        {"swift": True, "contract": False, "run_macos": False},
        "pr owner swift skips macos",
    )
    _assert_equal(
        evaluate([".github/workflows/ui-tests.yml"], **base_pr),
        {"swift": False, "contract": True, "run_macos": False},
        "pr owner contract skips macos",
    )
    _assert_equal(
        evaluate(["Packages/GanchoKit/Package.resolved"], **base_pr),
        {"swift": True, "contract": False, "run_macos": True},
        "pr owner manifest runs macos",
    )
    _assert_equal(
        evaluate(["Dependencies/Package.resolved"], **base_pr),
        {"swift": True, "contract": False, "run_macos": True},
        "pr owner app lock runs macos",
    )
    _assert_equal(
        evaluate(["project.yml"], **base_pr),
        {"swift": True, "contract": False, "run_macos": True},
        "pr owner project.yml runs macos",
    )
    _assert_equal(
        evaluate(
            ["Packages/GanchoKit/Sources/Foo.swift"],
            **{**base_pr, "commit_authors": [owner, "centinela-bot[bot]"]},
        ),
        {"swift": True, "contract": False, "run_macos": True},
        "pr with bot commit runs macos",
    )
    _assert_equal(
        evaluate(
            ["Packages/GanchoKit/Sources/Foo.swift"],
            **{**base_pr, "commit_authors": [owner, ""]},
        ),
        {"swift": True, "contract": False, "run_macos": True},
        "pr with missing commit author runs macos",
    )
    _assert_equal(
        evaluate(
            ["CONTRIBUTING.md"],
            **{**base_pr, "head_repo": "contributor/gancho"},
        ),
        {"swift": False, "contract": False, "run_macos": True},
        "pr fork runs macos",
    )
    _assert_equal(
        evaluate(
            ["CONTRIBUTING.md"],
            **{**base_pr, "author": "dependabot[bot]", "commit_authors": ["dependabot[bot]"]},
        ),
        {"swift": False, "contract": False, "run_macos": True},
        "pr dependabot runs macos",
    )
    _assert_equal(
        evaluate(
            ["CONTRIBUTING.md"],
            **{**base_pr, "labels": ["ci: macos"]},
        ),
        {"swift": False, "contract": False, "run_macos": True},
        "pr ci: macos label runs macos",
    )
    _assert_equal(
        evaluate([], event="workflow_dispatch"),
        {"swift": True, "contract": True, "run_macos": True},
        "workflow_dispatch",
    )
    _assert_equal(
        evaluate([], **base_pr),
        {"swift": True, "contract": False, "run_macos": True},
        "empty files fail-open",
    )

    print("✓ CI change classifier self-test passed")


def _read_lines(path: str | None) -> list[str]:
    if path is None:
        return []
    return Path(path).read_text(encoding="utf-8").splitlines()


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="Classify changed paths for CI and hooks.")
    parser.add_argument("--self-test", action="store_true", help="Run built-in unit checks.")
    parser.add_argument("--event", default="pull_request", help="GitHub event name.")
    parser.add_argument("--repo", default="", help="Base repository owner/name.")
    parser.add_argument("--head-repo", default="", help="Head repository owner/name.")
    parser.add_argument("--author", default="", help="PR author login.")
    parser.add_argument("--owner", default="", help="Repository owner login.")
    parser.add_argument(
        "--commit-authors-file",
        default=None,
        help="File containing one commit author login per line (empty line = unknown).",
    )
    parser.add_argument(
        "--labels-file",
        default=None,
        help="File containing one PR label name per line.",
    )
    parser.add_argument(
        "--files-file",
        default=None,
        help="File containing one changed path per line (defaults to stdin).",
    )
    parser.add_argument(
        "--format",
        choices=("github", "shell"),
        default="github",
        help="Output key=value format.",
    )
    args = parser.parse_args(argv)

    if args.self_test:
        run_self_test()
        return 0

    if args.files_file is not None:
        files = _read_lines(args.files_file)
    else:
        files = sys.stdin.read().splitlines()

    commit_authors = _read_lines(args.commit_authors_file) if args.commit_authors_file else None
    labels = _read_lines(args.labels_file) if args.labels_file else None

    result = evaluate(
        files,
        event=args.event,
        repo=args.repo,
        head_repo=args.head_repo,
        author=args.author,
        commit_authors=commit_authors,
        owner=args.owner,
        labels=labels,
    )

    for key in ("swift", "contract", "run_macos"):
        print(f"{key}={'true' if result[key] else 'false'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
