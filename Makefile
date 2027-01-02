# Gancho developer entry points.
# `make help` lists targets.

XCODEGEN ?= xcodegen
SWIFTLINT ?= swiftlint
SCHEME_MAC ?= Gancho
SCHEME_IOS ?= GanchoiOS
SCHEME_STOREKIT ?= GanchoStoreKit
PACKAGE ?= Packages/GanchoKit
SWIFT_PACKAGE_FLAGS ?= --disable-automatic-resolution --disable-index-store
# Match CI's cap so local runs don't starve Swift Testing time limits.
SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH ?= 6
XCODE_PACKAGE_FLAGS ?= -disableAutomaticPackageResolution
# Default signing team for local signed builds. Override for forks/CI with
# `make install-ios DEVELOPMENT_TEAM=<team-id>`.
DEVELOPMENT_TEAM ?= JGWX5ZT2N2
# Target a specific device for `install-ios` with `make install-ios IOS_DEVICE=<uuid>`.
# Left empty, install-ios auto-detects the connected iPhone/iPad (in the recipe,
# where DEVELOPER_DIR is exported — macOS's make 3.81 doesn't pass it to $(shell)).
IOS_DEVICE ?=
# macOS 26+ requires the XCUITest runner to be signed. UI tests run with
# isolated disposable stores and never need CloudKit/Push profiles, so ad-hoc
# signing matches CI and works with the isolated Debug bundle identifier.
TEST_UI_SIGNING_FLAGS ?= CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES \
	CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
	GANCHO_MAC_ENTITLEMENTS_PATH= GANCHO_PROVISIONING_PROFILE_SPECIFIER= \
	ENABLE_HARDENED_RUNTIME=NO
MAC_UI_RESULT_BUNDLE ?= build/macos-ui-tests.xcresult
IOS_UI_RESULT_BUNDLE ?= build/ios-ui-tests.xcresult
IPAD_UI_RESULT_BUNDLE ?= build/ipad-ui-tests.xcresult
DUO_UI_RESULT_BUNDLE ?= build/duo-ui-tests.xcresult
SNAPSHOT_RESULT_BUNDLE ?= build/macos-snapshot-tests.xcresult
UI_EVIDENCE_DIR ?= build/ui-test-evidence
# The direct-download build flavor. Empty by default; the release DMG lane sets
# GANCHO_COMPILATION_CONDITIONS=GANCHO_DIRECT_DOWNLOAD. Exported so XcodeGen
# can apply it to SWIFT_ACTIVE_COMPILATION_CONDITIONS.
export GANCHO_COMPILATION_CONDITIONS ?=
# Polar Customer Portal pins and checkout link injected at release build time.
# Empty by default so unconfigured builds fail closed without contacting Polar.
export GANCHO_POLAR_ORGANIZATION_ID ?=
export GANCHO_POLAR_BENEFIT_ID ?=
export GANCHO_POLAR_CHECKOUT_URL ?=

# When xcode-select points at CommandLineTools, `swift test` cannot find the
# Swift Testing module and `xcodebuild` is unavailable. Prefer the full Xcode
# toolchain whenever it is installed, without requiring `sudo xcode-select`.
ifeq ($(shell uname -s),Darwin)
ifeq ($(shell xcode-select -p),/Library/Developer/CommandLineTools)
ifneq ($(wildcard /Applications/Xcode.app),)
export DEVELOPER_DIR := /Applications/Xcode.app/Contents/Developer
endif
endif
endif

.PHONY: help catalog-noise project fetch-sparkle resolve-dependencies dependency-check build build-signed build-tests build-ios install-ios test check-pr test-storekit coverage coverage-check test-ui capture-snapshots test-snapshots record-snapshots bench-ui test-ui-ios test-ui-ipad test-ui-duo test-sync-e2e test-shortcuts-menu test-shortcuts-recorder ui-evidence bench format lint swiftlint warnings-check release-check package-macos package-dmg appcast qa-release site-check hooks clean-artifacts clean open

help: ## List available targets
	@grep -E '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  make %-24s %s\n", $$1, $$2}'

fetch-sparkle: ## Fetch the pinned Sparkle.framework into Vendor/ (auto-updater)
	./scripts/fetch-sparkle.sh

project: fetch-sparkle ## Regenerate Gancho.xcodeproj from project.yml
	$(XCODEGEN) generate

resolve-dependencies: project ## Refresh both canonical SwiftPM locks after changing a requirement
	PACKAGE=$(PACKAGE) SCHEME=$(SCHEME_MAC) ./scripts/resolve-dependencies.sh

