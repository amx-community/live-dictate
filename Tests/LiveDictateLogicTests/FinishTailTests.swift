import Testing
@testable import LiveDictateLogic

/// The finish tail: text stream_finish decodes after the last VAD endpoint.
struct FinishTailTests {
    typealias Tracker = FinishTail.SpeechTracker

    static func tracker(_ events: [Tracker.Event], vad: Bool = true) -> Tracker {
        var t = Tracker(vadEnabled: vad)
        for e in events { t.record(e) }
        return t
    }

    static func decide(_ tail: String, streamed: String = "Да.", _ t: Tracker, _ c: [Float] = []) -> FinishTail.Decision {
        FinishTail.decide(tail: tail, streamed: streamed, tracker: t, confidences: c)
    }
    static let dropNoSpeech = FinishTail.Decision.drop(reason: FinishTail.noSpeechReason)
    static let dropSilent = FinishTail.Decision.drop(reason: FinishTail.silentReason)

    /// A quiet one-word dictation: the VAD reported nothing at all, nothing was
    /// streamed, the whole dictation is the finish tail. Kept from 0.6 confidence
    /// (the highest word's, as `dropped_tail` reports it).
    @Test func aSilentVADDictationIsJudgedByConfidence() {
        let silent = Self.tracker([])
        // Real quiet dictations (−12…−20 dB).
        #expect(Self.decide("Проверка.", streamed: "", silent, [0.85]) == .keep)
        #expect(Self.decide("Так.", streamed: "", silent, [0.69]) == .keep)
        #expect(Self.decide("Я.", streamed: "", silent, [0.80]) == .keep)
        #expect(Self.decide("x", streamed: "", silent, [0.6]) == .keep, "the threshold itself keeps")
        #expect(Self.decide("Проверка диктовки.", streamed: "", silent, [0.4, 0.9]) == .keep, "the highest word")
        // Hallucinations with no VAD event top out at 0.52 («Right.» at −18 dB).
        #expect(Self.decide("Right.", streamed: "", silent, [0.52]) == Self.dropSilent)
        #expect(Self.decide("Okay.", streamed: "", silent, [0.39]) == Self.dropSilent)
        #expect(Self.decide("Так.", streamed: "", silent, []) == Self.dropSilent, "no word timestamps: no evidence")
        // Any VAD event and the rule is the VAD's: an endpoint with no speech after it drops.
        #expect(Self.decide(" Так.", streamed: "", Self.tracker([.speechStart, .endpoint]), [0.9]) == Self.dropNoSpeech)
        #expect(Self.decide("Так.", streamed: "", Self.tracker([.speechStart]), [0.1]) == .keep)
        // Without a VAD the 0.3 rule applies, not this one.
        #expect(Self.decide("Так.", streamed: "", Self.tracker([], vad: false), [0.5]) == .keep)
    }

    @Test func speechSinceTheLastEndpointIsTracked() {
        #expect(!Self.tracker([]).speechSinceEndpoint && !Self.tracker([]).heardSpeech)
        #expect(Self.tracker([.speechStart]).speechSinceEndpoint)
        #expect(!Self.tracker([.speechStart, .endpoint]).speechSinceEndpoint, "the «Right.» case")
        #expect(Self.tracker([.speechStart, .endpoint]).heardSpeech)
        #expect(Self.tracker([.speechStart, .endpoint, .speechStart]).speechSinceEndpoint)
    }

