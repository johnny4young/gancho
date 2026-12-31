import Foundation

/// The System Settings pane that grants direct paste-back permission on a given macOS version.
public enum PastePermissionPane: String, CaseIterable, Equatable, Sendable {
    /// macOS 15–26: System Settings › Privacy & Security › Accessibility.
    case accessibility
    /// macOS 27.0–27.2: System Settings › Privacy & Security › Device Control and Data Access.
    case deviceControlAndDataAccess
    /// macOS 27.3+: System Settings › Privacy & Security › System & App Protection Override.
    case systemAndAppProtectionOverride

    /// Resolves the pane for `version`.
    public static func current(
        version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> Self {
        PastePermissionCopy.pane(for: version)
    }

    public var showsOverrideGuidance: Bool {
        self == .systemAndAppProtectionOverride
    }
}

public enum PastePermissionCopy {
    public static func pane(for version: OperatingSystemVersion) -> PastePermissionPane {
        if version.majorVersion < 27 {
            return .accessibility
        }
        if version.majorVersion == 27 && version.minorVersion < 3 {
            return .deviceControlAndDataAccess
        }
        return .systemAndAppProtectionOverride
    }

    /// Parses a `major`, `major.minor`, or `major.minor.patch` string for DEBUG snapshot overrides.
    public static func parseVersion(_ value: String) -> OperatingSystemVersion? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard (1...3).contains(parts.count),
            parts.allSatisfy({ ($0 ?? -1) >= 0 }),
            let major = parts[0]
        else { return nil }
        let minor = parts.count >= 2 ? (parts[1] ?? 0) : 0
        let patch = parts.count >= 3 ? (parts[2] ?? 0) : 0
        return OperatingSystemVersion(
            majorVersion: major, minorVersion: minor, patchVersion: patch)
    }

    public static func paneName(for pane: PastePermissionPane) -> String {
        switch pane {
        case .accessibility: "Accessibility"
        case .deviceControlAndDataAccess: "Device Control and Data Access"
        case .systemAndAppProtectionOverride: "System & App Protection Override"
        }
    }

    public static func onboardingBodyKey(for pane: PastePermissionPane) -> String {
        switch pane {
        case .accessibility:
            // swiftlint:disable:next line_length
            "Gancho presses ⌘V for you in the app you came from using Accessibility. Screen Recording (for screen text) and Paste from Other Apps are optional and only requested when you use them."
        case .deviceControlAndDataAccess:
            // swiftlint:disable:next line_length
            "Gancho presses ⌘V for you in the app you came from using Device Control and Data Access. Screen Recording (for screen text) and Paste from Other Apps are optional and only requested when you use them."
        case .systemAndAppProtectionOverride:
            // swiftlint:disable:next line_length
            "Gancho presses ⌘V for you in the app you came from using System & App Protection Override. Screen Recording (for screen text) and Paste from Other Apps are optional and only requested when you use them."
        }
    }

    public static func copyOnlyToastKey(for pane: PastePermissionPane) -> String {
        switch pane {
        case .accessibility:
            "Copied — enable Accessibility to paste directly"
        case .deviceControlAndDataAccess:
            "Copied — enable Device Control and Data Access to paste directly"
        case .systemAndAppProtectionOverride:
            "Copied — enable System & App Protection Override to paste directly"
        }
    }
}
