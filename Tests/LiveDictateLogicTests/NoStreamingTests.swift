import Foundation
import Testing
@testable import LiveDictateLogic

/// "No streaming": the chunk picker's fourth option and the indicator.
@Suite struct NoStreamingTests {
    @Test func theChunkPicker() {
        #expect(DictationChunk.all == [.streaming(milliseconds: 160), .streaming(milliseconds: 320),
                                       .streaming(milliseconds: 640), .wholeUtterance])
        #expect(DictationChunk(futureContextMs: 320, streaming: true) == .streaming(milliseconds: 320))
        #expect(DictationChunk(futureContextMs: 320, streaming: false) == .wholeUtterance)
        #expect(!DictationChunk.wholeUtterance.isStreaming && DictationChunk.streaming(milliseconds: 160).isStreaming)
        // Picking "no streaming" keeps the context (the streaming session keeps it); a context turns streaming on.
        #expect(DictationChunk.wholeUtterance.stored(keepingContext: 640) == (640, false))
        #expect(DictationChunk.streaming(milliseconds: 160).stored(keepingContext: 640) == (160, true))
    }

    @Test func theInFieldIndicatorIsOff() {
        #expect(!DictationIndicator.inFieldEnabled, "Telegram opens its emoji pop-up on «🎤»: menu-bar state only")
    }

    @Test func theIndicatorIsOneDelete() {
        #expect(DictationIndicator.text == "🎤")
        #expect(DictationIndicator.text.unicodeScalars.count == 1, "no variation selector to strand")
        #expect(DictationIndicator.text.count == DictationIndicator.backspaces)
        #expect("🎙️".unicodeScalars.count == 2, "why not the studio microphone")
    }

    @Test func shownOnlyInCheckableTextFields() {
        #expect(DictationIndicator.shouldShow(editableFocus: true, secureInput: false, appUnverifiable: false))
        #expect(!DictationIndicator.shouldShow(editableFocus: false, secureInput: false, appUnverifiable: false),
                "a message list, a calendar: nothing to type into")
        #expect(!DictationIndicator.shouldShow(editableFocus: true, secureInput: true, appUnverifiable: false),
                "secure input: the tap cannot see the user's typing")
        #expect(!DictationIndicator.shouldShow(editableFocus: true, secureInput: false, appUnverifiable: true),
                "an app where reading it back failed")
    }

    /// A Delete only when it provably removes our «🎤».
    @Test func deletedOnlyWhenProvablyOurs() {
        typealias O = DictationIndicator.Outcome
        let ok = DictationIndicator.Check(secureInput: false, sameApp: true, sameElement: true, indicatorBeforeCaret: true,
                                          caretWhereExpected: true, inputCountAtIndicator: 5, inputCountNow: 5)
        func o(_ typed: Bool = true, _ change: (inout DictationIndicator.Check) -> Void = { _ in }) -> O {
            var c = ok
            change(&c)
            return DictationIndicator.outcome(indicatorTyped: typed, check: c)
        }
        #expect(o() == .replace(backspaces: 1))
        #expect(o { $0.caretWhereExpected = nil } == .replace(backspaces: 1), "not read back yet, but seen now")
        #expect(o(false) == .typeAfterIt, "no indicator was typed")
        #expect(o { $0.secureInput = true } == .typeAfterIt)
        #expect(o { $0.sameElement = false } == .typeAfterIt, "focus moved to another element")
        #expect(o { $0.indicatorBeforeCaret = false } == .typeAfterIt, "not right before the caret (or AX tells nothing)")
        #expect(o { $0.caretWhereExpected = false } == .typeAfterIt, "the caret moved")
        #expect(o { $0.inputCountNow = 6 } == .typeAfterIt, "a key press or click in between")
        #expect(o { $0.inputCountNow = nil } == .typeAfterIt, "no event tap")
        #expect(o { $0.sameApp = false } == .doNotType, "another app in front: nothing typed, nothing deleted")
        #expect(o(false) { $0.sameApp = false } == .doNotType)
    }
}

