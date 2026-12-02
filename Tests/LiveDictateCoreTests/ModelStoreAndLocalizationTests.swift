import Foundation
import Testing
@testable import LiveDictateCore

/// The model files on disk: one file per catalog model in one directory, so
/// both can be installed at once; "installed" means the expected size.
@Suite struct ModelStoreTests {
    /// A fresh directory; files are made sparse (truncated to size), not written.
    static func tempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-dictate-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makeFile(_ url: URL, size: Int64) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url)
        try h.truncate(atOffset: UInt64(size))
        try h.close()
    }

    @Test func eachModelHasItsOwnFileInTheModelsDirectory() {
        let small = ModelStore.modelURL(ModelCatalog.small), large = ModelStore.modelURL(ModelCatalog.large)
        #expect(small != large)
        #expect(small.deletingLastPathComponent() == ModelStore.directory)
        #expect(large.deletingLastPathComponent() == ModelStore.directory)
        #expect(ModelStore.directory.path.hasSuffix("Application Support/live-dictate/models"))
        #expect(large.lastPathComponent == "gigaam-multilingual-v2-rnnt-q8_0.gguf")
    }

    @Test func modelsCoexistAndAreInstalledOnlyAtTheirExactSize() throws {
        let dir = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let small = ModelCatalog.small, large = ModelCatalog.large
        #expect(ModelStore.installedIDs(in: dir).isEmpty)

        try Self.makeFile(ModelStore.modelURL(large, in: dir), size: large.expectedSize - 1)
        #expect(!ModelStore.isInstalled(large, in: dir))
        #expect(ModelStore.installedIDs(in: dir).isEmpty)

        try Self.makeFile(ModelStore.modelURL(small, in: dir), size: small.expectedSize)
        #expect(ModelStore.installedIDs(in: dir) == [small.id])

        try Self.makeFile(ModelStore.modelURL(large, in: dir), size: large.expectedSize)
        #expect(ModelStore.installedIDs(in: dir) == [small.id, large.id])
        #expect(ModelCatalog.onboardingComplete(microphone: true, accessibility: true,
                                                installed: ModelStore.installedIDs(in: dir)))
    }

    @Test func aPartialDownloadIsPerModel() throws {
        let dir = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let large = ModelCatalog.large
        try Self.makeFile(ModelStore.partialURL(large, in: dir), size: 1_000_000)
        #expect(ModelStore.partialBytes(large, in: dir) == 1_000_000)
        #expect(ModelStore.partialBytes(ModelCatalog.small, in: dir) == 0)
        // The downloader resumes from that model's own .part.
        #expect(ModelDownloader(model: large, directory: dir).resumeOffset == 1_000_000)
        #expect(ModelDownloader(model: ModelCatalog.small, directory: dir).resumeOffset == 0)
        #expect(!ModelStore.isInstalled(large, in: dir))
    }

    @Test func deleteRemovesTheFileAndItsPartOnlyForThatModel() throws {
        let dir = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let small = ModelCatalog.small, large = ModelCatalog.large, diar = ModelCatalog.diarization
        for m in [small, large, diar] { try Self.makeFile(ModelStore.modelURL(m, in: dir), size: m.expectedSize) }
        try Self.makeFile(ModelStore.partialURL(small, in: dir), size: 1_000)  // a stale .part next to it
        try Self.makeFile(ModelStore.partialURL(large, in: dir), size: 2_000)

        try ModelStore.delete(small, in: dir)
        #expect(!FileManager.default.fileExists(atPath: ModelStore.modelURL(small, in: dir).path))
        #expect(!FileManager.default.fileExists(atPath: ModelStore.partialURL(small, in: dir).path))
        #expect(ModelStore.installedIDs(in: dir) == [large.id])
        #expect(ModelStore.partialBytes(large, in: dir) == 2_000, "another model's .part is kept")
        #expect(ModelStore.isInstalled(diar, in: dir))

        // The selected model gone: dictation is refused, never served by the other one.
        #expect(ModelCatalog.readiness(selectedID: small.id, installed: ModelStore.installedIDs(in: dir))
            == .selectedMissing(small, othersInstalled: true))

        // Only a .part: deleting removes it. Nothing there: not an error.
        try ModelStore.delete(large, in: dir)
        try ModelStore.delete(large, in: dir)
        #expect(ModelStore.partialBytes(large, in: dir) == 0)
        #expect(ModelStore.installedIDs(in: dir).isEmpty)

        try ModelStore.delete(diar, in: dir)
        #expect(!ModelStore.isInstalled(diar, in: dir))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    @Test func theDiarizationModelAloneDoesNotCompleteOnboarding() throws {
        let dir = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let diar = ModelCatalog.diarization
        try Self.makeFile(ModelStore.modelURL(diar, in: dir), size: diar.expectedSize)
        #expect(ModelStore.isInstalled(diar, in: dir))
        #expect(ModelStore.installedIDs(in: dir).isEmpty, "not a recognition model")
        #expect(!ModelCatalog.onboardingComplete(microphone: true, accessibility: true,
                                                 installed: ModelStore.installedIDs(in: dir)))
        let small = ModelCatalog.small
        try Self.makeFile(ModelStore.modelURL(small, in: dir), size: small.expectedSize)
        #expect(ModelCatalog.onboardingComplete(microphone: true, accessibility: true,
                                                installed: ModelStore.installedIDs(in: dir)))
    }
}

