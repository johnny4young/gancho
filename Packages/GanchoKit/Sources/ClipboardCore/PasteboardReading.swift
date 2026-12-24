import Foundation

/// What the capture engine needs from a pasteboard, split by privacy cost.
///
/// `currentChangeCount()` and `currentTypes()` are metadata-only and never
/// trigger the OS pasteboard-privacy flow; `readPayload()` is a full read that
/// can block indefinitely while macOS awaits user consent under `.ask`, so it
/// must run off the main thread. Implementations must be thread-safe.
public protocol PasteboardReading: Sendable {
    /// Cheap, metadata-only. Bumps whenever any app writes the pasteboard.
    func currentChangeCount() -> Int

    /// Cheap, metadata-only. Used for the sensitive-type veto BEFORE any
    /// content is read, and for the Universal Clipboard badge.
    func currentTypes() -> Set<String>

    /// Full content read — the only call with a privacy cost. Returns the
    /// richest payload available, or nil when the pasteboard is empty or
    /// the read was denied by the OS.
    func readPayload() -> PasteboardCapture.Payload?
}
