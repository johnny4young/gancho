import Foundation
import GanchoKit
import Testing

/// Localization gate: bilingual from the
/// first real string. Reads the app String Catalogs straight from the repo
/// (path-derived from #filePath), so the gate runs in plain `swift test`.
@Suite("Localization gate — en + es from day one")
struct LocalizationTests {
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // file → GanchoKitTests
        .deletingLastPathComponent()  // → Tests
        .deletingLastPathComponent()  // → GanchoKit
        .deletingLastPathComponent()  // → Packages
        .deletingLastPathComponent()  // → repo root
    static let catalogPaths = [
        "Apps/GanchoMac/Localizable.xcstrings",
        "Apps/GanchoiOS/Localizable.xcstrings",
        // The widget extension is its own bundle with its own catalog.
        "Apps/GanchoWidgets/Localizable.xcstrings",
        // The keyboard extension, likewise.
        "Apps/GanchoKeyboard/Localizable.xcstrings",
        // The share extension shows its own sheet.
        "Apps/GanchoShare/Localizable.xcstrings"
    ]

    struct Catalog {
        var path: String
        var strings: [String: [String: Any]]
    }

    static func loadCatalogs() throws -> [Catalog] {
        try catalogPaths.map { path in
            let url = repoRoot.appendingPathComponent(path)
            let object =
                try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
            let strings = (object?["strings"] as? [String: [String: Any]]) ?? [:]
            return Catalog(path: path, strings: strings)
        }
    }

    /// The es string unit(s) for a key: a single `stringUnit`, every category
    /// of a `variations.plural`, and any nested `substitutions` plural units.
    static func esUnits(_ value: [String: Any]) -> [(state: String?, value: String)] {
        guard let es = (value["localizations"] as? [String: Any])?["es"] as? [String: Any] else {
            return []  // No es localization at all → let the emptiness be the failure.
        }
        var units: [(state: String?, value: String)] = []
        if let unit = es["stringUnit"] as? [String: Any] {
            units.append((unit["state"] as? String, unit["value"] as? String ?? ""))
        }
        if let plural = (es["variations"] as? [String: Any])?["plural"] as? [String: Any] {
            units += plural.values
                .compactMap { ($0 as? [String: Any])?["stringUnit"] as? [String: Any] }
                .map { ($0["state"] as? String, $0["value"] as? String ?? "") }
        }
        if let subs = es["substitutions"] as? [String: Any] {
            for sub in subs.values {
                if let plural = ((sub as? [String: Any])?["variations"] as? [String: Any])?[
                    "plural"
                ] as? [String: Any] {
                    units += plural.values
                        .compactMap { ($0 as? [String: Any])?["stringUnit"] as? [String: Any] }
                        .map { ($0["state"] as? String, $0["value"] as? String ?? "") }
                }
            }
        }
        return units
    }

    /// Top-level es values with `%#@name@` substitutions expanded to their
    /// underlying `%<argNum>$<formatSpecifier>` placeholder for alignment checks.
    static func esPlaceholderValues(_ value: [String: Any]) -> [String] {
        guard let es = (value["localizations"] as? [String: Any])?["es"] as? [String: Any] else {
            return []
        }
        if let subs = es["substitutions"] as? [String: Any],
            let raw = (es["stringUnit"] as? [String: Any])?["value"] as? String
        {
            var expanded = raw
            for (name, subAny) in subs {
                guard let sub = subAny as? [String: Any],
                    let fmt = sub["formatSpecifier"] as? String
                else { continue }
                let token = "%#@\(name)@"
                expanded = expanded.replacingOccurrences(of: token, with: "%\(fmt)")
            }
            return [expanded]
        }
        return esUnits(value).map(\.value)
    }

