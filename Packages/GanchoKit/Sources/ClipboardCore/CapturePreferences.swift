import Foundation

/// User-controlled capture knobs, persisted as one JSON blob under a single
/// defaults key (atomic load/save, easy migration). The Settings UI binds to
/// this; the monitor only consumes it — ownership stays with the app layer.
public struct CapturePreferences: Sendable, Equatable, Codable {
    /// Capture PNG/TIFF payloads. Off ⇒ image-only copies are skipped
    /// BEFORE the content read (their types give them away).
    public var captureImages: Bool
    /// Capture file references copied in Finder.
    public var captureFileReferences: Bool
    /// Keep RTF/HTML fidelity. Off ⇒ rich payloads degrade to their plain
    /// text companion instead of being dropped.
    public var captureRichText: Bool
    /// Private mode: capture is fully paused, and anything copied while
    /// paused is NEVER captured retroactively on resume.
    public var isPrivateModePaused: Bool
    /// When the current Private Mode began; nil when it is off or predates the stamp.
    public var privateModeStartedAt: Date?
    /// When Private Mode turns itself off; nil means it stays on until the user turns it off.
    public var privateModeEndsAt: Date?
    /// Copies made during the current Private Mode, counted from the change
    /// count and the type list only: their content is never read.
    public var privateModeSkippedCopies: Int
    /// The same text copied twice in quick succession appends to the clip
    /// before it. Off by default.
    public var mergeDoubleCopies: Bool
    /// A soft sound confirms a merge. On by default.
    public var playsMergeSound: Bool
    /// The copy-time action HUD. Off by default.
    public var copyActions: CopyActionSwitches
    /// A drop shelf at the notch (top center without one). Off by default.
    public var notchShelf: Bool
    /// Clears externally copied secrets from the system pasteboard after 60 s
    /// unless something else is copied first. On by default.
    public var autoClearExternalSecrets: Bool

    public init(
        captureImages: Bool = true,
        captureFileReferences: Bool = true,
        captureRichText: Bool = true,
        isPrivateModePaused: Bool = false,
        privateModeStartedAt: Date? = nil,
        privateModeEndsAt: Date? = nil,
        privateModeSkippedCopies: Int = 0,
        mergeDoubleCopies: Bool = false,
        playsMergeSound: Bool = true,
        copyActions: CopyActionSwitches = CopyActionSwitches(),
        notchShelf: Bool = false,
        autoClearExternalSecrets: Bool = true
    ) {
        self.captureImages = captureImages
        self.captureFileReferences = captureFileReferences
        self.captureRichText = captureRichText
        self.isPrivateModePaused = isPrivateModePaused
        self.privateModeStartedAt = privateModeStartedAt
        self.privateModeEndsAt = privateModeEndsAt
        self.privateModeSkippedCopies = privateModeSkippedCopies
        self.mergeDoubleCopies = mergeDoubleCopies
        self.playsMergeSound = playsMergeSound
        self.copyActions = copyActions
        self.notchShelf = notchShelf
        self.autoClearExternalSecrets = autoClearExternalSecrets
    }

