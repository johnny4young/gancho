import Testing

@testable import GanchoAppCore

@Suite("One paste waits for the clipboard at a time") @MainActor
struct ClipboardPasteGateTests {
    private let gate = ClipboardPasteGate()
    private final class Pasted { var names: [String] = [] }
    private let pasted = Pasted()

    /// A paste that waits until `ready` finishes, as one waits for a check.
    private func paste(
        _ name: String, endsWithPanel: Bool = true, after ready: AsyncStream<Void>
    ) -> Task<Void, Never>? {
        gate.run(endsWithPanel: endsWithPanel) { [pasted] in
            // Awaited apart, so canceling the paste does not end the wait.
            await Task { for await _ in ready {} }.value
            guard !Task.isCancelled else { return }
            pasted.names.append(name)
        }
    }

    @Test("A repeat is ignored while one waits, whatever the route, and works after it")
    func repeatIsIgnored() async {
        let (ready, check) = AsyncStream<Void>.makeStream()
        let first = paste("snippet", after: ready)
        #expect(paste("snippet", after: ready) == nil)
        #expect(paste("recipe", endsWithPanel: false, after: ready) == nil)
        check.finish()
        await first?.value
        #expect(pasted.names == ["snippet"])

        await paste("again", after: ready)?.value
        #expect(pasted.names == ["snippet", "again"])
    }

    @Test("Closing the panel cancels a waiting snippet, and frees the next paste at once")
    func closingThePanel() async {
        let (firstReady, firstCheck) = AsyncStream<Void>.makeStream()
        let (nextReady, nextCheck) = AsyncStream<Void>.makeStream()
        let canceled = paste("canceled", after: firstReady)
        gate.panelClosed()
        let next = paste("next", after: nextReady)
        #expect(next != nil)

        firstCheck.finish()
        await canceled?.value
        #expect(paste("repeat", after: nextReady) == nil, "the canceled one freed only itself")
        nextCheck.finish()
        await next?.value
        #expect(pasted.names == ["next"])
    }

    @Test("Closing the panel while a snippet is read stops it before it can run")
    func closingThePanelDuringTheRead() async {
        #expect(await gate.whilePanelOpen { "body" } == "body")
        let read = await gate.whilePanelOpen {
            gate.panelClosed()
            return "body"
        }
        #expect(read == nil)
    }

    @Test("Closing the panel leaves a shortcut's paste alone")
    func shortcutOutlivesThePanel() async {
        let (ready, check) = AsyncStream<Void>.makeStream()
        let recipe = paste("recipe", endsWithPanel: false, after: ready)
        gate.panelClosed()
        check.finish()
        await recipe?.value
        #expect(pasted.names == ["recipe"])
    }

    @Test("beginDelivery protects only the matching token from panelClosed")
    func beginDeliveryProtectsMatchingTokenOnly() async {
        let (waitDeliver, finishDeliver) = AsyncStream<Void>.makeStream()
        let (started, markStarted) = AsyncStream<Void>.makeStream()
        var capturedToken: ClipboardPasteGate.Token?
        let delivering = gate.run(endsWithPanel: true) { [gate, pasted] token in
            capturedToken = token
            gate.beginDelivery(token)
            markStarted.finish()
            await Task { for await _ in waitDeliver {} }.value
            guard !Task.isCancelled else { return }
            pasted.names.append("delivered")
        }
        for await _ in started {}
        // Panel self-hides during delivery; must not cancel the active paste.
        gate.panelClosed()
        finishDeliver.finish()
        await delivering?.value
        #expect(pasted.names == ["delivered"])

        // A stale token from an earlier paste cannot protect a newer waiting paste.
        let (secondWait, finishSecond) = AsyncStream<Void>.makeStream()
        let waiting = paste("waiting", endsWithPanel: true, after: secondWait)
        if let stale = capturedToken {
            gate.beginDelivery(stale)
        }
        gate.panelClosed()
        finishSecond.finish()
        await waiting?.value
        #expect(pasted.names == ["delivered"])
    }
}