/// The UI strings: Sources/LiveDictate/Resources/{en,ru}.lproj/Localizable.strings
/// and Resources/{en,ru}.lproj/InfoPlist.strings, read from the source tree.
@Suite struct LocalizationTests {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let appSources = root.appendingPathComponent("Sources/LiveDictate")
    static let languages = ["en", "ru"]

    static func table(_ lang: String, _ name: String = "Localizable") throws -> [String: String] {
        let dir = name == "Localizable" ? appSources.appendingPathComponent("Resources") : root.appendingPathComponent("Resources")
        let url = dir.appendingPathComponent("\(lang).lproj/\(name).strings")
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try #require(plist as? [String: String], "\(url.path) is not a strings table")
    }

    /// printf conversions in order (`%%` excluded), e.g. ["%@", "%ld"].
    static func specifiers(_ s: String) -> [String] {
        let re = try! NSRegularExpression(pattern: "%(?:\\d+\\$)?[-+ #0]*\\d*(?:\\.\\d+)?(?:ll|l|h|q|z|t|j)?[@dDiuUxXoOfFeEgGcCsSpaA%]")
        return re.matches(in: s, range: NSRange(s.startIndex..., in: s))
            .map { String(s[Range($0.range, in: s)!]) }
            .filter { $0 != "%%" }
            .map { $0.replacingOccurrences(of: "\\.\\d+", with: "", options: .regularExpression) }  // precision may differ
    }

    /// Key literals in the app's Swift sources (every L10n key has one of these prefixes).
    static func keysUsedInSources() throws -> Set<String> {
        let re = try NSRegularExpression(pattern:
            "\"((?:status|missing|menu|window|welcome|model|download|settings|hotkey|drop|error|recordings|speech|launch)\\.[A-Za-z0-9.-]+)\"")
        var keys = Set<String>()
        let files = try FileManager.default.contentsOfDirectory(at: appSources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                keys.insert(String(text[Range(m.range(at: 1), in: text)!]))
            }
        }
        // Built from the catalog id: "model.\(id).description".
        for model in ModelCatalog.downloadable { keys.insert("model.\(model.id).description") }
        return keys
    }

    @Test func everyKeyIsInBothLanguagesWithTheSameFormatSpecifiers() throws {
        let en = try Self.table("en"), ru = try Self.table("ru")
        #expect(!en.isEmpty)
        #expect(Set(en.keys).subtracting(ru.keys).sorted() == [], "missing in ru")
        #expect(Set(ru.keys).subtracting(en.keys).sorted() == [], "missing in en")
        for (key, value) in en {
            #expect(!value.isEmpty, "\(key) is empty in en")
            guard let other = ru[key] else { continue }
            #expect(!other.isEmpty, "\(key) is empty in ru")
            #expect(Self.specifiers(value) == Self.specifiers(other), "\(key): \(value) vs \(other)")
        }
    }

    @Test func everyKeyTheAppUsesExistsAndNoneIsUnused() throws {
        let en = Set(try Self.table("en").keys)
        let used = try Self.keysUsedInSources()
        #expect(used.subtracting(en).sorted() == [], "used in Sources/LiveDictate but missing from the tables")
        #expect(en.subtracting(used).sorted() == [], "in the tables but never used")
    }

    @Test func microphonePromptIsLocalized() throws {
        for lang in Self.languages {
            let t = try Self.table(lang, "InfoPlist")
            #expect(t.keys.sorted() == ["NSMicrophoneUsageDescription"])
        }
        #expect(try Self.table("ru", "InfoPlist")["NSMicrophoneUsageDescription"]?.contains("Mac") == true)
    }

    /// The Russian table resolves through Bundle, as Bundle.main does in the .app.
    @Test func russianResolvesThroughABundle() throws {
        let path = Self.appSources.appendingPathComponent("Resources/ru.lproj").path
        let ru = try #require(Bundle(path: path))
        #expect(ru.localizedString(forKey: "menu.start", value: nil, table: nil) == "Начать диктовку")
        #expect(ru.localizedString(forKey: "status.modelMissing", value: nil, table: nil) == "Модель %@ не скачана")
    }
}

