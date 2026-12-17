// swift-tools-version: 6.2
// GanchoKit — the engine room. All feature/core code lives here; the app
// targets in Apps/ are thin shells. Eight library products plus a CLI:
//   GanchoKit      — models, store protocols, sync boundary
//   ClipboardCore  — platform pasteboard adapters (macOS capture, iOS intent-based)
//   GanchoAI       — local classification, OCR, models, and text embeddings
//   GanchoDesign   — design tokens shared across platforms
//   GanchoTelemetry — bucket-only analytics transport (kept outside the core)
//   GanchoSync     — CloudKit sync adapter (the only CloudKit importer)
//   GanchoAppCore  — platform-neutral app-layer coordinators shared by both shells
//   GanchoMCP      — local MCP server protocol + tools
//   gancho         — executable: the CLI + stdio MCP server (Homebrew)

import PackageDescription

let package = Package(
    name: "GanchoKit",
    platforms: [
        .macOS(.v26),
        .iOS(.v26)
    ],
    products: [
        .library(name: "GanchoKit", targets: ["GanchoKit"]),
        .library(name: "ClipboardCore", targets: ["ClipboardCore"]),
        .library(name: "GanchoAI", targets: ["GanchoAI"]),
        .library(name: "GanchoDesign", targets: ["GanchoDesign"]),
        // Telemetry transport, deliberately OUTSIDE the engine room so the
        // core never links a network SDK (threat-model boundary).
        .library(name: "GanchoTelemetry", targets: ["GanchoTelemetry"]),
        // CloudKit sync adapter — the ONLY target allowed to import
        // CloudKit; the core stays behind the `SyncEngine` boundary.
        .library(name: "GanchoSync", targets: ["GanchoSync"]),
        // Platform-neutral app-layer coordinators shared by the Mac and iOS
        // shells. May be @MainActor; must NOT import AppKit/UIKit/SwiftUI/CloudKit.
        .library(name: "GanchoAppCore", targets: ["GanchoAppCore"]),
        // Local MCP server protocol + tools. Pure logic over the store
        // boundary; the `gancho` executable wires it to stdio. The apps do
        // NOT link it — they only need the model types in GanchoKit.
        .library(name: "GanchoMCP", targets: ["GanchoMCP"]),
        // The `gancho` CLI + stdio MCP server, distributed via Homebrew.
        .executable(name: "gancho", targets: ["gancho"])
    ],
    dependencies: [
        // SQLCipher-enabled GRDB fork (branch `sqlcipher-7.12.1`, exact revision so
        // the encryption layer cannot silently drift on re-resolve). See
        // docs/DEPENDENCIES.md for the rebase runbook and docs/ARCHITECTURE.md.
        .package(
            url: "https://github.com/johnny4young/GRDB.swift.git",
            revision: "55926b2ec8768c085ce14e18741c4fc61a0766f0"),
        // Layout-aware keycodes for the synthetic ⌘V (covers Dvorak-QWERTY⌘).
        // Inherited practice from years of Maccy/community plumbing (MIT).
        .package(url: "https://github.com/Clipy/Sauce.git", from: "2.4.0"),
        // Privacy-first product analytics (bucket-only events). Confined to
        // the GanchoTelemetry target.
        .package(url: "https://github.com/TelemetryDeck/SwiftSDK", from: "2.0.0")
    ],
    targets: [
        .target(
            name: "GanchoKit",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")],
            // SQLCipher APIs (`usePassphrase`) are gated behind this flag in
            // both GRDB and our own `#if SQLITE_HAS_CODEC` encryption path.
            swiftSettings: [.define("SQLITE_HAS_CODEC")]),
        .target(
            name: "ClipboardCore",
            dependencies: [
                "GanchoKit",
                .product(name: "Sauce", package: "Sauce", condition: .when(platforms: [.macOS]))
            ]),
        .target(name: "GanchoAI", dependencies: ["GanchoKit"]),
        .target(
            name: "GanchoDesign", dependencies: ["GanchoKit"],
            // The bundled typefaces (OFL 1.1), registered at launch.
            resources: [.process("Resources")]),
        .target(
            name: "GanchoTelemetry",
            dependencies: [
                "GanchoKit",
                .product(name: "TelemetryDeck", package: "SwiftSDK")
            ]),
        .target(name: "GanchoSync", dependencies: ["GanchoKit"]),
        .target(
            name: "GanchoAppCore",
            dependencies: ["GanchoKit", "GanchoAI", "ClipboardCore"]),
        .target(name: "GanchoMCP", dependencies: ["GanchoKit"]),
        .executableTarget(
            name: "gancho", dependencies: ["GanchoKit", "GanchoMCP", "GanchoAI", "ClipboardCore"]),
        .testTarget(
            name: "GanchoKitTests",
            dependencies: ["GanchoKit"],
            // Lets the on-disk encryption tests compile their `#if SQLITE_HAS_CODEC` path.
            swiftSettings: [.define("SQLITE_HAS_CODEC")]),
        .testTarget(name: "GanchoMCPTests", dependencies: ["GanchoMCP", "GanchoKit"]),
        .testTarget(name: "GanchoSyncTests", dependencies: ["GanchoSync", "GanchoKit"]),
        .testTarget(name: "GanchoAppCoreTests", dependencies: ["GanchoAppCore"]),
        .testTarget(name: "ClipboardCoreTests", dependencies: ["ClipboardCore"]),
        .testTarget(name: "GanchoAITests", dependencies: ["GanchoAI"]),
        // Depends on the EXECUTABLE, not on a new library product: the
        // CLI's pure decisions are an implementation detail, and the
        // product list is this package's advertised public surface.
        .testTarget(name: "GanchoCLITests", dependencies: ["gancho"]),
        .testTarget(name: "GanchoDesignTests", dependencies: ["GanchoDesign"])
    ]
)
