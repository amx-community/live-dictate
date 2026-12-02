// The text audiocpp_stream_finish decodes after the last VAD endpoint.
//
// After a Silero endpoint closes a phrase, GigaAM restarts its decoder. When
// the key is released, stream_finish decodes the rest — usually a few hundred
// milliseconds of near-silence — from that fresh state and often "hears" a
// word in it: «Right.», «Шахман.», «0.», confidence 0.14–0.21, the word ending
// exactly at the release. Hotwords make it more frequent; a short tap on noise
// does the same with no endpoint at all. A finish tail the VAD heard no speech
// in is therefore dropped (not typed, no phrase fix), unless it ends the last
// streamed word or the VAD heard nothing at all. Upstream: docs/upstream-bugs.md.

/// Which parts of a dictation the VAD heard speech in, and what to do with the
/// text stream_finish adds.
///
/// Two cases keep a tail whatever the VAD says:
/// - It **continues the last streamed word** (the stream typed «Провер», the
///   finish adds «ка.»). After an endpoint GigaAM joins the new segment with a
///   space, so a tail decoded from a fresh state always starts with one; a tail
///   without it is the end of a word the speaker was saying at the release.
/// - The VAD is **deaf**: it reported no speech start in the whole dictation, yet
///   the stream typed text (quiet speech, a distant microphone: Silero never
///   fires). Its silence is then no evidence; the tail is judged as without a
///   VAD (by confidence), and the phrase fix runs.
///
/// And one case is judged by a stricter confidence: the VAD reported **nothing at
/// all** and nothing was streamed — a quiet one-word dictation that fits entirely
/// in the finish («Проверка.», «Так.»). The tail is kept when its highest word
/// confidence is at least `silentDictationConfidence`.
public enum FinishTail {
    /// Without a (working) VAD a finish tail is dropped only when every one of
    /// its words is below this confidence (the hallucinated words were
    /// 0.06–0.25; the last words of other real dictations 0.49 and up).
    public static let lowConfidence: Float = 0.3

    /// With the VAD on but silent (no event at all) and nothing streamed, the
    /// tail is kept when its highest word confidence reaches this. Measured on
    /// real dictations at −12…−20 dB: real one-word dictations 0.69–0.99
    /// («Проверка.», «Короче.», «Плохо.», «Я.», «Так.»); hallucinations with no
    /// VAD event at most 0.52 (noise taps 0.16–0.28, audio.cpp's sample 0.22–0.39,
    /// «Right.» 0.52). Recovers 18 of 19 such lost dictations.
    public static let silentDictationConfidence: Float = 0.6

    /// Follows a stream's VAD events in the order they come.
    public struct SpeechTracker: Equatable, Sendable {
        public enum Event: Sendable { case speechStart, endpoint }

        public let vadEnabled: Bool
        /// A speech start since the last endpoint (or the stream's start).
        public private(set) var speechSinceEndpoint = false
        /// A speech start anywhere in the dictation.
        public private(set) var heardSpeech = false
        /// Any VAD event (a speech start or an endpoint) in the dictation.
        public private(set) var heardAnything = false
        private var closedHadStart = false

        public init(vadEnabled: Bool) {
            self.vadEnabled = vadEnabled
        }

        public mutating func record(_ event: Event) {
            heardAnything = true
            switch event {
            case .speechStart:
                speechSinceEndpoint = true
                heardSpeech = true
            case .endpoint:
                closedHadStart = speechSinceEndpoint
                speechSinceEndpoint = false
            }
        }

        /// Whether a phrase with text (the only kind that is closed) is re-checked:
        /// it had a speech start, or there is no VAD, or the VAD has not fired once
        /// in the dictation (deaf: its silence tells nothing).
        public var closedPhraseHadSpeech: Bool { !vadEnabled || closedHadStart || !heardSpeech }
        /// The same for the phrase being dictated.
        public var openPhraseHasSpeech: Bool { !vadEnabled || speechSinceEndpoint || !heardSpeech }
    }

