import Foundation
import Testing
@testable import LiveDictateLogic

/// Words → voices → replicas (SpeakerAttribution).
@Suite struct SpeakerAttributionTests {
    typealias W = TimedWord
    static func turn(_ voice: String, _ start: Double, _ end: Double) -> SpeakerTurn {
        SpeakerTurn(start: start, end: end, voice: voice)
    }
    static func voices(_ words: [W], _ turns: [SpeakerTurn]) -> [String?] {
        SpeakerAttribution.voices(for: words, turns: turns)
    }
    static func lines(_ words: [W], _ turns: [SpeakerTurn]) -> [String] {
        SpeakerAttribution.transcript(words: words, turns: turns).replicas.map { "\($0.speaker): \($0.text)" }
    }

    @Test func wordGoesToTheVoiceOverlappingItLongest() {
        let turns = [Self.turn("s0", 0, 1.2), Self.turn("s1", 1.2, 3)]
        #expect(Self.voices([W(start: 1.0, end: 1.6, text: "да")], turns) == ["s1"])  // 0.4 s vs 0.2 s
        #expect(Self.voices([W(start: 0.9, end: 1.3, text: "да")], turns) == ["s0"])  // 0.3 s vs 0.1 s
    }

    @Test func overlapIsSummedOverAVoicesTurns() {
        // s0 has two short turns inside the word (0.15 + 0.15), s1 one of 0.25.
        let turns = [Self.turn("s0", 0, 0.15), Self.turn("s1", 0.15, 0.4), Self.turn("s0", 0.4, 0.55)]
        #expect(Self.voices([W(start: 0, end: 0.55, text: "слово")], turns) == ["s0"])
    }

    @Test func overlappingSpeechTieGoesToTheVoiceThatAppearedFirst() {
        // Both voices cover the whole word: the earlier voice wins, whatever the id says.
        let turns = [Self.turn("speaker_1", 0, 5), Self.turn("speaker_0", 2, 3)]
        #expect(Self.voices([W(start: 2.2, end: 2.8, text: "вместе")], turns) == ["speaker_1"])
    }

    @Test func zeroLengthWordCountsAsAPoint() {
        let turns = [Self.turn("a", 0.5, 1.5), Self.turn("b", 1.5, 2)]
        #expect(Self.voices([W(start: 1.0, end: 1.0, text: "и")], turns) == ["a"])
        #expect(Self.voices([W(start: 1.5, end: 1.5, text: "и")], turns) == ["b"])
    }

    @Test func pauseInsideASentenceKeepsThePreviousVoice() {
        // "думаю" falls in a gap of both turns; the sentence is not over, so it stays with a.
        let turns = [Self.turn("a", 0, 1), Self.turn("b", 2, 3)]
        let words = [W(start: 0.5, end: 0.8, text: "я"), W(start: 1.3, end: 1.6, text: "думаю"),
                     W(start: 2.1, end: 2.5, text: "Нет.")]
        #expect(Self.voices(words, turns) == ["a", "a", "b"])
    }

    @Test func pauseAfterASentenceGoesToTheTurnThatFollows() {
        let turns = [Self.turn("a", 0, 1), Self.turn("b", 2, 3)]
        let words = [W(start: 0.3, end: 0.9, text: "Привет."), W(start: 1.3, end: 1.5, text: "Ну"),
                     W(start: 2.1, end: 2.5, text: "здравствуй.")]
        #expect(Self.voices(words, turns) == ["a", "b", "b"])
    }

    @Test func longPauseIsNotBridgedEvenInsideASentence() {
        // The raw head has no punctuation: a word 3 s after the last one goes by distance.
        let turns = [Self.turn("a", 0, 1), Self.turn("b", 4.6, 6)]
        let words = [W(start: 0.5, end: 0.8, text: "раз"), W(start: 4.0, end: 4.2, text: "два")]
        #expect(Self.voices(words, turns) == ["a", "b"])
    }

    @Test func wordFarFromEveryTurnGoesToTheNearestOne() {
        let words = [W(start: 0.1, end: 0.5, text: "Всё."), W(start: 10, end: 10.5, text: "Эхо.")]
        #expect(Self.voices(words, [Self.turn("a", 0, 1), Self.turn("b", 12, 13)]) == ["a", "b"])   // 1.75 s to b
        #expect(Self.voices(words, [Self.turn("a", 0, 9.8), Self.turn("b", 12, 13)]) == ["a", "a"]) // 0.45 s to a
    }

    @Test func newSpeakersFirstWordsAtTheEndOfTheOldSentenceMoveToThem() {
        // "А я" overlap a's turn (word times drift), but follow a's sentence end: they are b's.
        let turns = [Self.turn("a", 0, 3), Self.turn("b", 3, 6)]
        let words = [W(start: 0.2, end: 0.8, text: "Хорошо."), W(start: 1, end: 2, text: "Спасибо."),
                     W(start: 2.5, end: 2.7, text: "А"), W(start: 2.75, end: 2.9, text: "я"),
                     W(start: 3.2, end: 3.6, text: "думаю"), W(start: 3.7, end: 4.2, text: "иначе.")]
        #expect(Self.lines(words, turns) == ["A: Хорошо. Спасибо.", "B: А я думаю иначе."])
    }

