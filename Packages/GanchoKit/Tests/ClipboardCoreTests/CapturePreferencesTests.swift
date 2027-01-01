import Foundation
import Testing

@testable import ClipboardCore

@Suite("Capture preferences — stored blob compatibility")
struct CapturePreferencesTests {
    @Test("A blob saved before the Private Mode timer keeps its choices")
    func legacyBlobDecodes() throws {
        let legacy = Data(
            #"{"captureImages":false,"captureFileReferences":true,"captureRichText":true,"isPrivateModePaused":true}"#
                .utf8)
        let prefs = try JSONDecoder().decode(CapturePreferences.self, from: legacy)
        #expect(!prefs.captureImages)
        #expect(prefs.isPrivateModePaused)
        #expect(prefs.privateModeStartedAt == nil)
        #expect(prefs.privateModeEndsAt == nil)
        #expect(prefs.privateModeSkippedCopies == 0)
    }

    @Test("Importing settings changes the choices but never the live Private Mode session")
    func importKeepsTheLiveSession() {
        let start = Date(timeIntervalSince1970: 1_000)
        let live = CapturePreferences(
            captureImages: true, isPrivateModePaused: true, privateModeStartedAt: start,
            privateModeEndsAt: start.addingTimeInterval(3_600), privateModeSkippedCopies: 4)
        let imported = CapturePreferences(captureImages: false)

        let adopted = live.adoptingSettings(from: imported)

        #expect(!adopted.captureImages)
        #expect(adopted.isPrivateModePaused)
        #expect(adopted.privateModeStartedAt == start)
        #expect(adopted.privateModeEndsAt == start.addingTimeInterval(3_600))
        #expect(adopted.privateModeSkippedCopies == 4)

        let resumed = CapturePreferences().adoptingSettings(from: live)
        #expect(!resumed.isPrivateModePaused, "a file exported mid-session starts no session")
        #expect(resumed.privateModeEndsAt == nil)
    }

    @Test("A settings file from before auto-clear keeps the current choice")
    func importWithoutAutoClearKeepsTheChoice() throws {
        let off = CapturePreferences(autoClearExternalSecrets: false)
        let old = Data(
            #"{"captureImages":false,"captureFileReferences":true,"captureRichText":true,"isPrivateModePaused":false}"#
                .utf8)
        let adopted = try #require(off.adoptingSettings(fromJSON: old))
        #expect(!adopted.autoClearExternalSecrets)
        #expect(!adopted.captureImages)

        let newer = try JSONEncoder().encode(off)
        #expect(
            CapturePreferences().adoptingSettings(fromJSON: newer)?.autoClearExternalSecrets
                == false, "a file that has the choice still applies it")
        #expect(off.adoptingSettings(fromJSON: Data("{}".utf8)) == nil)
    }

    @Test("Auto-off defaults to one hour, and Until I turn it off has no deadline")
    func autoOffChoices() throws {
        let defaults = try #require(UserDefaults(suiteName: "auto-off-\(UUID().uuidString)"))
        #expect(PrivateModeAutoOff.load(from: defaults) == .oneHour)
        #expect(PrivateModeAutoOff.oneHour.duration == 3_600)
        defaults.set(0, forKey: PrivateModeAutoOff.defaultsKey)
        #expect(PrivateModeAutoOff.load(from: defaults).duration == nil)
        defaults.set(7, forKey: PrivateModeAutoOff.defaultsKey)
        #expect(PrivateModeAutoOff.load(from: defaults) == .oneHour, "an unknown value falls back")
    }

    @Test("The timer and the count survive a save and load")
    func roundTrip() throws {
        let defaults = try #require(UserDefaults(suiteName: "capture-prefs-\(UUID().uuidString)"))
        let start = Date(timeIntervalSince1970: 1_000)
        let saved = CapturePreferences(
            isPrivateModePaused: true, privateModeStartedAt: start,
            privateModeEndsAt: start.addingTimeInterval(3_600), privateModeSkippedCopies: 3,
            notchShelf: true)
        saved.save(to: defaults)
        #expect(CapturePreferences.load(from: defaults) == saved)
    }

    @Test("Double-copy merging is off and its sound on, by default and in older blobs")
    func mergeDefaults() throws {
        #expect(!CapturePreferences().mergeDoubleCopies)
        #expect(CapturePreferences().playsMergeSound)
        let old = Data(
            #"{"captureImages":true,"captureFileReferences":true,"captureRichText":true,"isPrivateModePaused":false}"#
                .utf8)
        let decoded = try JSONDecoder().decode(CapturePreferences.self, from: old)
        #expect(!decoded.mergeDoubleCopies)
        #expect(decoded.playsMergeSound)
        #expect(decoded.copyActions == CopyActionSwitches())
        #expect(!decoded.notchShelf)
        #expect(!CapturePreferences().notchShelf)
        #expect(decoded.autoClearExternalSecrets)
        #expect(CapturePreferences().autoClearExternalSecrets)
        let disabled = CapturePreferences(autoClearExternalSecrets: false)
        let encoded = try JSONEncoder().encode(disabled)
        let reloaded = try JSONDecoder().decode(CapturePreferences.self, from: encoded)
        #expect(!reloaded.autoClearExternalSecrets)
    }

    @Test("Copy actions start off with every kind on, and keep a saved choice")
    func copyActionDefaults() throws {
        let defaults = CopyActionSwitches()
        #expect(!defaults.isEnabled)
        #expect(defaults.colors && defaults.links && defaults.oneTimeCodes)
        let partial = try JSONDecoder().decode(
            CopyActionSwitches.self, from: Data(#"{"isEnabled":true,"links":false}"#.utf8))
        #expect(partial == CopyActionSwitches(isEnabled: true, links: false))
        let kindOnly = try JSONDecoder().decode(
            CopyActionSwitches.self, from: Data(#"{"links":false}"#.utf8))
        #expect(!kindOnly.isEnabled)
    }
}
