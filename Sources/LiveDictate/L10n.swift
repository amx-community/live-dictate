import Foundation
import LiveDictateCore

/// Localized UI text. The strings are `Resources/{en,ru}.lproj/Localizable.strings`
/// of this target (SwiftPM resources, `defaultLocalization: "en"`). build.sh copies
/// both `.lproj` folders into the app's `Contents/Resources`; outside the .app
/// (`swift run`, a bare executable) the SwiftPM resource bundle next to the
/// executable holds them. Either way the strings are read from the chosen
/// `<lang>.lproj` directly (`Localizer`), so Settings › General › Language
/// applies at once, without a relaunch: views re-render because they observe
/// `AppSettings`, whose `interfaceLanguage` calls `select` before they do.
/// Logs stay English: only what the user reads goes through here.
enum L10n {
    static let localizer: Localizer = {
        _ = UserDefaults.standard  // registers the argument domain (-AppleLanguages) first
        return Localizer(container: container, systemPreferences: systemPreferences, choice: launchChoice)
    }()

    /// The bundle holding the `.lproj` folders.
    private static var container: Bundle {
        if Bundle.main.url(forResource: "Localizable", withExtension: "strings") != nil { return .main }
        let dir = Bundle.main.executableURL?.deletingLastPathComponent() ?? Bundle.main.bundleURL
        return Bundle(url: dir.appendingPathComponent("live-dictate_LiveDictate.bundle")) ?? .main  // keys only; not expected
    }

    /// A `-AppleLanguages` launch argument (as in `--l10n-check -AppleLanguages '(ru)'`).
    private static var argumentLanguages: [String]? {
        UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["AppleLanguages"] as? [String]
    }

    /// The order "System" follows: a `-AppleLanguages` argument, else the
    /// system-wide list (not this app's own `AppleLanguages`, which the Language
    /// setting writes).
    private static func systemPreferences() -> [String] {
        if let args = argumentLanguages { return args }
        let global = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        return global?["AppleLanguages"] as? [String] ?? Locale.preferredLanguages
    }

    /// At launch the stored setting decides, unless a `-AppleLanguages` argument
    /// is given (it wins, as it does for AppKit); a later change in Settings always applies.
    private static var launchChoice: String? {
        if argumentLanguages != nil { return nil }
        return InterfaceLanguage(rawValue: UserDefaults.standard.string(forKey: AppSettings.Keys.interfaceLanguage) ?? "")?.code
    }

    /// Switches every string read from now on; called by AppSettings.
    static func select(_ choice: InterfaceLanguage) { localizer.select(choice.code) }

    /// The localization in use ("en" or "ru").
    static var language: String { localizer.language }
    /// The UI language's locale, for `.environment(\.locale, …)`.
    static var locale: Locale { localizer.locale }

    static func tr(_ key: String) -> String { localizer.string(key) }

    /// Numbers are formatted for the UI language (`1,5` in Russian).
    static func tr(_ key: String, _ args: CVarArg...) -> String { localizer.format(key, args) }

    /// The key of `n`'s plural form in the UI language (each form its own literal key).
    static func plural(_ n: Int, one: String, few: String, many: String) -> String {
        switch PluralForm.of(n, language: language) {
        case .one: return one
        case .few: return few
        case .many: return many
        }
    }

