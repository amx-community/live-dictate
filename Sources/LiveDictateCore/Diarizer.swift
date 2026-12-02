import AudioCpp
import Foundation

/// What the diarizer found in one file.
public struct Diarization: Sendable {
    /// Every voice's turns, sorted by start; turns of different voices may overlap.
    public var turns: [SpeakerTurn]
    public var audioSeconds: Double
    public var wallSeconds: Double

    /// Distinct voices, in order of first appearance.
    public var voices: [String] {
        var seen = Set<String>()
        return turns.compactMap { seen.insert($0.voice).inserted ? $0.voice : nil }
    }
}

/// Nemotron 3 Diarization (audio.cpp family `nemotron_3_diar`, task `diar`): who
/// spoke when in a whole file, up to 8 voices, numbered in order of first
/// appearance. Owns its own registry, model and session (it shares nothing with
/// the GigaAM model).
///
/// The C API returns the turns as speaker turns of the result
/// (`audiocpp_result_speaker_turn`: start/end sample at 16 kHz, `speaker_<n>`,
/// mean activity probability as confidence); no text, segments or words. Turns of
/// different voices may overlap.
///
/// Not thread-safe: create it and call `diarize` on one serial queue.
public final class Diarizer {
    private let handle: AudioCppHandleToken
    /// How the file goes through the model.
    public enum Mode: String, Sendable {
        /// The whole file in one `session_run`. Simple, but audio.cpp then builds
        /// features and pre-encodes the whole file at once: peak memory grows by
        /// about 55 MB per minute of audio (lab CPU, see README).
        case offline
        /// The file is pushed through a streaming session in the model's preferred
        /// chunks (27.2 s with the default `very_high` profile) and the final
        /// result carries every turn. Same geometry as offline; memory stays flat.
        case streaming
    }

    private let registry: OpaquePointer
    private let model: OpaquePointer
    private let session: OpaquePointer
    public let path: URL
    public let backend: Backend
    public let mode: Mode
    /// Streaming: samples per push (the session's preferred chunk).
    private let chunkSamples: Int
    public let loadSeconds: Double

    public static let family = "nemotron_3_diar"
    public static let sampleRate = 16_000

    public init(path: URL, backend: Backend = Backend(), mode: Mode = .streaming) throws {
        try AudioCppLibrary.checkABI()
        guard FileManager.default.fileExists(atPath: path.path) else {
            throw AudioCppError(operation: "model_load", status: -1, statusName: "missing file", detail: path.path)
        }
        handle = try AudioCppHandleToken("nemotron diarizer")
        let started = Date()
        var reg: OpaquePointer?
        try check(audiocpp_registry_create(nil, &reg), "registry_create")
        guard let reg else { throw AudioCppError(operation: "registry_create", status: -1, statusName: "NULL", detail: "") }
        var mdl: OpaquePointer?
        let loaded: audiocpp_status = Self.family.withCString { family in
            var cfg = audiocpp_model_config(family_hint: family, config_id: nil, weight_id: nil, model_spec_override: nil)
            return audiocpp_model_load(reg, path.path, &cfg, nil, &mdl)
        }
        guard loaded == AUDIOCPP_OK, let mdl else {
            let err = AudioCppError(operation: "model_load (diarization)", status: Int32(loaded.rawValue),
                                    statusName: String(cString: audiocpp_status_string(loaded)),
                                    detail: String(cString: audiocpp_last_error()))
            audiocpp_registry_free(reg)
            throw err
        }
        guard audiocpp_model_supports(mdl, "diar", mode.rawValue) == 1 else {
            let family = String(cString: audiocpp_model_family(mdl))
            audiocpp_model_free(mdl)
            audiocpp_registry_free(reg)
            throw AudioCppError(operation: "model_supports", status: -1, statusName: "unsupported",
                                detail: "\(family) does not advertise diar/\(mode.rawValue) (need Nemotron 3 Diarization)")
        }
        var sess: OpaquePointer?
        let created: audiocpp_status = backend.name.withCString { name in
            var cfg = audiocpp_backend_config(backend: name, device: 0, threads: Int32(backend.threads))
            return mode.rawValue.withCString { audiocpp_session_create(mdl, "diar", $0, &cfg, nil, &sess) }
        }
        guard created == AUDIOCPP_OK, let sess else {
            let err = AudioCppError(operation: "session_create diar on \(backend.name)", status: Int32(created.rawValue),
                                    statusName: String(cString: audiocpp_status_string(created)),
                                    detail: String(cString: audiocpp_last_error()))
            audiocpp_model_free(mdl)
            audiocpp_registry_free(reg)
            throw err
        }
        var chunk: Int64 = 0
        if mode == .streaming {
            let policy = audiocpp_stream_policy(sess, nil, nil, &chunk, nil)
            if policy != AUDIOCPP_OK {
                let err = AudioCppError(operation: "stream_policy (diar)", status: Int32(policy.rawValue),
                                        statusName: String(cString: audiocpp_status_string(policy)),
                                        detail: String(cString: audiocpp_last_error()))
                audiocpp_session_free(sess)
                audiocpp_model_free(mdl)
                audiocpp_registry_free(reg)
                throw err
            }
        }
        registry = reg
        model = mdl
        session = sess
        self.path = path
        self.backend = backend
        self.mode = mode
        chunkSamples = chunk > 0 ? Int(chunk) : 435_200
        loadSeconds = Date().timeIntervalSince(started)
    }

