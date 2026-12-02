import AudioCpp
import Foundation

public struct OfflineTranscript: Sendable {
    public var text: String
    public var segments: [TimedText]
    public var words: [TimedText]
    public var audioSeconds: Double
    public var wallSeconds: Double

    /// Segment lines "[mm:ss.s – mm:ss.s] text". GigaAM reports segments only
    /// for chunked (long or VAD-split) audio; a short file becomes one line
    /// spanning its words (or the whole file when there are none).
    public func timestampedText() -> String {
        var lines: [TimedText] = segments
        if lines.isEmpty, !text.isEmpty {
            let start = words.first?.start ?? 0
            let end = words.last?.end ?? audioSeconds
            lines = [TimedText(start: start, end: end, text: text, confidence: 0)]
        }
        return lines.map { "[\(Self.clock($0.start)) – \(Self.clock($0.end))] \($0.text)" }.joined(separator: "\n")
    }

    /// Word lines "mm:ss.ss  word  (confidence)".
    public func wordLines() -> String {
        words.map { String(format: "%@  %@  (%.2f)", Self.clock($0.start, decimals: 2), $0.text, $0.confidence) }
            .joined(separator: "\n")
    }

    public static func clock(_ seconds: Double, decimals: Int = 1) -> String {
        let s = max(0, seconds)
        let minutes = Int(s / 60)
        let rest = s - Double(minutes * 60)
        let width = decimals + 3
        return String(format: "%02d:%0\(width).\(decimals)f", minutes, rest)
    }
}

/// Full-context (non-streaming) GigaAM transcription of a whole file.
/// Not thread-safe; call from one serial queue.
public final class OfflineTranscriber {
    private let handle: AudioCppHandleToken
    private let session: OpaquePointer
    /// The model this session was created for (a session never outlives it).
    public let model: GigaAMModel
    public let head: String
    /// The audio.cpp backend its session runs on ("cpu", "metal").
    public let backendName: String
    private let vadPath: String?

    /// `vadModelPath` (Silero) switches long-form chunking to audio_chunk_mode=vad,
    /// which the GigaAM docs measure slightly better than quiet-energy chunking.
    public init(model: GigaAMModel, head: String = "e2e", vadModelPath: String? = nil, backend: Backend = Backend()) throws {
        guard head == "e2e" || head == "raw" else { throw ConfigError("head must be e2e or raw") }
        handle = try AudioCppHandleToken("gigaam offline session")
        var options = ["gigaam_asr.head": head]
        let vad = vadModelPath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        if let vad { options["gigaam_asr.vad_model_path"] = vad }
        self.model = model
        self.head = head
        self.backendName = backend.name
        self.vadPath = vad
        session = try model.createSession(mode: "offline", backend: backend, options: options)
        if vad != nil {
            // GigaAM builds its Silero VAD session on the first run with VAD chunking and
            // keeps it. Built here, on a tenth of a second of silence, under SileroGate: a
            // long transcription later never builds one while another session does. If
            // this fails, the first real run is made under the gate instead.
            do {
                try SileroGate.run { _ = try runOnce(samples: [Float](repeating: 0, count: 1_600)) }
                vadReady = true
            } catch {
                FileHandle.standardError.write(Data("live-dictate: VAD warm-up failed (\(error)); the first run builds it under the VAD lock\n".utf8))
            }
        } else {
            vadReady = true
        }
    }

    /// The Silero VAD session exists (or none is needed): runs need not take SileroGate.
    private var vadReady = false

    deinit { audiocpp_session_free(session) }

    /// `language`: Multilingual-v2's language hint; "" = automatic (no option sent).
    public func transcribe(samples: [Float], sampleRate: Int = 16_000, hotwords: String = "",
                           language: String = "") throws -> OfflineTranscript {
        if vadReady {
            return try runOnce(samples: samples, sampleRate: sampleRate, hotwords: hotwords, language: language)
        }
        // The warm-up failed: this run builds the Silero session, under the gate (once).
        let r = try SileroGate.run {
            try runOnce(samples: samples, sampleRate: sampleRate, hotwords: hotwords, language: language)
        }
        vadReady = true
        return r
    }

    private func runOnce(samples: [Float], sampleRate: Int = 16_000, hotwords: String = "",
                         language: String = "") throws -> OfflineTranscript {
        var options = ["return_timestamps": "true"]
        if vadPath != nil { options["audio_chunk_mode"] = "vad" }
        let hw = hotwords.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hw.isEmpty { options["hotwords"] = hw }
        let lang = language.trimmingCharacters(in: .whitespaces)
        if !lang.isEmpty { options["language"] = lang }
        let request = try AudioCppRequest(options: options)
        try request.setAudio(samples, sampleRate: sampleRate)
        let started = Date()
        var result: OpaquePointer?
        let status = audiocpp_session_run(session, request.handle, &result)
        defer { audiocpp_result_free(result) }
        try check(status, "session_run (offline)")
        guard let result else { throw ConfigError("offline run returned no result") }
        let rate = Double(sampleRate)
        return OfflineTranscript(
            text: StreamingEngine.text(of: result),
            segments: StreamingEngine.segments(of: result, sampleRate: rate),
            words: StreamingEngine.words(of: result, sampleRate: rate),
            audioSeconds: Double(samples.count) / rate,
            wallSeconds: Date().timeIntervalSince(started))
    }
}

/// The offline pass of a no-streaming dictation, as the probe's replay "offline,
/// whole" runs it too: the whole utterance, Silero VAD chunking (when a VAD file
/// is given), the configured head, hotwords and language hint.
public enum WholeUtterance {
    public static func transcriber(model: GigaAMModel, head: String, vadPath: String?,
                                   backend: Backend) throws -> OfflineTranscriber {
        try OfflineTranscriber(model: model, head: head, vadModelPath: vadPath, backend: backend)
    }

    /// The utterance's text; nothing (an empty transcript) for no audio.
    public static func recognize(_ transcriber: OfflineTranscriber, samples: [Float], hotwords: String,
                                 language: String) throws -> OfflineTranscript {
        guard !samples.isEmpty else {
            return OfflineTranscript(text: "", segments: [], words: [], audioSeconds: 0, wallSeconds: 0)
        }
        return try transcriber.transcribe(samples: samples, hotwords: hotwords, language: language)
    }
}
