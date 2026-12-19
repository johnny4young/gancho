import Foundation

#if canImport(FoundationModels)
    import FoundationModels
#endif

/// One shared interpretation of whether the Foundation Models tier can run
/// here. Presentation consumes this value instead of re-implementing the
/// availability check, so "needs macOS 26" and "Apple Intelligence is off"
/// stay distinguishable in the interface.
///
/// The deterministic tiers (classification, OCR, secret detection, PII
/// redaction, semantic retrieval) do not consult this — they run everywhere.
public enum IntelligenceCapability: Equatable, Sendable {
    /// The on-device model can answer: OS 26+ and Apple Intelligence is ready.
    case available
    /// This OS predates the Foundation Models tier (macOS < 26).
    case requiresMacOS26
    /// Apple Intelligence is off, still downloading its assets, or unsupported
    /// on this hardware.
    case modelUnavailable

    public var canUseModel: Bool { self == .available }

    /// Launch argument that forces `.modelUnavailable`, so UI tests and
    /// snapshots don't depend on the host's Apple Intelligence state.
    public static let simulateModelUnavailableArgument = "-simulate-model-unavailable"

    /// Launch argument that forces `.requiresMacOS26`, so UI tests can cover
    /// the Sequoia floor deterministically on macOS 26+ hosts.
    public static let simulateSequoiaArgument = "-simulate-sequoia-capabilities"

    public static func current(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> IntelligenceCapability {
        if arguments.contains(simulateModelUnavailableArgument) { return .modelUnavailable }
        #if os(macOS)
            if arguments.contains(simulateSequoiaArgument) { return .requiresMacOS26 }
        #endif
        guard #available(macOS 26.0, iOS 26.0, *) else { return .requiresMacOS26 }
        return isSystemModelAvailable ? .available : .modelUnavailable
    }

    /// The single model readiness check every model-backed service gates on.
    /// The simulate arguments only change what `current()` presents.
    static var isModelReady: Bool {
        isSystemModelAvailable
    }

    private static var isSystemModelAvailable: Bool {
        #if canImport(FoundationModels)
            guard #available(macOS 26.0, iOS 26.0, *) else { return false }
            return SystemLanguageModel.default.availability == .available
        #else
            return false
        #endif
    }
}