    @Test func phraseFixesSkipOnlyPhrasesWithoutSpeechFromAVADThatHears() {
        #expect(Self.tracker([.speechStart, .endpoint]).closedPhraseHadSpeech)
        #expect(!Self.tracker([.speechStart, .endpoint, .endpoint]).closedPhraseHadSpeech,
                "a second endpoint with no speech start between")
        #expect(!Self.tracker([.speechStart, .endpoint]).openPhraseHasSpeech)
        // A deaf VAD (no speech start in the whole dictation): its silence tells nothing.
        #expect(Self.tracker([.endpoint]).closedPhraseHadSpeech)
        #expect(Self.tracker([]).openPhraseHasSpeech)
        #expect(FinishTail.phraseFixSkip(closedBy: Self.tracker([.speechStart, .endpoint, .endpoint]))
                == FinishTail.noSpeechInPhrase)
        #expect(FinishTail.phraseFixSkip(closedBy: Self.tracker([.endpoint])) == nil)
        #expect(FinishTail.phraseFixSkip(lastPhrase: Self.tracker([]), tailDropped: false) == nil, "deaf: re-checked")
        #expect(FinishTail.phraseFixSkip(lastPhrase: Self.tracker([.speechStart]), tailDropped: false) == nil)
        #expect(FinishTail.phraseFixSkip(lastPhrase: Self.tracker([.speechStart, .endpoint]), tailDropped: false)
                == FinishTail.noSpeechInPhrase)
        // A dropped tail is never typed again by the fix, whatever the VAD said.
        #expect(FinishTail.phraseFixSkip(lastPhrase: Self.tracker([], vad: false), tailDropped: true)
                == FinishTail.tailDroppedInPhrase)
        #expect(FinishTail.phraseFixSkip(lastPhrase: Self.tracker([.speechStart]), tailDropped: true)
                == FinishTail.tailDroppedInPhrase)
    }

    @Test func withoutAVADEveryPhraseCountsAsSpeech() {
        #expect(Self.tracker([], vad: false).openPhraseHasSpeech)
        #expect(Self.tracker([.speechStart, .endpoint, .endpoint], vad: false).closedPhraseHadSpeech)
    }

    @Test func aTailWithNoVADSpeechIsDropped() {
        let afterEndpoint = Self.tracker([.speechStart, .endpoint])
        #expect(Self.decide(" Шахман.", afterEndpoint, [0.14]) == Self.dropNoSpeech)
        // Confidence does not matter with a VAD: «Okay.» at 0.49 was a hallucination too.
        #expect(Self.decide(" Okay.", afterEndpoint, [0.49]) == Self.dropNoSpeech)
        #expect(Self.decide(" ...", streamed: "you.", afterEndpoint, [0.06]) == Self.dropNoSpeech,
                "a new token after an endpoint, punctuation or not")
        // A tap on noise: nothing streamed, no VAD event at all, low confidence.
        #expect(Self.decide("Right.", streamed: "", Self.tracker([]), [0.2]) == Self.dropSilent)
        #expect(Self.decide("0.", streamed: "", Self.tracker([]), [0.21]) == Self.dropSilent)
    }

    @Test func aTailWithVADSpeechIsKept() {
        let speaking = Self.tracker([.speechStart, .endpoint, .speechStart])
        #expect(Self.decide(" here.", speaking, [0.1]) == .keep)
        #expect(Self.decide(" than you.", Self.tracker([.speechStart]), [0.9, 0.8]) == .keep)
    }

    /// Rule 1: the end of the word the speaker was saying at the release.
    @Test func aTailContinuingTheLastStreamedWordIsKept() {
        let afterEndpoint = Self.tracker([.speechStart, .endpoint])
        #expect(Self.decide("ка.", streamed: "Провер", afterEndpoint, [0.1]) == .keep)
        #expect(Self.decide("к.", streamed: "Микрофончи", Self.tracker([]), [0.1]) == .keep)
        #expect(Self.decide(".", streamed: "Проверка диктовки", afterEndpoint) == .keep)
        #expect(Self.decide("ка.", streamed: "Провер", Self.tracker([], vad: false), [0.1]) == .keep)
        #expect(FinishTail.continuesWord(tail: "ка.", streamed: "Провер"))
        #expect(!FinishTail.continuesWord(tail: " Right.", streamed: "Да."), "after an endpoint: a space")
        #expect(!FinishTail.continuesWord(tail: "Right.", streamed: "Да. "))
        #expect(!FinishTail.continuesWord(tail: "Right.", streamed: ""), "a tap on noise")
    }

    /// Rule 2: a VAD that never fired while the stream typed text is deaf.
    @Test func aDeafVADFallsBackToConfidence() {
        let deaf = Self.tracker([])
        #expect(Self.decide(" диктовки.", streamed: "Проверка", deaf, [0.8]) == .keep)
        #expect(Self.decide(" диктовки.", streamed: "Проверка", deaf, []) == .keep, "no timestamps: no evidence")
        #expect(Self.decide(" Right.", streamed: "Проверка.", deaf, [0.2])
                == .drop(reason: FinishTail.deafLowConfidenceReason))
        #expect(Self.decide(" Right.", streamed: " ", deaf, [0.2]) == Self.dropSilent,
                "only whitespace streamed: not deaf, a tap")
        #expect(Self.decide(" Right.", streamed: "Да.", Self.tracker([.endpoint]), [0.9]) == .keep,
                "an endpoint without a speech start is still deaf")
    }

    @Test func anEmptyOrBlankTailIsKept() {
        let t = Self.tracker([.speechStart, .endpoint])
        #expect(Self.decide("", t) == .keep)
        #expect(Self.decide(" ", t) == .keep)
    }

    @Test func withoutAVADOnlyAnAllLowConfidenceTailIsDropped() {
        let noVAD = Self.tracker([], vad: false)
        let low = FinishTail.Decision.drop(reason: FinishTail.lowConfidenceReason)
        #expect(Self.decide(" Right.", noVAD, [0.2]) == low)
        #expect(Self.decide(" a b", noVAD, [0.29, 0.1]) == low)
        #expect(Self.decide(" a b", noVAD, [0.29, 0.3]) == .keep, "one word at the threshold keeps the tail")
        #expect(Self.decide(" Right.", noVAD, []) == .keep, "no word timestamps: no evidence")
        // Rule 3: punctuation alone has no confidence of its own (it would borrow the last word's).
        #expect(Self.decide(" .", noVAD, [0.1]) == .keep)
        #expect(Self.decide(" ...", noVAD, [0.1]) == .keep)
    }

    @Test func tailWordsAreTheLastOnes() {
        let all: [Float] = [0.9, 0.8, 0.7, 0.2]
        #expect(FinishTail.confidences(ofTail: " Right.", final: all) == [0.2])
        #expect(FinishTail.confidences(ofTail: "onger than you.", final: all) == [0.8, 0.7, 0.2],
                "a tail finishing the last streamed word counts that word")
        #expect(FinishTail.confidences(ofTail: " ", final: all) == [])
        #expect(FinishTail.confidences(ofTail: "a b c d e", final: [0.5]) == [0.5])
    }

    @Test func typingPlanTailIsWhatAcceptWouldAdd() {
        var plan = TypingPlan(leadingSeparator: " ")
        _ = plan.accept(delta: "Hello")
        #expect(plan.tail(final: "Hello world.") == " world.")
        #expect(plan.tail(final: " Hello") == "")
        #expect(plan.tail(final: "Goodbye") == nil, "a divergence")
        #expect(plan.accept(final: "Hello world.") == " world.", "the separator went with the first delta")
        #expect(plan.streamText == "Hello world.")
    }
}
