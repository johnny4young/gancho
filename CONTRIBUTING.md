# Contributing

Gancho is source-available under **[FSL-1.1-MIT](LICENSE)** (Functional Source
License, Version 1.1, converting to MIT two years after each release).
Contributions — bug reports, fixes, and features — are welcome. By submitting a contribution, you grant the project maintainer a perpetual,
irrevocable, worldwide, non-exclusive, royalty-free, sublicensable copyright
and patent license to use, modify, redistribute, and relicense your
contribution as part of Gancho (including under FSL-1.1-MIT, MIT upon
conversion, and commercial offerings). Open an issue to discuss larger changes first, then
send a pull request.

## Prerequisites

- An Apple Silicon Mac with macOS 15.0+ to run the app (macOS 26+ for the Foundation Models and Liquid Glass tiers), Xcode 26+ to build
- XcodeGen: `brew install xcodegen`
- SwiftLint: `brew install swiftlint`
- Node.js, the LTS line in `.nvmrc`, for `make site-check` (`fnm install`)

## Workflow

```bash
make test        # fast feedback: package unit tests
make check-pr    # full local pre-PR gate: lint + package tests + coverage floor
make site-check  # verify static site structure, contrast, and product-truth checks
make open        # generate + open the Xcode project
make format      # before every commit
make lint        # CI runs this with --strict
```

Conventions live in [AGENTS.md](AGENTS.md). Architecture decisions live in
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md), localization rules in
[docs/LOCALIZATION.md](docs/LOCALIZATION.md), and public claim verification in
[docs/PRODUCT-TRUTH.md](docs/PRODUCT-TRUTH.md). Product scope and acceptance
criteria are tracked in the maintainer's local planning docs (not committed) —
PRs and commits describe the functionality they deliver.

## Branches & pull requests

- **Never commit straight to `main`.** Branch off `main` with a
  [Conventional Commits](https://www.conventionalcommits.org/)-style name:
  `feat/…`, `fix/…`, `refactor/…`, `chore/…`, `docs/…`.
- One coherent change per branch. Keep the PR reviewable; split unrelated work.
- Open the PR against `main` (`gh pr create --base main`). Use Conventional
  Commits for the title and messages.
- **CI must be green before merge.** The `CI` workflow runs `PR Gate (Linux)` on
  every pull request (swift-format, SwiftLint, dependency locks, release/site/product-truth
  checks, and script self-tests). The macOS package test + coverage (≥ 80% floor)
  suite runs automatically on `push: main` (swift/contract changes), external forks,
  bot or non-maintainer commits, manifest changes (`Package.swift`, `Package.resolved`,
  `project.yml`), and PRs labeled `ci: macos` (add the label and choose **Re-run all jobs**).
  Run `make check-pr` locally before pushing.
- PRs merge with a **merge commit** once `PR Gate (Linux)` passes and every review
  thread is resolved. **The branch is deleted automatically on merge** — start each
  new change from a fresh branch off the updated `main` rather than reusing a merged one.
- Don't put internal planning identifiers in code comments, commit messages, or
  PR text; the product-truth gate rejects them.
