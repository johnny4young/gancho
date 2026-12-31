import Synchronization
import Testing

@testable import ClipboardCore

@Suite("DrainLockSignal — overlapping lock ownership counting")
struct DrainLockSignalTests {
    @Test("Waiter resumes only after every overlapping holder releases")
    func overlappingHoldersKeepWaiterBlocked() async {
        let signal = DrainLockSignal()
        signal.setHeld(true)
        signal.setHeld(true)

        let resumed = Mutex(false)
        let waiter = Task {
            await signal.waitUntilReleased()
            resumed.withLock { $0 = true }
        }

        try? await Task.sleep(for: .milliseconds(20))
        #expect(!resumed.withLock { $0 })

        signal.setHeld(false)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(!resumed.withLock { $0 })

        signal.setHeld(false)
        await waiter.value
        #expect(resumed.withLock { $0 })
    }

    @Test("Extra release calls clamp at zero instead of going negative")
    func extraReleaseClampsAtZero() async {
        let signal = DrainLockSignal()
        signal.setHeld(false)
        signal.setHeld(false)
        signal.setHeld(true)

        let resumed = Mutex(false)
        let waiter = Task {
            await signal.waitUntilReleased()
            resumed.withLock { $0 = true }
        }

        try? await Task.sleep(for: .milliseconds(20))
        #expect(!resumed.withLock { $0 })

        signal.setHeld(false)
        await waiter.value
        #expect(resumed.withLock { $0 })
    }
}
