import Foundation
import Testing

@testable import GanchoAI

@Suite("Intelligence capability")
struct IntelligenceCapabilityTests {
    @Test("The simulate-Sequoia argument forces the pre-26 answer on macOS")
    func simulateSequoiaArgumentWins() {
        #if os(macOS)
            #expect(
                IntelligenceCapability.current(
                    arguments: [IntelligenceCapability.simulateSequoiaArgument])
                    == .requiresMacOS26)
        #else
            #expect(
                IntelligenceCapability.current(
                    arguments: [IntelligenceCapability.simulateSequoiaArgument])
                    != .requiresMacOS26)
        #endif
    }

    @Test("The simulate argument forces the unavailable answer")
    func simulateModelUnavailableArgumentWins() {
        #expect(
            IntelligenceCapability.current(
                arguments: [IntelligenceCapability.simulateModelUnavailableArgument])
                == .modelUnavailable)
    }

    @Test("The simulate-unavailable argument takes precedence over simulate-Sequoia")
    func simulateUnavailablePrecedesSequoia() {
        #expect(
            IntelligenceCapability.current(arguments: [
                IntelligenceCapability.simulateSequoiaArgument,
                IntelligenceCapability.simulateModelUnavailableArgument
            ]) == .modelUnavailable)
    }

    @Test("Without arguments, requiresMacOS26 mirrors the running OS")
    func genuineAnswerMirrorsOS() {
        let capability = IntelligenceCapability.current(arguments: [])
        if #available(macOS 26.0, iOS 26.0, *) {
            #expect(capability != .requiresMacOS26)
        } else {
            #expect(capability == .requiresMacOS26)
        }
    }

    @Test("Only the available case may use the model")
    func onlyAvailableUsesModel() {
        #expect(IntelligenceCapability.available.canUseModel)
        #expect(!IntelligenceCapability.requiresMacOS26.canUseModel)
        #expect(!IntelligenceCapability.modelUnavailable.canUseModel)
    }
}
