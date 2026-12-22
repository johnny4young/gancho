import ClipboardCore
import GanchoAI
import GanchoKit

extension SensitiveDataDetector {
    /// `shouldConceal` off the main actor: a megabyte takes about two seconds.
    @concurrent public func conceals(
        _ content: ClipContent, policy: SecretDetectionPolicy
    ) async -> Bool {
        content.plainText.map { shouldConceal($0, policy: policy) } ?? false
    }
}

/// Copies whose content is checked before the write. The latest copy wins, and
/// a clipboard that changed during the check is left alone.
@MainActor public final class CheckedCopy {
    private let clipboardRevision: () -> Int
    private var latest = 0

    public init(clipboardRevision: @escaping () -> Int) {
        self.clipboardRevision = clipboardRevision
    }

    /// Begins a copy. The result is true until another begins or the clipboard changes.
    public func begin() -> () -> Bool {
        latest += 1
        let (copy, revision) = (latest, clipboardRevision())
        return { self.latest == copy && self.clipboardRevision() == revision }
    }

    /// `check` returns nil to abandon the copy; `write` never suspends.
    @discardableResult
    public func start<Checked: Sendable>(
        check: @escaping () async -> Checked?, write: @escaping (Checked) -> Void
    ) -> Task<Void, Never> {
        let isCurrent = begin()
        return Task {
            guard let checked = await check(), isCurrent() else { return }
            write(checked)
        }
    }
}
