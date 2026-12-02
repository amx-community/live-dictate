import Foundation

// A kept recording ("My recordings"): one dictation's audio exactly as it was
// pushed into the stream (16 kHz mono, stored as 16-bit PCM) plus record.json,
// which says what the app saw and did with it, so a mis-recognition can be
// replayed and tuned later. Off by default; see RecordingStore for where and
// how they are kept.
//
// JSON keys are snake_case (`JSONEncoder.keyEncodingStrategy = .convertToSnakeCase`),
// so property names avoid upper-case acronyms (`modelId`, not `modelID`): the
// reverse conversion would not find them. `schemaVersion` is bumped on any
// incompatible change; optional fields may be added without a bump.

/// record.json.
public struct RecordingRecord: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    /// The directory name: a sortable UTC timestamp and a short random suffix.
    public var id: String
    public var createdAt: Date
    public var durationSeconds: Double
    public var audio: AudioInfo
    public var app: AppInfo
    public var model: ModelInfo
    public var settings: RecordingSettings
    /// The frontmost app when the dictation started (bundle id only, never a window title).
    public var targetBundleId: String?
    /// Whitespace typed before the dictation's first text (the space between dictations).
    public var leadingSeparator: String
    /// The dictation's text as it ended up on screen: the separator, the stream
    /// text, and every phrase correction applied (PhraseLedger.screenText).
    public var typedText: String
    /// What the stream produced (deltas plus the finish tail), without corrections.
    public var streamText: String
    /// audiocpp_stream_finish's transcript.
    public var finalText: String
    /// The final transcript did not start with the streamed text (TypingPlan.divergence).
    public var divergence: Bool
    /// Characters typed in total (stream, separator and the retyped text of corrections).
    public var typedCharacters: Int
    /// Delete presses in total (phrase corrections).
    public var backspaces: Int
    /// Each piece of stream text, at the audio position (samples pushed) where it came out.
    public var deltas: [RecordedDelta]
    /// Voice-activity events of the stream (speech start with probability, phrase ends).
    public var voiceActivity: [VoiceActivity]
    /// The stream's words with samples and confidence (from the final result).
    public var words: [WordTiming]
    /// Phrases between endpoints, with what the phrase fix did to each.
    public var phrases: [RecordedPhrase]
    /// Later re-runs of the audio, oldest first.
    public var retranscriptions: [Retranscription]
    /// The recognition failed (a no-streaming dictation's offline pass): the error,
    /// and the audio kept for a re-run. Absent when it did not fail.
    public var failure: String?
    /// A no-streaming dictation: what Accessibility said about the focus when its
    /// text was typed (roles and booleans only). Absent otherwise.
    public var focus: FocusSnapshot?
    /// A streaming dictation whose finish tail was not typed (`FinishTail`):
    /// stream_finish's text after the last VAD endpoint with no speech in it, or,
    /// without a VAD, one whose words were all below 0.3 confidence. Absent otherwise.
    public var droppedTail: DroppedTail?

    public init(id: String, createdAt: Date, audio: AudioInfo, app: AppInfo, model: ModelInfo,
                settings: RecordingSettings, targetBundleId: String?, leadingSeparator: String, typedText: String,
                streamText: String, finalText: String, divergence: Bool, typedCharacters: Int, backspaces: Int,
                deltas: [RecordedDelta], voiceActivity: [VoiceActivity], words: [WordTiming],
                phrases: [RecordedPhrase], retranscriptions: [Retranscription] = [], failure: String? = nil,
                focus: FocusSnapshot? = nil, droppedTail: DroppedTail? = nil) {
        schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.createdAt = createdAt
        durationSeconds = Double(audio.sampleCount) / Double(audio.sampleRate)
        self.audio = audio
        self.app = app
        self.model = model
        self.settings = settings
        self.targetBundleId = targetBundleId
        self.leadingSeparator = leadingSeparator
        self.typedText = typedText
        self.streamText = streamText
        self.finalText = finalText
        self.divergence = divergence
        self.typedCharacters = typedCharacters
        self.backspaces = backspaces
        self.deltas = deltas
        self.voiceActivity = voiceActivity
        self.words = words
        self.phrases = phrases
        self.retranscriptions = retranscriptions
        self.failure = failure
        self.focus = focus
        self.droppedTail = droppedTail
    }

    public struct AudioInfo: Codable, Equatable, Sendable {
        public var file: String
        public var sampleRate: Int
        public var channels: Int
        /// "pcm_s16le".
        public var format: String
        public var sampleCount: Int64
        /// The dictation ran longer than `DictationCapture.maxSeconds`; only its start was kept.
        public var truncated: Bool

        public init(file: String = RecordingStore.audioFileName, sampleRate: Int = 16_000, channels: Int = 1,
                    format: String = "pcm_s16le", sampleCount: Int64, truncated: Bool) {
            self.file = file
            self.sampleRate = sampleRate
            self.channels = channels
            self.format = format
            self.sampleCount = sampleCount
            self.truncated = truncated
        }
    }

    public struct AppInfo: Codable, Equatable, Sendable {
        public var version: String?
        public var build: String?
        /// The git commit the app was built from (build.sh stamps it), when known.
        public var commit: String?
        public var audiocppVersion: String

        public init(version: String?, build: String?, commit: String?, audiocppVersion: String) {
            self.version = version
            self.build = build
            self.commit = commit
            self.audiocppVersion = audiocppVersion
        }

        /// From the running bundle's Info.plist (nil fields outside the .app).
        public static var current: AppInfo {
            let info = Bundle.main.infoDictionary ?? [:]
            return AppInfo(version: info["CFBundleShortVersionString"] as? String,
                           build: info["CFBundleVersion"] as? String,
                           commit: info["LDGitCommit"] as? String,
                           audiocppVersion: AudioCppLibrary.buildVersion)
        }
    }

    public struct ModelInfo: Codable, Equatable, Sendable {
        /// Catalog id ("gigaam-v4"), or "custom" for a file outside the catalog.
        public var id: String
        public var displayName: String
        public var fileName: String
        /// SHA-256 of the file: the catalog's pinned hash (checked when it was downloaded).
        public var sha256: String?

        public init(id: String, displayName: String, fileName: String, sha256: String?) {
            self.id = id
            self.displayName = displayName
            self.fileName = fileName
            self.sha256 = sha256
        }

        public init(_ spec: ModelSpec) {
            self.init(id: spec.id, displayName: spec.displayName, fileName: spec.fileName, sha256: spec.expectedSHA256)
        }

        /// The catalog model, nil for "custom".
        public var spec: ModelSpec? { ModelCatalog.model(id: id) }
    }
}

