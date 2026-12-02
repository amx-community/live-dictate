import Foundation

/// Decides WHAT to type from the stream for one dictation (hotkey on → hotkey
/// off). Pure logic, no event posting, so it is unit-tested.
///
/// Why typing deltas directly is safe for GigaAM-v4 streaming (decision, see README):
///   - the decoder is greedy RNN-T; tokens are final once emitted
///     (session.cpp publish_stream: "Tokens are final once emitted"),
///   - the published transcript is `committed segments + " " + decode(current
///     tokens)`; an endpoint moves the current segment into `committed` with the
///     same " " separator, so the running transcript only ever grows,
///   - PartialTextPublisher turns it into append-only deltas and holds back a
///     partial UTF-8 character.
/// So the stream itself never needs a backspace: every delta is typed as it
/// arrives. The one place text arrives without a delta is
/// audiocpp_stream_finish (finalize() discards the last pending event): we type
/// `final` minus the stream text consumed so far. If `final` does not start with
/// it (should not happen), we type nothing more and report the divergence
/// instead of guessing with backspaces in someone else's app.
///
/// This type follows the STREAM only. What is on screen can differ once a phrase
/// has been corrected offline; that is `PhraseLedger`'s job. The finish check
/// compares the stream's final transcript with the stream text, which phrase
/// corrections never change, so it stays valid after any number of corrections.
public struct TypingPlan {
    /// Stream text consumed so far (without the leading separator). Not the
    /// screen: see `PhraseLedger.screenText` for that.
    public private(set) var streamText = ""
    public private(set) var divergence: String?
    private let leadingSeparator: String
    private var separatorUsed = false

    /// `leadingSeparator` is typed once before the first non-empty text (e.g. a
    /// space when the previous dictation into the same app ended without one).
    public init(leadingSeparator: String = "") {
        self.leadingSeparator = leadingSeparator
    }

    /// Text to type for a streamed delta.
    public mutating func accept(delta: String) -> String {
        guard !delta.isEmpty else { return "" }
        var out = delta
        if streamText.isEmpty {
            // A stream never starts with a space today, but trim defensively so
            // the separator logic owns inter-dictation spacing.
            let trimmed = String(delta.drop(while: { $0 == " " }))
            if trimmed.isEmpty { return "" }
            out = trimmed
        }
        let prefix = separatorPrefix()
        streamText += out
        return prefix + out
    }

    /// Text to type when the stream finishes with full transcript `final`.
    public mutating func accept(final: String) -> String {
        if let tail = tail(final: final) {
            guard !tail.isEmpty else { return "" }
            let prefix = separatorPrefix()
            streamText += tail
            return prefix + tail
        }
        let finalText = String(final.drop(while: { $0 == " " }))
        divergence = "streamed \(streamText.debugDescription) but final is \(finalText.debugDescription)"
        return ""
    }

    /// What `accept(final:)` would add (without the leading separator); nil when
    /// the final transcript does not continue the streamed text.
    public func tail(final: String) -> String? {
        let finalText = String(final.drop(while: { $0 == " " }))
        // Byte-wise, not Character-wise: a delta may end between a base letter
        // and its combining mark, which String.hasPrefix would call a mismatch.
        guard finalText.utf8.starts(with: streamText.utf8) else { return nil }
        return String(decoding: finalText.utf8.dropFirst(streamText.utf8.count), as: UTF8.self)
    }

    private mutating func separatorPrefix() -> String {
        guard !separatorUsed else { return "" }
        separatorUsed = true
        return leadingSeparator
    }

    /// The separator the NEXT dictation should start with, given what the
    /// previous one left on screen: a space unless it is empty or ends in whitespace.
    public static func separator(after previous: String) -> String {
        guard let last = previous.last else { return "" }
        return last.isWhitespace ? "" : " "
    }
}

/// UTF-16 chunks for CGEventKeyboardSetUnicodeString, which is only reliable for
/// short strings (16 UTF-16 units per event works reliably). Never splits a surrogate pair.
public func utf16Chunks(_ s: String, size: Int = 16) -> [[UInt16]] {
    let units = Array(s.utf16)
    var out: [[UInt16]] = []
    var i = 0
    while i < units.count {
        var end = min(i + size, units.count)
        if end < units.count, end - i > 1, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
        out.append(Array(units[i..<end]))
        i = end
    }
    return out
}
