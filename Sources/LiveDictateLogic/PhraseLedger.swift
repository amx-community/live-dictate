import Foundation

/// What one dictation has put on screen, phrase by phrase, and how to correct a
/// phrase once its offline (full-context) transcript is known.
///
/// A phrase is the text the stream typed between two endpoints (a pause of
/// `endpoint_silence_ms` seen by Silero VAD), or between the last endpoint and
/// the end of the dictation. The screen is modelled as
///
///     phrase 0 (lead + screen) + phrase 1 (lead + screen) + … + open phrase
///
/// where `lead` is the whitespace typed before a phrase (the " " the stream puts
/// between segments, or the space between two dictations) and `screen` is the
/// phrase's text as it is on screen now: the stream's version, or the offline
/// version once corrected. The stream's own text is kept separately (`stream`),
/// so the screen and the stream may differ without either being lost.
///
/// Correcting phrase N means: erase the part of N that differs from the offline
/// text AND everything typed after N (phrase N+1 may already be under way while
/// N is being re-checked), then type the corrected tail of N followed by the
/// erased later text, verbatim. Edits happen only at the end of the text, so they
/// work through key events in any app.
///
/// Counting assumption (documented, not verifiable here): one Delete key press
/// removes one Character — one extended grapheme cluster, the unit Swift's
/// `String.count` uses — as in NSTextView/TextEdit and most Cocoa text fields.
/// An app that deletes per Unicode scalar or per UTF-16 unit (some terminals
/// with combining marks or ZWJ emoji) would be left with debris; Cyrillic,
/// "ё" and ordinary punctuation are one scalar per Character and unaffected.
///
/// Pure value type: no event posting, no clocks, so every decision is tested.
/// The caller (main thread) owns it and applies an `Edit` only together with the
/// key events that perform it.
public struct PhraseLedger: Sendable {
    public struct Phrase: Equatable, Sendable {
        /// Whitespace typed before the phrase text. Never touched by corrections.
        public var lead = ""
        /// The stream's text for the phrase.
        public var stream = ""
        /// What is on screen for the phrase now (`stream` until corrected).
        public var screen = ""
        /// First audio sample of the phrase (the previous endpoint, or 0).
        public var startSample: Int64
        /// Endpoint sample; nil while the phrase is still open.
        public var endSample: Int64?
        /// External-input counter when the phrase's first text was typed; nil if
        /// it was unknown then (no event tap).
        public var inputMark: Int?
        public var corrected = false

        public init(startSample: Int64) { self.startSample = startSample }
        public var isClosed: Bool { endSample != nil }
    }

    /// Why a correction was not made. Carries lengths only, never text, so it
    /// can go to the system log.
    public enum Skip: Equatable, Sendable, CustomStringConvertible {
        case unknownPhrase
        case phraseOpen
        case alreadyCorrected
        /// The offline run returned no text: never erase on an empty result.
        case emptyOffline
        /// Offline text equals what is on screen: nothing to do.
        case unchanged
        /// The frontmost app is not the one the dictation typed into.
        case otherApp
        /// No event tap, so outside input cannot be ruled out.
        case inputUnknown
        /// Keys were pressed or the mouse clicked since the phrase began typing.
        case externalInput(Int)
        /// The edit would need more backspaces than allowed.
        case tooLong(backspaces: Int, limit: Int)
        /// The focused element is not the text the phrase was typed into (another
        /// element, not editable text, or text that no longer ends with ours).
        case focusNotTyped

        public var description: String {
            switch self {
            case .unknownPhrase: return "unknown phrase"
            case .phraseOpen: return "phrase still open"
            case .alreadyCorrected: return "already corrected"
            case .emptyOffline: return "offline result empty"
            case .unchanged: return "offline result equals the screen"
            case .otherApp: return "frontmost app changed"
            case .inputUnknown: return "event tap not running"
            case .externalInput(let n): return "\(n) outside key/mouse event(s) since the phrase began"
            case .tooLong(let b, let limit): return "needs \(b) backspaces, limit \(limit)"
            case .focusNotTyped: return "focus is not the text we typed into"
            }
        }
    }

