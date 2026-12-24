import Foundation
import Testing

@testable import GanchoDesign

@Suite("AppLanguage — live bundle localization")
struct AppLanguageTests {
    private func makeLocalizedBundle() throws -> (bundle: Bundle, root: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("app-language-\(UUID().uuidString).bundle", isDirectory: true)
        let en = root.appendingPathComponent("en.lproj", isDirectory: true)
        let es = root.appendingPathComponent("es.lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: en, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: es, withIntermediateDirectories: true)
        try Data(#""Quit Gancho" = "Quit Gancho";"#.utf8)
            .write(to: en.appendingPathComponent("Localizable.strings"))
        try Data(#""Quit Gancho" = "Salir de Gancho";"#.utf8)
            .write(to: es.appendingPathComponent("Localizable.strings"))
        let bundle = try #require(Bundle(url: root))
        return (bundle, root)
    }

    @Test("localizedString resolves English and Spanish .lproj translations and falls back cleanly")
    func localizedStringUsesOverrideLproj() throws {
        let (bundle, root) = try makeLocalizedBundle()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(AppLanguage.english.localizedString("Quit Gancho", in: bundle) == "Quit Gancho")
        #expect(
            AppLanguage.spanish.localizedString("Quit Gancho", in: bundle) == "Salir de Gancho")
        #expect(AppLanguage.spanish.localizedString("Missing Key", in: bundle) == "Missing Key")
        let quit = LocalizedStringResource("Quit Gancho", bundle: .atURL(bundle.bundleURL))
        #expect(quit.string(in: AppLanguage.english.resolvedLocale) == "Quit Gancho")
        #expect(quit.string(in: AppLanguage.spanish.resolvedLocale) == "Salir de Gancho")
        #expect(AppLanguage.english.resolvedLocale.identifier == "en")
        #expect(AppLanguage.spanish.resolvedLocale.identifier == "es")
    }
}
