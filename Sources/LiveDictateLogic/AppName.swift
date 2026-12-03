import Foundation

/// The name a recording's target app is shown by (My Recordings). The app
/// resolves the bundle id to the installed app and reads its names; this is the
/// pure part: which name to show, and the fallback when the app is not installed.
public enum AppName {
    /// The app's name in `language` (the interface language, "en"/"ru"), as its
    /// bundle localizes it: `InfoPlist.loctable` (language → keys, recent apps),
    /// else `<language>.lproj/InfoPlist.strings`; then its Info.plist name; then
    /// Finder's name (which follows the system language, not the app's).
    /// `CFBundleDisplayName` before `CFBundleName` everywhere. nil: none of them.
    public static func pick(language: String, loctable: [String: [String: String]]?,
                            lprojStrings: [String: String]?, info: [String: String]?,
                            finder: String?) -> String? {
        func name(_ d: [String: String]?) -> String? {
            guard let d else { return nil }
            return (d["CFBundleDisplayName"]).flatMap(cleaned) ?? (d["CFBundleName"]).flatMap(cleaned)
        }
        let table = loctable.flatMap { t in
            t[language] ?? t.first { $0.key.hasPrefix(language + "_") || $0.key.hasPrefix(language + "-") }?.value
        }
        return name(table) ?? name(lprojStrings) ?? name(info) ?? finder.flatMap(cleaned)
    }

    /// No bundle id: "—". Otherwise its last component ("com.apple.TextEdit" →
    /// "TextEdit"), the best guess when the app is not on this Mac.
    public static func fallback(bundleId: String?) -> String {
        guard let b = bundleId, !b.isEmpty else { return "—" }
        return b.split(separator: ".").last.map(String.init) ?? b
    }

    /// A display name as shown: without a trailing ".app" (FileManager keeps it
    /// when Finder shows extensions); nil when nothing is left.
    public static func cleaned(_ displayName: String) -> String? {
        var name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.lowercased().hasSuffix(".app") { name = String(name.dropLast(4)) }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}
