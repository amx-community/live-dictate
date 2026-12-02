import Foundation
import Testing
@testable import LiveDictateCore

// TypingPlan, PhraseLedger, utf16Chunks and Hotkey tests: Tests/LiveDictateLogicTests.

@Suite struct PacketizerTests {
    @Test func packetizerEmitsFixedPacketsAndKeepsRemainder() {
        var p = Packetizer(size: 320)
        #expect(p.append([Float](repeating: 1, count: 300)).isEmpty)
        let out = p.append([Float](repeating: 2, count: 700))
        #expect(out.count == 3)
        #expect(out.allSatisfy { $0.count == 320 })
        #expect(out[0][299] == 1 && out[0][300] == 2)
        #expect(p.pendingCount == 40)
        #expect(p.flush().count == 40)
        #expect(p.pendingCount == 0)
    }
}

@Suite struct ConfigTests {
    @Test func hotwordsDoNotNeedANewSessionButPauseAndChunkDo() {
        let base = StreamConfig(futureContextMs: 160, vadModelPath: "/v", endpointSilenceMs: 500)
        var hw = base; hw.hotwords = "Kubernetes"
        #expect(base.sessionCompatible(with: hw))
        var ctx = base; ctx.futureContextMs = 320
        #expect(!base.sessionCompatible(with: ctx))
        var ep = base; ep.endpointSilenceMs = 700
        #expect(!base.sessionCompatible(with: ep))
        var head = base; head.head = "raw"
        #expect(!base.sessionCompatible(with: head))
    }

    @Test func optionsMapToTheDocumentedKeys() {
        let c = StreamConfig(futureContextMs: 320, head: "raw", vadModelPath: "/vad", endpointSilenceMs: 500,
                             hotwords: " Gemma, Kubernetes ")
        #expect(c.sessionOptions == ["gigaam_asr.future_context_ms": "320", "gigaam_asr.head": "raw",
                                     "gigaam_asr.vad_model_path": "/vad"])
        #expect(c.requestOptions == ["endpoint_silence_ms": "500", "hotwords": "Gemma, Kubernetes"])
        let off = StreamConfig(endpointSilenceMs: 0)
        #expect(off.sessionOptions["gigaam_asr.vad_model_path"] == nil)
        #expect(off.requestOptions.isEmpty)
        #expect(throws: ConfigError.self) { try StreamConfig(futureContextMs: 200).validate() }
    }

    @Test func languageIsARequestOptionThatKeepsTheSession() {
        let base = StreamConfig(futureContextMs: 320, vadModelPath: "/v", endpointSilenceMs: 500)
        var es = base; es.language = " es "
        #expect(es.requestOptions["language"] == "es")
        #expect(base.requestOptions["language"] == nil)
        #expect(base.sessionCompatible(with: es))
    }

    @Test func clockFormatting() {
        #expect(OfflineTranscript.clock(0) == "00:00.0")
        #expect(OfflineTranscript.clock(75.25, decimals: 2) == "01:15.25")
    }
}

