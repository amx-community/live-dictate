import Foundation
import Testing
@testable import LiveDictateCore

/// The finish tail (`FinishTail`): what stream_finish decodes after the last VAD
/// endpoint is not typed when the VAD heard no speech there, and record.json says so.
@Suite(.serialized) struct FinishTailIntegrationTests {
    @Test func aDroppedTailIsKeptInTheRecord() throws {
        let store = RecordingStoreTests.tempStore()
        defer { RecordingStoreTests.cleanup(store) }
        let keeper = RecordingKeeper(store: store)
        keeper.enabled = true
        let id = RecordingStore.makeID()
        #expect(keeper.begin(generation: 1, context: RecordingStoreTests.context(id)))
        var capture = DictationCapture()
        capture.pushed([Float](repeating: 0.01, count: 32_000))
        capture.droppedTail = DroppedTail(text: " Right.", confidence: 0.19, reason: FinishTail.noSpeechReason)
        keeper.finished(generation: 1, capture: capture, streamText: "Да.", divergence: false)
        store.waitUntilIdle()
        let json = try String(contentsOf: store.recordURL(id), encoding: .utf8)
        #expect(json.contains("\"dropped_tail\""))
        let record = try store.loadNow(id)
        #expect(record.droppedTail == capture.droppedTail)

        // Records without it (every older one) read as before.
        let other = RecordingStore.makeID()
        #expect(keeper.begin(generation: 2, context: RecordingStoreTests.context(other)))
        var plain = DictationCapture()
        plain.pushed([Float](repeating: 0.01, count: 32_000))
        keeper.finished(generation: 2, capture: plain, streamText: "Да.", divergence: false)
        store.waitUntilIdle()
        #expect(try !String(contentsOf: store.recordURL(other), encoding: .utf8).contains("dropped_tail"))
        #expect(try store.loadNow(other).droppedTail == nil)
    }

    static func stream(_ samples: [Float], hotwords: String = "", vad: Bool = true,
                       phraseFix: Bool = false) throws -> Replay.StreamResult {
        let model = try EngineIntegrationTests.load(ModelCatalog.small)
        let engine = try StreamingEngine(model: model, config: StreamConfig(
            futureContextMs: 160, vadModelPath: vad ? BundledResources.vadPath() : nil, endpointSilenceMs: 500,
            backend: Backend(name: "cpu")))
        let fixer = phraseFix ? try OfflineTranscriber(model: model, head: "e2e", vadModelPath: nil,
                                                       backend: Backend(name: "cpu")) : nil
        return try Replay.stream(engine: engine, phraseFix: fixer, samples: samples, hotwords: hotwords, language: "")
    }

