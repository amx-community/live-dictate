import AudioCpp
import Foundation

/// The audio of one synthesis request.
public struct SynthesizedSpeech: Sendable {
    /// Mono float samples.
    public var samples: [Float]
    public var sampleRate: Int
    public var wallSeconds: Double

    public var audioSeconds: Double { Double(samples.count) / Double(max(sampleRate, 1)) }
}

/// GigaEdge TTS (audio.cpp family `gigaedge_tts`, task `tts`, mode `offline`):
/// Russian text in, 24 kHz mono speech out, one `session_run` per request.
/// Owns its own registry, model and session (it shares nothing with the
/// recognition models). The session is created once and reused for every request.
///
/// `textDataPath`: the directory with the CC BY-SA dictionaries (`yo.dict`,
/// `morph.dict`), passed as the session option `gigaedge_tts.text_data_path`;
/// without it the text stage runs in its soft mode ('ё' and the agreement of
/// numbers from the built-in tables only).
///
/// Not thread-safe: create it and call `synthesize` on one serial queue.
public final class SpeechSynthesizer {
    private let handle: AudioCppHandleToken
    /// Its entry in `AudioCppHandles.shared` while it lives.
    public var handleID: Int { handle.id }
    public static let family = "gigaedge_tts"
    /// What the model produces (the result says so too; `synthesize` reports the result's rate).
    public static let sampleRate = 24_000

    private let registry: OpaquePointer
    private let model: OpaquePointer
    private let session: OpaquePointer
    public let path: URL
    public let backend: Backend
    public let textDataPath: URL?
    /// Registry + model load.
    public let loadSeconds: Double
    /// `session_create` (on Metal: the device and its pipelines).
    public let sessionSeconds: Double

    public init(path: URL, textDataPath: URL?, backend: Backend = Backend()) throws {
        try AudioCppLibrary.checkABI()
        guard FileManager.default.fileExists(atPath: path.path) else {
            throw AudioCppError(operation: "model_load", status: -1, statusName: "missing file", detail: path.path)
        }
        handle = try AudioCppHandleToken("gigaedge tts")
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
            let err = AudioCppError(operation: "model_load (tts)", status: Int32(loaded.rawValue),
                                    statusName: String(cString: audiocpp_status_string(loaded)),
                                    detail: String(cString: audiocpp_last_error()))
            audiocpp_registry_free(reg)
            throw err
        }
        guard audiocpp_model_supports(mdl, "tts", "offline") == 1 else {
            let family = String(cString: audiocpp_model_family(mdl))
            audiocpp_model_free(mdl)
            audiocpp_registry_free(reg)
            throw AudioCppError(operation: "model_supports", status: -1, statusName: "unsupported",
                                detail: "\(family) does not advertise tts/offline (need GigaEdge TTS)")
        }
        let loadSeconds = Date().timeIntervalSince(started)
        let sessionStarted = Date()
        var sess: OpaquePointer?
        var options: [String: String] = [:]
        if let textDataPath { options["\(Self.family).text_data_path"] = textDataPath.path }
        let created: audiocpp_status
        do {
            let opts = try AudioCppOptions(options)
            created = backend.name.withCString { name in
                var cfg = audiocpp_backend_config(backend: name, device: 0, threads: Int32(backend.threads))
                return audiocpp_session_create(mdl, "tts", "offline", &cfg, opts.handle, &sess)
            }
        } catch {
            audiocpp_model_free(mdl)
            audiocpp_registry_free(reg)
            throw error
        }
        guard created == AUDIOCPP_OK, let sess else {
            let err = AudioCppError(operation: "session_create tts on \(backend.name)", status: Int32(created.rawValue),
                                    statusName: String(cString: audiocpp_status_string(created)),
                                    detail: String(cString: audiocpp_last_error()))
            audiocpp_model_free(mdl)
            audiocpp_registry_free(reg)
            throw err
        }
        registry = reg
        model = mdl
        session = sess
        self.path = path
        self.backend = backend
        self.textDataPath = textDataPath
        self.loadSeconds = loadSeconds
        sessionSeconds = Date().timeIntervalSince(sessionStarted)
    }

    deinit {
        audiocpp_session_free(session)
        audiocpp_model_free(model)
        audiocpp_registry_free(registry)
    }

    /// Speaks `text` (one request; the model's own text stage normalizes it and
    /// may cut a long text into sentences of its own, with its pauses between
    /// them but none after the last). `speed`: the model's tempo multiplier
    /// (0.25–4, see SpeechRate), nil for the voice's own.
    public func synthesize(_ text: String, voice: SpeechVoice = .female, speed: Double? = nil) throws -> SynthesizedSpeech {
        var options = ["voice_id": voice.rawValue]
        if let speed {
            let s = min(max(speed, SpeechRate.speedRange.lowerBound), SpeechRate.speedRange.upperBound)
            options["speed"] = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), s)
        }
        let request = try AudioCppRequest(options: options)
        try check(audiocpp_request_set_text(request.handle, text, nil), "request_set_text")
        let started = Date()
        var result: OpaquePointer?
        defer { audiocpp_result_free(result) }
        try check(audiocpp_session_run(session, request.handle, &result), "session_run (tts)")
        guard let result else { throw ConfigError("speech synthesis returned no result") }
        var data: UnsafePointer<Float>?
        var frames = 0
        var rate: Int32 = 0
        var channels: Int32 = 0
        try check(audiocpp_result_audio(result, &data, &frames, &rate, &channels), "result_audio (tts)")
        let wall = Date().timeIntervalSince(started)
        guard let data, frames > 0 else {
            return SynthesizedSpeech(samples: [], sampleRate: Int(rate > 0 ? rate : Int32(Self.sampleRate)), wallSeconds: wall)
        }
        let ch = Int(max(channels, 1))
        var samples = [Float](repeating: 0, count: frames)
        if ch == 1 {
            samples.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: data, count: frames) }
        } else {  // interleaved: average the channels
            for f in 0..<frames {
                var sum: Float = 0
                for c in 0..<ch { sum += data[f * ch + c] }
                samples[f] = sum / Float(ch)
            }
        }
        return SynthesizedSpeech(samples: samples, sampleRate: Int(rate), wallSeconds: wall)
    }
}