    deinit {
        audiocpp_session_free(session)
        audiocpp_model_free(model)
        audiocpp_registry_free(registry)
    }

    /// Diarizes 16 kHz mono samples of a whole file (see `Mode` for how).
    /// `threshold`: speaker activity threshold (audio.cpp's `speaker_threshold`, 0.5).
    public func diarize(samples: [Float], sampleRate: Int = Diarizer.sampleRate,
                        threshold: Double? = nil) throws -> Diarization {
        guard sampleRate == Self.sampleRate else { throw ConfigError("diarization needs 16 kHz audio") }
        var options: [String: String] = [:]
        if let threshold { options["speaker_threshold"] = String(threshold) }
        let request = try AudioCppRequest(options: options)
        let started = Date()
        var result: OpaquePointer?
        defer { audiocpp_result_free(result) }
        switch mode {
        case .offline:
            try request.setAudio(samples, sampleRate: sampleRate)
            try check(audiocpp_session_run(session, request.handle, &result), "session_run (diar)")
        case .streaming:
            try check(audiocpp_stream_start(session, request.handle), "stream_start (diar)")
            do {
                try samples.withUnsafeBufferPointer { buf in
                    var offset = 0
                    while offset < buf.count {
                        let n = min(chunkSamples, buf.count - offset)
                        var event: OpaquePointer?
                        try check(audiocpp_stream_push(session, buf.baseAddress! + offset, n, Int32(sampleRate), 1,
                                                       Int64(offset), &event), "stream_push (diar)")
                        // Completed turns arrive as events too; the final result has them all.
                        while let e = event {
                            audiocpp_event_free(e)
                            event = nil
                            try check(audiocpp_stream_next_event(session, &event), "stream_next_event (diar)")
                        }
                        offset += n
                    }
                }
                try check(audiocpp_stream_finish(session, &result), "stream_finish (diar)")
            } catch {
                _ = audiocpp_stream_reset(session)
                throw error
            }
        }
        guard let result else { throw ConfigError("diarization returned no result") }
        let rate = Double(sampleRate)
        var turns: [SpeakerTurn] = []
        let n = audiocpp_result_speaker_turn_count(result)
        turns.reserveCapacity(n)
        for i in 0..<n {
            var s: Int64 = 0, e: Int64 = 0
            var id: UnsafePointer<CChar>?
            var confidence: Float = 0
            guard audiocpp_result_speaker_turn(result, i, &s, &e, &id, &confidence, nil) == AUDIOCPP_OK else { continue }
            turns.append(SpeakerTurn(start: Double(s) / rate, end: Double(e) / rate,
                                     voice: id.map { String(cString: $0) } ?? "", confidence: confidence))
        }
        return Diarization(turns: turns, audioSeconds: Double(samples.count) / rate,
                           wallSeconds: Date().timeIntervalSince(started))
    }
}

extension OfflineTranscript {
    /// The recognized words for speaker attribution.
    public var timedWords: [TimedWord] {
        words.map { TimedWord(start: $0.start, end: $0.end, text: $0.text) }
    }

    /// The text Transcribe a File shows (and `live-dictate asr` prints): replicas
    /// "[mm:ss] A: …" when two or more speakers were found, otherwise the
    /// timestamped segments; the word lines below either with `words`.
    public func displayText(speakers: SpeakerTranscript?, words: Bool) -> String {
        var text = timestampedText()
        if let speakers, speakers.speakers.count >= 2 { text = speakers.text() }
        return words ? text + "\n\n" + wordLines() : text
    }

    /// Words of this transcript attributed to the diarizer's turns.
    public func speakers(_ diarization: Diarization,
                         options: SpeakerAttribution.Options = .init()) -> SpeakerTranscript {
        SpeakerAttribution.transcript(words: timedWords, turns: diarization.turns, options: options)
    }
}