    /// One correction: press Delete `backspaces` times, then type `text`.
    public struct Edit: Equatable, Sendable {
        public var phrase: Int
        /// Characters (grapheme clusters) to erase from the end of the screen text.
        public var backspaces: Int
        /// Corrected tail of the phrase + the later text, retyped.
        public var text: String
        /// The phrase's screen text after the edit.
        public var corrected: String
        /// Of `backspaces`, how many fall inside the phrase itself (the rest is later text).
        public var phraseBackspaces: Int
    }

    public enum Decision: Equatable, Sendable {
        case edit(Edit)
        case skip(Skip)
    }

    /// Conditions checked at the moment of correcting.
    public struct Guards: Equatable, Sendable {
        /// The frontmost app is still the one the dictation started in.
        public var sameApp: Bool
        /// The external-input counter now (nil: unknown, no event tap).
        public var inputCount: Int?
        /// Upper bound on Delete presses for one correction.
        public var maxBackspaces: Int

        public static let defaultMaxBackspaces = 80

        public init(sameApp: Bool, inputCount: Int?, maxBackspaces: Int = Guards.defaultMaxBackspaces) {
            self.sameApp = sameApp
            self.inputCount = inputCount
            self.maxBackspaces = maxBackspaces
        }
    }

    public private(set) var phrases: [Phrase] = [Phrase(startSample: 0)]

    public init() {}

    /// The dictation's text as it is on screen.
    public var screenText: String { phrases.map { $0.lead + $0.screen }.joined() }
    /// The dictation's text as the stream produced it (with the same leads).
    public var streamText: String { phrases.map { $0.lead + $0.stream }.joined() }
    /// Index of the open phrase (always the last one).
    public var openPhrase: Int { phrases.count - 1 }

    /// Records text that was just typed, in order, for the open phrase.
    /// Whitespace before the phrase's first text becomes its `lead`.
    /// `inputCount` is the external-input counter at this moment.
    public mutating func typed(_ text: String, inputCount: Int?) {
        guard !text.isEmpty else { return }
        let i = openPhrase
        var rest = Substring(text)
        if phrases[i].stream.isEmpty {
            let ws = rest.prefix(while: { $0.isWhitespace })
            phrases[i].lead += ws
            rest = rest.dropFirst(ws.count)
            guard !rest.isEmpty else { return }
            phrases[i].inputMark = inputCount
        }
        phrases[i].stream += rest
        phrases[i].screen += rest
    }

    /// The stream closed the open phrase at `endSample`. Returns the closed
    /// phrase's index, or nil when it has no text (then nothing is closed and
    /// the open phrase simply starts at `endSample`).
    @discardableResult
    public mutating func closePhrase(endSample: Int64) -> Int? {
        let i = openPhrase
        guard !phrases[i].stream.isEmpty else {
            phrases[i].startSample = endSample
            return nil
        }
        phrases[i].endSample = endSample
        phrases.append(Phrase(startSample: endSample))
        return i
    }

    /// What to do with the offline transcript `offline` of closed phrase `index`.
    public func plan(phrase index: Int, offline: String, guards: Guards) -> Decision {
        guard phrases.indices.contains(index) else { return .skip(.unknownPhrase) }
        let p = phrases[index]
        guard p.isClosed else { return .skip(.phraseOpen) }
        guard !p.corrected else { return .skip(.alreadyCorrected) }
        let fixed = offline.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fixed.isEmpty else { return .skip(.emptyOffline) }
        // Character (grapheme) comparison, canonical equivalence included: a
        // precomposed "ё" offline equals a decomposed one on screen.
        guard p.screen != fixed else { return .skip(.unchanged) }

        guard guards.sameApp else { return .skip(.otherApp) }
        guard let now = guards.inputCount, let mark = p.inputMark else { return .skip(.inputUnknown) }
        guard now == mark else { return .skip(.externalInput(now - mark)) }

        let common = Self.commonPrefixCount(p.screen, fixed)
        let later = phrases[(index + 1)...].map { $0.lead + $0.screen }.joined()
        let phraseBackspaces = p.screen.count - common
        let backspaces = phraseBackspaces + later.count
        guard backspaces <= guards.maxBackspaces else {
            return .skip(.tooLong(backspaces: backspaces, limit: guards.maxBackspaces))
        }
        // Keep the screen's own Characters for the common part (it is what is
        // really there), the offline ones after it.
        let corrected = String(p.screen.prefix(common)) + String(fixed.dropFirst(common))
        return .edit(Edit(phrase: index, backspaces: backspaces, text: String(fixed.dropFirst(common)) + later,
                          corrected: corrected, phraseBackspaces: phraseBackspaces))
    }