    /// Blobs saved before the Private Mode timer, the merge switches, the
    /// copy actions, the notch shelf or external-secret auto-clear decode
    /// with their defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        captureImages = try container.decode(Bool.self, forKey: .captureImages)
        captureFileReferences = try container.decode(Bool.self, forKey: .captureFileReferences)
        captureRichText = try container.decode(Bool.self, forKey: .captureRichText)
        isPrivateModePaused = try container.decode(Bool.self, forKey: .isPrivateModePaused)
        privateModeStartedAt = try container.decodeIfPresent(
            Date.self, forKey: .privateModeStartedAt)
        privateModeEndsAt = try container.decodeIfPresent(Date.self, forKey: .privateModeEndsAt)
        privateModeSkippedCopies =
            try container.decodeIfPresent(Int.self, forKey: .privateModeSkippedCopies) ?? 0
        mergeDoubleCopies =
            try container.decodeIfPresent(Bool.self, forKey: .mergeDoubleCopies) ?? false
        playsMergeSound =
            try container.decodeIfPresent(Bool.self, forKey: .playsMergeSound) ?? true
        copyActions =
            try container.decodeIfPresent(CopyActionSwitches.self, forKey: .copyActions)
            ?? CopyActionSwitches()
        notchShelf = try container.decodeIfPresent(Bool.self, forKey: .notchShelf) ?? false
        autoClearExternalSecrets =
            try container.decodeIfPresent(Bool.self, forKey: .autoClearExternalSecrets) ?? true
    }

    /// Imported settings with this value's Private Mode session kept. A
    /// session belongs to the running app: a settings file must neither end
    /// one that is on nor start one that was on when the file was written.
    public func adoptingSettings(from imported: CapturePreferences) -> CapturePreferences {
        var adopted = imported
        adopted.isPrivateModePaused = isPrivateModePaused
        adopted.privateModeStartedAt = privateModeStartedAt
        adopted.privateModeEndsAt = privateModeEndsAt
        adopted.privateModeSkippedCopies = privateModeSkippedCopies
        return adopted
    }

    /// The settings in a file, adopted as above; nil when it can't be read. A
    /// file from before auto-clear says nothing about it, so this value's stays.
    public func adoptingSettings(fromJSON data: Data) -> CapturePreferences? {
        struct AutoClearChoice: Decodable { let autoClearExternalSecrets: Bool? }
        let decoder = JSONDecoder()
        guard let imported = try? decoder.decode(CapturePreferences.self, from: data),
            let choice = try? decoder.decode(AutoClearChoice.self, from: data)
        else { return nil }
        var adopted = adoptingSettings(from: imported)
        adopted.autoClearExternalSecrets =
            choice.autoClearExternalSecrets ?? autoClearExternalSecrets
        return adopted
    }

    private static let defaultsKey = "capture-preferences"

    /// Missing or corrupt data falls back to defaults — preferences are not
    /// worth failing capture over.
    public static func load(from defaults: UserDefaults) -> CapturePreferences {
        guard let data = defaults.data(forKey: defaultsKey),
            let prefs = try? JSONDecoder().decode(CapturePreferences.self, from: data)
        else { return CapturePreferences() }
        return prefs
    }

    public func save(to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

/// Which copies get the copy-time action HUD: the master switch, then one per kind.
public struct CopyActionSwitches: Sendable, Equatable, Codable {
    public var isEnabled: Bool
    public var colors: Bool
    public var links: Bool
    public var oneTimeCodes: Bool

    public init(
        isEnabled: Bool = false, colors: Bool = true, links: Bool = true, oneTimeCodes: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.colors = colors
        self.links = links
        self.oneTimeCodes = oneTimeCodes
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        colors = try container.decodeIfPresent(Bool.self, forKey: .colors) ?? true
        links = try container.decodeIfPresent(Bool.self, forKey: .links) ?? true
        oneTimeCodes = try container.decodeIfPresent(Bool.self, forKey: .oneTimeCodes) ?? true
    }
}

/// How long Private Mode stays on before capture resumes by itself.
public enum PrivateModeAutoOff: Int, Sendable, CaseIterable, Identifiable {
    case fifteenMinutes = 15
    case thirtyMinutes = 30
    case oneHour = 60
    case twoHours = 120
    case never = 0

    public static let defaultsKey = "private-mode-auto-off-minutes"
    public static let standard = Self.oneHour

    public var id: Int { rawValue }

    /// Nil keeps Private Mode on until the user turns it off.
    public var duration: TimeInterval? {
        self == .never ? nil : TimeInterval(rawValue * 60)
    }

    public static func load(from defaults: UserDefaults) -> Self {
        (defaults.object(forKey: defaultsKey) as? Int).flatMap(Self.init(rawValue:)) ?? standard
    }
}