/// End-to-end on the real models, each when its file is present (the app's
/// models directory): every streamed delta plus the finish tail must reproduce
/// the final transcript exactly (the append-only assumption behind typing
/// deltas without backspaces), and the words must match the CPU reference for
/// audio.cpp's own English test clip. Serialized: one model on the GPU at a time.
@Suite(.serialized) struct EngineIntegrationTests {
    /// 14 s English clip shipped with audio.cpp; scripts/build-audiocpp.sh clones it.
    static let sample = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".build-deps/audio.cpp/assets/resources/sample_16k.wav")

    /// CPU reference (x86-64, audio.cpp at the pinned commit, GigaAM-v4 q8_0, head
    /// e2e, 160 ms chunk). Metal may differ in punctuation and case, so only the
    /// words are compared. Multilingual-v2 gives the same words on this clip.
    static let referenceText =
        "Some call me nature, others call me Mother Nature. I've been here for over 4.5 billion years. 22 500 times longer than you."

    /// Letters and digits only, lowercased: punctuation, case and spacing are ignored.
    static func wordsOnly(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    static func available(_ model: ModelSpec) -> Bool {
        ModelStore.isInstalled(model) && FileManager.default.fileExists(atPath: sample.path)
            && BundledResources.vadPath() != nil
    }
    static let smallAvailable = available(ModelCatalog.small)
    static let largeAvailable = available(ModelCatalog.large)

    static func load(_ spec: ModelSpec) throws -> GigaAMModel {
        AudioCppLibrary.setLogHandler({ _ in }, minimumLevel: 4)
        return try GigaAMModel(path: ModelStore.modelURL(spec))
    }

    /// Streams the clip twice on one session (it is reused across utterances).
    static func checkStream(_ model: GigaAMModel, context: Int, language: String = "") throws {
        let samples = try AudioFileDecoder.decode(url: sample)
        let engine = try StreamingEngine(model: model, config: StreamConfig(
            futureContextMs: context, vadModelPath: BundledResources.vadPath(), endpointSilenceMs: 500,
            language: language))
        for _ in 0..<2 {
            try engine.start()
            var plan = TypingPlan()
            var p = Packetizer(size: engine.chunkSamples)
            for packet in p.append(samples) { _ = plan.accept(delta: try engine.push(packet).delta) }
            let final = try engine.finish()
            _ = plan.accept(final: final.text)
            #expect(plan.divergence == nil)
            #expect(plan.streamText == final.text)
            #expect(wordsOnly(final.text) == wordsOnly(referenceText), "got: \(final.text)")
        }
    }

    @Test(.enabled(if: smallAvailable), arguments: [160, 320, 640])
    func deltasReproduceFinalTranscript(context: Int) throws {
        try Self.checkStream(try Self.load(ModelCatalog.small), context: context)
    }

    @Test(.enabled(if: largeAvailable), arguments: [160, 320, 640])
    func multilingualDeltasReproduceFinalTranscript(context: Int) throws {
        try Self.checkStream(try Self.load(ModelCatalog.large), context: context)
    }

    /// The `language` request option reaches Multilingual-v2 (stream and offline);
    /// a hint the model does not know is refused at stream start.
    @Test(.enabled(if: largeAvailable))
    func multilingualLanguageHint() throws {
        let model = try Self.load(ModelCatalog.large)
        try Self.checkStream(model, context: 320, language: "en")
        try Self.checkStream(model, context: 320, language: "ru-en")
        let engine = try StreamingEngine(model: model, config: StreamConfig(futureContextMs: 320))
        #expect(throws: AudioCppError.self) { try engine.start(language: "xx") }
        let samples = try AudioFileDecoder.decode(url: Self.sample)
        let offline = try OfflineTranscriber(model: model, head: "e2e")
        let r = try offline.transcribe(samples: samples, language: "en")
        #expect(Self.wordsOnly(r.text) == Self.wordsOnly(Self.referenceText), "got: \(r.text)")
    }

    /// The phrase re-check on the real model, synchronously (no race): endpoints
    /// cut the audio, each phrase goes through a full-context offline run, the
    /// planned Delete/typing events are replayed on a simulated text field and
    /// must leave exactly the ledger's screen text; the stream's own text must
    /// still reproduce the final transcript. Words are not compared with the
    /// whole-file offline reference: per-phrase context is shorter.
    @Test(.enabled(if: smallAvailable))
    func phraseFixesReplayOntoTheScreen() throws {
        let model = try Self.load(ModelCatalog.small)
        let samples = try AudioFileDecoder.decode(url: Self.sample)
        let engine = try StreamingEngine(model: model, config: StreamConfig(
            futureContextMs: 160, vadModelPath: BundledResources.vadPath(), endpointSilenceMs: 300))
        let offline = try OfflineTranscriber(model: model, head: "e2e")
        try engine.start()
        var plan = TypingPlan()
        var ledger = PhraseLedger()
        var screen = SimulatedScreen()
        var audio = PhraseAudioBuffer(maxSamples: 30 * 16_000)
        var endpoints = 0
        func type(_ s: String) { screen.type(s); ledger.typed(s, inputCount: 0) }
        func close(at end: Int64) throws {
            let pcm = audio.takePhrase(endingAt: end)
            guard let i = ledger.closePhrase(endSample: end), let pcm else { return }
            let text = try offline.transcribe(samples: pcm).text
            if case .edit(let e) = ledger.plan(phrase: i, offline: text, guards: .init(sameApp: true, inputCount: 0,
                                                                                         maxBackspaces: 10_000)) {
                screen.perform(e)
                ledger.apply(e)
            }
        }
        var p = Packetizer(size: engine.chunkSamples)
        for packet in p.append(samples) + [p.flush()].filter({ !$0.isEmpty }) {
            audio.append(packet)
            let u = try engine.push(packet)
            type(plan.accept(delta: u.delta))
            if let end = u.segmentEndSample { endpoints += 1; try close(at: end) }
        }
        let final = try engine.finish()
        type(plan.accept(final: final.text))
        try close(at: audio.position)
        #expect(plan.divergence == nil)
        #expect(ledger.streamText == final.text)
        #expect(screen.text == ledger.screenText)
        #expect(ledger.phrases.allSatisfy { $0.screen.isEmpty || !$0.screen.hasPrefix(" ") })
        print("endpoints: \(endpoints); phrases:", ledger.phrases.filter { $0.isClosed }.map { ($0.stream, $0.screen) })
    }
}
