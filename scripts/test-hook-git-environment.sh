#!/bin/sh
# Verifies git hook environment isolation (linked worktree `core.bare` guard)
# and `pre-push` routing across docs-only, Swift, contract, new-branch,
# branch-deletion, and missing-origin/main fallback scenarios.
set -eu
unset $(git rev-parse --local-env-vars)

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/gancho-hook-env.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

fail() {
    echo "test-hook-git-environment: $1" >&2
    exit 1
}

git init -q -b main "$tmp/main"
git init -q --bare "$tmp/remote.git"
git -C "$tmp/main" -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false \
    commit -q --allow-empty -m base
git -C "$tmp/main" worktree add -q -b linked "$tmp/linked"

expect_not_bare() {
    if [ "$(git -C "$tmp/main" config --get core.bare)" != false ]; then
        fail "$1 marked the repository bare"
    fi
}

GIT_DIR="$tmp/main/.git/worktrees/linked" \
    python3 "$root/scripts/restore-xcode-catalog-noise.py" --self-test >/dev/null
expect_not_bare "the catalog self-test"

# The hooks run for real; only what they call is replaced.
mkdir "$tmp/linked/scripts"
printf 'raise SystemExit(0)\n' >"$tmp/linked/scripts/restore-xcode-catalog-noise.py"
printf 'lint check-pr release-check site-check:\n\t@cd "$$(mktemp -d)" && git init -q\n' >"$tmp/linked/Makefile"

git -C "$tmp/linked" -c core.hooksPath="$root/scripts/githooks" \
    -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false \
    commit -q --allow-empty -m change >/dev/null
expect_not_bare "the pre-commit hook"

git -C "$tmp/linked" -c core.hooksPath="$root/scripts/githooks" \
    push -q "$tmp/remote.git" linked >/dev/null 2>&1
expect_not_bare "the pre-push hook"

# Routing matrix for scripts/githooks/pre-push
init_routed_repo() {
    repo_dir="$1"
    remote_dir="$2"
    with_origin="$3"
    log_file="$repo_dir/.hook-calls.log"

    git init -q -b main "$repo_dir"
    git init -q --bare "$remote_dir"
    mkdir -p "$repo_dir/scripts" "$repo_dir/docs" "$repo_dir/Packages/GanchoKit/Sources"
    cp "$root/scripts/classify-ci-changes.py" "$repo_dir/scripts/classify-ci-changes.py"
    printf 'raise SystemExit(0)\n' >"$repo_dir/scripts/restore-xcode-catalog-noise.py"
    cat >"$repo_dir/Makefile" <<EOF
lint:
	@echo lint >> "$log_file"
check-pr:
	@echo check-pr >> "$log_file"
release-check:
	@echo release-check >> "$log_file"
site-check:
	@echo site-check >> "$log_file"
EOF
    git -C "$repo_dir" add .
    git -C "$repo_dir" -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false \
        commit -q -m "chore: seed"
    if [ "$with_origin" = "1" ]; then
        git -C "$repo_dir" remote add origin "$remote_dir"
        git -C "$repo_dir" push -q -u origin main --no-verify
    fi
}

expect_calls() {
    label="$1"
    log_file="$2"
    expected="$3"
    actual=""
    if [ -f "$log_file" ]; then
        actual=$(tr '\n' ' ' <"$log_file" | sed 's/ *$//')
    fi
    if [ "$actual" != "$expected" ]; then
        fail "$label: expected '$expected', got '$actual'"
    fi
}

repo="$tmp/routed"
origin="$tmp/routed-origin.git"
log="$repo/.hook-calls.log"
init_routed_repo "$repo" "$origin" 1

# 1. docs_only push on existing branch -> fast checks only
printf 'note\n' >"$repo/CONTRIBUTING.md"
git -C "$repo" add CONTRIBUTING.md
git -C "$repo" -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false \
    commit -q -m "docs: update contributing"
rm -f "$log"
git -C "$repo" -c core.hooksPath="$root/scripts/githooks" push -q origin main >/dev/null 2>&1
expect_calls "docs_only push" "$log" "release-check site-check"

# 2. swift push -> full check-pr
printf 'let x = 1\n' >"$repo/Packages/GanchoKit/Sources/Sample.swift"
git -C "$repo" add Packages/GanchoKit/Sources/Sample.swift
git -C "$repo" -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false \
    commit -q -m "feat: add sample"
rm -f "$log"
git -C "$repo" -c core.hooksPath="$root/scripts/githooks" push -q origin main >/dev/null 2>&1
expect_calls "swift push" "$log" "check-pr"

# 3. contract push -> full check-pr
printf 'truth\n' >"$repo/docs/PRODUCT-TRUTH.md"
git -C "$repo" add docs/PRODUCT-TRUTH.md
git -C "$repo" -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false \
    commit -q -m "docs: update product truth"
rm -f "$log"
git -C "$repo" -c core.hooksPath="$root/scripts/githooks" push -q origin main >/dev/null 2>&1
expect_calls "contract push" "$log" "check-pr"

# 4. new branch (remote_sha all zeros) with origin/main -> merge-base diff (docs_only)
git -C "$repo" checkout -q -b docs-branch
printf 'more\n' >>"$repo/CONTRIBUTING.md"
git -C "$repo" add CONTRIBUTING.md
git -C "$repo" -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false \
    commit -q -m "docs: branch edit"
rm -f "$log"
git -C "$repo" -c core.hooksPath="$root/scripts/githooks" push -q origin docs-branch >/dev/null 2>&1
expect_calls "new branch docs_only" "$log" "release-check site-check"

# 5. branch deletion (local_sha all zeros) -> skip checks
rm -f "$log"
git -C "$repo" -c core.hooksPath="$root/scripts/githooks" push -q origin --delete docs-branch >/dev/null 2>&1
expect_calls "branch deletion" "$log" ""

# 6. temp repo without origin/main -> fail-open to check-pr
no_origin="$tmp/no-origin"
no_origin_remote="$tmp/no-origin-remote.git"
no_origin_log="$no_origin/.hook-calls.log"
init_routed_repo "$no_origin" "$no_origin_remote" 0
printf 'note\n' >"$no_origin/CONTRIBUTING.md"
git -C "$no_origin" add CONTRIBUTING.md
git -C "$no_origin" -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false \
    commit -q -m "docs: no origin"
rm -f "$no_origin_log"
git -C "$no_origin" -c core.hooksPath="$root/scripts/githooks" push -q "$no_origin_remote" main >/dev/null 2>&1
expect_calls "missing origin/main fail-open" "$no_origin_log" "check-pr"

echo "Hook git environment test passed"