    public enum Decision: Equatable, Sendable {
        case keep
        case drop(reason: String)
    }

    public static let noSpeechReason = "no VAD speech since the last endpoint"
    public static let lowConfidenceReason = "every word below 0.3 confidence (no VAD)"
    public static let deafLowConfidenceReason = "every word below 0.3 confidence (the VAD heard no speech at all)"
    public static let silentReason = "no VAD event and nothing streamed, highest word confidence below 0.6"
    /// A phrase fix's reason when the phrase had no VAD speech: its offline run
    /// hallucinates the same way («Right.»), so it is not re-checked.
    public static let noSpeechInPhrase = "no VAD speech in the phrase"
    /// A phrase fix's reason when the phrase's finish tail was dropped: the
    /// offline run would type the dropped word again.
    public static let tailDroppedInPhrase = "its finish tail was dropped"

    /// What to do with `tail`, the text stream_finish adds to `streamed` (the text
    /// the stream typed before it, `TypingPlan.streamText`). `confidences`: those
    /// of the tail's words (`confidences(ofTail:final:)`).
    public static func decide(tail: String, streamed: String, tracker: SpeechTracker,
                              confidences: [Float]) -> Decision {
        guard tail.contains(where: { !$0.isWhitespace }) else { return .keep }
        if continuesWord(tail: tail, streamed: streamed) { return .keep }
        let deaf = tracker.vadEnabled && !tracker.heardSpeech && streamed.contains(where: { !$0.isWhitespace })
        if tracker.vadEnabled && !deaf {
            if tracker.speechSinceEndpoint { return .keep }
            // A silent VAD and nothing streamed: the whole dictation is in the tail.
            if !tracker.heardAnything {
                guard let best = confidences.max(), best >= silentDictationConfidence else {
                    return .drop(reason: silentReason)
                }
                return .keep
            }
            return .drop(reason: noSpeechReason)
        }
        // By confidence. Punctuation alone («.») has no confidence of its own: kept.
        guard tail.contains(where: { $0.isLetter || $0.isNumber }) else { return .keep }
        if !confidences.isEmpty, confidences.allSatisfy({ $0 < lowConfidence }) {
            return .drop(reason: deaf ? deafLowConfidenceReason : lowConfidenceReason)
        }
        return .keep
    }

    /// The tail goes on with the last streamed word: something was streamed, it
    /// does not end in whitespace, and the tail does not start with it.
    public static func continuesWord(tail: String, streamed: String) -> Bool {
        guard let last = streamed.last, !last.isWhitespace, let first = tail.first else { return false }
        return !first.isWhitespace
    }

    /// Why the phrase an endpoint closed is not re-checked (nil: it is).
    public static func phraseFixSkip(closedBy tracker: SpeechTracker) -> String? {
        tracker.closedPhraseHadSpeech ? nil : noSpeechInPhrase
    }

    /// Why the last phrase, closed at the release, is not re-checked (nil: it is).
    public static func phraseFixSkip(lastPhrase tracker: SpeechTracker, tailDropped: Bool) -> String? {
        if tailDropped { return tailDroppedInPhrase }
        return tracker.openPhraseHasSpeech ? nil : noSpeechInPhrase
    }

    /// The confidences of the final words `tail` holds: as many of the last
    /// words as the tail has whitespace-separated pieces (a tail that finishes
    /// the last streamed word, "onger" of "longer", counts that word).
    /// `final`: every final word's confidence, in order.
    public static func confidences(ofTail tail: String, final: [Float]) -> [Float] {
        let pieces = tail.split(whereSeparator: { $0.isWhitespace }).count
        return Array(final.suffix(pieces))
    }
}

/// A finish tail that was not typed, as record.json keeps it (`dropped_tail`).
public struct DroppedTail: Codable, Equatable, Sendable {
    public var text: String
    /// The highest confidence of its words (nil: the stream had no word timestamps).
    public var confidence: Float?
    public var reason: String

    public init(text: String, confidence: Float?, reason: String) {
        self.text = text
        self.confidence = confidence
        self.reason = reason
    }
}