/// The session and request settings of a dictation (or of a re-run).
public struct RecordingSettings: Codable, Equatable, Sendable {
    public var futureContextMs: Int
    public var endpointSilenceMs: Int
    public var head: String
    public var hotwords: String
    /// Multilingual-v2's language hint ("" = automatic).
    public var language: String
    /// Silero VAD endpointing was on (a VAD and a positive pause).
    public var vadEnabled: Bool
    public var fixPhrases: Bool
    public var backend: String
    /// The stream was asked for word timestamps and confidences.
    public var returnTimestamps: Bool
    /// false: a no-streaming dictation (the whole utterance recognized offline when
    /// the key was released: `finalText` is that text, `phrases` its one phrase).
    /// Absent (older records, and streaming ones): streaming.
    public var streaming: Bool?

    /// Whether the dictation streamed.
    public var isStreaming: Bool { streaming ?? true }

    public init(futureContextMs: Int, endpointSilenceMs: Int, head: String, hotwords: String, language: String,
                vadEnabled: Bool, fixPhrases: Bool, backend: String, returnTimestamps: Bool, streaming: Bool = true) {
        self.futureContextMs = futureContextMs
        self.endpointSilenceMs = endpointSilenceMs
        self.head = head
        self.hotwords = hotwords
        self.language = language
        self.vadEnabled = vadEnabled
        self.fixPhrases = fixPhrases
        self.backend = backend
        self.returnTimestamps = returnTimestamps
        self.streaming = streaming ? nil : false  // only a no-streaming record says so
    }

    public init(config: StreamConfig, hotwords: String, language: String, fixPhrases: Bool, returnTimestamps: Bool,
                streaming: Bool = true) {
        self.init(futureContextMs: config.futureContextMs, endpointSilenceMs: config.endpointSilenceMs,
                  head: config.head, hotwords: hotwords, language: language, vadEnabled: config.endpointEnabled,
                  fixPhrases: fixPhrases, backend: config.backend.name, returnTimestamps: returnTimestamps,
                  streaming: streaming)
    }

