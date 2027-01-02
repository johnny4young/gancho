# Releasing Gancho

Gancho's release lane is fail-closed: one source of truth for versions, an
auditable changelog, a tagged GitHub Release workflow, a reproducible macOS DMG,
artifact QA, and a signed Sparkle update feed.

The App Store/TestFlight submission path and any production payment/account
setup remain owner-gated. This runbook covers the repository mechanics that keep
release metadata synchronized.

## Routine release, step by step

v0.11.1 and v0.12.0 followed this path: a release-prep PR, a tag on its merge
commit, which makes `release.yml` build, sign, notarize and publish everything,
then a post-publication alignment PR. An agent can follow this section top to
bottom; the sections below hold the detail behind each step.

1. **Agree the version.** Find the last tag with
   `git describe --tags --abbrev=0` and audit the range with
   `git log --oneline <last-tag>..origin/main`. Minor when the range ships
   features, patch when it only fixes. The author confirms the version before
   anything changes.
2. **Open the release-prep PR** from a worktree on `origin/main`, on a branch
   named `chore/release-X.Y.Z`, titled `chore(release): prepare vX.Y.Z`. It
   changes:
   - `project.yml`: `MARKETING_VERSION` to `X.Y.Z` and `CURRENT_PROJECT_VERSION`
     to the previous build number plus one.
   - `CHANGELOG.md`: rename the `[Unreleased]` content to
     `## [X.Y.Z] - YYYY-MM-DD` under a fresh, empty `## [Unreleased]`. Each
     `### Added`/`### Changed`/`### Fixed` heading appears once per version.
   - `docs/releases/vX.Y.Z.md`: the GitHub release body. Its first line is
     `# Gancho vX.Y.Z — <tagline>`, and it needs `## Install or update`,
     `## Availability` and `## Release verification`; copy the shape of the
     previous note. Until publication, the verification section says the
     candidate is not published yet.
   - `scripts/homebrew/gancho.rb`: `version "X.Y.Z"`. When the macOS deployment
     floor changes, also update `depends_on macos:` in `packaging/Casks/gancho.rb`
     (keep its published `version` and `sha256` until step 10).
   - `Packages/GanchoKit/Sources/GanchoMCP/MCPServer.swift`:
     `defaultServerVersion` to `X.Y.Z` (the version `gancho mcp` reports).
   - README status lines (`**Status: public <last>…**` stays on the published
     version; `**Source version: vX.Y.Z (unreleased).**`), the hero screenshot
     and caption, and `docs/PRODUCT-TRUTH.md`.
   - `site/index.html`: both languages of the `rel.kicker` (Spanish
     `En preparación · vX.Y.Z` in the markup, English `In preparation · vX.Y.Z`
     in the i18n table), `site/assets/vX.Y.Z-release.png` with matching
     `og:image`/`twitter:image`, the previous release moved into the recent
     milestones and archive, and the previous release's `release-X-Y-Z` id
     added to the ordered list in `scripts/check-site.sh`.
   - `docs/release-announcements.md`: the entry for the version, marked not to
     post before publication.

   Step 2 of [Tagged release flow](#tagged-release-flow) and the screenshot
   rules in its step 3 apply. Write the PR body with what ships, the gates run,
   and the hosted UI run on the candidate. Merge it with a merge commit once CI
   is green. **Its merge commit is the release commit.**
3. **Prove the release commit.**
   - `make release-check` and `make site-check` pass on it (CI runs both).
   - The `CI` push run on the release commit is green:
     `gh run list --workflow ci.yml --branch main --limit 3`.
   - Locally, sequentially: `make format` (no diff), `make lint`, `make test`,
     `make build`, `make build-ios`.
   - The hosted UI suite on the candidate:
     `gh workflow run ui-tests.yml --ref <branch> -f scope=full`. Inspect the
     executed tests, skips and failures, and list known failures in the PR.
   - The first launch on macOS 15, on the same branch:
     `gh workflow run macos-15-canary.yml --ref <branch>`. `release.yml` repeats
     it only after the tag is public, when a code fix means moving the tag.
4. **Check the prerequisites.** `release.yml` reads these repository secrets
   (names only; values live in GitHub and the author's Keychain):
   `MACOS_CERTIFICATE_P12`, `MACOS_CERTIFICATE_PASSWORD`,
   `MACOS_CODE_SIGN_IDENTITY`, `MACOS_SIGN_TEAM_ID`,
   `MACOS_PROVISIONING_PROFILE_BASE64`, `MACOS_NOTARY_KEY_P8`,
   `MACOS_NOTARY_KEY_ID`, `MACOS_NOTARY_KEY_ISSUER_ID`,
   `SPARKLE_EDDSA_PRIVATE_KEY` and `TAP_DEPLOY_KEY`. Confirm they exist with
   `gh secret list`, and confirm the Polar repository variables
   (`GANCHO_POLAR_ORGANIZATION_ID`, `GANCHO_POLAR_BENEFIT_ID`,
   `GANCHO_POLAR_CHECKOUT_URL`) exist with `gh variable list`. If the release adds a CloudKit field, deploy the schema
   first ([Deploying the CloudKit schema](#deploying-the-cloudkit-schema)).
   Also check the Developer ID provisioning profile has not expired; ask the
   author where the current profile file is.
5. **Signed dry run, when possible.** With the Developer ID identity, the
   `gancho-notary` Keychain profile and the provisioning profile on this Mac,
   run step 7 of [Tagged release flow](#tagged-release-flow) from a detached
   worktree at the release commit. v0.12.0 was cut without the profile on the
   local Mac, so `release.yml` on the tag was its first signed build; skip this
   step only with the author's OK, and say so in the prep PR.
6. **Stop and ask.** Show the author the release commit SHA, the version and
   build, the title (`vX.Y.Z`, see [Title format](#title-format)) and
   `docs/releases/vX.Y.Z.md`, and wait for an explicit OK. Pushing the tag
   publishes immediately: there is no draft stage.
7. **Tag and push** the release commit, never `HEAD` of a moved `main`:

   ```bash
   git tag -a vX.Y.Z -m "Gancho vX.Y.Z" <release-commit>
   git push origin vX.Y.Z
   ```

   `release.yml` verifies (sync guard, tag equals `MARKETING_VERSION`, curated
   note, lint, tests, both builds, a first launch on macOS 15), then builds and
   notarizes the DMG, runs `qa-release.sh`, signs the appcast, publishes the
   GitHub release with the DMG, its `.sha256`, `gancho-cask-update.txt` and
   `appcast.xml`, bumps the cask in `johnny4young/homebrew-tap`, and deploys the
   appcast to GitHub Pages.
   Watch it with `gh run watch <run-id>`; it takes about 20 minutes.
8. **Recover a partial publish** without rebuilding:
   - Pages step failed (it did for v0.12.0):
     `gh workflow run appcast-redeploy.yml -f tag=vX.Y.Z`.
   - Cask step skipped or failed:
     `gh workflow run update-cask.yml -f tag=vX.Y.Z`.
   - Failed before `Publish GitHub release`: no release exists, but the tag
     does. Ask the author before deleting or moving a pushed tag.
9. **Verify it is live.**
   - `gh release view vX.Y.Z` lists `Gancho-X.Y.Z.dmg`, its `.sha256`,
     `gancho-cask-update.txt` and `appcast.xml`.
   - Download into a scratch directory and QA the published bytes:
     `gh release download vX.Y.Z --pattern 'Gancho-*' --dir <scratch>`, then
     `shasum -a 256 <scratch>/Gancho-X.Y.Z.dmg` must print the hash in
     `Gancho-X.Y.Z.dmg.sha256` (the sidecar names `dist/…`, so `shasum -c` does
     not apply), and
     `REQUIRE_SYNC_ENTITLEMENTS=1 ./scripts/qa-release.sh <scratch>/Gancho-X.Y.Z.dmg`
     must pass.
   - The signed DMG opens on macOS 15:
     `gh workflow run macos-15-canary.yml -f release_tag=vX.Y.Z`. The gate in
     `release.yml` launches an unsigned build.
   - The feed: `curl -fsSL https://johnny4young.github.io/gancho/appcast.xml`
     has an item with `sparkle:shortVersionString` `X.Y.Z`.
   - The cask:
     `gh api repos/johnny4young/homebrew-tap/contents/Casks/gancho.rb --jq .content | base64 -d`
     shows the new `version` and the sidecar's `sha256`.
10. **Open the alignment PR**, titled
    `docs(release): align the repository with the published vX.Y.Z`:
    - `packaging/Casks/gancho.rb`: the published `version` and `sha256`.
    - `site/appcast.xml`: the release's `appcast.xml` asset. This mirror is the
      base the next release's `generate_appcast` extends, so keep it current.
    - README `**Status: public vX.Y.Z…**`, `docs/PRODUCT-TRUTH.md`,
      `docs/DEPLOYMENT-FLOOR.md`, the site kicker (`Disponible · vX.Y.Z`,
      `Available now · vX.Y.Z`) and the three landing DMG size badges
      (`data-dmg-size`, the appcast length in decimal MB;
      `scripts/check-product-truth.sh` prints the expected value).
    - The `CHANGELOG.md` date set to the publication day, plus an
      `[Unreleased]` `### Fixed` entry for the alignment itself.
    - `docs/releases/vX.Y.Z.md` `## Release verification`: publication date,
      release commit, build number, release workflow run, any redeploy run, and
      the DMG SHA-256. After it merges, sync the published body with
      `gh release edit vX.Y.Z --notes-file docs/releases/vX.Y.Z.md`.
11. **Symbols.** `release.yml` does not keep the dSYM: the runner's
    `build/release-macos-direct` is discarded, and no symbols are attached to
    the release. A local signed dry run leaves its dSYM under
    `build/release-macos-direct/Build/Products/Release/`, but it belongs to that
    build, not to the published binary. Ask the author before relying on
    symbolication of a released crash.
12. **Clean up** the release worktrees and any scratch downloads.

### Title format

The GitHub release title is the bare tag, set by `release.yml`: `v0.12.0`,
`v0.11.1`, `v0.11.0`, `v0.10.2`. The story lives in the body's first line,
`docs/releases/vX.Y.Z.md`, for example
`# Gancho v0.12.0 — A new look, and a lighter Mac app` and
`# Gancho v0.11.1 — Windows in front, a quieter idle`.

## Release artifacts

| Artifact | Status | Produced by |
| --- | --- | --- |
| macOS `Gancho.app` ZIP | Local/fork development artifact | `scripts/package-macos-zip.sh` |
| macOS `Gancho.dmg` (direct-download channel) | Developer ID + notarization + Sparkle + production CloudKit build (`GANCHO_DIRECT_DOWNLOAD`) | `scripts/package-macos-dmg.sh` / `.github/workflows/release.yml` |
| Sparkle `appcast.xml` | EdDSA-signed update feed; `release.yml` deploys it to GitHub Pages at the app's `SUFeedURL`, and `site/appcast.xml` is the committed mirror the next release extends | `scripts/generate-appcast.sh` |
| GitHub release notes | Curated outcome-led notes, versioned with the tagged source | `docs/releases/vX.Y.Z.md` + `.github/workflows/release.yml` |
| Homebrew cask (`gancho`) | `brew install --cask gancho` installs the GUI app **and** the bundled `gancho` CLI (symlinked onto PATH) from the notarized DMG; the cask is edited in `packaging/Casks/gancho.rb` and `update-cask.yml` regenerates and pushes it to [johnny4young/homebrew-tap](https://github.com/johnny4young/homebrew-tap) | `packaging/Casks/gancho.rb` + `update-cask.yml` |
| CLI Homebrew formula template | Alternative from-source install of just the `gancho` CLI + MCP server (the cask already bundles it); not published to the tap, but `make release-check` keeps its version synced | `scripts/homebrew/gancho.rb` |
| Marketing website | Static landing deployed from `site/` to Cloudflare Pages; GitHub Pages serves only the signed appcast and redirect stub | `.github/workflows/pages.yml` + `.github/workflows/release.yml` |

The unsigned ZIP path is for local and fork validation only. A production direct
download must use a Developer ID Application certificate, a matching production
CloudKit/Push provisioning profile, and notarization credentials. The tagged
workflow refuses to publish if any of these or the Sparkle signing key is absent.

## Version sources of truth

- `project.yml` owns `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` for every
  app target generated by XcodeGen.
- `CHANGELOG.md` must keep `## [Unreleased]` at the top and the newest versioned
  `## [x.y.z]` heading equal to `MARKETING_VERSION`. A prepared heading is not
  proof that the artifact has been published.
- `docs/releases/vX.Y.Z.md` is the concise GitHub Release story for the current
  `MARKETING_VERSION`. It must cover user outcomes, installation or update,
  availability limits, and verified release evidence.
- `scripts/homebrew/gancho.rb` is the CLI formula template. Its `version` must
  match `MARKETING_VERSION`; `make release-check` fails otherwise.
- `.github/workflows/release.yml` refuses to publish a tag whose `vX.Y.Z` does
  not match `MARKETING_VERSION`.

Public availability is independent of the source version. The README's public
status and website download requirements describe the latest verified published
artifact; candidate notes remain explicitly unreleased until publication. Do
not advance download claims when merely preparing a version. After authorized
publication, reconcile the public tag, release notes, artifact requirements and
both website languages against the release that actually exists.

Run the sync guard locally before tagging:

```bash
make release-check
```

## Local dry run

```bash
make release-check
VERSION=0.1.0 ./scripts/package-macos-zip.sh
./scripts/qa-release.sh dist/Gancho-0.1.0.zip
```

With no signing identity the script creates an unsigned ZIP and prints a clear
warning. Once a Developer ID identity is available, run a signed local dry run:

```bash
CODE_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
MACOS_NOTARY_KEY_P8="$HOME/keys/AuthKey_XXXXXXXXXX.p8" \
MACOS_NOTARY_KEY_ID="XXXXXXXXXX" \
MACOS_NOTARY_KEY_ISSUER_ID="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx" \
VERSION=0.1.0 ./scripts/package-macos-zip.sh
```

## Tagged release flow

1. Update `project.yml`:
   - `MARKETING_VERSION` to the semantic version you are shipping.
   - `CURRENT_PROJECT_VERSION` to a monotonically increasing build number.
2. Audit the complete release range before writing the story. Do not rely only
   on `[Unreleased]`; compare every merged commit since the previous tag:

   ```bash
   previous_tag="$(git describe --tags --abbrev=0)"
   git log --oneline "${previous_tag}..HEAD"
   ```

   Turn that inventory into outcome-led copy for every shipped feature. Update
   the dated `CHANGELOG.md` entry, `docs/releases/vX.Y.Z.md`, the README's
   current-release section, `docs/PRODUCT-TRUTH.md`, both website languages,
   and the pull request body. Keep implementation detail as proof, not as the
   headline. The curated release note must also state installation and update
   paths, honest availability limits, automated artifact evidence, and any
   manual smoke result actually completed for that exact candidate.
3. Capture one privacy-safe, fixture-backed product screenshot from the release
   build with a focused XCUITest. Publish it as
   `site/assets/vX.Y.Z-release.png`, embed it in the README and website, and use
   its absolute `https://gancho.app/...` URL for Open Graph and Twitter cards.
   Crop through the tested app surface; never publish a full-desktop capture or
   unrelated user content. Inspect the image at desktop and mobile breakpoints.
   The panel screens in the README and the website's screens band come from
   `ProductScreensUITests` the same way: run `make test-ui` and
   `make ui-evidence`, then scale the `screen-panel-*` attachments to 1200 px
   wide into `site/assets/` when the panel they show has changed. Captures from
   the hosted UI workflow's evidence artifact are 1x (864 px) and are published
   at their native size, with the `<img>` width/height updated to match.
4. Keep the website's release hierarchy current: feature the version being
   shipped with its screenshot, move the previous current release into the
   compact recent-evolution milestones, and keep the full collapsible archive
   newest first. Do not invent historical screenshots when authentic product
   evidence is unavailable.
5. Update `scripts/homebrew/gancho.rb` to the same version;
   `make release-check` requires it.
6. Run the gates, sequentially:

   ```bash
   make release-check
   make site-check
   make format
   make lint
   make test
   make build
   make build-ios
   ```

   Also run package coverage and explicitly dispatch the native UI workflow on
   the exact candidate SHA; it does not run automatically for every PR. Inspect
   executed tests and skips, not only job badges. Complete the signed-device
   matrix and accessibility checks separately; hosted UI is not that evidence.

7. **Build the signed dry run before tagging** whenever the provisioning
   profile is on this Mac; skipping it needs the author's OK (see
   [Routine release](#routine-release-step-by-step), step 5). CI never
   notarizes, so signing and notarization defects stay invisible until a
   real notarized build, and a tag that fails at that point leaves a pushed
   tag with no artifact. Prerequisites are listed under
   [Cutting a direct-download release](#cutting-a-direct-download-release):

   ```bash
   CODE_SIGN_IDENTITY="Developer ID Application: <Name> (JGWX5ZT2N2)" \
   MACOS_SIGN_TEAM_ID=JGWX5ZT2N2 \
   MACOS_PROVISIONING_PROFILE="$HOME/Downloads/Gancho.provisionprofile" \
   MACOS_NOTARY_KEYCHAIN_PROFILE=gancho-notary \
   GANCHO_POLAR_ORGANIZATION_ID="<polar-org-id>" \
   GANCHO_POLAR_BENEFIT_ID="<polar-benefit-id>" \
   GANCHO_POLAR_CHECKOUT_URL="<polar-checkout-url>" \
   REQUIRE_PRODUCTION_RELEASE=1 make package-dmg
   REQUIRE_SYNC_ENTITLEMENTS=1 ./scripts/qa-release.sh "dist/Gancho-X.Y.Z.dmg"
   ```

   It must reach `✓ Notarized and stapled` for both the app and the DMG. If it
   does not, see
   [Notarization and profile failures](#notarization-and-profile-failures)
   before changing anything.
8. Review the rendered README, website, social card, and release pull request as
   a prospective user: the new capabilities, trust boundary, and reason to
   upgrade should be clear without reading the diff.
9. Merge the release-prep PR, wait for the author's OK, then tag its merge
   commit and push only the tag:

   ```bash
   git tag -a vX.Y.Z -m "Gancho vX.Y.Z" <release-commit>
   git push origin vX.Y.Z
   ```

The release workflow re-runs the sync guard, validates the tagged version's
curated release note, and runs lint, tests, and both app builds before
publishing. The publish job packages the macOS app, computes a SHA-256 sidecar,
validates the mounted DMG and its embedded profile, publishes the curated note,
and attaches the DMG, checksum, cask update, and signed appcast. The workflow
does not fall back to an auto-generated pull-request list.

## Direct-download channel (DMG + Sparkle auto-update)

The direct-download build turns on `GANCHO_DIRECT_DOWNLOAD`, updates itself
with [Sparkle](https://sparkle-project.org), and verifies Pro keys through Polar
Customer Portal (see [Direct-download Pro status](#direct-download-pro-status-payments)).
The App Store build never links the updater. `Sparkle.framework` and its CLI tools are fetched (checksum-pinned)
into the git-ignored `Vendor/` by `scripts/fetch-sparkle.sh`; `make project`,
CI, and the packaging scripts all run it first.

The production profile makes the artifact capable of connecting to CloudKit;
it does not grant product access. `SyncEnablement` also requires the Pro tier, so
a clean public direct install remains Free and local-only until the user activates
a valid Polar Pro license key.

### Sparkle update keys

- The **public** EdDSA key is baked into the app as `SUPublicEDKey` (in
  `Apps/GanchoMac/Info.plist`). The app rejects any update whose signature does
  not verify against it.
- The **private** EdDSA key was created by `Vendor/bin/generate_keys`. The CI
  release signs the appcast with it from the `SPARKLE_EDDSA_PRIVATE_KEY` secret
  (`generate_keys -x` exports it); a local `make appcast` reads it from the
  maintainer's login Keychain instead. Confirm the keypair before a release:

  ```bash
  Vendor/bin/generate_keys -p   # must equal SUPublicEDKey in Info.plist
  ```

### App signing entitlements

The direct-download build signs with
`Apps/GanchoMac/Gancho-DirectDownload.entitlements`, which requests the production
CloudKit container and push environment. Apple treats these as restricted
entitlements, so the app must embed a matching Developer ID provisioning profile
at `Gancho.app/Contents/embedded.provisionprofile`. The packaging and QA scripts
validate the profile team, app identifier, expiration, CloudKit container,
production environment, push environment, and final signed entitlements.

Before cutting the first sync-enabled direct release, the owner must:

1. enable iCloud/CloudKit and Push Notifications for the explicit macOS App ID;
2. create and download a Developer ID provisioning profile for
   `com.johnny4young.gancho` with those capabilities;
3. deploy the required CloudKit schema to the production environment (see
   [Deploying the CloudKit schema](#deploying-the-cloudkit-schema));
4. activate Pro through a production-safe path on a clean install and confirm
   the entitlement survives relaunch and update without any private signing key
   in the application;
5. run the signed release candidate on two Macs using the same Apple Account and
   pass [the two-Mac matrix](#the-two-mac-matrix).

### The two-Mac matrix

The default last gate before a sync-enabled tag. It exists because everything below is
invisible to CI: the tests run against a fake sync engine, so the only proof
that the **signed, profile-backed** artifact talks to the **Production**
CloudKit schema is running it.

If the maintainer explicitly defers this matrix for an early release, its notes
must state the untested boundaries and the matrix must use the released artifact
after publication. Such an exception is not a pass and never waives signing,
notarization, integrity or automated checks.

Use the artifact you are about to publish — not a Debug build. A Debug build
talks to the *Development* environment, where `CKSyncEngine` creates missing
fields on the fly, so it cannot detect the one failure this gate is for: a
field missing from the Production schema, which is rejected rather than
created. Install the DMG on both Macs, sign both into the **same Apple
Account**, and enable iCloud Drive on both.

Notation: **A** and **B** are the two Macs. "converges" means the change
appears on the other Mac without any manual refresh, and its footer settles on
**Synced** (`checkmark.icloud`) rather than staying on **Waiting to sync · N**.

| # | Step | Do it on | Pass condition |
| --- | --- | --- | --- |
| 1 | Clean install, first launch, no license | A + B | Both run local-only. Sync is off and says so; nothing is uploaded while the tier is free. |
| 2 | Activate Pro with a real license key | A | Pro unlocks; the footer starts syncing. Quit and relaunch — Pro survives, and no license-signing key exists in the bundle. |
| 3 | Activate the **same** key | B | Accepted as a second seat. If the plan's seats are exhausted, the refusal names *that* reason. |
| 4 | Copy something new | A | Converges to B, with its **kind**, title, source app, and — new in 0.8.3 — the **originating device name** in the clip detail. |
| 5 | Edit the clip's text and title | B | The edit converges back to A. The older version does not resurrect on the next sync tick. |
| 6 | Create a board, give it a color **and an emoji**, file two clips into it | A | Board, identity, and both memberships converge to B. **The emoji is the field most likely to fail**: it is `encryptedValues["emoji"]`, and it never entered the schema until a board actually had one. |
| 7 | Add one of those clips to a second board | B | Both memberships hold on A. Neither board loses the clip. |
| 8 | Delete a board | A | It disappears on B and **stays gone** after a relaunch. A board that returns as an empty placeholder means the tombstone did not travel. |
| 9 | Delete a clip | B | It disappears on A and does not come back. |
| 10 | Copy a secret (an API key or a card number) | A | Stays masked on A and **never appears on B**, expires on its own short lifetime on A, and its content never appears in either app's logs. Sync stays healthy. |
| 11 | Set a short retention window, then wait it out | A | Aged-out clips disappear on both. Pinned clips and board members survive, on both. |
| 12 | Turn off Wi-Fi, keep working | B | Capture, search, and paste-back keep working offline. The footer explains the pause instead of erroring, and Pro stays active — the licence has a 30-day offline grace. |
| 13 | Reconnect | B | Everything queued while offline converges to A. Nothing is lost and nothing duplicates. |
| 14 | Quit and relaunch both | A + B | Both come back to the same history, same boards, same pins. |
| 15 | Turn on **Merge double copies**, copy some text in Notes, select other text and press ⌘C twice | A | One clip holds both parts on A, and B shows the same text with its parts. The footer settles on **Synced** on both: a rejected record here means `Clip.parts` is missing from Production. |
| 16 | **Settings → Pro → Deactivate this Mac** | B | The seat is released. B drops to free and keeps its **encrypted local history**. A is untouched and still Pro. |

If sync stalls at any row on a Debug build, `Settings → Pro → Reset & re-pull
sync` (Debug-only) discards the local `CKSyncEngine` state token and re-pulls.
Release builds do not have it: record the row and the stall, then quit and
relaunch both apps. Needing either is itself a finding, because a released
build should never require it.

**For 0.8.3 specifically**, one of the two Macs should be running **macOS 15.4
Sequoia**, since this is the first release to advertise that floor. On it,
confirm the shape of the degradation rather than its absence: clip titles fall
back to the deterministic heuristics, Smart Paste rewrites / Translate / Ask
your clipboard are unavailable and say why, deterministic PII redaction still
works, and the interface uses opaque materials in place of Liquid Glass.

### Notarization and profile failures

Both failures below were hit for real while cutting v0.8.0. The packaging and
validation scripts already handle them; this section exists so the symptom stays
recognizable if it resurfaces — for example after an Xcode upgrade changes the
signing defaults.

**Symptom: `error: profile does not authorize CloudKit` from the profile
validator, on a profile that is actually correct.** Apple issues
`com.apple.developer.icloud-services` as the `"*"` wildcard (all iCloud
services) in a Developer ID profile, not as the explicit `["CloudKit"]` array a
Mac App Store profile carries. Both authorize CloudKit, so
`validate-macos-release-profile.sh` accepts either shape. Related trap:
`plutil -extract … json` cannot serialize a bare `"*"` scalar — it fails with
`Invalid object in plist for JSON format` and returns nothing — so that check
reads the value as `xml1` instead.

**Symptom: `notarization status was Invalid` (statusCode 4000) with `The
executable requests the com.apple.security.get-task-allow entitlement`.**
`xcodebuild build` injects that debugging entitlement into every executable in
the bundle — the app and the embedded `gancho-cli` — and
notarization rejects all of them. Passing `ENABLE_GET_TASK_ALLOW=NO` does **not**
affect the `build` action (only `archive`, whose export path has its own
problems). `package-macos-dmg.sh` therefore strips the entitlement after the
build and re-signs inside-out, re-sealing the app last. When removing it with
`plutil -remove`, escape the dots — `'com\.apple\.security\.get-task-allow'` —
because plutil treats `.` as a key-path level separator, so the unescaped key
silently matches nothing and the removal appears to succeed while changing
nothing. Verify with:

```bash
codesign -d --entitlements :- "Gancho.app/Contents/MacOS/<executable>" | grep get-task-allow
```

### Deploying the CloudKit schema

The signed DMG requests `com.apple.developer.icloud-container-environment =
Production`, so a released build talks to the **Production** environment of
`iCloud.com.johnny4young.gancho`. A Debug build talks to **Development**, and on
the Mac it keeps its own store, sync state, Keychain items and preferences in
`Application Support/Gancho-Debug` and the `.debug` Keychain services, apart from
the installed app. It shares the Accessibility grant, shortcuts, language,
menu-bar item visibility and helper, so quit the installed app before running it.

That difference is the whole hazard. In Development, `CKSyncEngine` creates
record types and fields on the fly the first time a value is written. **In
Production the schema is locked**: a record carrying a field the schema does not
know is rejected. So Production only ever gets what a deploy promotes from
Development — and Development only knows about fields that were actually
written.

**Consequence: a field that is always `nil` during development never enters the
schema.** Explicitly exercise optional fields before comparing environments:

| Type | Field | Written as | How to exercise it |
| --- | --- | --- | --- |
| `Board` | `emoji` | `encryptedValues["emoji"]` → ENCRYPTED STRING | give a board an emoji |
| `Clip` | `encryptedContentHash` | `encryptedValues["encryptedContentHash"]` → ENCRYPTED STRING | capture any new clip |
| `Clip` | `encryptedSourceDeviceName` | `encryptedValues["encryptedSourceDeviceName"]` → ENCRYPTED STRING | capture a new clip on each device; legacy imports may remain nil |
| `Clip` | `parts` | `encryptedValues["parts"]` → ENCRYPTED STRING | turn on Merge double copies and press ⌘C twice on a selection |

Before deploying, diff the schema against what the mappers write:

```bash
grep -oE 'record\["[a-zA-Z]+"\]|encryptedValues\["[a-zA-Z]+"\]' \
  Packages/GanchoKit/Sources/GanchoSync/ClipRecordMapper.swift \
  Packages/GanchoKit/Sources/GanchoSync/BoardRecordMapper.swift | sort -u
```

Every name there must exist in the Development schema, with **encrypted fields
created as ENCRYPTED STRING**. Prefer creating a field by exercising the app so
CloudKit infers the type; only add one by hand when nothing can produce a value,
and then match the mapper exactly (`record[…]` is plain, `encryptedValues[…]` is
encrypted). Metadata adds six entries per type, so the console total is
`fields + 6`.

Deploying is **additive and irreversible**: fields and record types cannot be
removed from Production afterwards. Review the diff the console shows, then
*Deploy Schema Changes…* and confirm the same types and fields under the
Production selector.

### Notarization credentials

Store them once in the login Keychain (no secret juggling per build):

```bash
xcrun notarytool store-credentials "gancho-notary" \
  --apple-id "<your-apple-id>" --team-id "JGWX5ZT2N2" \
  --password "<app-specific-password>"   # from appleid.apple.com
```

### Cutting a direct-download release

**A tag is a complete release.** With the signing secrets configured (table
above), pushing `vX.Y.Z` runs `release.yml`, which builds the signed + notarized
DMG, signs the appcast, publishes the GitHub release, bumps the Homebrew tap
cask, and deploys the appcast to GitHub Pages:

```bash
git tag -a vX.Y.Z -m "Gancho vX.Y.Z" <release-commit> && git push origin vX.Y.Z
```

The local flow below is for **testing** the artifacts before a tag. It is not a
publish fallback: pushing the tag always runs `release.yml`, which builds its own
DMG and fails closed before creating the release if a secret is missing, so a
local DMG cannot be attached to a CI release. If CI cannot publish, ask the
author how to proceed. The Sparkle signature is over the DMG bytes, so a local
appcast only ever describes the local DMG. One-time local prerequisites: the
Developer ID cert in the Keychain, the `gancho-notary` notary profile (above),
and the Developer ID provisioning profile. Fill the placeholders and run:

```bash
ID=<developer-id-sha1-hash>     # security find-identity -v -p codesigning
VERSION=<x.y.z>                 # must equal MARKETING_VERSION in project.yml
PROFILE="$HOME/Downloads/Gancho.provisionprofile"

# 1. Build the signed/notarized DMG + the EdDSA-signed appcast (local).
CODE_SIGN_IDENTITY="$ID" \
MACOS_SIGN_TEAM_ID=JGWX5ZT2N2 \
MACOS_PROVISIONING_PROFILE="$PROFILE" \
MACOS_NOTARY_KEYCHAIN_PROFILE=gancho-notary \
GANCHO_POLAR_ORGANIZATION_ID="<polar-org-id>" \
GANCHO_POLAR_BENEFIT_ID="<polar-benefit-id>" \
GANCHO_POLAR_CHECKOUT_URL="<polar-checkout-url>" \
REQUIRE_PRODUCTION_RELEASE=1 make package-dmg
REQUIRE_SYNC_ENTITLEMENTS=1 ./scripts/qa-release.sh "dist/Gancho-$VERSION.dmg"
make appcast

# 2. Inspect, then discard: never commit this local site/appcast.xml.
git restore site/appcast.xml
```

Notes:

- Without `REQUIRE_PRODUCTION_RELEASE=1`, the script can still build an unsigned
  local artifact. Production mode requires identity, team, provisioning profile,
  and notary credentials and rejects an embedded private license signer. The
  `MACOS_NOTARY_KEY_*` App Store Connect API-key variables are an alternative to
  the Keychain notary profile.
- `release.yml` regenerates the tap's cask from `packaging/Casks/gancho.rb`
  and pushes it over `TAP_DEPLOY_KEY`; `update-cask.yml` (input `tag`) does the
  same from an already-published DMG. Edit the cask only in
  `packaging/Casks/gancho.rb`: the tap copy is generated, never hand-edited.
- Never commit an `appcast.xml` whose enclosure points at a DMG not yet uploaded
  — Sparkle would chase a missing file. `make appcast` overwrites
  `site/appcast.xml`, so generate it only when the DMG is ready.

## GitHub Actions secrets

The tagged workflow fails closed when a production secret is absent; it never
publishes a DMG that is unsigned, unnotarized, missing its required production
profile, or unable to verify Sparkle updates. End-user sync readiness still
requires the separate Pro activation and two-device evidence described above.

| Secret | Purpose |
| --- | --- |
| `MACOS_CODE_SIGN_IDENTITY` | Developer ID Application identity name used by `xcodebuild` |
| `MACOS_CERTIFICATE_P12` | Base64-encoded `.p12` export of the Developer ID certificate and private key |
| `MACOS_CERTIFICATE_PASSWORD` | Password for the `.p12` export |
| `MACOS_SIGN_TEAM_ID` | Developer Team ID used for signing and profile validation |
| `MACOS_PROVISIONING_PROFILE_BASE64` | Base64-encoded Developer ID profile for `com.johnny4young.gancho`, with production CloudKit + Push |
| `MACOS_NOTARY_KEY_P8` | Base64-encoded App Store Connect API private key for notarization |
| `MACOS_NOTARY_KEY_ID` | App Store Connect API key ID |
| `MACOS_NOTARY_KEY_ISSUER_ID` | App Store Connect issuer ID |
| `MACOS_NOTARY_APPLE_ID` | Apple ID fallback for `notarytool` (not configured; the API key is used) |
| `MACOS_NOTARY_PASSWORD` | App-specific password fallback for `notarytool` (not configured; the API key is used) |
| `MACOS_NOTARY_TEAM_ID` | Team ID for Apple ID notarization fallback |
| `TAP_DEPLOY_KEY` | SSH deploy key with write access on `johnny4young/homebrew-tap` (scoped to that one repo, unlike a PAT), used to push the cask bump — the same key style Vitrine uses for its tap |
| `SPARKLE_EDDSA_PRIVATE_KEY` | The EdDSA private key (`Vendor/bin/generate_keys -x`) that signs the appcast in CI. Its public half is the `SUPublicEDKey` in `Info.plist`; required for a tag |
| `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_ACCOUNT_ID` | Deploy the marketing landing to Cloudflare Pages (`gancho-web` → gancho.app) from the Website workflow |

The App Store Connect API-key path wins when both notarization credential styles
are configured.

### GitHub Actions repository variables

| Variable | Purpose |
| --- | --- |
| `GANCHO_POLAR_ORGANIZATION_ID` | Polar organization ID injected into `Info.plist` during release DMG builds (`release.yml`) |
| `GANCHO_POLAR_BENEFIT_ID` | Polar benefit ID injected into `Info.plist` during release DMG builds (`release.yml`) |
| `GANCHO_POLAR_CHECKOUT_URL` | Polar checkout URL injected into `Info.plist` during release DMG builds (`release.yml`) |
| `PUBLIC_POLAR_CHECKOUT_PRO` | Polar checkout link injected into `site/index.html` by `pages.yml`; the deploy fails when it is missing or not an `https://buy.polar.sh/…` link |
| `PUBLIC_POLAR_CHECKOUT_MAC_BUNDLE` | Polar checkout link for the 3-app Mac bundle injected by `pages.yml` |
| `PUBLIC_TURNSTILE_SITE_KEY` | Cloudflare Turnstile site key for the opt-in release-updates form (`pages.yml`) |

### Direct-download Pro status (payments)

**Polar is the entitlement authority.** The app never issues an entitlement of
its own, so no signing key exists to embed, extract, or rotate — a distributed
build carries no payments secret at all.

The lifecycle, all through the Polar Customer Portal License Keys API:

1. the buyer purchases through the hosted checkout (`PolarStore`) and receives
   a license key;
2. activation POSTs to `/v1/customer-portal/license-keys/activate` with the
   build-pinned `organization_id` (and validates the pinned `benefit_id`), and
   Gancho records what the active `LicenseAuthority` issued — license key,
   activation id, issuing `provider`, anonymous instance label, and validation
   stamps — in the Keychain (`LicenseActivationRecord`). Pre-field records
   decode as `.lemonSqueezy`, and unrecognized future provider names decode as
   `.legacy` instead of dropping Pro on downgrade;
3. Gancho re-confirms weekly against `/v1/customer-portal/license-keys/validate`
   only when the record's `provider` matches the build's active
   `LicenseAuthority`. A rejection from the matching provider revokes; an
   unreachable network never does, nor does an answer that is not Polar's own
   (HTTP `410 Gone`, or a `403`, which Polar's validate route never sends), so
   Pro survives a 30-day offline grace window. Records from a mismatched/retiring
   provider are never validated against a new provider's endpoint, keep Pro
   locally until migrated, and surface a "Migrate license" action in Settings →
   Pro;
4. `/v1/customer-portal/license-keys/deactivate` releases this Mac's slot (HTTP
   204) when the stored record matches the active authority, which is how a
   license moves between machines. Settings offers only migration for a record
   from a previous provider, because its slot cannot be released from the app.
   Polar enforces the activation limit.

Refunds and revocations therefore reach an install on its next due launch
check. There is no Gancho-operated server: Polar, which already takes the
money, is also the authority on who is entitled.

Configure the Polar license-key benefit with **no expiry**: Pro is perpetual, and
Polar refuses to activate an expired key on another Mac. If a key does carry a
date, the app ignores it and keeps Pro, including when validation answers `404`
with `"License key has expired."`. That match is on Polar's exact wording, because
a refunded key gets the same `ResourceNotFound` code with a different message.
Polar answers it before looking up the activation, so for an expired key the app
cannot tell whether this Mac still holds its slot.

Change the benefit in place and keep its ID. The app pins `GANCHO_POLAR_BENEFIT_ID`
and reads any other benefit as a foreign license, so a release with a new ID
revokes every existing key at its next check.

A build without the Polar identifiers can neither confirm nor revoke a license,
so it keeps the stored one and records a diagnostic. Release packaging rejects
such a build.

The accepted trade-off: with no signing key there is no cryptographic barrier
against a user editing their own Keychain record to postpone the next check.
That exposes a single install until its next successful validation — strictly
better than an embedded private key, where extracting one build would
compromise every entitlement, permanently.

The App Store build continues to use StoreKit and is independent of this
direct-download activation path.

## Artifact QA

`scripts/qa-release.sh` accepts a `.dmg`, `.zip`, or `.app`. DMGs are mounted
read-only. The gate validates the bundle
structure, version/build metadata, `LSUIElement`, executable presence, signature
state, hardened runtime, app and DMG stapling, Gatekeeper, and the production
CloudKit/Push profile when `REQUIRE_SYNC_ENTITLEMENTS=1`. It also prints the
manual release smoke that must be walked on a clean compatible Mac:

1. Launch Gancho from the installed app and confirm no Dock icon appears.
2. Confirm the menu-bar item appears and the history panel opens with the
   configured shortcut.
3. Copy non-sensitive text and confirm it appears in history.
4. Copy from a password manager or an item carrying sensitive pasteboard markers
   and confirm Gancho does not store it.
5. Paste a selected history item back into a text field.
6. If sync is part of the release, activate a production-safe Pro entitlement,
   then repeat capture/retention checks on a second device with the same iCloud
   account.

Record the macOS build, hardware architecture, app version, artifact checksum,
and manual smoke result in the release notes before publishing broadly.

## Website (Cloudflare Pages) + appcast (GitHub Pages)

The marketing landing lives in `site/` and deploys to **Cloudflare Pages** at the
canonical domain **https://gancho.app** through `.github/workflows/pages.yml` on
pushes to `main` that touch the site or the Pages workflow. Keep it static: no
build step, no external trackers, no clipboard content, and no passive third-party
network calls (only user-initiated links to GitHub/Polar and the opt-in release-updates
form, which lazy-loads Cloudflare Turnstile on interaction and submits to
`updates.johnny4young.dev`).

GitHub Pages deliberately keeps serving **only** the signed Sparkle **appcast** —
`https://johnny4young.github.io/gancho/appcast.xml`, the `SUFeedURL` baked into the
app, which every install polls, so that URL must keep resolving — plus a redirect
stub at the old site root that forwards the legacy github.io URL to gancho.app.

If a tag's release published but its Pages deploy failed, the feed still serves
the previous version. Deploy the published appcast again without rebuilding the
DMG it signs (only the latest release is accepted):

```bash
gh workflow run appcast-redeploy.yml -f tag=vX.Y.Z
```

Run the local structural check before changing the site:

```bash
make site-check
```

### One-time Cloudflare setup (owner-gated)

1. Create the Pages project once from the terminal:

   ```bash
   npx wrangler pages project create gancho-web --production-branch=main
   ```

2. Add the custom domain `gancho.app` to the `gancho-web` project (Cloudflare
   dashboard → Workers & Pages → gancho-web → Custom domains), with DNS on
   Cloudflare.
3. Set the repo secrets `CLOUDFLARE_API_TOKEN` (a token scoped to **Pages → Edit**
   for the account) and `CLOUDFLARE_ACCOUNT_ID`. Until they exist the Cloudflare
   deploy step skips and only the appcast publishes, so the workflow never fails
   for lack of them.

The Sparkle `SUFeedURL` in `Apps/GanchoMac/Info.plist` stays on github.io and must
not change — existing installs poll it for updates.

## Security releases

Security fixes are developed in private and released with neutral public text
until the DMG and appcast are live. Follow the
[vulnerability response runbook](runbooks/vulnerability-report.md#fix-and-release-in-private).