/// A phrase fix is blocked only on positive evidence; when Accessibility cannot tell, the old guards decide.
@Suite struct PhraseFixFocusTests {
    static func info(_ role: String?, subrole: String? = nil, text: Bool = false, caret: Bool = false,
                     settable: Bool = false) -> ElementInfo {
        ElementInfo(role: role, subrole: subrole, hasStringValue: text, hasSelectedRange: caret, valueSettable: settable)
    }
    static let textArea = info("AXTextArea", text: true, caret: true, settable: true)

    static func decide(_ bundle: String?, recorded: ElementInfo?, current: ElementInfo?, same: Bool?,
                       matches: Bool?) -> PhraseFixFocus.Decision {
        PhraseFixFocus.decide(.init(bundleID: bundle, recorded: recorded, current: current, sameElement: same,
                                    textBeforeCaretMatches: matches))
    }

    @Test func realAppCases() {
        // iTerm2 + Claude Code: the AX caret is the terminal cursor, the text box-drawn: not evidence.
        #expect(Self.decide("com.googlecode.iterm2", recorded: Self.textArea, current: Self.textArea, same: true,
                            matches: false) == .allowed)
        // Mail's message list took the stream's keystrokes.
        #expect(Self.decide("com.apple.mail", recorded: Self.info("AXTable"), current: Self.info("AXTable"), same: true,
                            matches: nil) != .allowed)
        // TextEdit: the user moved to another text area.
        #expect(Self.decide("com.apple.TextEdit", recorded: Self.textArea, current: Self.textArea, same: false,
                            matches: nil) != .allowed)
        // Accessibility told nothing: the old guards decide.
        #expect(Self.decide("com.example.app", recorded: nil, current: nil, same: nil, matches: nil) == .allowed)
        // Electron: a group with text or a caret is an editor; without either, a list or a pane.
        #expect(Self.decide("com.microsoft.VSCode", recorded: Self.info("AXGroup", caret: true),
                            current: Self.info("AXGroup", caret: true), same: true, matches: nil) == .allowed)
        #expect(Self.decide("com.tdesktop.Telegram", recorded: Self.info("AXWebArea", text: true),
                            current: Self.info("AXWebArea", text: true), same: true, matches: false) == .allowed,
                "a web area's text: not a reliable caret either")
        // Electron without AXManualAccessibility reports a real editor as a bare group: no evidence.
        #expect(Self.decide("com.microsoft.VSCode", recorded: Self.info("AXGroup"), current: Self.info("AXGroup"),
                            same: true, matches: nil) == .allowed)
        #expect(Self.decide("com.example.electron", recorded: Self.info("AXWebArea"), current: Self.info("AXWebArea"),
                            same: true, matches: nil) == .allowed)
    }

    @Test func moreRules() {
        // The text check counts only in native fields, and not in terminals.
        #expect(Self.decide("com.apple.TextEdit", recorded: Self.textArea, current: Self.textArea, same: true,
                            matches: false) != .allowed)
        #expect(Self.decide("com.apple.Safari", recorded: Self.info("AXTextField", text: true, caret: true),
                            current: Self.info("AXTextField", text: true, caret: true), same: true, matches: false) != .allowed)
        #expect(Self.decide("com.apple.Terminal", recorded: Self.textArea, current: Self.textArea, same: true,
                            matches: false) == .allowed)
        #expect(Self.decide("com.apple.TextEdit", recorded: Self.textArea, current: Self.textArea, same: true,
                            matches: true) == .allowed)
        // Only the current element read (a timeout then): no evidence of a move.
        #expect(Self.decide(nil, recorded: nil, current: Self.textArea, same: nil, matches: nil) == .allowed)
        // A move away from something that was not text is not evidence (the old guards decide).
        #expect(Self.decide(nil, recorded: Self.info("AXUnknown"), current: Self.textArea, same: false, matches: nil)
                == .allowed)
        // Focus now on a button, a menu, a row, an image.
        for role in ["AXButton", "AXMenuItem", "AXMenuBar", "AXRow", "AXCell", "AXOutline", "AXImage", "AXBrowser", "AXList"] {
            #expect(Self.decide(nil, recorded: nil, current: Self.info(role), same: nil, matches: nil) != .allowed, "\(role)")
        }
    }

    @Test func elementInfo() {
        #expect(Self.textArea.isEditableText)
        #expect(!Self.info("AXTextField", subrole: "AXSecureTextField").isEditableText)
        #expect(Self.info("AXGroup", caret: true, settable: true).isEditableText)
        #expect(!Self.info("AXGroup", text: true).isEditableText)
        #expect(!Self.info("AXGroup").isListLike && !Self.info("AXWebArea").isListLike, "groups are not evidence")
        #expect(Self.info("AXTable").isListLike && Self.info("AXMenuItem").isListLike)
        #expect(!Self.info(nil).isListLike, "unknown role: no evidence")
        #expect(Self.textArea.caretIsReliable(bundleID: "com.apple.TextEdit"))
        #expect(!Self.textArea.caretIsReliable(bundleID: "net.kovidgoyal.kitty"))
        #expect(Self.info("AXTextField").caretIsReliable(bundleID: "com.googlecode.iterm2"), "a native field, even in a terminal app")
        #expect(TerminalApps.contains("com.googlecode.iterm2") && TerminalApps.contains("com.mitchellh.ghostty"))
        #expect(!TerminalApps.contains("com.apple.TextEdit") && !TerminalApps.contains(nil))
        #expect(TerminalApps.bundleIDs.count == 8)
    }

    /// Terminals (iTerm2 + Claude Code): the indicator under the terminal rule.
    @Test func terminalsUseTheTerminalRule() {
        #expect(DictationIndicator.shouldShow(editableFocus: false, secureInput: false, appUnverifiable: true, terminal: true),
                "no editable or read-back checks in a terminal")
        #expect(!DictationIndicator.shouldShow(editableFocus: true, secureInput: true, appUnverifiable: false, terminal: true),
                "secure input (sudo, Secure Keyboard Entry): no indicator")
        func o(_ change: (inout DictationIndicator.Check) -> Void) -> DictationIndicator.Outcome {
            var c = DictationIndicator.Check(secureInput: false, sameApp: true, sameElement: false,
                                             indicatorBeforeCaret: false, caretWhereExpected: nil,
                                             inputCountAtIndicator: 3, inputCountNow: 3, terminalRule: true)
            change(&c)
            return DictationIndicator.outcome(indicatorTyped: true, check: c)
        }
        #expect(o { _ in } == .replace(backspaces: 1), "same app, no input, no secure input: one Delete")
        #expect(o { $0.inputCountNow = 4 } == .typeAfterIt, "a key or click in between")
        #expect(o { $0.inputCountNow = nil } == .typeAfterIt, "no event tap")
        #expect(o { $0.secureInput = true } == .typeAfterIt, "secure input at the finish")
        #expect(o { $0.sameApp = false } == .doNotType)
        // Outside terminals the element and caret checks still apply.
        #expect(o { $0.terminalRule = false } == .typeAfterIt)
    }

    @Test func theSkipReasonIsRecorded() {
        #expect(PhraseLedger.Skip.focusNotTyped.description == "focus is not the text we typed into")
    }

    /// The diagnostics keep roles and booleans only.
    @Test func snapshotsHoldNoText() throws {
        let s = FocusSnapshot(bundleId: "com.googlecode.iterm2", current: Self.textArea, textReadable: true,
                              caretMatchesTyped: false, typedInto: Self.textArea, sameElement: true,
                              decision: "allowed", reason: nil)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = .sortedKeys
        let json = String(decoding: try encoder.encode(s), as: UTF8.self)
        #expect(json == #"{"bundle_id":"com.googlecode.iterm2","caret_matches_typed":false,"decision":"allowed","editable":true,"role":"AXTextArea","same_element":true,"text_readable":true,"typed_into_role":"AXTextArea","value_settable":true}"#)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        #expect(try decoder.decode(FocusSnapshot.self, from: Data(json.utf8)) == s)
        #expect(s.summary.contains("allowed") && s.summary.contains("AXTextArea"))
    }
}
