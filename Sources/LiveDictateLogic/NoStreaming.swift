import Foundation

/// The chunk picker of Settings › Recognition: streaming with a future context
/// (160 / 320 / 640 ms), or no streaming — the utterance is recognized as a
/// whole when the hotkey is released (one offline pass, VAD chunking).
public enum DictationChunk: Hashable, Sendable {
    case streaming(milliseconds: Int)
    case wholeUtterance

    /// The streaming contexts (StreamConfig.allowedContexts).
    public static let streamingContexts = [160, 320, 640]
    /// The picker's options, in order.
    public static let all: [DictationChunk] = streamingContexts.map { .streaming(milliseconds: $0) } + [.wholeUtterance]

    /// The stored settings: the future context and whether dictation streams.
    public init(futureContextMs: Int, streaming: Bool) {
        self = streaming ? .streaming(milliseconds: futureContextMs) : .wholeUtterance
    }

    public var isStreaming: Bool {
        if case .streaming = self { return true }
        return false
    }

    /// What to store when this option is picked: the future context (kept as it
    /// was for "no streaming": the streaming session keeps it) and the streaming flag.
    public func stored(keepingContext current: Int) -> (futureContextMs: Int, streaming: Bool) {
        switch self {
        case .streaming(let ms): return (ms, true)
        case .wholeUtterance: return (current, false)
        }
    }
}

/// What a no-streaming dictation shows while the key is held: «🎤» typed into
/// the focused text field at the start, removed with one Delete before the text
/// is typed. «🎤» (U+1F3A4) is one code point with emoji presentation by default,
/// so one Delete removes it in every editor; «🎙️» needs a variation selector
/// (U+1F399 U+FE0F), and editors that delete by code point would leave a stray
/// selector or need two presses.
///
/// The safety rule: a Delete is pressed only when it provably removes our «🎤» —
/// never a character or a selected message of the user's. The app checks it
/// through Accessibility (the focused element, its text and caret); whatever
/// cannot be checked is left alone, a stray «🎤» being acceptable and a lost
/// character not.
public enum DictationIndicator {
    /// Off: no «🎤» is typed into the focused field; a no-streaming dictation shows
    /// only the menu-bar state. Tried: in Telegram typing «🎤» opens the
    /// emoji suggestion pop-up and the indicator is not removed, and there is no way
    /// to remove it reliably across apps. The code below (Accessibility checks, the
    /// terminal rule) stays for a better indicator; it is not offered in Settings.
    public static let inFieldEnabled = false

    public static let text = "🎤"
    /// Delete presses that remove `text`.
    public static let backspaces = 1

    /// Whether to type the indicator at the start: only into an editable text
    /// element (a text field, area, combo or search field, or an element whose
    /// value and selection can be set), with Secure Event Input off (then the
    /// event tap is blind to the user's typing), in an app where reading it back
    /// through Accessibility has not failed before.
    /// In a terminal (TerminalApps) the focus is always its text input and its
    /// Accessibility caret is unreliable, so the terminal rule applies instead: shown
    /// whenever Secure Event Input is off, removed under the old guards only.
    public static func shouldShow(editableFocus: Bool, secureInput: Bool, appUnverifiable: Bool,
                                  terminal: Bool = false) -> Bool {
        if terminal { return !secureInput }
        return editableFocus && !secureInput && !appUnverifiable
    }

    /// What was checked before the Delete.
    public struct Check: Equatable, Sendable {
        /// Secure Event Input is on (a password field, iTerm2's Secure Keyboard Entry, sudo).
        public var secureInput: Bool
        /// The app in front is the one dictated into.
        public var sameApp: Bool
        /// The focused element is the one the indicator was typed into (CFEqual).
        public var sameElement: Bool
        /// Accessibility shows «🎤» right before the caret, nothing selected.
        public var indicatorBeforeCaret: Bool
        /// The caret is where it was right after the indicator was typed (nil: not read then).
        public var caretWhereExpected: Bool?
        /// Outside key presses and clicks counted when the indicator was typed, and now
        /// (nil: not known — the event tap is not running).
        public var inputCountAtIndicator: Int?
        public var inputCountNow: Int?
        /// A terminal: the element and caret checks do not apply (the terminal rule:
        /// same app, no outside input, no secure input).
        public var terminalRule: Bool

        public init(secureInput: Bool, sameApp: Bool, sameElement: Bool, indicatorBeforeCaret: Bool,
                    caretWhereExpected: Bool?, inputCountAtIndicator: Int?, inputCountNow: Int?,
                    terminalRule: Bool = false) {
            self.terminalRule = terminalRule
            self.secureInput = secureInput
            self.sameApp = sameApp
            self.sameElement = sameElement
            self.indicatorBeforeCaret = indicatorBeforeCaret
            self.caretWhereExpected = caretWhereExpected
            self.inputCountAtIndicator = inputCountAtIndicator
            self.inputCountNow = inputCountNow
        }
    }

    public enum Outcome: Equatable, Sendable {
        /// Remove the indicator, then type the text (when there is one).
        case replace(backspaces: Int)
        /// Type the text without deleting anything (no indicator, or not provably ours
        /// right before the caret: it stays).
        case typeAfterIt
        /// Type nothing: another app is in front (the text goes to the menu and the
        /// recording, never into an app the user did not dictate into).
        case doNotType
    }

    public static func outcome(indicatorTyped: Bool, check: Check) -> Outcome {
        guard check.sameApp else { return .doNotType }
        let elementOK = check.terminalRule
            || (check.sameElement && check.indicatorBeforeCaret && check.caretWhereExpected != false)
        guard indicatorTyped, !check.secureInput, elementOK,
              let before = check.inputCountAtIndicator, let now = check.inputCountNow, before == now else {
            return .typeAfterIt
        }
        return .replace(backspaces: backspaces)
    }
}
