import AudioCpp
import Foundation

/// Options that shape a GigaAM streaming session. Fields marked "session" are
/// fixed when the session is created (audiocpp_session_create); changing them
/// needs a new session. The rest are request options given to every
/// audiocpp_stream_start.
public struct StreamConfig: Equatable, Sendable {
    /// session: gigaam_asr.future_context_ms — encoder chunk, one of 160/320/640.
    public var futureContextMs: Int
    /// session: gigaam_asr.head — "e2e" (punctuation + capitals) or "raw".
    public var head: String
    /// session: gigaam_asr.vad_model_path — Silero streaming VAD for endpoints.
    public var vadModelPath: String?
    /// request: endpoint_silence_ms. Treated as session-bound here (a change
    /// recreates the session, see `sessionCompatible`): older audio.cpp builds
    /// refused to change it within a session. The pinned build accepts a new
    /// value on the next stream, so this is conservative, not required.
    public var endpointSilenceMs: Int
    /// request: hotwords (comma/semicolon/newline separated).
    public var hotwords: String
    /// request: language — Multilingual-v2's language hint ("es", "ru-en"); ""
    /// sends no option (the automatic language prior). Only set it for a model
    /// that takes it (`ModelSpec.supportsLanguageHint`).
    public var language: String
    public var backend: Backend

    public init(futureContextMs: Int = 160, head: String = "e2e", vadModelPath: String? = nil,
                endpointSilenceMs: Int = 500, hotwords: String = "", language: String = "",
                backend: Backend = Backend()) {
        self.futureContextMs = futureContextMs
        self.head = head
        self.vadModelPath = vadModelPath
        self.endpointSilenceMs = endpointSilenceMs
        self.hotwords = hotwords
        self.language = language
        self.backend = backend
    }

    public static let allowedContexts = [160, 320, 640]

    /// Endpointing is on only with a VAD and a positive pause.
    public var endpointEnabled: Bool { endpointSilenceMs > 0 && vadModelPath != nil }

    public var sessionOptions: [String: String] {
        var o = ["gigaam_asr.future_context_ms": String(futureContextMs), "gigaam_asr.head": head]
        if endpointEnabled, let vad = vadModelPath { o["gigaam_asr.vad_model_path"] = vad }
        return o
    }

    public var requestOptions: [String: String] {
        var o: [String: String] = [:]
        if endpointEnabled { o["endpoint_silence_ms"] = String(endpointSilenceMs) }
        let hw = hotwords.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hw.isEmpty { o["hotwords"] = hw }
        let lang = language.trimmingCharacters(in: .whitespaces)
        if !lang.isEmpty { o["language"] = lang }
        return o
    }

    /// True when `other` can reuse a session created for `self`.
    public func sessionCompatible(with other: StreamConfig) -> Bool {
        sessionOptions == other.sessionOptions && requestOptions["endpoint_silence_ms"] == other.requestOptions["endpoint_silence_ms"]
            && backend == other.backend
    }

    public func validate() throws {
        guard Self.allowedContexts.contains(futureContextMs) else {
            throw ConfigError("future context must be 160, 320 or 640 ms, got \(futureContextMs)")
        }
        guard head == "e2e" || head == "raw" else { throw ConfigError("head must be e2e or raw, got \(head)") }
        guard endpointSilenceMs >= 0 else { throw ConfigError("endpoint pause must not be negative") }
    }
}

public struct ConfigError: Error, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
}

/// What one push (plus the drained event queue) produced.
public struct StreamUpdate: Equatable, Sendable {
    /// Newly appended transcript text. GigaAM publishes the DIFFERENCE of its
    /// running transcript (PartialTextPublisher), not a snapshot.
    public var delta: String = ""
    public var speechStarted = false
    /// An endpoint closed a segment (VAD saw endpoint_silence_ms of silence).
    public var segmentEnded = false
    /// Where that segment ended: the sample index since stream start (input
    /// samples; the app pushes 16 kHz, so 16 kHz samples). The segment began at
    /// the previous endpoint (or 0): GigaAM restarts its stream right at the
    /// endpoint, so consecutive segments tile the audio.
    ///
    /// Ordering within one update: `delta` is text of the segment that ends
    /// here. audio.cpp merges all events of one push into one, so the order of
    /// text and endpoint inside a push is not reported; it does not need to be,
    /// because after an endpoint GigaAM needs a whole encoder chunk (≥ 160 ms) of
    /// new audio before it can emit text, and a push is one 20 ms packet.
    public var segmentEndSample: Int64?
    public var isFinal = false
    /// Every voice-activity event of this push, in order (speech start with
    /// Silero's probability, segment ends), for recordings.
    public var voiceActivity: [VoiceActivity] = []
    public var isEmpty: Bool { delta.isEmpty && !speechStarted && !segmentEnded && !isFinal }
}

public struct StreamFinal: Sendable {
    /// The whole transcript of the stream (committed segments joined by spaces).
    public var text: String
    public var segments: [TimedText]
    /// Every word of the stream with its samples and confidence, when the
    /// stream was started with `returnTimestamps` (empty otherwise). GigaAM
    /// publishes cumulative word lists; the final result holds them all.
    public var words: [WordTiming] = []
}