/// Switching the interface language while the app runs: `Localizer` (what
/// L10n uses) over the real tables in the source tree, which hold `en.lproj`
/// and `ru.lproj` as the .app's Contents/Resources does.
@Suite struct LocalizerTests {
    static let container = Bundle(url: LocalizationTests.appSources.appendingPathComponent("Resources"))!

    /// The system preferences as a test changes them.
    final class Preferences: @unchecked Sendable { var languages: [String] = ["en-US"] }

    static func localizer(_ choice: String?, system: Preferences = Preferences()) -> Localizer {
        Localizer(container: container, systemPreferences: { system.languages }, choice: choice)
    }

    @Test func anExplicitChoiceWinsOverTheSystem() {
        let system = Preferences()
        system.languages = ["en-US"]
        let ru = Self.localizer("ru", system: system)
        #expect(ru.language == "ru")
        #expect(ru.string("menu.start") == "Начать диктовку")
        system.languages = ["ru-RU"]
        let en = Self.localizer("en", system: system)
        #expect(en.language == "en")
        #expect(en.string("menu.start") == "Start Dictation")
    }

    @Test func systemFollowsTheGivenPreferences() {
        #expect(Localizer.resolve(choice: nil, available: ["en", "ru"], systemPreferences: ["ru-UA", "en"]) == "ru")
        #expect(Localizer.resolve(choice: nil, available: ["en", "ru"], systemPreferences: ["en-UA", "ru-UA"]) == "en")
        // The first preference with a table, not simply the first one.
        #expect(Localizer.resolve(choice: nil, available: ["en", "ru"], systemPreferences: ["uk-UA", "ru-UA"]) == "ru")
        // Nothing matches: English.
        #expect(Localizer.resolve(choice: nil, available: ["en", "ru"], systemPreferences: ["de-DE"]) == "en")
        #expect(Localizer.resolve(choice: nil, available: ["en", "ru"], systemPreferences: []) == "en")
        #expect(Localizer.resolve(choice: "fr", available: ["en", "ru"], systemPreferences: ["ru"]) == "en")

        let system = Preferences()
        system.languages = ["ru-RU", "en-US"]
        let l = Self.localizer(nil, system: system)
        #expect(l.choice == nil)
        #expect(l.language == "ru")
        #expect(l.string("settings.appLanguage.system") == "Как в системе")
    }

    @Test func switchingBackAndForthReturnsTheRightStrings() {
        let system = Preferences()
        system.languages = ["en-GB"]
        let l = Self.localizer(nil, system: system)
        #expect(l.language == "en")
        let enQuit = l.string("menu.quit")

        l.select("ru")
        #expect(l.language == "ru")
        #expect(l.string("menu.start") == "Начать диктовку")
        #expect(l.format("status.modelMissing", ["GigaAM-v4"]) == "Модель GigaAM-v4 не скачана")
        let ruQuit = l.string("menu.quit")
        #expect(ruQuit != enQuit)

        l.select("en")
        #expect(l.language == "en")
        #expect(l.string("menu.start") == "Start Dictation")
        #expect(l.string("menu.quit") == enQuit)

        l.select("ru")
        #expect(l.string("menu.quit") == ruQuit)

        // Back to System: the preferences are read again, as they are now.
        system.languages = ["ru-RU"]
        l.select(nil)
        #expect(l.choice == nil)
        #expect(l.language == "ru")
        system.languages = ["en-US"]
        l.select(nil)
        #expect(l.language == "en")
        #expect(l.string("menu.start") == "Start Dictation")
    }

    /// Numbers follow the UI language: a decimal comma in Russian, a point in English.
    @Test func formattingUsesTheLanguagesLocale() {
        let l = Self.localizer("ru")
        #expect(l.locale.language.languageCode?.identifier == "ru")
        #expect(l.format("drop.stats", ["a.wav", 1.5, 2.25, 0.5]) == "a.wav — 1,5 с аудио за 2,2 с (RTF 0,500)")
        l.select("en")
        #expect(l.locale.language.languageCode?.identifier == "en")
        #expect(l.format("drop.stats", ["a.wav", 1.5, 2.25, 0.5]) == "a.wav — 1.5 s of audio in 2.2 s (RTF 0.500)")
    }
}
