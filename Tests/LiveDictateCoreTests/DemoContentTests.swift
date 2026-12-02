import Foundation
import Testing
@testable import LiveDictateCore

/// The invented content of the README screenshots (DemoContent) gives what the
/// pictures show: two speakers and their replicas, a few recordings, a short note.
struct DemoContentTests {
    @Test(arguments: DemoContent.Language.allCases)
    func fileTranscriptionHasTwoSpeakers(_ lang: DemoContent.Language) {
        let demo = DemoContent.fileTranscription(lang)
        #expect(demo.speakers.speakers == ["A", "B"])
        #expect(demo.speakers.replicas.count == 5)
        let text = demo.transcript.displayText(speakers: demo.speakers, words: false)
        #expect(text.hasPrefix("[00:00] A: "))
        #expect(text.split(separator: "\n").count == 5)
    }

    @Test(arguments: DemoContent.Language.allCases)
    func recordingsAreInventedAndComplete(_ lang: DemoContent.Language) {
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        let items = DemoContent.recordings(lang, now: now)
        #expect(items.count == 4)
        for (record, samples) in items {
            #expect(!record.typedText.isEmpty && record.typedText == record.finalText)
            #expect(record.settings.hotwords.isEmpty)
            #expect(Int64(samples.count) == record.audio.sampleCount)
            #expect(record.createdAt <= now)
        }
        #expect(items[0].record.retranscriptions.count == 1)
    }

    @Test(arguments: DemoContent.Language.allCases)
    func markdownNoteSplitsIntoSentences(_ lang: DemoContent.Language) {
        let doc = DemoContent.markdownDocument(lang)
        #expect(MarkdownSpeech.isMarkdownFile(doc.name))
        let n = SentenceSplitter.split(MarkdownSpeech.speakableText(doc.text)).count
        #expect((10...20).contains(n))
    }
}
