import ClipboardCore
import GanchoAI
import GanchoKit
import Testing

@testable import GanchoAppCore

@Suite("Checked copies") @MainActor
struct CheckedCopyTests {
    @MainActor private final class Board {
        var revision = 1
        var writes: [String] = []

        func write(_ text: String) {
            writes.append(text)
            revision += 1
        }
    }

    /// Holds a check open until the test releases it.
    @MainActor private final class Gate {
        private var waiter: CheckedContinuation<Void, Never>?
        private var isOpen = false

        func wait() async {
            if !isOpen { await withCheckedContinuation { waiter = $0 } }
        }

        func open() {
            isOpen = true
            waiter?.resume()
            waiter = nil
        }
    }

    /// The main actor runs jobs in order: a check that suspends lets the test
    /// resume before it finishes, and one that blocks does not.
    @Test("The secret check leaves the main actor free")
    func checkRunsOffTheMainActor() async {
        let secret = ClipContent.text("db pass" + "word: hunter2-is-bad")
        var finished = false
        let check = Task { @MainActor in
            let conceals = await SensitiveDataDetector().conceals(secret, policy: .default)
            finished = true
            return conceals
        }
        await Task.yield()
        #expect(!finished)
        #expect(await check.value)
    }

    @Test("Images and ordinary words are not concealed")
    func ordinaryContent() async {
        let image = ClipContent.binary(data: .init(), typeIdentifier: "public.png")
        #expect(await !SensitiveDataDetector().conceals(image, policy: .default))
        #expect(await !SensitiveDataDetector().conceals(.text("lunch at noon"), policy: .default))
    }

    @Test("A later copy wins over one still being checked")
    func laterCopyWins() async {
        let board = Board()
        let copies = CheckedCopy { board.revision }
        let gates = (slow: Gate(), later: Gate())
        let slow = copies.start(
            check: {
                await gates.slow.wait()
                return "slow"
            }, write: board.write)
        let later = copies.start(
            check: {
                await gates.later.wait()
                return "later"
            }, write: board.write)
        gates.slow.open()
        await slow.value
        gates.later.open()
        await later.value
        #expect(board.writes == ["later"])
    }

    @Test("A clipboard that changed during the check is left alone")
    func changedClipboardIsKept() async {
        let board = Board()
        await CheckedCopy { board.revision }.start(
            check: {
                board.revision += 1
                return "stale"
            }, write: board.write
        ).value
        #expect(board.writes.isEmpty)
    }

    @Test("An abandoned check writes nothing")
    func abandonedCheck() async {
        let board = Board()
        await CheckedCopy { board.revision }.start(check: { String?.none }, write: board.write)
            .value
        #expect(board.writes.isEmpty)
    }
}
