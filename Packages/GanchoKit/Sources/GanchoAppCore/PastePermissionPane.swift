import Foundation

/// The Privacy & Security entry that grants paste-back; macOS 27 renamed it twice.
public enum PastePermissionPane: Equatable, Sendable {
    case accessibility
    case deviceControlAndDataAccess
    case systemAndAppProtectionOverride

    public init(
        _ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) {
        switch (version.majorVersion, version.minorVersion) {
        case (..<27, _): self = .accessibility
        case (27, ..<3): self = .deviceControlAndDataAccess
        default: self = .systemAndAppProtectionOverride
        }
    }
}