    @Test("Every key carries a translated Spanish value")
    func everyKeyHasSpanish() throws {
        for catalog in try Self.loadCatalogs() {
            #expect(!catalog.strings.isEmpty, "\(catalog.path) must not be empty")
            for (key, value) in catalog.strings {
                let units = Self.esUnits(value)
                #expect(!units.isEmpty, "\(catalog.path): '\(key)' has no es value")
                for unit in units {
                    #expect(
                        unit.state == "translated",
                        "\(catalog.path): '\(key)' is missing a translated es value")
                    #expect(
                        unit.value.isEmpty == false,
                        "\(catalog.path): '\(key)' has an empty es value")
                }
            }
        }
    }

    @Test("Format placeholders match between English keys and Spanish values")
    func placeholdersAligned() throws {
        for catalog in try Self.loadCatalogs() {
            for (key, value) in catalog.strings {
                for esValue in Self.esPlaceholderValues(value) {
                    #expect(
                        Self.placeholders(in: key) == Self.placeholders(in: esValue),
                        "\(catalog.path): placeholder mismatch in '\(key)' → '\(esValue)'")
                }
            }
        }
    }

    // The sweep keeps catalog loading, literal discovery, and assertion context
    // together so localization failures point at the offending string.
    // swiftlint:disable function_body_length
    /// Sweep: every user-facing prose literal in app code must be a catalog key
    /// — and not merely *somewhere*, but in the catalog of EACH bundle that
    /// ships the file. Beyond SwiftUI `Text` / `Label`, it covers the
    /// declaration forms that also reach users: App Intents (`title`,
    /// `IntentDescription`, `IntentDialog`, a `dialog:` result) and WidgetKit
    /// gallery metadata (`configurationDisplayName`, `description`). Each bundle
    /// resolves a `LocalizedStringResource` from its OWN catalog, so a shared
    /// string shown in N bundles must be translated in all N.
    ///
    /// Enforcement is PER-BUNDLE, not "present in some catalog": that loophole
    /// is exactly what let the Save Clipboard intent ship English on iOS while
    /// it was localized for the widget. `Apps/GanchoShared` compiles into the
    /// iOS app, the widget AND the keyboard, but only the app + widget vend its
    /// App Intents to users, so those are the catalogs required (the keyboard
    /// extension does not surface them). Directories without their own catalog
    /// (`GanchoShare`) fall back to "present in any".
    ///
    /// Two forms the sweep used to miss, both common enough to have shipped a
    /// gap. Interpolated copy counts: `Text("No clips for “\(query)”.")`
    /// resolves to the key `No clips for “%@”.`, and skipping those (the old
    /// capture group could not cross a `\(` at all) is how that very key
    /// shipped missing while Spanish users read English. And a declaration
    /// TYPED `LocalizedStringKey` is a key with no `Text(…)` around it —
    /// `case .today: "Today"` in a `-> LocalizedStringKey` switch.
    ///
    /// The pattern list is the gate's real surface area: a localized
    /// initializer that is not listed is simply not enforced. `TextField`,
    /// `Picker`, `.help`, and the accessibility pair went unlisted long enough
    /// for the direct-download license field to ship an English placeholder on
    /// the one screen where clarity matters most, while the catalogs already
    /// carried ~60 strings from those same initializers — the copy was ahead of
    /// the gate. When a SwiftUI API takes a localized title, add it here.
    /// Every `.searchable` prompt literal in `source`.
    ///
    /// Separated from the sweep because reaching a prompt needs a balanced scan
    /// rather than a pattern: it is never the first argument, and the arguments
    /// before it routinely contain their own parentheses.
    private func searchablePrompts(
        in source: String, matching regex: NSRegularExpression
    ) -> [[SwiftLiteralSegment]] {
        let wholeFile = NSRange(source.startIndex..., in: source)
        return regex.matches(in: source, range: wholeFile).compactMap { match in
            guard let range = Range(match.range, in: source) else { return nil }
            let opened = source.index(before: range.upperBound)
            guard
                let quote = SwiftLiteralScanner.topLevelStringArgument(
                    in: source, callOpenedAt: opened, label: "prompt")
            else { return nil }
            return SwiftLiteralScanner.scan(source, from: quote).segments
        }
    }

    @Test("No hardcoded user-facing prose outside the catalogs")
    func hardcodedSweep() throws {
        // swiftlint:enable function_body_length
        let catalogs = try Self.loadCatalogs()
        let keysByCatalog = Dictionary(
            uniqueKeysWithValues: catalogs.map { ($0.path, Set($0.strings.keys)) })
        let anyCatalogKeys = Set(catalogs.flatMap(\.strings.keys))

        func requiredCatalogs(for file: String) -> [String] {
            if file.hasPrefix("GanchoMac/") { return ["Apps/GanchoMac/Localizable.xcstrings"] }
            if file.hasPrefix("GanchoiOS/") { return ["Apps/GanchoiOS/Localizable.xcstrings"] }
            if file.hasPrefix("GanchoWidgets/") {
                return ["Apps/GanchoWidgets/Localizable.xcstrings"]
            }
            if file.hasPrefix("GanchoKeyboard/") {
                return ["Apps/GanchoKeyboard/Localizable.xcstrings"]
            }
            if file.hasPrefix("GanchoShared/") {
                return [
                    "Apps/GanchoiOS/Localizable.xcstrings",
                    "Apps/GanchoWidgets/Localizable.xcstrings"
                ]
            }
            return []  // No dedicated catalog → fall back to "any catalog".
        }

        // Each pattern ends just BEFORE the opening quote of a user-facing
        // literal; `SwiftLiteralScanner` reads the literal itself, so
        // interpolated copy is covered instead of silently skipped.
        // Container/control patterns are deliberately NOT word-boundary
        // anchored: `Button(` must also match wrapper components such as
        // `ActionButton(` — a wrapper is exactly where a gap once hid.
        let literalPatterns = [
            #"(?:Text|Label)\(\s*(?=")"#,
            #"(?:Button|Toggle|Menu|Section)\(\s*(?=")"#,
            #"ActionButton\(\s*(?=")"#,
            // Every other SwiftUI initializer whose FIRST argument is a
            // localized title. These reach users exactly like `Text`, and were
            // simply never listed — the catalogs already carry ~60 of these
            // strings, so the copy was ahead of the gate rather than the other
            // way round.
            #"(?:TextField|SecureField|Picker|LabeledContent|Stepper)\(\s*(?=")"#,
            #"(?:Link|DisclosureGroup|NavigationLink|GroupBox|ShareLink)\(\s*(?=")"#,
            // Modifiers that render or announce a literal. `.help` shows a
            // tooltip; the accessibility pair is what VoiceOver reads aloud, so
            // an untranslated one is a Spanish user hearing English.
            #"\.(?:help|accessibilityLabel|accessibilityHint|navigationSubtitle)\(\s*(?=")"#,
            #"\.(?:navigationTitle|alert|confirmationDialog)\(\s*(?=")"#,
            #"LocalizedString(?:Resource|Key)\(\s*(?=")"#,
            #"LocalizedString(?:Resource|Key)\s*=\s*(?=")"#,
            #"String\(\s*localized:\s*(?=")"#,
            #"(?:AppLanguage|\blanguage)\s*\.\s*localizedString\(\s*(?=")"#,
            #"IntentDescription\(\s*(?=")"#,
            #"IntentDialog\(\s*(?=")"#,
            #"\bdialog:\s*(?=")"#,
            #"\.configurationDisplayName\(\s*(?=")"#,
            #"\.description\(\s*(?=")"#
        ]
        // A declaration typed `LocalizedStringKey` needs no `Text(…)` wrapper
        // to reach users: `case .today: "Today"` in a `-> LocalizedStringKey`
        // switch IS a catalog key, and so is every other literal in that body.
        // Each pattern ends ON the delimiter opening the body.
        let keyBodyPatterns: [(pattern: String, open: Character, close: Character)] = [
            (#"(?:->|:)\s*LocalizedStringKey\??\s*\{"#, "{", "}"),
            (#":\s*\[LocalizedStringKey\]\s*=\s*\["#, "[", "]")
        ]
        // A comment can sit between the parenthesis and its literal, such as a
        // lint suppression above a long string.
        let literalRegexes = try literalPatterns.map {
            try NSRegularExpression(
                pattern: $0.replacingOccurrences(
                    of: #"\s*(?=")"#, with: #"\s*(?://[^\n]*\n\s*)*(?=")"#))
        }
        let keyBodyRegexes = try keyBodyPatterns.map {
            (regex: try NSRegularExpression(pattern: $0.pattern), open: $0.open, close: $0.close)
        }
        // `.searchable(text:prompt:)` — the prompt is placeholder copy and is
        // never the first argument, so reaching it means stepping over the
        // arguments before it. A regex cannot: bounded by `[^)]*` it stops at
        // the first `)`, so any call with a parenthesized argument ahead of the
        // prompt — `text: binding()`, `placement: .navigationBarDrawer(…)` —
        // matched nothing and went unchecked.
        let searchableRegex = try NSRegularExpression(pattern: #"\.searchable\("#)

        let appsDir = Self.repoRoot.appendingPathComponent("Apps")
        let files = try FileManager.default.subpathsOfDirectory(atPath: appsDir.path)
            .filter { $0.hasSuffix(".swift") }

        for file in files {
            let source = try String(
                contentsOf: appsDir.appendingPathComponent(file), encoding: .utf8)
            let required = requiredCatalogs(for: file)
            let wholeFile = NSRange(source.startIndex..., in: source)
            var literals: [[SwiftLiteralSegment]] = []
            for regex in literalRegexes {
                for match in regex.matches(in: source, range: wholeFile) {
                    guard let range = Range(match.range, in: source),
                        let segments = SwiftLiteralScanner.scan(
                            source, from: range.upperBound
                        ).segments
                    else { continue }
                    literals.append(segments)
                }
            }
            literals += searchablePrompts(in: source, matching: searchableRegex)

            for (regex, open, close) in keyBodyRegexes {
                for match in regex.matches(in: source, range: wholeFile) {
                    guard let range = Range(match.range, in: source) else { continue }
                    let opened = source.index(before: range.upperBound)
                    let end = SwiftLiteralScanner.blockEnd(
                        in: source, openedAt: opened, open: open, close: close)
                    literals += SwiftLiteralScanner.literals(
                        in: source, range: source.index(after: opened)..<end)
                }
            }

            for segments in literals {
                let candidates = SwiftLiteralScanner.localizedKeys(for: segments)
                guard let key = candidates.first, Self.isUserFacingCopy(segments, key: key)
                else { continue }
                if required.isEmpty {
                    #expect(
                        candidates.contains(where: anyCatalogKeys.contains),
                        "Apps/\(file): hardcoded prose '\(key)' is not in any String Catalog")
                } else {
                    for catalog in required {
                        let keys = keysByCatalog[catalog] ?? []
                        #expect(
                            candidates.contains(where: keys.contains),
                            "Apps/\(file): '\(key)' is missing from \(catalog)")
                    }
                }
            }
        }
    }

    /// Is this literal user-facing copy — the thing a translator would touch?
    ///
    /// Prose contains a space; a lone Capitalized word is UI copy too ("Clear",
    /// "Share", "Recent"), while the lowercase single tokens that reach these
    /// call sites are SF Symbol names ("globe", "delete.left") and must not
    /// false-positive. That capitalization rule used to apply only to
    /// interactive-control patterns, which silently excused `Text("Recent")`
    /// and the `dialog: "Copied."` of an App Intent.
    ///
    /// An interpolated literal additionally needs a letter in its STATIC text:
    /// `"\(label): \(preview)"` and `"\(title) · \(count)"` compose values that
    /// are localized (or numeric) already, leaving a translator nothing to
    /// change, while `"No clips for “\(query)”."` plainly is copy.
    static func isUserFacingCopy(_ segments: [SwiftLiteralSegment], key: String) -> Bool {
        var staticText = ""
        var isInterpolated = false
        for segment in segments {
            switch segment {
            case .text(let text): staticText += text
            case .interpolation: isInterpolated = true
            }
        }
        if isInterpolated, !staticText.contains(where: \.isLetter) { return false }
        return key.contains(" ") || key.first?.isUppercase == true
    }

    @Test("Every ClipContentKind has human-readable English and Spanish labels")
    func clipContentKindLabelsAreHumanReadable() throws {
        let catalogs = try Self.loadCatalogs()
        guard
            let macCatalog = catalogs.first(where: {
                $0.path == "Apps/GanchoMac/Localizable.xcstrings"
            })
        else {
            Issue.record("Missing macOS String Catalog")
            return
        }
        for kind in ClipContentKind.allCases {
            guard let entry = macCatalog.strings[kind.rawValue] else {
                Issue.record(
                    "Apps/GanchoMac/Localizable.xcstrings is missing ClipContentKind '\(kind.rawValue)'"
                )
                continue
            }
            let esUnits = Self.esUnits(entry)
            #expect(!esUnits.isEmpty, "'\(kind.rawValue)' is missing es label")
            let enUnit =
                ((entry["localizations"] as? [String: Any])?["en"] as? [String: Any])?[
                    "stringUnit"
                ] as? [String: Any]
            let enValue = (enUnit?["value"] as? String) ?? kind.rawValue
            let hasMidWordCamelCase = enValue.unicodeScalars.indices.dropFirst().contains { index in
                let prev = enValue.unicodeScalars[enValue.unicodeScalars.index(before: index)]
                let curr = enValue.unicodeScalars[index]
                return CharacterSet.lowercaseLetters.contains(prev)
                    && CharacterSet.uppercaseLetters.contains(curr)
            }
            #expect(
                !hasMidWordCamelCase,
                "ClipContentKind '\(kind.rawValue)' English label '\(enValue)' leaks camelCase")
        }
    }

    private static func placeholders(in text: String) -> [String] {
        let pattern = #"%(\d+\$)?(?:ll|l|z|t)?[@dDfFsScCuUxXo]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text).map { String(text[$0]) } }
            .map {
                $0.replacingOccurrences(of: #"^%\d+\$"#, with: "%", options: .regularExpression)
            }
            .sorted()
    }
}
