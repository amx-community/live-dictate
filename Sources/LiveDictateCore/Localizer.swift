import Foundation

/// UI strings from one language's `.lproj` of a container bundle, switchable
/// while the app runs. The container is the .app (`Bundle.main`, with
/// `en.lproj` and `ru.lproj` in `Contents/Resources`) or the SwiftPM resource
/// bundle; the strings are read from the chosen `<lang>.lproj` directly, so a
/// switch does not depend on the process-wide `AppleLanguages`, which macOS
/// reads once at launch.
///
/// A choice is a localization code ("en", "ru") or nil for the system order,
/// which is re-read through `systemPreferences` on every `select`. Thread-safe.
public final class Localizer: @unchecked Sendable {
    /// The fallback when nothing else matches (the package's `defaultLocalization`).
    public static let developmentLanguage = "en"

    private let lock = NSLock()
    private let container: Bundle
    private let available: [String]
    private let systemPreferences: () -> [String]
    private var state: (choice: String?, language: String, table: Bundle)

    /// - Parameters:
    ///   - container: the bundle holding the `<lang>.lproj` folders.
    ///   - systemPreferences: the preferred languages to follow for the "system" choice
    ///     (BCP 47, most preferred first), read on each `select(nil)`.
    ///   - choice: the initial choice, nil for the system order.
    public init(container: Bundle, systemPreferences: @escaping () -> [String], choice: String?) {
        self.container = container
        let found = container.localizations.filter { $0 != "Base" && container.path(forResource: $0, ofType: "lproj") != nil }
        // The development language first: Bundle.preferredLocalizations falls back to the first one.
        self.available = found.contains(Self.developmentLanguage)
            ? [Self.developmentLanguage] + found.filter { $0 != Self.developmentLanguage }
            : found
        self.systemPreferences = systemPreferences
        state = (choice, Self.developmentLanguage, container)
        select(choice)
    }

    /// The language an explicit choice or (nil) the system preferences resolve to,
    /// among `available`; the development language when none matches.
    public static func resolve(choice: String?, available: [String], systemPreferences: [String]) -> String {
        if let choice { return available.contains(choice) ? choice : developmentLanguage }
        return Bundle.preferredLocalizations(from: available, forPreferences: systemPreferences).first
            ?? developmentLanguage
    }

    /// Switches the strings to `choice` (nil: the system preferences as they are now).
    public func select(_ choice: String?) {
        let prefs = choice == nil ? systemPreferences() : []
        let language = Self.resolve(choice: choice, available: available, systemPreferences: prefs)
        let table = container.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)) ?? container
        lock.lock()
        state = (choice, language, table)
        lock.unlock()
    }

    private var snapshot: (choice: String?, language: String, table: Bundle) {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    /// The current choice (nil = system).
    public var choice: String? { snapshot.choice }
    /// The localization in use ("en" or "ru").
    public var language: String { snapshot.language }
    /// The `.lproj` bundle the strings come from (the container when it has none).
    public var table: Bundle { snapshot.table }

    /// The UI language's locale (`ru`, `en`), for SwiftUI's own strings and for
    /// number formatting: a decimal comma in Russian, a point in English. The
    /// region is left out on purpose, so the format matches the language
    /// whatever the system region is.
    public var locale: Locale { Self.locale(for: language) }

    /// The string for `key` in the language in use (the key itself when missing).
    public func string(_ key: String) -> String {
        table.localizedString(forKey: key, value: nil, table: nil)
    }

    /// `key`'s format filled with `args`, numbers formatted for `locale`.
    public func format(_ key: String, _ args: [CVarArg]) -> String {
        let s = snapshot
        let format = s.table.localizedString(forKey: key, value: nil, table: nil)
        return String(format: format, locale: Self.locale(for: s.language), arguments: args)
    }

    static func locale(for language: String) -> Locale { Locale(identifier: language) }
}