dependency-check: ## Verify the package and app dependency locks agree
	swift scripts/check-dependency-resolution.swift --self-test

build: project ## Build the macOS app (Debug, unsigned)
	xcodebuild $(XCODE_PACKAGE_FLAGS) -project Gancho.xcodeproj -scheme $(SCHEME_MAC) -configuration Debug \
		CODE_SIGNING_ALLOWED=NO build

build-signed: project ## Build the macOS app (Debug, team-signed) — stable identity so the Accessibility grant persists across rebuilds (paste-back testing)
	xcodebuild $(XCODE_PACKAGE_FLAGS) -project Gancho.xcodeproj -scheme $(SCHEME_MAC) -configuration Debug \
		CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=$(DEVELOPMENT_TEAM) -allowProvisioningUpdates build

build-tests: project ## Build the macOS app and its test bundles without running them (signed like test-ui)
	xcodebuild $(XCODE_PACKAGE_FLAGS) build-for-testing -project Gancho.xcodeproj -scheme $(SCHEME_MAC) \
		$(TEST_UI_SIGNING_FLAGS)

build-ios: project ## Build the iOS app (Debug, generic device, unsigned)
	xcodebuild $(XCODE_PACKAGE_FLAGS) -project Gancho.xcodeproj -scheme $(SCHEME_IOS) -configuration Debug \
		-destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build

install-ios: project ## Build the iOS app (Debug, team-signed) and install it on the connected iPhone/iPad
	@dev="$(IOS_DEVICE)"; \
	if [ -z "$$dev" ]; then \
		dev="$$(xcrun devicectl list devices 2>/dev/null | grep -iE 'iphone|ipad' | grep -i connected | grep -oE '[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}' | head -1)"; \
	fi; \
	if [ -z "$$dev" ]; then \
		echo "No connected iPhone/iPad found — plug one in and trust this Mac (see: xcrun devicectl list devices)"; exit 1; \
	fi; \
	echo "Installing on device $$dev…"; \
	xcodebuild $(XCODE_PACKAGE_FLAGS) -project Gancho.xcodeproj -scheme $(SCHEME_IOS) -configuration Debug \
		-destination 'generic/platform=iOS' -derivedDataPath build/ios \
		CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=$(DEVELOPMENT_TEAM) -allowProvisioningUpdates build && \
	xcrun devicectl device install app --device "$$dev" \
		build/ios/Build/Products/Debug-iphoneos/GanchoiOS.app

catalog-noise: ## Restore String Catalogs changed only by Xcode's rewrite
	python3 scripts/restore-xcode-catalog-noise.py

test: catalog-noise ## Run package unit tests (Swift Testing, shares coverage build cache)
	SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=$(SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH) \
		swift test $(SWIFT_PACKAGE_FLAGS) --package-path $(PACKAGE) --enable-code-coverage

check-pr: lint coverage ## Run the full local pre-PR gate (lint + package tests with coverage)

test-shortcuts-menu: ## Verify consumed shortcut events in an isolated signed native menu fixture
	bash scripts/test-keyboard-shortcuts-menu.sh

test-shortcuts-recorder: ## Verify shortcut recording and restoration in an isolated signed native fixture
	SHORTCUT_ACCEPTANCE_SCOPE=recorder bash scripts/test-keyboard-shortcuts-menu.sh

coverage: catalog-noise ## Run package tests with coverage and enforce the production-source floor
	mkdir -p build
	set -o pipefail; SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=$(SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH) \
		swift test $(SWIFT_PACKAGE_FLAGS) --package-path $(PACKAGE) --enable-code-coverage \
		2>&1 | tee build/package-test.log
	./scripts/check-build-warnings.sh build/package-test.log
	./scripts/check-coverage.sh

coverage-check: ## Self-test the production-source coverage classifier
	./scripts/check-coverage.sh --self-test

test-storekit: project ## Run serialized StoreKitTest purchase/entitlement automation
	mkdir -p build
	rm -rf build/storekit-tests.xcresult
	set -o pipefail; xcodebuild $(XCODE_PACKAGE_FLAGS) test -project Gancho.xcodeproj -scheme $(SCHEME_STOREKIT) \
		-destination 'platform=macOS' \
		-resultBundlePath build/storekit-tests.xcresult \
		CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES \
		CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
		CODE_SIGN_ENTITLEMENTS= PROVISIONING_PROFILE_SPECIFIER= \
		ENABLE_HARDENED_RUNTIME=NO \
		2>&1 | tee build/storekit-tests.log
	./scripts/check-build-warnings.sh build/storekit-tests.log

