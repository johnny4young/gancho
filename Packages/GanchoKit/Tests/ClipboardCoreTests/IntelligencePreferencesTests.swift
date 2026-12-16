import Foundation
import GanchoKit
import Testing

@testable import ClipboardCore

@Suite("Intelligence preferences")
struct IntelligencePreferencesTests {
    @Test("Defaults: every enrichment toggle starts on")
    func defaultsAllOn() {
        let prefs = IntelligencePreferences()
        #expect(prefs.intelligentTitles)
        #expect(prefs.semanticSearch)
        #expect(prefs.searchableScreenshots)
        #expect(prefs.detectSecrets)
        #expect(prefs.smartPaste)
        #expect(prefs.autoBoard)
    }

    @Test("Round-trips through UserDefaults, preserving each toggle")
    func roundTrips() throws {
        let defaults = try #require(UserDefaults(suiteName: "intel-\(UUID().uuidString)"))
        var prefs = IntelligencePreferences()
        prefs.semanticSearch = false
        prefs.detectSecrets = false
        prefs.save(to: defaults)

        let loaded = IntelligencePreferences.load(from: defaults)
        #expect(loaded == prefs)
        #expect(loaded.intelligentTitles)  // untouched stays on
        #expect(!loaded.semanticSearch)
        #expect(!loaded.detectSecrets)
    }

    @Test("Round-trips secret detection category toggles and exception hashes")
    func roundTripsSecretPolicy() throws {
        let defaults = try #require(UserDefaults(suiteName: "intel-sec-\(UUID().uuidString)"))
        var prefs = IntelligencePreferences()
        let key = try #require(SecretExceptionKey.random())
        prefs.secretDetection.exceptionKey = key
        prefs.secretDetection.setGroup(.passwords, enabled: false)
        prefs.secretDetection.allow(
            fullText: "PASSWORD=Sup3r$ecret!", matchedFragments: ["PASSWORD=Sup3r$ecret!"])
        prefs.save(to: defaults)

        var loaded = IntelligencePreferences.load(from: defaults)
        #expect(loaded.secretDetection.exceptionKey == nil, "the key never lands in defaults")
        #expect(!loaded.secretDetection.isAllowed(fullText: "PASSWORD=Sup3r$ecret!"))
        loaded.secretDetection.exceptionKey = key
        #expect(loaded == prefs)
        #expect(!loaded.secretDetection.isEnabled(.passwords))
        #expect(loaded.secretDetection.isEnabled(.awsKeys))
        #expect(loaded.secretDetection.exceptionCount == 1)
        #expect(loaded.secretDetection.isAllowed(fullText: "PASSWORD=Sup3r$ecret!"))
    }

    @Test("Secret exception cap evicts oldest entries without losing newest")
    func secretExceptionCap() {
        var policy = SecretDetectionPolicy(exceptionKey: SecretExceptionKey.random())
        let total = SecretDetectionPolicy.maxExceptions + 3
        for index in 0..<total {
            policy.allow(fullText: "entry-\(index)")
        }
        #expect(policy.exceptionCount == SecretDetectionPolicy.maxExceptions)
        #expect(!policy.isAllowed(fullText: "entry-0"))
        #expect(policy.isAllowed(fullText: "entry-\(total - 1)"))
    }

    @Test("Decoding tolerates missing keys — a newly added toggle defaults on")
    func decodeMissingKeysDefaultsOn() throws {
        // An older blob that only knew about one key must not flip the rest off.
        let json = Data(#"{"semanticSearch":false}"#.utf8)
        let prefs = try JSONDecoder().decode(IntelligencePreferences.self, from: json)
        #expect(!prefs.semanticSearch)  // honored
        #expect(prefs.intelligentTitles)  // missing → default on
        #expect(prefs.searchableScreenshots)
        #expect(prefs.detectSecrets)
        #expect(prefs.smartPaste)  // newest key, absent in the old blob → default on
        #expect(!prefs.upNext)  // the opt-in exception stays off
        #expect(!IntelligencePreferences().upNext)
    }

    @Test("Missing or corrupt blob loads as the all-on default")
    func missingBlobDefaults() throws {
        let defaults = try #require(UserDefaults(suiteName: "intel-empty-\(UUID().uuidString)"))
        #expect(IntelligencePreferences.load(from: defaults) == IntelligencePreferences())
    }
}