    /// Seeded Gaussian noise (Box–Muller over a 64-bit LCG): the same every run.
    static func noise(seconds: Double, sigma: Float, seed: UInt64 = 1) -> [Float] {
        var state = seed
        func uniform() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (Double(state >> 11) + 0.5) / Double(1 << 53)
        }
        return (0..<Int(seconds * 16_000)).map { _ in
            sigma * Float((-2 * log(uniform())).squareRoot() * cos(2 * Double.pi * uniform()))
        }
    }

    /// Nothing is typed after the last endpoint, and what the finish decoded
    /// there (if anything) is the dropped tail.
    static func expectNothingAfterTheLastEndpoint(_ r: Replay.StreamResult) throws {
        let endpoint = try #require(r.voiceActivity.last(where: { $0.kind != .speechStart }), "an endpoint")
        #expect(!r.voiceActivity.contains { $0.kind == .speechStart && $0.sample >= endpoint.sample },
                "no speech after the endpoint")
        #expect(r.phrases.allSatisfy { $0.startSample < endpoint.sample }, "no phrase was typed after it")
        if let d = r.droppedTail {
            #expect(r.finalText == r.streamText + d.text, "typed: \(r.streamText)")
            #expect(d.reason == FinishTail.noSpeechReason)
        } else {
            #expect(r.finalText == r.streamText, "the finish added nothing")
        }
    }

    /// The task's clip: speech, an endpoint, 100 ms more, the release.
    @Test(.enabled(if: EngineIntegrationTests.smallAvailable))
    func speechEndpointAndAHundredMillisecondsTypeNoTail() throws {
        let samples = try AudioFileDecoder.decode(url: EngineIntegrationTests.sample)
        // The first sentence's endpoint is at 5.60 s (500 ms of pause).
        let r = try Self.stream(Array(samples.prefix(5_700 * 16)), hotwords: "Ruby, Claude")
        try Self.expectNothingAfterTheLastEndpoint(r)
        #expect(EngineIntegrationTests.wordsOnly(r.streamText)
                == EngineIntegrationTests.wordsOnly("Some call me nature, others call me Mother Nature."))
    }

    /// A clip that does hallucinate at the finish (audio.cpp pinned, CPU): the
    /// whole sample and 0.7 s of silence with hotwords; after the last endpoint
    /// (14.40 s) the finish decodes « ...». It is not typed and is recorded.
    @Test(.enabled(if: EngineIntegrationTests.smallAvailable))
    func aHallucinatedFinishTailIsNotTyped() throws {
        let samples = try AudioFileDecoder.decode(url: EngineIntegrationTests.sample)
        let r = try Self.stream(samples + [Float](repeating: 0, count: 700 * 16), hotwords: "Ruby, Claude")
        try Self.expectNothingAfterTheLastEndpoint(r)
        let dropped = try #require(r.droppedTail, "the finish no longer hallucinates here: final \(r.finalText)")
        #expect(!dropped.text.trimmingCharacters(in: .whitespaces).isEmpty)
        #expect(EngineIntegrationTests.wordsOnly(r.streamText)
                == EngineIntegrationTests.wordsOnly(EngineIntegrationTests.referenceText))
    }

    /// Quiet speech: the sample at −52 dB, cut in the middle of «call». Silero
    /// never fires (no speech start at all), yet the stream typed «Some c». The
    /// finish's «all me …» is the end of that word: typed, and the phrase is re-checked.
    @Test(.enabled(if: EngineIntegrationTests.smallAvailable))
    func aDeafVADKeepsTheWordBeingSaid() throws {
        let gain = Float(pow(10, -52.0 / 20))
        let samples = try AudioFileDecoder.decode(url: EngineIntegrationTests.sample).prefix(1_600 * 16).map { $0 * gain }
        let r = try Self.stream(samples, phraseFix: true)
        #expect(!r.voiceActivity.contains { $0.kind == .speechStart }, "the VAD is deaf at this level")
        #expect(r.droppedTail == nil)
        #expect(r.finalText == r.streamText, "typed: \(r.streamText), final: \(r.finalText)")
        #expect(EngineIntegrationTests.wordsOnly(r.streamText).hasPrefix("somecallme"), "got: \(r.streamText)")
        let last = try #require(r.phrases.last)
        #expect(last.fix.status != .notChecked, "re-checked: \(last.fix.reason ?? "")")
    }

    /// No VAD, a short tap on noise with hotwords: the finish «hears» a word below
    /// 0.3 confidence. It is not typed, so nothing is left to re-check.
    @Test(.enabled(if: EngineIntegrationTests.smallAvailable))
    func withoutAVADALowConfidenceTapIsNotTyped() throws {
        let r = try Self.stream(Self.noise(seconds: 0.8, sigma: 300.0 / 32_768), hotwords: "Ruby, Claude",
                                vad: false, phraseFix: true)
        let dropped = try #require(r.droppedTail, "final: \(r.finalText) words: \(r.words)")
        #expect(dropped.reason == FinishTail.lowConfidenceReason)
        #expect(try #require(dropped.confidence) < FinishTail.lowConfidence)
        #expect(r.streamText.isEmpty && r.screenText.isEmpty && r.phrases.isEmpty)
    }
}