/// One voice-activity event of a stream, in input samples since stream start.
public struct VoiceActivity: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case speechStart = "speech_start"
        case speechEnd = "speech_end"
        case speechSegment = "speech_segment"
    }
    public var kind: Kind
    public var sample: Int64
    /// The detector's speech probability, when it reports one (Silero's speech start).
    public var probability: Float?

    public init(kind: Kind, sample: Int64, probability: Float? = nil) {
        self.kind = kind
        self.sample = sample
        self.probability = probability
    }
}

/// A word with its sample range (16 kHz input samples) and confidence.
public struct WordTiming: Codable, Equatable, Sendable {
    public var word: String
    public var startSample: Int64
    public var endSample: Int64
    public var confidence: Float

    public init(word: String, startSample: Int64, endSample: Int64, confidence: Float) {
        self.word = word
        self.startSample = startSample
        self.endSample = endSample
        self.confidence = confidence
    }

    /// From a `TimedText` in seconds (offline results).
    public init(_ t: TimedText, sampleRate: Double = 16_000) {
        self.init(word: t.text, startSample: Int64((t.start * sampleRate).rounded()),
                  endSample: Int64((t.end * sampleRate).rounded()), confidence: t.confidence)
    }
}

public struct TimedText: Equatable, Sendable {
    public var start: Double  // seconds
    public var end: Double
    public var text: String
    public var confidence: Float
}

/// One GigaAM (v4 or Multilingual-v2) streaming session, kept hot across utterances.
///
/// NOT thread-safe (the C handles are not): the caller must call every method from
/// one serial queue. Never call it from an audio render/tap callback.
public final class StreamingEngine {
    private let handle: AudioCppHandleToken
    public let config: StreamConfig
    public let chunkSamples: Int
    public static let sampleRate = 16_000
    private let model: GigaAMModel
    private let session: OpaquePointer
    private var streaming = false
    private var position: Int64 = 0

    public init(model: GigaAMModel, config: StreamConfig) throws {
        try config.validate()
        if let vad = config.vadModelPath, config.endpointSilenceMs > 0,
           !FileManager.default.fileExists(atPath: vad) {
            throw ConfigError("Silero VAD weights not found at \(vad)")
        }
        handle = try AudioCppHandleToken("gigaam streaming session")
        self.model = model
        self.config = config
        session = try model.createSession(mode: "streaming", backend: config.backend, options: config.sessionOptions)
        var chunk: Int64 = 0
        var output = AUDIOCPP_STREAM_OUTPUT_FINAL_RESULT
        do {
            try check(audiocpp_stream_policy(session, nil, &output, &chunk, nil), "stream_policy")
        } catch {
            audiocpp_session_free(session)
            throw error
        }
        chunkSamples = chunk > 0 ? Int(chunk) : 320
    }

    deinit { audiocpp_session_free(session) }

    public var isStreaming: Bool { streaming }

    /// Begins an utterance. Resets any stream in flight (audiocpp_stream_start does).
    /// `hotwords` and `language` override the config's request options when
    /// given (they change without a new session). `returnTimestamps` asks for
    /// per-word samples and confidences in the final result (recordings only).
    public func start(hotwords: String? = nil, language: String? = nil, returnTimestamps: Bool = false) throws {
        var options = config.requestOptions
        if returnTimestamps { options["return_timestamps"] = "true" }
        if let hotwords {
            let hw = hotwords.trimmingCharacters(in: .whitespacesAndNewlines)
            options["hotwords"] = hw.isEmpty ? nil : hw
        }
        if let language {
            let lang = language.trimmingCharacters(in: .whitespaces)
            options["language"] = lang.isEmpty ? nil : lang
        }
        let request = try AudioCppRequest(options: options)
        // With an endpoint VAD, stream_start builds a Silero session (the first time, and
        // when the pause changes): never at the same time as another one (SileroGate).
        if config.sessionOptions["gigaam_asr.vad_model_path"] != nil {
            try SileroGate.run { try check(audiocpp_stream_start(session, request.handle), "stream_start") }
        } else {
            try check(audiocpp_stream_start(session, request.handle), "stream_start")
        }
        streaming = true
        position = 0
    }

    /// Feeds one packet of 16 kHz mono float samples and returns what it produced.
    public func push(_ samples: [Float]) throws -> StreamUpdate {
        guard streaming else { throw ConfigError("push without start") }
        var update = StreamUpdate()
        var event: OpaquePointer?
        let status = samples.withUnsafeBufferPointer { buf in
            audiocpp_stream_push(session, buf.baseAddress, buf.count, Int32(Self.sampleRate), 1, position, &event)
        }
        try check(status, "stream_push")
        position += Int64(samples.count)
        if let event { Self.absorb(event, into: &update); audiocpp_event_free(event) }
        // Drain anything the family queued itself (gigaam returns everything
        // from push today; the queue is drained anyway, per the API contract).
        while true {
            var queued: OpaquePointer?
            try check(audiocpp_stream_next_event(session, &queued), "stream_next_event")
            guard let queued else { break }
            Self.absorb(queued, into: &update)
            audiocpp_event_free(queued)
        }
        return update
    }