    /// Records an edit that has just been performed on screen.
    public mutating func apply(_ edit: Edit) {
        guard phrases.indices.contains(edit.phrase) else { return }
        phrases[edit.phrase].screen = edit.corrected
        phrases[edit.phrase].corrected = true
    }

    /// Number of leading Characters `a` and `b` share.
    static func commonPrefixCount(_ a: String, _ b: String) -> Int {
        var n = 0
        for (x, y) in zip(a, b) {
            guard x == y else { break }
            n += 1
        }
        return n
    }
}

/// The current dictation's 16 kHz audio from the last phrase boundary on, so a
/// closed phrase's samples can be handed to the offline re-check. Positions are
/// absolute sample indices since the dictation started — the same numbers the
/// stream reports for endpoints, because the app pushes 16 kHz mono itself.
///
/// Memory is bounded: at most `maxSamples` of a phrase are useful (a longer
/// phrase is not re-checked), so older audio is dropped once the buffer holds
/// 1.5 × that much, and `takePhrase` then returns nil for the truncated phrase.
public struct PhraseAudioBuffer: Sendable {
    public let maxSamples: Int
    /// First sample of the phrase now being recorded.
    public private(set) var phraseStart: Int64 = 0
    /// Samples appended since the dictation started.
    public private(set) var position: Int64 = 0
    private var bufferStart: Int64 = 0
    private var samples: [Float] = []

    public init(maxSamples: Int) {
        precondition(maxSamples > 0)
        self.maxSamples = maxSamples
    }

    public mutating func append(_ more: [Float]) {
        samples += more
        position += Int64(more.count)
        if samples.count > maxSamples + maxSamples / 2 {
            let drop = samples.count - maxSamples
            samples.removeFirst(drop)
            bufferStart += Int64(drop)
        }
    }

    /// The audio of the phrase that ends at `end`, i.e. [phraseStart, end); the
    /// next phrase starts at `end`. Nil when the phrase is empty, longer than
    /// `maxSamples`, or its start was already dropped.
    public mutating func takePhrase(endingAt end: Int64) -> [Float]? {
        let end = min(max(end, phraseStart), position)
        defer {
            phraseStart = end
            if end > bufferStart {
                samples.removeFirst(Int(end - bufferStart))
                bufferStart = end
            }
        }
        guard end > phraseStart, bufferStart <= phraseStart, end - phraseStart <= Int64(maxSamples) else { return nil }
        let from = Int(phraseStart - bufferStart)
        return Array(samples[from..<from + Int(end - phraseStart)])
    }
}

/// A plain model of a text field that receives only typed text and Delete
/// presses at its end, one Character per Delete (the `PhraseLedger` assumption).
/// Used by tests and the probe to check that the planned key events really
/// turn the screen into `PhraseLedger.screenText`.
public struct SimulatedScreen: Equatable, Sendable {
    public private(set) var text = ""
    public init(_ text: String = "") { self.text = text }
    public mutating func type(_ s: String) { text += s }
    public mutating func backspace(_ count: Int) { text.removeLast(min(max(count, 0), text.count)) }
    public mutating func perform(_ edit: PhraseLedger.Edit) {
        backspace(edit.backspaces)
        type(edit.text)
    }
}
