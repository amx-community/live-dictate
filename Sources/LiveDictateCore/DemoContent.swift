import Foundation

/// Invented content for the README screenshots (`live-dictate --screenshots`,
/// scripts/screenshots.sh): a short interview, a few dictations and a Markdown
/// note, in English and Russian. Nothing here is a real recording, text, file,
/// path or person; the recordings' audio is silence.
public enum DemoContent {
    public enum Language: String, CaseIterable, Sendable { case en, ru }

    // MARK: Transcribe a File

    public struct FileResult {
        public let name: String
        public let transcript: OfflineTranscript
        public let diarization: Diarization
        public let speakers: SpeakerTranscript
    }

    /// Two people talk about a release: the words spread over each line's time,
    /// the turns from the same script, attributed by the app's own rules.
    public static func fileTranscription(_ lang: Language) -> FileResult {
        let lines: [(voice: String, start: Double, end: Double, text: String)] = lang == .en ? [
            ("speaker_0", 0.4, 5.6, "Thanks for joining. Let's start with the plan for next week."),
            ("speaker_1", 6.1, 11.8, "Sure. The new build is ready, and the tests pass on both machines."),
            ("speaker_0", 12.3, 14.9, "Great. What is left before the release?"),
            ("speaker_1", 15.4, 21.7, "The documentation, a few screenshots and one more check on the older laptop."),
            ("speaker_0", 22.2, 26.8, "Then let's meet again on Thursday and decide."),
        ] : [
            ("speaker_0", 0.4, 5.9, "Спасибо, что пришли. Давайте начнём с плана на следующую неделю."),
            ("speaker_1", 6.4, 12.3, "Конечно. Новая сборка готова, тесты проходят на обеих машинах."),
            ("speaker_0", 12.8, 15.2, "Отлично. Что осталось до выпуска?"),
            ("speaker_1", 15.7, 22.4, "Документация, несколько скриншотов и ещё одна проверка на старом ноутбуке."),
            ("speaker_0", 22.9, 27.6, "Тогда встретимся в четверг и решим."),
        ]
        var words: [TimedText] = []
        for line in lines {
            let pieces = line.text.split(separator: " ").map(String.init)
            let step = (line.end - line.start) / Double(pieces.count)
            for (i, w) in pieces.enumerated() {
                let s = line.start + Double(i) * step
                words.append(TimedText(start: s, end: s + step * 0.85, text: w, confidence: 0.95))
            }
        }
        let seconds = 28.0
        let transcript = OfflineTranscript(text: lines.map(\.text).joined(separator: " "), segments: [], words: words,
                                           audioSeconds: seconds, wallSeconds: 1.9)
        let turns = lines.map { SpeakerTurn(start: $0.start - 0.2, end: $0.end + 0.2, voice: $0.voice, confidence: 0.9) }
        let diarization = Diarization(turns: turns, audioSeconds: seconds, wallSeconds: 0.4)
        return FileResult(name: lang == .en ? "interview.m4a" : "интервью.m4a", transcript: transcript,
                          diarization: diarization, speakers: transcript.speakers(diarization))
    }

    // MARK: My Recordings