    /// Ends the utterance: decodes the rest of the audio and returns the full
    /// transcript. The tail produced here is NOT delivered as an event
    /// (finalize() drops the pending event), so callers diff `text` against what
    /// they already consumed. Leaves the session ready for the next start().
    public func finish() throws -> StreamFinal {
        guard streaming else { return StreamFinal(text: "", segments: []) }
        streaming = false
        var result: OpaquePointer?
        let status = audiocpp_stream_finish(session, &result)
        defer { audiocpp_result_free(result) }
        try check(status, "stream_finish")
        guard let result else { return StreamFinal(text: "", segments: []) }
        let final = StreamFinal(text: Self.text(of: result), segments: Self.segments(of: result),
                                words: Self.wordTimings(of: result))
        try check(audiocpp_stream_reset(session), "stream_reset")
        return final
    }

    /// Drops the utterance without decoding its tail.
    public func cancel() {
        streaming = false
        _ = audiocpp_stream_reset(session)
    }

    // MARK: - result accessors

    private static func absorb(_ event: OpaquePointer, into update: inout StreamUpdate) {
        if audiocpp_event_is_final(event) == 1 { update.isFinal = true }
        if let view = audiocpp_event_as_result(event) {
            var text: UnsafePointer<CChar>?
            if audiocpp_result_text(view, &text, nil) == AUDIOCPP_OK, let text {
                update.delta += String(cString: text)
            }
        }
        // audiocpp_event_voice_activity(event, i, &kind, &sample, &probability).
        // GigaAM reports SPEECH_START (sample = estimated speech onset) and, at an
        // endpoint, SPEECH_SEGMENT with sample = the segment's end (its start is
        // the previous endpoint). Segments without text are not reported.
        let n = audiocpp_event_voice_activity_count(event)
        for i in 0..<n {
            var kind = AUDIOCPP_VOICE_ACTIVITY_SPEECH_START
            var sample: Int64 = 0
            var probability: Float = 0
            if audiocpp_event_voice_activity(event, i, &kind, &sample, &probability) == AUDIOCPP_OK {
                let k: VoiceActivity.Kind = kind == AUDIOCPP_VOICE_ACTIVITY_SPEECH_START ? .speechStart
                    : kind == AUDIOCPP_VOICE_ACTIVITY_SPEECH_END ? .speechEnd : .speechSegment
                // 0 is what a detector without a probability leaves (strings and numbers are never unset).
                update.voiceActivity.append(VoiceActivity(kind: k, sample: sample,
                                                          probability: probability > 0 ? probability : nil))
                if kind == AUDIOCPP_VOICE_ACTIVITY_SPEECH_START {
                    update.speechStarted = true
                } else {
                    update.segmentEnded = true
                    update.segmentEndSample = max(update.segmentEndSample ?? 0, sample)
                }
            }
        }
    }

    static func text(of result: OpaquePointer) -> String {
        var text: UnsafePointer<CChar>?
        guard audiocpp_result_text(result, &text, nil) == AUDIOCPP_OK, let text else { return "" }
        return String(cString: text)
    }

    static func segments(of result: OpaquePointer, sampleRate: Double = Double(sampleRate)) -> [TimedText] {
        let n = audiocpp_result_segment_count(result)
        var out: [TimedText] = []
        for i in 0..<n {
            var s: Int64 = 0, e: Int64 = 0
            var conf: Float = 0
            var text: UnsafePointer<CChar>?
            guard audiocpp_result_segment(result, i, &s, &e, &conf, &text) == AUDIOCPP_OK else { continue }
            out.append(TimedText(start: Double(s) / sampleRate, end: Double(e) / sampleRate,
                                 text: text.map { String(cString: $0) } ?? "", confidence: conf))
        }
        return out
    }

    /// Words in input samples (no conversion to seconds).
    static func wordTimings(of result: OpaquePointer) -> [WordTiming] {
        let n = audiocpp_result_word_count(result)
        var out: [WordTiming] = []
        for i in 0..<n {
            var s: Int64 = 0, e: Int64 = 0
            var conf: Float = 0
            var word: UnsafePointer<CChar>?
            guard audiocpp_result_word(result, i, &word, &s, &e, &conf) == AUDIOCPP_OK else { continue }
            out.append(WordTiming(word: word.map { String(cString: $0) } ?? "", startSample: s, endSample: e,
                                  confidence: conf))
        }
        return out
    }

    static func words(of result: OpaquePointer, sampleRate: Double = Double(sampleRate)) -> [TimedText] {
        let n = audiocpp_result_word_count(result)
        var out: [TimedText] = []
        for i in 0..<n {
            var s: Int64 = 0, e: Int64 = 0
            var conf: Float = 0
            var word: UnsafePointer<CChar>?
            guard audiocpp_result_word(result, i, &word, &s, &e, &conf) == AUDIOCPP_OK else { continue }
            out.append(TimedText(start: Double(s) / sampleRate, end: Double(e) / sampleRate,
                                 text: word.map { String(cString: $0) } ?? "", confidence: conf))
        }
        return out
    }
}