bench: ## Run the scale performance harnesses (seeds 100k rows; not for the PR loop)
	# --no-parallel is load-bearing, not tidiness. Swift Testing runs SUITES
	# concurrently by default, and each harness's `.serialized` trait only
	# orders the tests INSIDE it — so without this the 100k-row storage
	# harness, the embedding scan and the classifier would time each other's
	# contention and report it as their own cost. Measured: two `.serialized`
	# suites sleeping 1 s each finish in 1.0 s together, 2.0 s with this flag.
	env GANCHO_PERF=1 swift test $(SWIFT_PACKAGE_FLAGS) --package-path $(PACKAGE) \
		--no-parallel \
		--filter 'PerformanceHarnessTests|EmbeddingIndexPerformanceTests|RuleClassifierPerformanceTests'

test-ui: project ## Run the XCUITest smoke suite (drives the real app; signed runner)
	mkdir -p build
	rm -rf $(MAC_UI_RESULT_BUNDLE)
	xcodebuild $(XCODE_PACKAGE_FLAGS) test -project Gancho.xcodeproj -scheme $(SCHEME_MAC) \
		-only-testing:GanchoUITests -resultBundlePath $(MAC_UI_RESULT_BUNDLE) \
		$(TEST_UI_SIGNING_FLAGS)

capture-snapshots: project ## Capture real app surfaces into build/design-snapshots (Retina Mac, local only)
	mkdir -p build
	rm -rf build/design-snapshots build/design-snapshot-attachments $(SNAPSHOT_RESULT_BUNDLE)
	TEST_RUNNER_GANCHO_SNAPSHOTS=1 xcodebuild $(XCODE_PACKAGE_FLAGS) test -project Gancho.xcodeproj \
		-scheme $(SCHEME_MAC) -only-testing:GanchoUITests/DesignV4SnapshotUITests \
		-resultBundlePath $(SNAPSHOT_RESULT_BUNDLE) $(TEST_UI_SIGNING_FLAGS)
	./scripts/export-xcresult-attachments.sh $(SNAPSHOT_RESULT_BUNDLE) build/design-snapshot-attachments
	node scripts/collect-design-snapshots.mjs build/design-snapshot-attachments build/design-snapshots

test-snapshots: capture-snapshots ## Capture real app surfaces and compare them with swift-snapshot-testing
	swift test $(SWIFT_PACKAGE_FLAGS) --package-path Tests/DesignSnapshots

record-snapshots: capture-snapshots ## Re-record every image snapshot baseline, then verify against it
	rm -f Tests/DesignSnapshots/Tests/DesignSnapshotTests/__Snapshots__/DesignSnapshotTests/screen.*.png
	-GANCHO_SNAPSHOT_RECORD=all swift test $(SWIFT_PACKAGE_FLAGS) --package-path Tests/DesignSnapshots
	swift test $(SWIFT_PACKAGE_FLAGS) --package-path Tests/DesignSnapshots

bench-ui: project ## Panel-open and paste-dispatch signpost baselines on the real app (local only)
	mkdir -p build
	rm -rf build/macos-perf-tests.xcresult
	TEST_RUNNER_GANCHO_PERF=1 xcodebuild $(XCODE_PACKAGE_FLAGS) test -project Gancho.xcodeproj \
		-scheme $(SCHEME_MAC) -only-testing:GanchoUITests/PerformanceBaselineUITests \
		-resultBundlePath build/macos-perf-tests.xcresult $(TEST_UI_SIGNING_FLAGS)

ui-evidence: ## Export kept screenshots and attachments from the macOS UI result bundle
	./scripts/export-xcresult-attachments.sh $(MAC_UI_RESULT_BUNDLE) $(UI_EVIDENCE_DIR)

test-sync-e2e: project ## Live two-engine sync harness vs the REAL dev container (owner-gated; signed host + iCloud)
	# The TEST_RUNNER_ prefix is how xcodebuild forwards an env var INTO the test
	# host process (it strips the prefix). Setting a bare GANCHO_SYNC_E2E only
	# reaches xcodebuild itself — the suite's `.enabled(if:)` gate then reads
	# nothing and SILENTLY SKIPS while still reporting success.
	TEST_RUNNER_GANCHO_SYNC_E2E=1 xcodebuild $(XCODE_PACKAGE_FLAGS) test -project Gancho.xcodeproj -scheme $(SCHEME_MAC) \
		-only-testing:GanchoSyncE2ETests \
		CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=$(DEVELOPMENT_TEAM) -allowProvisioningUpdates