/// One piece of a text spoken by `SpeechSynthesizer.speak`.
public struct SpokenPiece: Sendable {
    public var index: Int
    public var piece: SpeechPiece
    /// The speech followed by the piece's pause (empty for a refused piece).
    public var samples: [Float]
    public var sampleRate: Int
    /// Seconds of speech, without the pause.
    public var speechSeconds: Double
    /// `session_run` time.
    public var wallSeconds: Double
    /// The model refused this piece (AUDIOCPP_ERR_INVALID_ARGUMENT, e.g. nothing to
    /// speak in it): it is skipped and the next one is spoken.
    public var refused: AudioCppError?
}

extension SpeechSynthesizer {
    /// Speaks `pieces` in order, one request each, and hands each one — its speech
    /// with the pause after it appended — to `each` as soon as it is ready; `each`
    /// returns false to stop before the next piece. A piece the model refuses is
    /// handed over with `refused` set and the rest are spoken; any other error is
    /// thrown. The one loop of Read Aloud, `live-dictate tts` and the probe.
    public func speak(_ pieces: [SpeechPiece], voice: SpeechVoice, speed: Double? = nil,
                      each: (SpokenPiece) -> Bool) throws {
        for (i, piece) in pieces.enumerated() {
            var spoken: SpokenPiece
            do {
                let r = try synthesize(piece.text, voice: voice, speed: speed)
                var samples = r.samples
                samples.append(contentsOf: repeatElement(0, count: piece.pauseSamples(sampleRate: r.sampleRate)))
                spoken = SpokenPiece(index: i, piece: piece, samples: samples, sampleRate: r.sampleRate,
                                     speechSeconds: r.audioSeconds, wallSeconds: r.wallSeconds)
            } catch let e as AudioCppError where e.isInvalidInput {
                spoken = SpokenPiece(index: i, piece: piece, samples: [], sampleRate: Self.sampleRate,
                                     speechSeconds: 0, wallSeconds: 0, refused: e)
            }
            if !each(spoken) { return }
        }
    }
}