    @Test func aLongerTailOrNoSentenceEndStaysWithTheOldSpeaker() {
        let turns = [Self.turn("a", 0, 3), Self.turn("b", 3, 6)]
        // Three words after the sentence end: too many to move.
        let three = [W(start: 0.2, end: 0.8, text: "Хорошо."), W(start: 2.2, end: 2.4, text: "А"),
                     W(start: 2.5, end: 2.7, text: "вот"), W(start: 2.75, end: 2.9, text: "я"),
                     W(start: 3.2, end: 3.6, text: "думаю.")]
        #expect(Self.lines(three, turns) == ["A: Хорошо. А вот я", "B: думаю."])
        // No punctuation (raw head): nothing ends a sentence, nothing moves.
        let raw = [W(start: 0.2, end: 0.8, text: "хорошо"), W(start: 1, end: 2, text: "спасибо"),
                   W(start: 2.5, end: 2.7, text: "а"), W(start: 3.2, end: 3.6, text: "думаю")]
        #expect(Self.lines(raw, turns) == ["A: хорошо спасибо а", "B: думаю"])
        // Too long ago (1.5 s > 1.2 s) to be drift.
        let slow = [W(start: 0.2, end: 0.8, text: "Хорошо."), W(start: 1.0, end: 1.4, text: "А"),
                    W(start: 2.3, end: 2.5, text: "я"), W(start: 3.2, end: 3.6, text: "думаю.")]
        #expect(Self.lines(slow, turns) == ["A: Хорошо. А я", "B: думаю."])
    }

    @Test func shortInterjectionDoesNotSplitAReplica() {
        let words = [W(start: 0.2, end: 0.5, text: "Я"), W(start: 0.6, end: 1.0, text: "хотел"),
                     W(start: 1.1, end: 2.9, text: "сказать,"), W(start: 3.0, end: 3.2, text: "угу"),
                     W(start: 3.3, end: 3.6, text: "что"), W(start: 3.7, end: 4.0, text: "это"),
                     W(start: 4.1, end: 4.6, text: "важно.")]
        let short = [Self.turn("a", 0, 3), Self.turn("b", 3.0, 3.25), Self.turn("a", 3.25, 6)]
        #expect(Self.lines(words, short) == ["A: Я хотел сказать, угу что это важно."])
        // 0.4 s is a replica of its own.
        var longer = words
        longer[3] = W(start: 3.0, end: 3.4, text: "угу")
        longer[4] = W(start: 3.45, end: 3.6, text: "что")
        let long = [Self.turn("a", 0, 3), Self.turn("b", 3.0, 3.42), Self.turn("a", 3.42, 6)]
        #expect(Self.lines(longer, long) == ["A: Я хотел сказать,", "B: угу", "A: что это важно."])
    }

    @Test func shortRunBetweenTwoDifferentSpeakersOrAtTheEndStays() {
        let turns = [Self.turn("a", 0, 2), Self.turn("b", 2, 2.2), Self.turn("c", 2.2, 4)]
        let words = [W(start: 0.5, end: 1.9, text: "раз"), W(start: 2.0, end: 2.15, text: "два"),
                     W(start: 2.5, end: 3.5, text: "три")]
        #expect(Self.lines(words, turns) == ["A: раз", "B: два", "C: три"])
        let end = [Self.turn("a", 0, 2), Self.turn("b", 2, 2.2)]
        #expect(Self.lines(Array(words.prefix(2)), end) == ["A: раз", "B: два"])
    }

    @Test func consecutiveTurnsOfOneSpeakerAreOneReplica() {
        let turns = [Self.turn("a", 0, 2), Self.turn("a", 2.5, 4), Self.turn("b", 4, 5)]
        let words = [W(start: 0.2, end: 1.0, text: "Первая"), W(start: 1.1, end: 1.9, text: "часть,"),
                     W(start: 2.6, end: 3.4, text: "вторая."), W(start: 4.1, end: 4.8, text: "Ответ.")]
        let t = SpeakerAttribution.transcript(words: words, turns: turns)
        #expect(t.replicas.map(\.text) == ["Первая часть, вторая.", "Ответ."])
        #expect(t.replicas[0].start == 0.2 && t.replicas[0].end == 3.4)
        #expect(t.replicas[1].start == 4.1 && t.replicas[1].end == 4.8)
    }