    /// The stream configuration to replay with. `vadPath` is today's Silero
    /// file; endpointing stays off when the recording had it off.
    public func streamConfig(vadPath: String?, backend override: String? = nil) -> StreamConfig {
        StreamConfig(futureContextMs: futureContextMs, head: head, vadModelPath: vadEnabled ? vadPath : nil,
                     endpointSilenceMs: vadEnabled ? endpointSilenceMs : 0, hotwords: hotwords, language: language,
                     backend: Backend(name: override ?? backend))
    }
}

/// A piece of stream text and the audio position (samples pushed so far) at which it came out.
public struct RecordedDelta: Codable, Equatable, Sendable {
    public var sample: Int64
    public var text: String

    public init(sample: Int64, text: String) {
        self.sample = sample
        self.text = text
    }
}

/// One phrase: the stream's text between two endpoints and what the phrase fix did.
public struct RecordedPhrase: Codable, Equatable, Sendable {
    public var index: Int
    /// Sample range in the WAV: [startSample, endSample). endSample is nil for
    /// a phrase that was never closed.
    public var startSample: Int64
    public var endSample: Int64?
    /// Whitespace typed before the phrase.
    public var lead: String
    public var streamText: String
    /// The phrase's text on screen at the end (the offline text once corrected).
    public var screenText: String
    public var fix: PhraseFix

    public init(index: Int, startSample: Int64, endSample: Int64?, lead: String, streamText: String,
                screenText: String, fix: PhraseFix) {
        self.index = index
        self.startSample = startSample
        self.endSample = endSample
        self.lead = lead
        self.streamText = streamText
        self.screenText = screenText
        self.fix = fix
    }

    /// The phrases of `ledger` that have text, with `fixes` by index (`pending` for a closed one without).
    public static func from(ledger: PhraseLedger, fixes: [Int: PhraseFix]) -> [RecordedPhrase] {
        ledger.phrases.enumerated().compactMap { i, p in
            guard !p.stream.isEmpty || p.isClosed else { return nil }
            let fix = fixes[i] ?? PhraseFix(status: p.isClosed ? .pending : .notChecked,
                                            reason: p.isClosed ? nil : "phrase not closed")
            return RecordedPhrase(index: i, startSample: p.startSample, endSample: p.endSample, lead: p.lead,
                                  streamText: p.stream, screenText: p.screen, fix: fix)
        }
    }
}

/// What the offline re-check of a phrase did.
public struct PhraseFix: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        /// The re-check had not returned when the record was written.
        case pending
        /// The phrase was corrected on screen.
        case applied
        /// Re-checked, not corrected (see `reason`: equal text, a guard, a newer dictation…).
        case skipped
        /// Not re-checked (the fix is off, the phrase was too long, the model changed).
        case notChecked = "not_checked"
        /// The offline run failed.
        case failed
    }
    public var status: Status
    /// Why it was skipped / not checked / failed (no transcript text).
    public var reason: String?
    public var offlineText: String?
    public var backspaces: Int?
    /// Of `backspaces`, those inside the phrase itself.
    public var phraseBackspaces: Int?
    /// Characters retyped by the correction (corrected tail + later text).
    public var typedCharacters: Int?
    public var offlineAudioSeconds: Double?
    public var offlineWallSeconds: Double?
    /// What Accessibility said about the focus when the fix was decided (roles and
    /// booleans only), to learn what real apps report. Absent in older records.
    public var focus: FocusSnapshot?

    public init(status: Status, reason: String? = nil, offlineText: String? = nil, backspaces: Int? = nil,
                phraseBackspaces: Int? = nil, typedCharacters: Int? = nil, offlineAudioSeconds: Double? = nil,
                offlineWallSeconds: Double? = nil) {
        self.status = status
        self.reason = reason
        self.offlineText = offlineText
        self.backspaces = backspaces
        self.phraseBackspaces = phraseBackspaces
        self.typedCharacters = typedCharacters
        self.offlineAudioSeconds = offlineAudioSeconds
        self.offlineWallSeconds = offlineWallSeconds
    }

    /// The outcome of `PhraseLedger.plan` for an offline result.
    public static func decided(_ decision: PhraseLedger.Decision, offline: String, audioSeconds: Double,
                               wallSeconds: Double) -> PhraseFix {
        switch decision {
        case .edit(let e):
            return PhraseFix(status: .applied, offlineText: offline, backspaces: e.backspaces,
                             phraseBackspaces: e.phraseBackspaces, typedCharacters: e.text.count,
                             offlineAudioSeconds: audioSeconds, offlineWallSeconds: wallSeconds)
        case .skip(let why):
            return PhraseFix(status: .skipped, reason: why.description, offlineText: offline,
                             offlineAudioSeconds: audioSeconds, offlineWallSeconds: wallSeconds)
        }
    }
}

