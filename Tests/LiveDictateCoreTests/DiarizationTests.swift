import Foundation
import Testing
@testable import LiveDictateCore

/// Nemotron 3 Diarization through the C API (needs the downloaded model:
/// `live-dictate-probe download --model-id nemotron-3-diarization`; skipped without it).
@Suite(.serialized) struct DiarizationIntegrationTests {
    static let sample = EngineIntegrationTests.sample
    static let available = ModelStore.isInstalled(ModelCatalog.diarization)
        && FileManager.default.fileExists(atPath: sample.path)

    /// CPU reference (x86-64, audio.cpp 602172b9 (tag amx-2026-12-01b-9c105c0), Q8_0, streaming and offline alike):
    /// one voice, four turns, in seconds (16 kHz samples / 16 000).
    static let referenceTurns: [(Double, Double)] = [(0.40, 2.07), (2.93, 5.04), (5.90, 9.68), (10.67, 13.84)]

    static func diarize(_ mode: Diarizer.Mode, backend: Backend = Backend()) throws -> Diarization {
        AudioCppLibrary.setLogHandler({ _ in }, minimumLevel: 4)
        let d = try Diarizer(path: ModelStore.modelURL(ModelCatalog.diarization), backend: backend, mode: mode)
        return try d.diarize(samples: try AudioFileDecoder.decode(url: sample))
    }

    @Test(.enabled(if: available))
    func oneVoiceFourTurnsInBothModes() throws {
        let streaming = try Self.diarize(.streaming)
        let offline = try Self.diarize(.offline)
        for r in [streaming, offline] {
            #expect(r.voices == ["speaker_0"])
            #expect(r.turns.count == Self.referenceTurns.count, "got \(r.turns.map { ($0.start, $0.end) })")
            for (t, ref) in zip(r.turns, Self.referenceTurns) {
                // Metal may move a boundary by a frame or two (10 ms frames).
                #expect(abs(t.start - ref.0) <= 0.05 && abs(t.end - ref.1) <= 0.05, "\(t) vs \(ref)")
            }
        }
        #expect(streaming.turns.map { [$0.start, $0.end] } == offline.turns.map { [$0.start, $0.end] },
                "streaming and offline give the same turns")
    }

    @Test(.enabled(if: available && EngineIntegrationTests.smallAvailable))
    func wordsOfOneVoiceAreOneReplica() throws {
        let model = try EngineIntegrationTests.load(ModelCatalog.small)
        let transcriber = try OfflineTranscriber(model: model, vadModelPath: BundledResources.vadPath())
        let transcript = try transcriber.transcribe(samples: try AudioFileDecoder.decode(url: Self.sample))
        let speakers = transcript.speakers(try Self.diarize(.streaming))
        #expect(speakers.speakers == ["A"])
        #expect(speakers.replicas.count == 1)
        #expect(EngineIntegrationTests.wordsOnly(speakers.replicas.map(\.text).joined(separator: " "))
                == EngineIntegrationTests.wordsOnly(EngineIntegrationTests.referenceText))
    }
}
