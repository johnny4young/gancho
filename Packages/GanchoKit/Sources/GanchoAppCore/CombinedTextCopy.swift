import GanchoKit

/// Main-actor validation cannot interleave with this app's state changes.
/// Check the external clipboard immediately before writing; platform I/O stays injected.
@MainActor public enum CombinedTextCopy {
    public enum Outcome: Sendable, Equatable {
        case copied
        case changed([CombinedTextPart])
        case blocked
        case invalid
    }

    public static func perform(
        expected: [CombinedTextPart], separator: String, from store: any ClipReading,
        conceals: (String) async -> Bool = { _ in true }, clipboardUnchanged: () -> Bool,
        isAllowed: () -> Bool, write: (_ text: String, _ concealed: Bool) -> Void
    ) async throws -> Outcome {
        try Task.checkCancellation()
        let service = CombinedTextService()
        // Checked first, so nothing suspends between the validation and the write.
        var concealed = true
        if let reviewed = try? service.compose(expected, separator: separator) {
            concealed = await conceals(reviewed)
        }
        let current = try await service.load(ids: expected.map(\.id), from: store)
        try Task.checkCancellation()
        guard isAllowed() else { return .blocked }
        guard current == expected else { return .changed(current) }
        guard let result = try service.compose(current, separator: separator) else {
            return .invalid
        }
        try Task.checkCancellation()
        guard clipboardUnchanged() else { return .changed(current) }
        write(result, concealed)
        return .copied
    }
}