    @Test func speakersAreLabelledInOrderOfTheirFirstWord() {
        // speaker_0 speaks first but says no recognized word; speaker_1's word comes first.
        let turns = [Self.turn("speaker_0", 0, 1), Self.turn("speaker_1", 1, 2), Self.turn("speaker_0", 2, 3),
                     Self.turn("speaker_2", 3, 4)]
        let words = [W(start: 1.1, end: 1.8, text: "Раз."), W(start: 2.1, end: 2.8, text: "Два."),
                     W(start: 3.1, end: 3.8, text: "Три.")]
        let t = SpeakerAttribution.transcript(words: words, turns: turns)
        #expect(t.speakers == ["A", "B", "C"])
        #expect(t.replicas.map(\.voice) == ["speaker_1", "speaker_0", "speaker_2"])
        #expect(t.text() == "[00:01] A: Раз.\n[00:02] B: Два.\n[00:03] C: Три.")
    }

    @Test func withoutTurnsTheTextIsOneReplicaWithoutASpeaker() {
        let words = [W(start: 0, end: 0.5, text: "Один"), W(start: 0.6, end: 1, text: " голос. ")]
        let t = SpeakerAttribution.transcript(words: words, turns: [])
        #expect(t.speakers.isEmpty)
        #expect(t.replicas == [Replica(speaker: "", voice: "", start: 0, end: 1, text: "Один голос.")])
        #expect(t.text() == "[00:00] Один голос.")
        #expect(SpeakerAttribution.transcript(words: [], turns: [Self.turn("a", 0, 1)]).replicas.isEmpty)
        // Empty words and turns of no length are ignored.
        let blank = [W(start: 0, end: 0.2, text: " "), W(start: 0.3, end: 0.6, text: "Да.")]
        #expect(SpeakerAttribution.transcript(words: blank, turns: [Self.turn("a", 0, 0), Self.turn("b", 0, 1)])
            .replicas.map(\.speaker) == ["A"])
    }

    @Test func clockAndNames() {
        #expect(SpeakerTranscript.clock(0) == "00:00")
        #expect(SpeakerTranscript.clock(61.9) == "01:01")
        #expect(SpeakerTranscript.clock(3599.99) == "59:59")
        #expect(SpeakerTranscript.clock(3725) == "1:02:05")
        #expect(SpeakerTranscript.clock(-1) == "00:00")
        #expect((0..<28).map(SpeakerAttribution.speakerName).suffix(3) == ["Z", "AA", "AB"])
        #expect(SpeakerAttribution.speakerName(0) == "A")
    }

    @Test func sentenceEnds() {
        for w in ["Да.", "как?", "Ура!", "ну…", " конец. "] { #expect(SpeakerAttribution.endsSentence(w), "\(w)") }
        for w in ["да,", "и", "т.е", "«цитата»"] { #expect(!SpeakerAttribution.endsSentence(w), "\(w)") }
    }

    /// An hour of speech: ~10 000 words, ~2 000 turns, finishes (the overlap scan is bounded).
    @Test func anHourOfWordsIsAttributed() {
        var turns: [SpeakerTurn] = []
        var t = 0.0
        for i in 0..<2000 {
            let len = 1.0 + Double(i % 7)
            turns.append(Self.turn("speaker_\(i % 3)", t, t + len))
            t += len + 0.2
        }
        var words: [W] = []
        var w = 0.0
        while w < t {
            words.append(W(start: w, end: w + 0.25, text: words.count % 9 == 8 ? "конец." : "слово"))
            w += 0.4
        }
        let r = SpeakerAttribution.transcript(words: words, turns: turns)
        #expect(r.speakers == ["A", "B", "C"])
        #expect(r.replicas.count > 1000 && r.replicas.count < 2500)
    }
}

@Suite struct DiarizationCatalogTests {
    @Test func diarizationModelIsPinnedAndNotARecognitionModel() {
        let d = ModelCatalog.diarization
        #expect(d.id == "nemotron-3-diarization")
        #expect(d.fileName == "nemotron-3-diarization-q8_0.gguf")
        #expect(d.expectedSize == 106_675_136 && d.megabytes == 107)
        #expect(d.expectedSHA256 == "9a737455bd10123bcf1e036d9a0b07b6e8c42e7d0dd1a5ee4141dc386db46d0b")
        #expect(d.url.absoluteString == "https://huggingface.co/audio-cpp/Nemotron-3-Diarization-GGUF/resolve/"
            + "647d39feaa0e91dca5ce355a95403837b76dff56/nemotron-3-diarization-q8_0.gguf")
        #expect(!ModelCatalog.all.contains(d))
        #expect(ModelCatalog.model(id: d.id) == nil, "never selectable for dictation")
        #expect(ModelCatalog.downloadableModel(id: d.id) == d)
        #expect(ModelCatalog.downloadable.map(\.id)
            == ["gigaam-v4", "gigaam-multilingual-v2", "nemotron-3-diarization", "gigaedge-tts"])
        let files = ModelCatalog.downloadable.flatMap(\.files).map(\.fileName)
        #expect(Set(files).count == files.count, "files coexist")
        // Installed alone, it neither completes onboarding nor becomes the selection.
        #expect(!ModelCatalog.onboardingComplete(microphone: true, accessibility: true, installed: [d.id]))
        #expect(ModelCatalog.selectionAfterDownload(selectedID: nil, downloadedID: d.id, installed: [d.id]) == "gigaam-v4")
    }
}