# Override the simulator with: make test-ui-ios IOS_SIM_DEST='platform=iOS Simulator,name=iPhone 17'
IOS_SIM_DEST ?= platform=iOS Simulator,name=iPhone 17
test-ui-ios: project ## Run the iOS XCUITest smoke suite on a simulator
	mkdir -p build
	rm -rf $(IOS_UI_RESULT_BUNDLE)
	xcodebuild $(XCODE_PACKAGE_FLAGS) test -project Gancho.xcodeproj -scheme $(SCHEME_IOS) \
		-only-testing:GanchoiOSUITests \
		-destination '$(IOS_SIM_DEST)' -resultBundlePath $(IOS_UI_RESULT_BUNDLE) \
		CODE_SIGNING_ALLOWED=NO

IPAD_SIM_DEST ?= platform=iOS Simulator,name=iPad Pro 13-inch (M5)
test-ui-ipad: ## Run the iOS XCUITest suite on an iPad simulator, where iPhone-only tests skip
	$(MAKE) test-ui-ios IOS_SIM_DEST='$(IPAD_SIM_DEST)' IOS_UI_RESULT_BUNDLE='$(IPAD_UI_RESULT_BUNDLE)'

DUO_SIM_DEST ?= platform=iOS Simulator,name=iPhone Duo
test-ui-duo: ## Run the iOS XCUITest suite on the iPhone Duo simulator
	$(MAKE) test-ui-ios IOS_SIM_DEST='$(DUO_SIM_DEST)' IOS_UI_RESULT_BUNDLE='$(DUO_UI_RESULT_BUNDLE)'

format: ## Format Swift sources in place
	swift format --in-place --recursive Apps $(PACKAGE)/Sources $(PACKAGE)/Tests Tests \
		scripts/check-dependency-resolution.swift scripts/smoke-launch-macos.swift

lint: dependency-check ## Verify formatting, SwiftLint rules, and dependency locks
	python3 scripts/classify-ci-changes.py --self-test
	python3 scripts/check-macos-floor-links.py --self-test
	python3 scripts/prepare-hosted-handoff-permissions.py --self-test
	python3 scripts/restore-xcode-catalog-noise.py --self-test
	python3 scripts/check-cli-signature.py --self-test
	./scripts/test-hook-git-environment.sh
	swift format lint --strict --recursive Apps $(PACKAGE)/Sources $(PACKAGE)/Tests Tests \
		scripts/check-dependency-resolution.swift scripts/smoke-launch-macos.swift
	$(MAKE) swiftlint

swiftlint: ## Run SwiftLint with the Portavoz-compatible strict rule set
	$(SWIFTLINT) lint --strict

warnings-check: ## Self-test the strict build-warning classifier
	./scripts/check-build-warnings.sh --self-test

release-check: warnings-check ## Verify release metadata/version sync before tagging
	./scripts/check-version-sync.sh
	./scripts/check-product-truth.sh
	./scripts/test-release-polar-guards.sh

package-macos: release-check project ## Build and package the macOS Release app as dist/Gancho-<version>.zip
	./scripts/package-macos-zip.sh

package-dmg: release-check ## Build the direct-download flavor and package it as a signed DMG
	./scripts/package-macos-dmg.sh

appcast: ## Sign the dist/*.dmg and refresh site/appcast.xml (maintainer Keychain EdDSA key)
	./scripts/generate-appcast.sh

qa-release: ## QA the newest DMG/ZIP or a provided ARTIFACT=/path/to/Gancho.app
	./scripts/qa-release.sh $${ARTIFACT:-}

site-check: ## Verify the static site structure (landing and appcast)
	./scripts/check-site.sh

hooks: ## Install the versioned git hooks (pre-commit lint; pre-push lint+tests, skipped without a Swift toolchain)
	git config core.hooksPath scripts/githooks
	chmod +x scripts/githooks/*

clean-artifacts: ## Remove heavy build outputs and SwiftPM index store without wiping .build
	rm -rf build/mac-ui build/ios build/ios-sim-audit build/release-macos build/release-macos-direct \
		build/*.xcresult build/*.log $(PACKAGE)/.build/*/index $(PACKAGE)/.build/out/Index.noindex

clean: ## Remove generated project and build artifacts
	rm -rf Gancho.xcodeproj $(PACKAGE)/.build build DerivedData

open: project ## Open the generated project in Xcode
	open Gancho.xcodeproj
