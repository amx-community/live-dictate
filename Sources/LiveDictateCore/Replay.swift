import Foundation

/// Re-runs a recording's audio (the re-eval tool behind "Re-transcribe" and
/// `live-dictate-probe replay`). The caller makes the sessions (so the app can
/// make them where its threading rules say) and runs this on one queue.
public enum Replay {
    public struct StreamResult: Sendable {
        /// audiocpp_stream_finish's transcript.
        public var finalText: String
        /// Deltas + the finish tail unless it was dropped (TypingPlan.streamText).
        public var streamText: String
        /// After the phrase fixes (the stream text when there was no fix session).
        public var screenText: String
        public var phrases: [RecordedPhrase]
        public var words: [WordTiming]
        public var voiceActivity: [VoiceActivity]
        public var deltas: [RecordedDelta]
        public var divergence: Bool
        /// The finish tail that was not typed (`FinishTail`), as the app drops it.
        public var droppedTail: DroppedTail?
        public var audioSeconds: Double
        public var wallSeconds: Double
    }

    public struct Cancelled: Error {}

    /// Streams `samples` through `engine` in its packets, as the app does, and
    /// (with `phraseFix`) re-checks every phrase offline at its endpoint
    /// synchronously with the guards passing, as `stream --fix-phrases` does.
    /// `isCancelled` is polled between packets; `progress` gets 0…1.
    public static func stream(engine: StreamingEngine, phraseFix: OfflineTranscriber?, samples: [Float],
                              hotwords: String, language: String, returnTimestamps: Bool = true,
                              isCancelled: () -> Bool = { false },
                              progress: (Double) -> Void = { _ in }) throws -> StreamResult {
        let started = Date()
        try engine.start(hotwords: hotwords, language: language, returnTimestamps: returnTimestamps)
        var packetizer = Packetizer(size: engine.chunkSamples)
        var plan = TypingPlan()
        var ledger = PhraseLedger()
        var audio = PhraseAudioBuffer(maxSamples: 30 * StreamingEngine.sampleRate)
        var capture = DictationCapture(maxSamples: 0)  // events and words only; the audio is `samples`
        var fixes: [Int: PhraseFix] = [:]
        var speech = FinishTail.SpeechTracker(vadEnabled: engine.config.endpointEnabled)

        func close(at end: Int64, skipFix: String?) throws {
            let pcm = audio.takePhrase(endingAt: end)
            guard let i = ledger.closePhrase(endSample: end) else { return }
            if let skipFix { fixes[i] = PhraseFix(status: .notChecked, reason: skipFix); return }
            guard let phraseFix else { fixes[i] = PhraseFix(status: .notChecked, reason: "phrase fix off"); return }
            guard let pcm else { fixes[i] = PhraseFix(status: .notChecked, reason: "longer than 30 s"); return }
            let r = try phraseFix.transcribe(samples: pcm, hotwords: hotwords, language: language)
            let decision = ledger.plan(phrase: i, offline: r.text,
                                       guards: .init(sameApp: true, inputCount: 0))  // the app's 80-Delete limit too
            if case .edit(let e) = decision { ledger.apply(e) }
            fixes[i] = PhraseFix.decided(decision, offline: r.text, audioSeconds: r.audioSeconds, wallSeconds: r.wallSeconds)
        }

        let packets = packetizer.append(samples) + [packetizer.flush()].filter { !$0.isEmpty }
        for (n, packet) in packets.enumerated() {
            if isCancelled() { engine.cancel(); throw Cancelled() }
            audio.append(packet)
            capture.pushed(packet)
            let u = try engine.push(packet)
            capture.absorb(u)
            speech.absorb(u)
            ledger.typed(plan.accept(delta: u.delta), inputCount: 0)
            if let end = u.segmentEndSample { try close(at: end, skipFix: FinishTail.phraseFixSkip(closedBy: speech)) }
            if n % 50 == 0 { progress(Double(n) / Double(max(packets.count, 1))) }
        }
        let final = try engine.finish()
        capture.finished(final)
        let tail = FinishTail.check(final: final, plan: plan, tracker: speech)
        if tail.decision == .keep { ledger.typed(plan.accept(final: final.text), inputCount: 0) }
        try close(at: audio.position,
                  skipFix: FinishTail.phraseFixSkip(lastPhrase: speech, tailDropped: tail.dropped != nil))
        progress(1)
        return StreamResult(finalText: final.text, streamText: plan.streamText, screenText: ledger.screenText,
                            phrases: RecordedPhrase.from(ledger: ledger, fixes: fixes), words: capture.words,
                            voiceActivity: capture.voiceActivity, deltas: capture.deltas,
                            divergence: plan.divergence != nil, droppedTail: tail.dropped, audioSeconds: Double(samples.count) / 16_000,
                            wallSeconds: Date().timeIntervalSince(started))
    }

    /// A stream re-run as a saved re-transcription.
    public static func retranscription(_ r: StreamResult, model: RecordingRecord.ModelInfo,
                                       settings: RecordingSettings, fixed: Bool) -> Retranscription {
        Retranscription(createdAt: Date(), model: model, mode: .stream, settings: settings, text: r.finalText,
                        screenText: fixed ? r.screenText : nil, words: r.words, phrases: r.phrases,
                        audioSeconds: r.audioSeconds, wallSeconds: r.wallSeconds)
    }

    /// An offline (full-context) run as a saved re-transcription.
    public static func retranscription(_ r: OfflineTranscript, model: RecordingRecord.ModelInfo,
                                       settings: RecordingSettings) -> Retranscription {
        Retranscription(createdAt: Date(), model: model, mode: .offline, settings: settings, text: r.text,
                        screenText: nil, words: r.words.map { WordTiming($0) }, phrases: nil,
                        audioSeconds: r.audioSeconds, wallSeconds: r.wallSeconds)
    }
}

/// Cancellation of a background re-run whose result is saved at the end.
/// `cancel()` and `commit()` decide atomically which one wins: once the result
/// is committed (it is being written), a cancel comes too late and the result
/// is kept; once cancelled, the result is never committed.
public final class CancelFlag: @unchecked Sendable {
    private enum State { case running, cancelled, committed }
    private let lock = NSLock()
    private var state = State.running

    public init() {}

    /// Cancelled before the result was committed (polled by the run itself).
    public var isSet: Bool { lock.lock(); defer { lock.unlock() }; return state == .cancelled }

    /// Cancels unless the result was committed first. True when the run is cancelled.
    @discardableResult
    public func cancel() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if state == .running { state = .cancelled }
        return state == .cancelled
    }

    /// Claims the result for writing. False when it was cancelled first.
    public func commit() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if state == .running { state = .committed }
        return state == .committed
    }
}
