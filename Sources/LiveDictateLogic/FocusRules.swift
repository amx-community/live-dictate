import Foundation

/// Terminal emulators by bundle id. In them the Accessibility caret is the
/// terminal's cursor (in a TUI such as Claude Code it is not after our text) and
/// the text is box-drawn and wrapped: the caret and text checks mean nothing
/// there, and the no-streaming indicator is not typed.
public enum TerminalApps {
    public static let bundleIDs: Set<String> = [
        "com.googlecode.iterm2", "com.apple.Terminal", "com.mitchellh.ghostty", "net.kovidgoyal.kitty",
        "com.github.wez.wezterm", "org.alacritty", "dev.warp.Warp-Stable", "co.zeit.hyper",
    ]

    public static func contains(_ bundleID: String?) -> Bool {
        bundleID.map(bundleIDs.contains) ?? false
    }
}

/// What Accessibility says about a focused element: roles and booleans only, never its text.
public struct ElementInfo: Codable, Equatable, Sendable {
    public var role: String?
    public var subrole: String?
    /// It has a string value (its text can be read).
    public var hasStringValue: Bool
    /// It reports a selected text range (a caret).
    public var hasSelectedRange: Bool
    public var valueSettable: Bool

    public init(role: String?, subrole: String?, hasStringValue: Bool, hasSelectedRange: Bool, valueSettable: Bool) {
        self.role = role
        self.subrole = subrole
        self.hasStringValue = hasStringValue
        self.hasSelectedRange = hasSelectedRange
        self.valueSettable = valueSettable
    }

    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    /// Editable text: a text role, or a settable value with a caret; never a password field.
    public var isEditableText: Bool {
        if subrole == "AXSecureTextField" { return false }
        if let role, Self.textRoles.contains(role) { return true }
        return valueSettable && hasSelectedRange
    }

    static let listLikeRoles: Set<String> = ["AXTable", "AXOutline", "AXList", "AXRow", "AXCell", "AXBrowser",
                                            "AXButton", "AXImage"]

    /// Positively not text: a list, table, outline, row, cell, browser, button, menu or
    /// image (a Mail or Notes list). A group or web area is not evidence either way:
    /// Electron apps without AXManualAccessibility (VS Code, Cursor, Slack, Obsidian)
    /// report their real editors as exactly that, so it is left to the other guards.
    public var isListLike: Bool {
        guard let role else { return false }
        return Self.listLikeRoles.contains(role) || role.hasPrefix("AXMenu")
    }

    /// A native text field whose caret and text can be trusted (not a terminal's text area).
    public func caretIsReliable(bundleID: String?) -> Bool {
        guard let role else { return false }
        if role == "AXTextField" || role == "AXSearchField" || role == "AXComboBox" { return true }
        return role == "AXTextArea" && !TerminalApps.contains(bundleID)
    }
}

/// Whether a phrase fix may press Delete where the focus is now. It is blocked
/// only on positive evidence that the Deletes would land outside our text;
/// when Accessibility cannot tell (no element, a timeout, an unknown role) the
/// phrase fix's other guards decide (same app, no outside input, no secure input).
public enum PhraseFixFocus {
    public struct Input: Equatable, Sendable {
        public var bundleID: String?
        /// The element the phrase's first text was typed into (nil: not read).
        public var recorded: ElementInfo?
        /// The focused element now (nil: not read).
        public var current: ElementInfo?
        /// The two are the same element (nil: one of them was not read).
        public var sameElement: Bool?
        /// The text before the caret ends with what the Deletes would remove (nil: not read).
        public var textBeforeCaretMatches: Bool?

        public init(bundleID: String?, recorded: ElementInfo?, current: ElementInfo?, sameElement: Bool?,
                    textBeforeCaretMatches: Bool?) {
            self.bundleID = bundleID
            self.recorded = recorded
            self.current = current
            self.sameElement = sameElement
            self.textBeforeCaretMatches = textBeforeCaretMatches
        }
    }

    public enum Decision: Equatable, Sendable {
        case allowed
        case blocked(String)
    }

    public static func decide(_ i: Input) -> Decision {
        if let r = i.recorded, r.isListLike { return .blocked("the phrase was typed into \(r.role ?? "?"), not text") }
        if let c = i.current, c.isListLike { return .blocked("focus is \(c.role ?? "?"), not text") }
        if let r = i.recorded, r.isEditableText, i.sameElement == false { return .blocked("focus moved to another element") }
        if i.textBeforeCaretMatches == false, let c = i.current, c.caretIsReliable(bundleID: i.bundleID) {
            return .blocked("the text before the caret is not what we typed")
        }
        return .allowed
    }
}

/// What the app saw of the focus when it decided about a phrase fix or a
/// no-streaming dictation: kept in record.json to learn what real apps report.
/// Roles and booleans only — never any text.
public struct FocusSnapshot: Codable, Equatable, Sendable {
    public var bundleId: String?
    /// The focused element at the decision (nil: none, or Accessibility did not answer).
    public var role: String?
    public var subrole: String?
    public var editable: Bool
    public var valueSettable: Bool
    /// Its text before the caret could be read.
    public var textReadable: Bool
    /// The text before the caret ended with what we typed (nil: not read).
    public var caretMatchesTyped: Bool?
    /// The element the text was typed into, when it was read then.
    public var typedIntoRole: String?
    /// The focused element is the one typed into (nil: not known).
    public var sameElement: Bool?
    /// "allowed" / "blocked" (phrase fix), "replace" / "type after it" / "do not type" /
    /// "no indicator" (no streaming).
    public var decision: String
    public var reason: String?

    public init(bundleId: String?, current: ElementInfo?, textReadable: Bool, caretMatchesTyped: Bool?,
                typedInto: ElementInfo?, sameElement: Bool?, decision: String, reason: String?) {
        self.bundleId = bundleId
        role = current?.role
        subrole = current?.subrole
        editable = current?.isEditableText ?? false
        valueSettable = current?.valueSettable ?? false
        self.textReadable = textReadable
        self.caretMatchesTyped = caretMatchesTyped
        typedIntoRole = typedInto?.role
        self.sameElement = sameElement
        self.decision = decision
        self.reason = reason
    }

    /// One line for the probe's replay.
    public var summary: String {
        var parts = ["\(decision)\(reason.map { " (\($0))" } ?? "")", "app \(bundleId ?? "?")",
                     "role \(role ?? "none")\(subrole.map { "/\($0)" } ?? "")",
                     "editable \(editable)", "settable \(valueSettable)", "text readable \(textReadable)"]
        if let c = caretMatchesTyped { parts.append("caret after ours \(c)") }
        if let t = typedIntoRole { parts.append("typed into \(t)") }
        if let s = sameElement { parts.append("same element \(s)") }
        return parts.joined(separator: ", ")
    }
}