    /// A language code's name in the UI language ("es" → "Spanish" / "испанский").
    static func languageName(_ code: String) -> String {
        let name = Locale(identifier: language).localizedString(forLanguageCode: code) ?? code
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    /// `--l10n-check` (hidden): prints the bundle, the localization in use and a
    /// few strings, then exits. With `-AppleLanguages '(ru)'` it shows whether
    /// the Russian strings resolve in the built .app, without starting the app;
    /// with `--l10n-switch` it also switches to the other language and back, as
    /// Settings does.
    static func printCheck() {
        print("container: \(container.bundlePath)")
        print("AppleLanguages: \(UserDefaults.standard.stringArray(forKey: "AppleLanguages") ?? [])")
        let stored = UserDefaults.standard.string(forKey: AppSettings.Keys.interfaceLanguage) ?? "system"
        print("system preferences: \(systemPreferences()), stored choice: \(stored), at launch: \(launchChoice ?? "system")")
        printStrings()
        if CommandLine.arguments.contains("--l10n-switch") {
            let other: InterfaceLanguage = language == "ru" ? .en : .ru
            for choice in [other, .system] {
                select(choice)
                print("-- after selecting \(choice.rawValue)")
                printStrings()
            }
        }
        let micKey = "NSMicrophoneUsageDescription"
        print("\(micKey) = \(Bundle.main.localizedString(forKey: micKey, value: "(none)", table: "InfoPlist"))")
    }

    private static func printStrings() {
        print("table: \(localizer.table.bundlePath), language in use: \(language), locale: \(locale.identifier)")
        for key in ["menu.start", "menu.permissions", "settings.model.missing", "model.gigaam-multilingual-v2.description"] {
            print("\(key) = \(tr(key))")
        }
    }
}

extension ModelSpec {
    /// One line for the Models list (localized by id).
    var localizedDescription: String { L10n.tr("model.\(id).description") }
    var sizeLabel: String { L10n.tr("model.size", megabytes) }
}

extension Hotkey {
    var localizedLabel: String {
        switch self {
        case .function(let name, _): return name
        case .rightOptionTap: return L10n.tr("hotkey.rightOption")
        case .rightCommandTap: return L10n.tr("hotkey.rightCommand")
        }
    }
}

/// Something to tell the user: `logText` goes to the system log in English,
/// `text` is shown in the UI in the app's language. Technical details (C API
/// messages, file names) are passed through as they are.
enum Problem: Error, Equatable {
    case modelNotLoaded
    case microphoneNotGranted
    case accessibilityNotGranted
    case microphoneStopped(String)
    case microphone(String)
    case applySettings(String)
    case load(String)
    case engine(String)
    case divergence(String)
    case noAudio
    /// A no-streaming dictation's text was not typed: another app was in front.
    case notTyped(String)
    /// A no-streaming dictation reached its longest length (minutes) and stopped.
    case utteranceTooLong(Int)

    var logText: String {
        switch self {
        case .modelNotLoaded: return "model is not loaded yet"
        case .microphoneNotGranted: return "microphone access is not granted"
        case .accessibilityNotGranted: return "Accessibility is not granted: text cannot be typed"
        case .microphoneStopped(let d): return "microphone stopped: \(d)"
        case .microphone(let d): return "microphone: \(d)"
        case .applySettings(let d): return "could not apply settings: \(d)"
        case .load(let d): return "could not load the model: \(d)"
        case .engine(let d): return d
        case .divergence(let d): return "final transcript differed from the streamed text (\(d))"
        case .noAudio: return "no audio in the file"
        case .notTyped(let t): return "not typed: another app came to the front (\(t.count) chars)"
        case .utteranceTooLong(let m): return "no-streaming dictation stopped at \(m) minutes"
        }
    }

    var text: String {
        switch self {
        case .modelNotLoaded: return L10n.tr("error.modelNotLoaded")
        case .microphoneNotGranted: return L10n.tr("error.micNotGranted")
        case .accessibilityNotGranted: return L10n.tr("error.axNotGranted")
        case .microphoneStopped(let d): return L10n.tr("error.micStopped", d)
        case .microphone(let d): return L10n.tr("error.mic", d)
        case .applySettings(let d): return L10n.tr("error.applySettings", d)
        case .load(let d): return L10n.tr("error.load", d)
        case .engine(let d): return L10n.tr("error.engine", d)
        case .divergence(let d): return L10n.tr("error.divergence", d)
        case .noAudio: return L10n.tr("error.noAudio")
        case .notTyped(let t): return L10n.tr("error.notTyped", t)
        case .utteranceTooLong(let m): return L10n.tr("error.utteranceTooLong", m)
        }
    }
}

/// A download failure in the UI's language (URLError's own text is already localized by the system).
func localizedDownloadError(_ error: Error) -> String {
    switch error {
    case DownloadError.http(let code): return L10n.tr("download.http", code)
    case DownloadError.sizeMismatch(let expected, let got): return L10n.tr("download.size", got, expected)
    case DownloadError.hashMismatch: return L10n.tr("download.hash")
    case DownloadError.cancelled: return L10n.tr("download.cancelled")
    case DownloadError.busy: return L10n.tr("download.busy")
    default: return error.localizedDescription
    }
}