/// A later re-run of a recording's audio.
public struct Retranscription: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable, CaseIterable {
        /// Full context over the whole recording (VAD chunking), like "Transcribe a file…".
        case offline
        /// Streaming with the recording's settings, the phrase fix replayed when it was on.
        case stream
    }
    public var createdAt: Date
    public var model: RecordingRecord.ModelInfo
    public var mode: Mode
    public var settings: RecordingSettings
    /// Offline: the transcript. Stream: the stream's final transcript.
    public var text: String
    /// Stream with the phrase fix: the text after the corrections.
    public var screenText: String?
    public var words: [WordTiming]
    public var phrases: [RecordedPhrase]?
    public var audioSeconds: Double
    public var wallSeconds: Double

    public init(createdAt: Date, model: RecordingRecord.ModelInfo, mode: Mode, settings: RecordingSettings,
                text: String, screenText: String?, words: [WordTiming], phrases: [RecordedPhrase]?,
                audioSeconds: Double, wallSeconds: Double) {
        self.createdAt = createdAt
        self.model = model
        self.mode = mode
        self.settings = settings
        self.text = text
        self.screenText = screenText
        self.words = words
        self.phrases = phrases
        self.audioSeconds = audioSeconds
        self.wallSeconds = wallSeconds
    }

    /// What to show and copy: the corrected text when there is one.
    public var displayText: String { screenText ?? text }
}

/// One dictation's audio and stream output, collected on the engine queue as
/// packets are pushed. Appending is cheap (a 20 ms packet → 320 Int16).
public struct DictationCapture: Sendable {
    /// Longest dictation kept whole (30 min, 57.6 MB of 16-bit audio); the rest is dropped and flagged.
    public static let maxSeconds = 30 * 60

    public let maxSamples: Int
    public private(set) var samples: [Int16] = []
    /// Samples pushed into the stream (also beyond `maxSamples`).
    public private(set) var position: Int64 = 0
    public private(set) var truncated = false
    public private(set) var deltas: [RecordedDelta] = []
    public private(set) var voiceActivity: [VoiceActivity] = []
    public private(set) var words: [WordTiming] = []
    public private(set) var finalText = ""
    /// The finish tail that was not typed (`FinishTail`); set by the dictation.
    public var droppedTail: DroppedTail?

    public init(maxSamples: Int = DictationCapture.maxSeconds * StreamingEngine.sampleRate) {
        self.maxSamples = maxSamples
        samples.reserveCapacity(min(maxSamples, 60 * StreamingEngine.sampleRate))
    }

    /// A packet about to be pushed (call before `absorb` of its update).
    public mutating func pushed(_ packet: [Float]) {
        position += Int64(packet.count)
        let room = maxSamples - samples.count
        if packet.count > room { truncated = true }
        for x in packet.prefix(max(room, 0)) { samples.append(WAV.int16(x)) }
    }

    /// What the push of the last packet produced.
    public mutating func absorb(_ update: StreamUpdate) {
        if !update.delta.isEmpty { deltas.append(RecordedDelta(sample: position, text: update.delta)) }
        voiceActivity += update.voiceActivity
    }

    /// A no-streaming dictation: the offline text and words of the whole utterance.
    public mutating func finishedOffline(_ transcript: OfflineTranscript) {
        finalText = transcript.text
        words = transcript.words.map { WordTiming($0) }
    }

    /// audiocpp_stream_finish's result.
    public mutating func finished(_ final: StreamFinal) {
        finalText = final.text
        words = final.words
        if !final.text.isEmpty, deltas.reduce(0, { $0 + $1.text.utf8.count }) < final.text.utf8.count {
            // The tail decoded only at the finish (no event carries it).
            let streamed = deltas.map(\.text).joined()
            if final.text.utf8.starts(with: streamed.utf8) {
                let tail = String(decoding: final.text.utf8.dropFirst(streamed.utf8.count), as: UTF8.self)
                if !tail.isEmpty { deltas.append(RecordedDelta(sample: position, text: tail)) }
            }
        }
    }
}
extension RecordingRecord: Identifiable {}