    /// A few kept dictations ending at `now`, newest first, each with silent audio of its length.
    public static func recordings(_ lang: Language, now: Date) -> [(record: RecordingRecord, samples: [Int16])] {
        let items: [(minutesAgo: Double, seconds: Double, app: String, text: String)] = lang == .en ? [
            (3, 6.8, "com.apple.Notes", "Buy coffee beans and call the bike shop about the brakes."),
            (17, 11.2, "com.apple.mail",
             "Hi Anna, the slides are ready. I moved the demo to the end and added a short summary."),
            (52, 4.1, "com.apple.TextEdit", "The meeting moves to Thursday at ten."),
            (130, 8.9, "com.apple.Notes", "Ideas for the weekend: the lake, the old town, a long walk."),
        ] : [
            (3, 6.8, "com.apple.Notes", "Купить кофе и позвонить в веломастерскую насчёт тормозов."),
            (17, 11.2, "com.apple.mail",
             "Анна, привет, слайды готовы. Я перенёс демо в конец и добавил короткий итог."),
            (52, 4.1, "com.apple.TextEdit", "Встреча переносится на четверг, на десять."),
            (130, 8.9, "com.apple.Notes", "Идеи на выходные: озеро, старый город, долгая прогулка."),
        ]
        let settings = RecordingSettings(futureContextMs: 160, endpointSilenceMs: 500, head: "e2e", hotwords: "",
                                         language: "", vadEnabled: true, fixPhrases: true, backend: "cpu",
                                         returnTimestamps: true)
        let model = RecordingRecord.ModelInfo(ModelCatalog.small)
        return items.enumerated().map { n, item in
            let created = now.addingTimeInterval(-item.minutesAgo * 60)
            let count = Int(item.seconds * 16_000)
            var ledger = PhraseLedger()
            let sentences = item.text.split(separator: ".", omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespaces) + "." }
            var fixes: [Int: PhraseFix] = [:]
            for (i, sentence) in sentences.enumerated() {
                ledger.typed((i == 0 ? "" : " ") + sentence, inputCount: 0)
                let end = Int64(Double(count) * Double(i + 1) / Double(sentences.count))
                if let index = ledger.closePhrase(endSample: end) {
                    fixes[index] = PhraseFix(status: .skipped, reason: "offline result equals the screen",
                                             offlineText: sentence, offlineAudioSeconds: item.seconds / Double(sentences.count),
                                             offlineWallSeconds: 0.06)
                }
            }
            let words = item.text.split(separator: " ").enumerated().map { i, w in
                WordTiming(word: String(w), startSample: Int64(i * 8_000), endSample: Int64(i * 8_000 + 6_000),
                           confidence: 0.93)
            }
            var retranscriptions: [Retranscription] = []
            if n == 0 {
                retranscriptions.append(Retranscription(
                    createdAt: created.addingTimeInterval(60), model: .init(ModelCatalog.large), mode: .offline,
                    settings: settings, text: item.text, screenText: nil, words: [], phrases: nil,
                    audioSeconds: item.seconds, wallSeconds: 0.42))
            }
            let record = RecordingRecord(
                id: RecordingStore.makeID(date: created), createdAt: created,
                audio: .init(sampleCount: Int64(count), truncated: false),
                app: .init(version: "1.0", build: "1", commit: nil, audiocppVersion: "demo"),
                model: model, settings: settings, targetBundleId: item.app, leadingSeparator: "",
                typedText: ledger.screenText, streamText: ledger.streamText, finalText: item.text, divergence: false,
                typedCharacters: item.text.count, backspaces: 0, deltas: [], voiceActivity: [], words: words,
                phrases: RecordedPhrase.from(ledger: ledger, fixes: fixes), retranscriptions: retranscriptions)
            return (record, [Int16](repeating: 0, count: count))
        }
    }

    // MARK: Read Aloud

    /// A short Markdown note: its file name and text.
    public static func markdownDocument(_ lang: Language) -> (name: String, text: String) {
        lang == .en ? ("trip-notes.md", """
            # Weekend trip

            We leave on **Saturday** at eight. The drive takes about two hours.

            ## What to bring

            - Warm jackets: the evenings are cold.
            - A thermos and some sandwiches.
            - The `offline` map of the park.

            ## Plan

            1. Walk around the lake in the morning.
            2. Lunch in the old town.
            3. Back home before dark.

            See the [park website](https://example.org/park) for the trail map.
            """) : ("поездка.md", """
            # Поездка на выходные

            Выезжаем в **субботу** в восемь. Дорога займёт около двух часов.

            ## Что взять

            - Тёплые куртки: вечером холодно.
            - Термос и бутерброды.
            - Карту парка, скачанную `офлайн`.

            ## План

            1. Утром прогулка вокруг озера.
            2. Обед в старом городе.
            3. Домой до темноты.

            Карта маршрутов — на [сайте парка](https://example.org/park).
            """)
    }
}
