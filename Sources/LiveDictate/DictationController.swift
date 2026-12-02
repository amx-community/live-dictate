import AppKit
import LiveDictateCore
import Foundation

/// Owns the hot model + streaming session and the per-dictation pipeline:
///
///   mic tap thread ──(enqueue samples)──▶ engine queue: packetize 20 ms → stream_push
///                                          ├─ deltas ─────────────────▶ main: Typer.type + ledger.typed
///                                          └─ endpoint + phrase audio ─▶ main: ledger.closePhrase
///                                                                          └▶ phrase queue: offline run
///                                                                               └▶ main: guards → ⌫ + retype
///
/// Every streaming C API call happens on `queue` (serial). The tap closure only
/// dispatches. Deltas, endpoints and the finish tail are dispatched to main from
/// that one serial queue, so they reach the screen in order.
///
/// Phrase fix (Settings, on by default): when the stream closes a phrase (an
/// endpoint, or the end of the dictation), the phrase's own audio — cut from
/// `audio` at the endpoint samples — is transcribed again offline with full
/// context, on its own session and queue. The result is compared on main with
/// what the phrase shows on screen; `PhraseLedger` plans the edit (erase the
/// differing tail and everything typed after the phrase, retype the corrected
/// tail and that later text) and the guards decide whether it may happen. The
/// ledger lives on main together with all typing, so a correction always sees
/// exactly what has been typed so far, including the next phrase the stream
/// went on typing while the offline run was busy.
///
/// No streaming (Settings: the chunk picker's "No streaming"): while the key is
/// held the engine queue only collects the audio; «🎤» is typed into the focused
/// text field (only an editable one, checked through Accessibility: FocusedText).
/// On release the whole utterance is recognized offline (WholeUtterance: VAD
/// chunking, on the dictation backend) on `utteranceQueue`, and on main the
/// indicator is removed only when Accessibility shows it right before the caret
/// of the same element, with no outside input and Secure Event Input off — then
/// the text is typed at once (DictationIndicator.outcome decides). One
/// recognition at a time: a dictation cannot start while one is pending.
///
/// Recordings (Settings, off by default): when `keeper` is enabled at a
/// dictation's start, the engine queue also keeps every pushed packet (as
/// 16-bit samples), the deltas, voice-activity events and the final words in a
/// `DictationCapture` — appends only, nothing that waits — and main hands it,
/// with the ledger and each phrase-fix outcome, to the keeper, which writes on
/// the store's own queue.
final class DictationController {
    enum Event {
        /// `modelURL` is loaded with a warm session (a later switch may already be queued).
        case loaded(modelURL: URL, loadSeconds: Double, sessionSeconds: Double)
        case recording(Bool)
        case typed(String)
        case finished(text: String, divergence: String?)
        /// A phrase was corrected; `screenText` is the dictation as it is on screen now.
        case phraseFixed(screenText: String)
        case error(Problem)
        /// No usable session (load or settings rebuild failed): dictation is unavailable.
        case engineFailed(Problem)
        /// A no-streaming dictation: its utterance is being recognized (true) / is done (false).
        case recognizing(Bool)
        /// A no-streaming dictation's text was not typed: another app was in front.
        case notTyped(String)
    }

    /// A model switch asked for during a dictation runs when it stops.
    private enum ModelChange {
        case load(URL, StreamConfig)
        case unload
    }

    /// Longest phrase re-checked offline; a longer one keeps the stream's text.
    static let maxPhraseSeconds = 30
    /// Most Delete presses one correction may make (the phrase's tail plus all later text).
    static let maxBackspaces = PhraseLedger.Guards.defaultMaxBackspaces

    let queue = DispatchQueue(label: "io.github.amx-community.live-dictate.engine", qos: .userInitiated)
    private let offlineQueue = DispatchQueue(label: "io.github.amx-community.live-dictate.offline", qos: .utility)
    /// Phrase re-checks: their own offline session on their own queue, so a long
    /// "Transcribe a file…" run never delays them and they never block streaming.
    private let phraseQueue = DispatchQueue(label: "io.github.amx-community.live-dictate.phrase", qos: .userInitiated)
    /// No-streaming utterances: recognized here, so the engine queue stays free.
    private let utteranceQueue = DispatchQueue(label: "io.github.amx-community.live-dictate.utterance",
                                               qos: .userInitiated)
    var onEvent: (Event) -> Void = { _ in }

    // queue-confined
    private var model: GigaAMModel?
    private var engine: StreamingEngine?
    /// The dictation settings in force (also in no-streaming mode, when `engine` is nil).
    private var currentConfig: StreamConfig?
    private var pendingConfig: StreamConfig?
    private var packetizer = Packetizer(size: 320)
    private var plan = TypingPlan()
    /// queue: which phrases of the dictation the VAD heard speech in (`FinishTail`).
    private var speech = FinishTail.SpeechTracker(vadEnabled: false)
    private var generation = 0
    private var active = false
    private var offline: OfflineTranscriber?
    private var pendingModelChange: ModelChange?
    /// Request options that change without a new session (apply at the next start).
    private var hotwords = ""
    private var language = ""
    /// The current dictation's audio since the last endpoint (what was pushed).
    private var audio = PhraseAudioBuffer(maxSamples: DictationController.maxPhraseSeconds * StreamingEngine.sampleRate)
    /// The whole dictation for a kept recording; nil when recordings are off.
    private var recordingCapture: DictationCapture?
    /// The current dictation does not stream: `consume` collects `utterance`.
    private var utteranceActive = false
    private var utterance: [Float] = []
    /// No streaming is selected: the utterance session is kept ready.
    private var utteranceWanted = false
    /// The no-streaming offline session (for the model, head and backend it was made for).
    private var utteranceTranscriber: OfflineTranscriber?

    // phraseQueue-confined
    private var phraseTranscriber: OfflineTranscriber?

    // main-confined
    private let capture = AudioCapture()
    private(set) var isRecording = false
    private var mainGeneration = 0
    /// The app quits (`shutdown`): typing and phrase fixes stop.
    private var quitting = false
    /// Screen model of the current (or the last) dictation, which dictation it
    /// belongs to and the app it typed into.
    private var ledger = PhraseLedger()
    private var ledgerGeneration = 0
    private var ledgerPID: pid_t = -1
    /// Where each phrase of the current dictation was typed (its first text): the
    /// focused element, if any, and whether it was editable text (PhraseFixFocus).
    private var phraseFocus: [Int: (element: AXUIElement?, info: ElementInfo?)] = [:]
    /// false: the next dictation does not stream (Settings › Recognition › "No streaming").
    /// Choosing it prepares the offline session right away.
    var streamingDictation = true {
        didSet {
            let wanted = !streamingDictation
            queue.async { [self] in
                utteranceWanted = wanted
                applyMode()  // now, or when the dictation in progress ends
            }
        }
    }

    /// The indicator typed for a no-streaming dictation.
    private struct Indicator {
        var generation: Int
        /// The focused element it was typed into (nil in a terminal: not read).
        var element: AXUIElement?
        /// A terminal: the terminal rule (same app, no outside input, no secure input).
        var terminal: Bool
        var pid: pid_t
        var bundleID: String?
        /// Outside key presses and clicks counted when it was typed.
        var inputCount: Int?
        /// The caret right after it, once read back through Accessibility.
        var caret: Int?
    }
    private var indicator: Indicator?
    /// Apps in which the indicator could not be read back: no indicator there (this session).
    private var unverifiableApps = Set<String>()
    /// A no-streaming dictation's utterance is being recognized: no new dictation
    /// starts and model switches wait (AppModel) until it is typed.
    private(set) var isRecognizing = false
    /// The leading separator of each no-streaming dictation, typed with its text.
    private var utteranceSeparator: [Int: String] = [:]
    /// The dictation in progress does not stream.
    private var recordingWholeUtterance = false
    /// Re-check each phrase offline when the stream closes it (Settings).
    /// Switching it on prepares the phrase session right away.
    var fixPhrases = true {
        didSet {
            let on = fixPhrases
            queue.async { self.fixPhrasesOnQueue = on }
            if fixPhrases, !oldValue { phraseQueue.async { self.warmPhraseSession() } }
        }
    }
    /// The event tap's count of outside key presses and clicks; nil when the
    /// tap is not running (then no correction is made).
    var externalInputCount: () -> Int? = { nil }
    /// Kept recordings (main-confined); its `enabled` is read at each start.
    let keeper: RecordingKeeper

    init(keeper: RecordingKeeper) {
        self.keeper = keeper
    }

    // MARK: model / session

    /// Loads the GGUF, creates the streaming session and warms it with a second
    /// of silence (pays graph allocation once, not on the first dictation).
    /// Another model's sessions (streaming, phrase fix, file) are dropped first,
    /// so two models are never held by this controller at once. During a
    /// dictation the switch waits until it stops: nothing changes models mid-dictation.
    func load(modelURL: URL, config: StreamConfig) {
        queue.async { [self] in
            if active { pendingModelChange = .load(modelURL, config); return }
            performLoad(modelURL: modelURL, config: config)
        }
    }

    /// Frees the model and every session (the selected model is not on disk).
    /// Deferred like `load` during a dictation.
    func unload() {
        queue.async { [self] in
            if active { pendingModelChange = .unload; return }
            releaseModel()
            log("model unloaded")
        }
    }

    /// queue
    private func releaseModel() {
        engine = nil
        offline = nil
        utteranceTranscriber = nil
        pendingConfig = nil
        model = nil
        // A phrase re-check in flight keeps its own reference until it returns.
        phraseQueue.async { self.phraseTranscriber = nil }
    }

    /// queue: a model change that waited for the dictation to stop.
    private func applyPendingModelChange() -> Bool {
        guard let change = pendingModelChange else { return false }
        pendingModelChange = nil
        switch change {
        case .load(let url, let config): performLoad(modelURL: url, config: config)
        case .unload: releaseModel(); log("model unloaded")
        }
        return true
    }

    /// queue
    private func performLoad(modelURL: URL, config: StreamConfig) {
        let warmPhraseFix = fixPhrases
        do {
            let model: GigaAMModel
            if let current = self.model, current.path == modelURL { model = current } else {
                releaseModel()  // free the old model's GPU buffers before loading the new one
                model = try GigaAMModel(path: modelURL)
                self.model = model
            }
            let t = Date()
            engine = nil
            utteranceTranscriber = nil
            pendingConfig = nil
            currentConfig = config
            hotwords = config.hotwords
            language = config.language
            if utteranceWanted {
                // No streaming: only the offline session (each session holds ~270 MB).
                _ = try utteranceSession()
            } else {
                try buildStreamingEngine(config)
            }
            let sessionSeconds = Date().timeIntervalSince(t)
            log(String(format: "model %.2f s, session+warm-up %.2f s", model.loadSeconds, sessionSeconds))
            emit(.loaded(modelURL: modelURL, loadSeconds: model.loadSeconds, sessionSeconds: sessionSeconds))
            // The phrase-fix session pays its graph allocation now, not on the first pause.
            if warmPhraseFix, !utteranceWanted { phraseQueue.async { self.warmPhraseSession() } }
        } catch {
            emit(.engineFailed(.load("\(error)")))
        }
    }

    /// queue: a warm streaming session for `config` (its graph allocated on a second of silence).
    private func buildStreamingEngine(_ config: StreamConfig) throws {
        guard let model else { throw Problem.modelNotLoaded }
        engine = nil
        let e = try StreamingEngine(model: model, config: config)
        try e.start()
        var silence = Packetizer(size: e.chunkSamples)
        for p in silence.append([Float](repeating: 0, count: 16_000)) { _ = try e.push(p) }
        _ = try e.finish()
        engine = e
        packetizer = Packetizer(size: e.chunkSamples)
    }

    /// queue: the sessions of the chosen mode, when no dictation runs. Streaming:
    /// the streaming session (and the phrase-fix session, warmed on its queue).
    /// No streaming: only the offline session — the other two are released, each
    /// holding about 270 MB (probe `session-memory`, README).
    private func applyMode() {
        guard !active, model != nil, let config = currentConfig else { return }
        if utteranceWanted {
            warmUtteranceSession()
            guard utteranceTranscriber != nil, engine != nil else { return }  // failed: streaming stays usable
            engine = nil
            pendingConfig = nil
            phraseQueue.async { self.phraseTranscriber = nil }
            log("no streaming: the streaming and phrase-fix sessions are released")
        } else {
            utteranceTranscriber = nil
            guard engine == nil else { return }
            do {
                let t = Date()
                try buildStreamingEngine(pendingConfig ?? config)
                pendingConfig = nil
                log(String(format: "streaming session made again in %.2f s", Date().timeIntervalSince(t)))
                if fixPhrasesOnQueue { phraseQueue.async { self.warmPhraseSession() } }
            } catch {
                emit(.engineFailed(.applySettings("\(error)")))
            }
        }
    }

    /// The phrase fix setting as the engine queue last saw it.
    private var fixPhrasesOnQueue = true

    /// New settings. Request-only changes (hotwords, language) apply at the next start();
    /// session options (chunk, head, VAD/pause) recreate the session — after the
    /// current dictation if one is running.
    func apply(config: StreamConfig) {
        queue.async { [self] in
            hotwords = config.hotwords
            language = config.language
            // A model switch waiting for the dictation to stop takes the newest settings.
            if case .load(let url, _) = pendingModelChange {
                pendingModelChange = .load(url, config)
                return
            }
            guard model != nil else { return }
            currentConfig = config
            guard let engine else {
                // No streaming: the offline session follows the head and backend (made
                // again now, or when the dictation in progress ends).
                if utteranceWanted, !active { warmUtteranceSession() }
                return
            }
            if engine.config.sessionCompatible(with: config) {
                pendingConfig = nil
                return
            }
            pendingConfig = config
            if !active { rebuild() }
        }
    }

    /// queue: replace the session with one for `pendingConfig`.
    private func rebuild() {
        guard let config = pendingConfig, let model else { return }
        pendingConfig = nil
        do {
            let t = Date()
            engine = nil  // free the old session (and its GPU buffers) first
            let e = try StreamingEngine(model: model, config: config)
            engine = e
            packetizer = Packetizer(size: e.chunkSamples)
            log(String(format: "session recreated (%d ms chunk, head %@, pause %d ms) in %.2f s",
                       config.futureContextMs, config.head, config.endpointSilenceMs, Date().timeIntervalSince(t)))
            // A new head needs a new phrase session: make it now, not on the next pause.
            phraseQueue.async { if self.phraseTranscriber != nil { self.warmPhraseSession() } }
            // And a new head or backend a new no-streaming session.
            if utteranceWanted { warmUtteranceSession() }
        } catch {
            emit(.engineFailed(.applySettings("\(error)")))
        }
    }

    // MARK: dictation

    func start(leadingSpaceEnabled: Bool) {
        guard !quitting else { return }  // the app quits: the microphone stays off
        dispatchPrecondition(condition: .onQueue(.main))
        guard !isRecording else { return }
        guard !isRecognizing else { NSSound.beep(); return }  // one recognition at a time
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        var separator = ""
        if leadingSpaceEnabled, ledgerPID == pid {
            separator = TypingPlan.separator(after: ledger.screenText)
        }
        isRecording = true
        mainGeneration += 1
        let gen = mainGeneration
        let previous = (ledger, ledgerGeneration, ledgerPID)
        keeper.ledger(ledger, generation: ledgerGeneration)  // the previous dictation's last state
        // A pending correction of the previous dictation is dropped from here on
        // (its generation no longer matches): the new text follows it on screen.
        ledger = PhraseLedger()
        ledgerGeneration = gen
        ledgerPID = pid
        phraseFocus = [:]
        let keep = keeper.enabled
        let target = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let fix = fixPhrases
        let whole = !streamingDictation
        recordingWholeUtterance = whole
        if whole { utteranceSeparator[gen] = separator }
        queue.async { [self] in
            generation = gen
            guard model != nil, let config = currentConfig, whole || engine != nil else {
                emit(.error(.modelNotLoaded))
                DispatchQueue.main.async { self.abortCapture() }
                return
            }
            if whole {
                // No streaming: collect the audio; the indicator goes on screen.
                utterance = []
                utterance.reserveCapacity(60 * StreamingEngine.sampleRate)
                utteranceActive = true
                active = true
                recordingCapture = nil
                if keep, let model {
                    recordingCapture = DictationCapture()
                    let context = RecordingKeeper.Context(
                        model: Self.modelInfo(model.path),
                        settings: RecordingSettings(config: config, hotwords: hotwords, language: language,
                                                    fixPhrases: false, returnTimestamps: true, streaming: false),
                        app: .current, targetBundleId: target, leadingSeparator: separator)
                    DispatchQueue.main.async { self.keeper.begin(generation: gen, context: context) }
                }
                DispatchQueue.main.async { self.showIndicator(generation: gen) }
                return
            }
            utteranceActive = false
            guard let engine else { return }  // checked above
            do {
                // Word timestamps always: a kept recording stores them, and the finish
                // tail is judged by their confidences (FinishTail). Measured: no
                // difference in push time or RTF.
                try engine.start(hotwords: hotwords, language: language, returnTimestamps: true)
                _ = packetizer.flush()
                audio = PhraseAudioBuffer(maxSamples: audio.maxSamples)
                plan = TypingPlan(leadingSeparator: separator)
                speech = FinishTail.SpeechTracker(vadEnabled: engine.config.endpointEnabled)
                active = true
                recordingCapture = nil
                if keep, let model {
                    recordingCapture = DictationCapture()
                    let context = RecordingKeeper.Context(
                        model: Self.modelInfo(model.path),
                        settings: RecordingSettings(config: engine.config, hotwords: hotwords, language: language,
                                                    fixPhrases: fix, returnTimestamps: true),
                        app: .current, targetBundleId: target, leadingSeparator: separator)
                    DispatchQueue.main.async { self.keeper.begin(generation: gen, context: context) }
                }
            } catch {
                emit(.error(.engine("\(error)")))
                DispatchQueue.main.async { self.abortCapture() }
            }
        }
        do {
            try capture.start(onSamples: { [weak self] samples in
                self?.queue.async { self?.consume(samples, generation: gen) }
            }, onFailure: { [weak self] error in
                self?.emit(.error(.microphoneStopped("\(error)")))
                self?.stop()
            })
            emit(.recording(true))
        } catch {
            isRecording = false
            (ledger, ledgerGeneration, ledgerPID) = previous
            queue.async { [self] in
                engine?.cancel()
                active = false
                utteranceActive = false
                utterance = []
                recordingCapture = nil
            }
            emit(.error(.microphone("\(error)")))
        }
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard isRecording else { return }
        isRecording = false
        capture.stop()
        if recordingWholeUtterance {
            recordingWholeUtterance = false
            isRecognizing = true
            emit(.recognizing(true))
            finishWholeUtterance(generation: mainGeneration)
            return
        }
        emit(.recording(false))
        let gen = mainGeneration
        queue.async { [self] in
            // Settings or the model changed mid-dictation; "no streaming" chosen during it.
            defer {
                if !applyPendingModelChange(), pendingConfig != nil { rebuild() }
                applyMode()  // "no streaming" chosen during the dictation
            }
            guard active, let engine else { return }
            active = false
            generation = -1  // drop late tap buffers
            do {
                let rest = packetizer.flush()
                if !rest.isEmpty {
                    audio.append(rest)
                    recordingCapture?.pushed(rest)
                    let update = try engine.push(rest)
                    recordingCapture?.absorb(update)
                    speech.absorb(update)
                    typeOut(plan.accept(delta: update.delta), generation: gen)
                    if let end = update.segmentEndSample {
                        phraseEnded(at: end, skipFix: FinishTail.phraseFixSkip(closedBy: speech), generation: gen)
                    }
                }
                let final = try engine.finish()
                recordingCapture?.finished(final)
                // The finish decodes the audio after the last endpoint from a fresh
                // decoder state: with no VAD speech in it, its word is a hallucination.
                let tail = FinishTail.check(final: final, plan: plan, tracker: speech)
                if let dropped = tail.dropped {
                    recordingCapture?.droppedTail = dropped
                    // Lengths only: transcripts never go to the system log.
                    log("finish tail not typed (\(dropped.reason)): \(dropped.text.count) chars"
                        + (dropped.confidence.map { String(format: ", confidence %.2f", $0) } ?? ""))
                } else {
                    typeOut(plan.accept(final: final.text), generation: gen)
                }
                // The end of the dictation closes the last phrase as well (in
                // hold-to-talk the key was just released: the speaker has paused).
                phraseEnded(at: audio.position,
                            skipFix: FinishTail.phraseFixSkip(lastPhrase: speech, tailDropped: tail.dropped != nil),
                            generation: gen)
                let divergence = plan.divergence
                // Lengths only: transcripts never go to the system log.
                if divergence != nil {
                    log("final transcript diverged from the streamed text (streamed \(plan.streamText.count) chars, final \(final.text.count))")
                }
                if let kept = recordingCapture {
                    // After the phrase closes above, so main has the whole ledger by then.
                    recordingCapture = nil
                    let streamText = plan.streamText
                    DispatchQueue.main.async {
                        self.recordingFinished(gen, capture: kept, streamText: streamText, divergence: divergence != nil)
                    }
                }
                emit(.finished(text: tail.dropped == nil ? final.text : plan.streamText, divergence: divergence))
            } catch {
                engine.cancel()
                dropCapture(generation: gen)
                emit(.error(.engine("\(error)")))
            }
        }
    }

    /// The app quits: the microphone stops, the dictation is dropped (nothing more
    /// is typed) and every model and session is released on its own queue — runs in
    /// flight keep theirs until they return (AppModel.prepareToQuit waits for them).
    func shutdown() {
        dispatchPrecondition(condition: .onQueue(.main))
        // An indicator on screen goes, if it provably is ours.
        if let mark = indicator, case .replace(let n) = indicatorOutcome(mark, generation: mark.generation) {
            Typer.backspace(n)
        }
        indicator = nil
        quitting = true  // nothing more is typed; a phrase fix still in flight is recorded as skipped
        abortCapture()
        queue.async { [self] in
            generation = -1
            active = false
            utteranceActive = false
            utterance = []
            engine?.cancel()
            recordingCapture = nil
            pendingModelChange = nil
            releaseModel()  // the streaming and file sessions, the model; the phrase session too
        }
        releaseDiarizer()
    }

    private func abortCapture() {
        capture.stop()
        if isRecording { isRecording = false; emit(.recording(false)) }
    }

    /// queue: packetize and push. Errors end the dictation.
    private func consume(_ samples: [Float], generation gen: Int) {
        if utteranceActive {
            guard gen == generation else { return }
            let cap = DictationCapture.maxSeconds * StreamingEngine.sampleRate
            let room = cap - utterance.count
            if room > 0 {
                utterance.append(contentsOf: samples.prefix(room))
                recordingCapture?.pushed(Array(samples.prefix(room)))
            }
            if utterance.count >= cap {
                // The longest no-streaming dictation: it ends here, and says so.
                generation = -1  // nothing more is collected
                DispatchQueue.main.async {
                    guard gen == self.mainGeneration, self.isRecording else { return }
                    self.stop()
                    self.emit(.error(.utteranceTooLong(DictationCapture.maxSeconds / 60)))
                }
            }
            return
        }
        guard active, gen == generation, let engine else { return }
        do {
            for packet in packetizer.append(samples) {
                audio.append(packet)
                recordingCapture?.pushed(packet)
                let update = try engine.push(packet)
                recordingCapture?.absorb(update)
                speech.absorb(update)
                typeOut(plan.accept(delta: update.delta), generation: gen)
                if let end = update.segmentEndSample {
                    phraseEnded(at: end, skipFix: FinishTail.phraseFixSkip(closedBy: speech), generation: gen)
                }
            }
        } catch {
            active = false
            engine.cancel()
            dropCapture(generation: gen)
            if !applyPendingModelChange(), pendingConfig != nil { rebuild() }
            emit(.error(.engine("\(error)")))
            DispatchQueue.main.async { self.abortCapture() }
        }
    }

    /// queue → main: types stream text and records it in the dictation's ledger.
    /// Text of an older dictation (its stop finished after a new start) is
    /// still typed, before anything of the new one, but is not the new ledger's.
    private func typeOut(_ text: String, generation gen: Int) {
        guard !text.isEmpty else { return }
        DispatchQueue.main.async {
            guard !self.quitting else { return }
            if gen == self.ledgerGeneration {
                // The phrase's first text: note where it goes, for its fix later.
                let index = self.ledger.openPhrase
                if self.phraseFocus[index] == nil, self.ledger.phrases[index].stream.isEmpty,
                   text.contains(where: { !$0.isWhitespace }) {
                    let element = FocusedText.focusedElement(pid: self.ledgerPID)
                    self.phraseFocus[index] = (element, element.flatMap(FocusedText.info))
                }
            }
            Typer.type(text)
            if gen == self.ledgerGeneration { self.ledger.typed(text, inputCount: self.externalInputCount()) }
            self.onEvent(.typed(text))
        }
    }

    // MARK: no streaming

    /// main: the no-streaming dictation started: «🎤» goes into the focused field —
    /// only an editable text element, with Secure Event Input off, in an app where
    /// reading it back has not failed — and is read back a moment later.
    private func showIndicator(generation gen: Int) {
        // Off (DictationIndicator.inFieldEnabled): the menu-bar state shows the recording.
        guard DictationIndicator.inFieldEnabled else { return }
        guard gen == mainGeneration, isRecording, !quitting else { return }
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let terminal = TerminalApps.contains(bundleID)
        if terminal {
            // The terminal rule: its focus is always its text input; no Accessibility reads.
            guard DictationIndicator.shouldShow(editableFocus: true, secureInput: FocusedText.secureInputOn,
                                                appUnverifiable: false, terminal: true) else {
                log("no streaming: no indicator (secure input in a terminal)")
                return
            }
            Typer.type(DictationIndicator.text)
            indicator = Indicator(generation: gen, element: nil, terminal: true, pid: ledgerPID, bundleID: bundleID,
                                  inputCount: externalInputCount(), caret: nil)
            return
        }
        let element = FocusedText.focusedElement(pid: ledgerPID)
        let editable = element.map(FocusedText.isEditableText) ?? false
        guard let element, DictationIndicator.shouldShow(
            editableFocus: editable, secureInput: FocusedText.secureInputOn,
            appUnverifiable: bundleID.map(unverifiableApps.contains) ?? false) else {
            log("no streaming: no indicator (\(editable ? "secure input or an unverifiable app" : "no editable text in focus"))")
            return
        }
        Typer.type(DictationIndicator.text)
        indicator = Indicator(generation: gen, element: element, terminal: false, pid: ledgerPID, bundleID: bundleID,
                              inputCount: externalInputCount(), caret: nil)
        readBackIndicator(generation: gen, attempt: 0)
    }

    /// main: the app handles the typed key event a moment later: read the caret then.
    /// When Accessibility tells nothing (not "something else is there"), the app is
    /// remembered as one where the indicator cannot be checked.
    private func readBackIndicator(generation gen: Int, attempt: Int) {
        let delays = [0.08, 0.2, 0.45, 1.0]
        guard attempt < delays.count else {
            if let mark = indicator, mark.generation == gen, mark.caret == nil, let id = mark.bundleID {
                unverifiableApps.insert(id)
                log("no streaming: the indicator cannot be read back in \(id): none there from now on")
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt]) { [self] in
            guard var mark = indicator, mark.generation == gen, mark.caret == nil, let element = mark.element else { return }
            switch FocusedText.caret(element, endingWith: DictationIndicator.text) {
            case .some(let c) where c.endsWith:
                mark.caret = c.location
                indicator = mark
            case .some:
                // Readable, and not right before the caret: it did not land, or the caret is
                // somewhere else in this app. Stays unverified; no indicator here from now on.
                if let id = mark.bundleID {
                    unverifiableApps.insert(id)
                    log("no streaming: the indicator was not found before the caret in \(id): none there from now on")
                }
            case .none:
                readBackIndicator(generation: gen, attempt: attempt + 1)
            }
        }
    }

    /// main: what may be done with the indicator now (DictationIndicator.outcome).
    private func indicatorOutcome(_ mark: Indicator?, generation gen: Int) -> DictationIndicator.Outcome {
        indicatorDecision(mark, generation: gen).outcome
    }

    /// main: the outcome, and what Accessibility said (for the recording: roles and booleans only).
    private func indicatorDecision(_ mark: Indicator?, generation gen: Int)
    -> (outcome: DictationIndicator.Outcome, snapshot: FocusSnapshot) {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        let sameApp = front != -1 && front == ledgerPID && gen == ledgerGeneration
        let pid = mark?.pid ?? ledgerPID
        let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        let focused = FocusedText.focusedElement(pid: pid)
        let info = focused.flatMap(FocusedText.info)
        func name(_ o: DictationIndicator.Outcome) -> String {
            switch o {
            case .replace: return "replace"
            case .typeAfterIt: return "type after it"
            case .doNotType: return "do not type"
            }
        }
        guard let mark else {
            let outcome = DictationIndicator.outcome(indicatorTyped: false, check: .init(
                secureInput: FocusedText.secureInputOn, sameApp: sameApp, sameElement: false,
                indicatorBeforeCaret: false, caretWhereExpected: nil, inputCountAtIndicator: nil,
                inputCountNow: externalInputCount()))
            return (outcome, FocusSnapshot(bundleId: bundleID, current: info, textReadable: false, caretMatchesTyped: nil,
                                           typedInto: nil, sameElement: nil, decision: name(outcome),
                                           reason: "no indicator was typed"))
        }
        if mark.terminal {
            // The terminal rule: same app, no outside input, no secure input (no caret reads).
            let outcome = DictationIndicator.outcome(indicatorTyped: true, check: .init(
                secureInput: FocusedText.secureInputOn, sameApp: sameApp && front == mark.pid, sameElement: false,
                indicatorBeforeCaret: false, caretWhereExpected: nil, inputCountAtIndicator: mark.inputCount,
                inputCountNow: externalInputCount(), terminalRule: true))
            return (outcome, FocusSnapshot(bundleId: bundleID, current: info, textReadable: false, caretMatchesTyped: nil,
                                           typedInto: nil, sameElement: nil, decision: name(outcome),
                                           reason: "terminal rule: same app, no input, no secure input"))
        }
        var sameElement = false
        if let a = focused, let b = mark.element { sameElement = CFEqual(a, b) }
        let caret = sameElement ? mark.element.flatMap { FocusedText.caret($0, endingWith: DictationIndicator.text) } : nil
        let outcome = DictationIndicator.outcome(indicatorTyped: true, check: .init(
            secureInput: FocusedText.secureInputOn, sameApp: sameApp && front == mark.pid, sameElement: sameElement,
            indicatorBeforeCaret: caret?.endsWith ?? false,
            caretWhereExpected: mark.caret.map { $0 == caret?.location },
            inputCountAtIndicator: mark.inputCount, inputCountNow: externalInputCount()))
        return (outcome, FocusSnapshot(bundleId: bundleID, current: info, textReadable: caret != nil,
                                       caretMatchesTyped: caret?.endsWith, typedInto: nil,
                                       sameElement: focused == nil ? nil : sameElement, decision: name(outcome),
                                       reason: mark.caret == nil ? "indicator not read back" : nil))
    }

    /// main → queue → utteranceQueue → main: recognize the whole utterance, then type it.
    private func finishWholeUtterance(generation gen: Int) {
        queue.async { [self] in
            // Settings or the model changed during the dictation; streaming chosen again.
            defer {
                if !applyPendingModelChange(), pendingConfig != nil { rebuild() }
                applyMode()
            }
            guard utteranceActive else {
                DispatchQueue.main.async { self.utteranceFinished(gen, result: nil, capture: nil, endSample: 0) }
                return
            }
            utteranceActive = false
            active = false
            generation = -1  // drop late tap buffers
            let samples = utterance
            utterance = []
            let capture = recordingCapture
            recordingCapture = nil
            let request = (hotwords: hotwords, language: language)
            let transcriber: OfflineTranscriber
            do {
                transcriber = try utteranceSession()
            } catch {
                let failure = Result<OfflineTranscript, Error>.failure(error)
                DispatchQueue.main.async { self.utteranceFinished(gen, result: failure, capture: capture, endSample: 0) }
                return
            }
            utteranceQueue.async {
                let result = Result {
                    try WholeUtterance.recognize(transcriber, samples: samples, hotwords: request.hotwords,
                                                 language: request.language)
                }
                if case .success(let r) = result {
                    log(String(format: "no streaming: %.1f s of audio recognized in %.2f s (%@)", r.audioSeconds,
                               r.wallSeconds, transcriber.backendName))
                }
                DispatchQueue.main.async {
                    self.utteranceFinished(gen, result: result, capture: capture, endSample: Int64(samples.count))
                }
            }
        }
    }

    /// main: the utterance's text. The indicator is removed and the text typed as
    /// DictationIndicator.outcome decides; the recording gets the text (or the
    /// failure, with the audio) either way.
    private func utteranceFinished(_ gen: Int, result: Result<OfflineTranscript, Error>?,
                                   capture: DictationCapture?, endSample: Int64) {
        defer {
            isRecognizing = false
            emit(.recognizing(false))
        }
        let mark = indicator?.generation == gen ? indicator : nil
        if mark != nil { indicator = nil }
        let separator = utteranceSeparator.removeValue(forKey: gen) ?? ""
        guard !quitting else { keeper.abandon(generation: gen); return }
        let (outcome, focusSnapshot) = indicatorDecision(mark, generation: gen)
        var deleted = 0
        if case .replace(let n) = outcome {
            Typer.backspace(n)
            deleted = n
        }
        guard let result, case .success(let r) = result else {
            // Failed (or never ran): the indicator went only if provably ours; the audio is kept.
            var failure = "no audio"
            if case .failure(let error)? = result {
                failure = "\(error)"
                emit(.error(.engine(failure)))
            }
            if gen == ledgerGeneration { keeper.ledger(ledger, generation: gen) }
            if let capture {
                keeper.finished(generation: gen, capture: capture, streamText: "", divergence: false,
                                typedCharacters: 0, backspaces: deleted, failure: failure, focus: focusSnapshot)
            } else {
                keeper.abandon(generation: gen)
            }
            return
        }
        let text = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var typed = ""
        switch outcome {
        case .replace, .typeAfterIt:
            if !text.isEmpty { typed = separator + text }
        case .doNotType:
            if !text.isEmpty { emit(.notTyped(text)) }
        }
        if !typed.isEmpty {
            Typer.type(typed)
            onEvent(.typed(typed))
        }
        // Lengths only: transcripts never go to the system log.
        log("no streaming: \(outcome), \(text.count) chars")
        if gen == ledgerGeneration {
            if !typed.isEmpty { ledger.typed(typed, inputCount: externalInputCount()) }
            if let index = ledger.closePhrase(endSample: endSample) {
                keeper.phraseFix(PhraseFix(status: .notChecked, reason: "no streaming: the whole utterance offline"),
                                 phrase: index, generation: gen)
            }
            keeper.ledger(ledger, generation: gen)
        }
        if var kept = capture {
            kept.finishedOffline(r)
            keeper.finished(generation: gen, capture: kept, streamText: "", divergence: false,
                            typedCharacters: typed.count, backspaces: deleted, focus: focusSnapshot)
        }
        emit(.finished(text: text, divergence: nil))
    }

    /// queue: the no-streaming offline session for the model, head and dictation
    /// backend of the streaming session (made again when one of them changed).
    private func utteranceSession() throws -> OfflineTranscriber {
        guard let model, let config = currentConfig else { throw Problem.modelNotLoaded }
        if let t = utteranceTranscriber, t.model === model, t.head == config.head, t.backendName == config.backend.name {
            return t
        }
        utteranceTranscriber = nil
        let t = try WholeUtterance.transcriber(model: model, head: config.head, vadPath: config.vadModelPath,
                                               backend: config.backend)
        utteranceTranscriber = t
        return t
    }

    /// queue: make the no-streaming session now (its VAD is warmed as it is made).
    private func warmUtteranceSession() {
        guard model != nil, currentConfig != nil else { return }  // loads later and warms then
        do {
            let t = Date()
            _ = try utteranceSession()
            log(String(format: "no-streaming session ready in %.2f s", Date().timeIntervalSince(t)))
        } catch {
            log("no-streaming session failed: \(error)")
        }
    }

    // MARK: phrase fix

    /// queue: the stream closed a phrase at sample `end`; cut its audio (also
    /// when the fix is off, so the buffer stays one phrase long) and hand both
    /// to main, behind the phrase's text.
    /// `skipFix`: why the phrase is not re-checked (`FinishTail.phraseFixSkip`), nil when it is.
    private func phraseEnded(at end: Int64, skipFix: String?, generation gen: Int) {
        let pcm = audio.takePhrase(endingAt: end)
        let source = ModelRef(model: model)
        DispatchQueue.main.async {
            self.closePhrase(at: end, audio: pcm, skipFix: skipFix, source: source, generation: gen)
        }
    }

    /// The model a phrase was dictated with. Weak: a pending re-check does not
    /// keep a model alive that a switch has released.
    private struct ModelRef { weak var model: GigaAMModel? }

    /// main: closes the phrase in the ledger and starts its offline re-check.
    private func closePhrase(at end: Int64, audio pcm: [Float]?, skipFix: String?, source: ModelRef,
                             generation gen: Int) {
        guard gen == ledgerGeneration, let index = ledger.closePhrase(endSample: end) else { return }
        keeper.ledger(ledger, generation: gen)
        guard fixPhrases else {
            keeper.phraseFix(PhraseFix(status: .notChecked, reason: "phrase fix off"), phrase: index, generation: gen)
            return
        }
        // No VAD speech (its offline run hallucinates the same word, «Right.»), or
        // its finish tail was dropped (the offline run would type it again).
        if let skipFix {
            keeper.phraseFix(PhraseFix(status: .notChecked, reason: skipFix), phrase: index, generation: gen)
            return
        }
        guard let pcm else {
            log("phrase \(index) not re-checked: longer than \(Self.maxPhraseSeconds) s")
            keeper.phraseFix(PhraseFix(status: .notChecked, reason: "longer than \(Self.maxPhraseSeconds) s"),
                             phrase: index, generation: gen)
            return
        }
        phraseQueue.async { [self] in
            do {
                // A model switch queued at the end of the dictation may already have
                // replaced the model: never "correct" a phrase with another model.
                guard let (transcriber, request) = try phraseSession(for: source) else {
                    log("phrase \(index) not re-checked: the model changed")
                    recordFix(PhraseFix(status: .notChecked, reason: "the model changed"), phrase: index, generation: gen)
                    return
                }
                let r = try transcriber.transcribe(samples: pcm, hotwords: request.hotwords, language: request.language)
                DispatchQueue.main.async { self.fixPhrase(index, offline: r, generation: gen) }
            } catch {
                log("phrase \(index) re-check failed: \(error)")
                recordFix(PhraseFix(status: .failed, reason: "\(error)"), phrase: index, generation: gen)
            }
        }
    }

    /// any queue → main: a phrase outcome for the dictation's recording.
    private func recordFix(_ fix: PhraseFix, phrase: Int, generation gen: Int) {
        DispatchQueue.main.async { self.keeper.phraseFix(fix, phrase: phrase, generation: gen) }
    }

    /// main: applies the offline text of phrase `index` if the guards allow.
    /// The plan, the key events and the ledger update happen in this one main
    /// block, so no stream text can be typed in between.
    private func fixPhrase(_ index: Int, offline r: OfflineTranscript, generation gen: Int) {
        let text = r.text
        let timing = String(format: "%.1f s of audio re-checked in %.2f s", r.audioSeconds, r.wallSeconds)
        func skipped(_ reason: String) -> PhraseFix {
            PhraseFix(status: .skipped, reason: reason, offlineText: text, offlineAudioSeconds: r.audioSeconds,
                      offlineWallSeconds: r.wallSeconds)
        }
        guard !quitting else {
            keeper.phraseFix(skipped("the app quit"), phrase: index, generation: gen)
            return
        }
        guard gen == ledgerGeneration else {
            log("phrase \(index) not fixed: a new dictation has started (\(timing))")
            keeper.phraseFix(skipped("a new dictation has started"), phrase: index, generation: gen)
            return
        }
        guard fixPhrases else {
            keeper.phraseFix(skipped("phrase fix turned off"), phrase: index, generation: gen)
            return
        }
        // Secure Event Input hides the user's keystrokes from the event tap: the
        // "nothing typed in between" guard would be blind, so nothing is deleted.
        guard !FocusedText.secureInputOn else {
            log("phrase \(index) not fixed: secure input is on (\(timing))")
            keeper.phraseFix(skipped("secure input"), phrase: index, generation: gen)
            return
        }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        let guards = PhraseLedger.Guards(sameApp: front != -1 && front == ledgerPID,
                                         inputCount: externalInputCount(), maxBackspaces: Self.maxBackspaces)
        var decision = ledger.plan(phrase: index, offline: text, guards: guards)
        // Never where there is positive evidence that the Deletes would land outside
        // our text (a message list that took the stream's keystrokes, another field
        // the user moved to); when Accessibility cannot tell, the guards above decide.
        var expected = ""
        if case .edit(let edit) = decision { expected = String(ledger.screenText.suffix(edit.backspaces)) }
        let focus = phraseFocusCheck(phrase: index, expectedBeforeCaret: expected)
        if case .edit = decision, case .blocked = focus.decision { decision = .skip(.focusNotTyped) }
        var snapshot = focus.snapshot
        if case .skip(let why) = decision, why != .focusNotTyped {
            snapshot.decision = "skipped"
            snapshot.reason = why.description
        }
        defer {
            keeper.ledger(ledger, generation: gen)
            var fix = PhraseFix.decided(decision, offline: text, audioSeconds: r.audioSeconds, wallSeconds: r.wallSeconds)
            fix.focus = snapshot
            keeper.phraseFix(fix, phrase: index, generation: gen)
        }
        // Lengths and reasons only: transcripts never go to the system log.
        switch decision {
        case .skip(.unchanged):
            log("phrase \(index): offline text equals the screen (\(timing))")
        case .skip(let why):
            log("phrase \(index) not fixed: \(why) (\(timing))")
        case .edit(let edit):
            Typer.backspace(edit.backspaces)
            Typer.type(edit.text)
            ledger.apply(edit)
            log("phrase \(index) fixed: \(edit.backspaces) backspaces (\(edit.phraseBackspaces) in the phrase), "
                + "typed \(edit.text.count) chars (\(timing))")
            onEvent(.phraseFixed(screenText: ledger.screenText))
        }
    }

    /// main: PhraseFixFocus for phrase `index`, read through Accessibility now, and
    /// what it saw (for the recording). `expectedBeforeCaret`: what the Deletes would
    /// remove ("" when no edit is planned: the caret is not compared).
    private func phraseFocusCheck(phrase index: Int, expectedBeforeCaret expected: String)
    -> (decision: PhraseFixFocus.Decision, snapshot: FocusSnapshot) {
        let recorded = phraseFocus[index]
        let bundleID = NSRunningApplication(processIdentifier: ledgerPID)?.bundleIdentifier
        let current = FocusedText.focusedElement(pid: ledgerPID)
        let currentInfo = current.flatMap(FocusedText.info)
        var sameElement: Bool?
        if let a = recorded?.element, let b = current { sameElement = CFEqual(a, b) }
        // Not in a terminal: its caret is the cursor (never evidence), and reading its text
        // could copy the whole scrollback on the main thread.
        let matches = !expected.isEmpty && !TerminalApps.contains(bundleID)
            ? current.flatMap { FocusedText.textBeforeCaretEnds(with: expected, in: $0) } : nil
        let decision = PhraseFixFocus.decide(.init(bundleID: bundleID, recorded: recorded?.info, current: currentInfo,
                                                   sameElement: sameElement, textBeforeCaretMatches: matches))
        let snapshot: FocusSnapshot
        switch decision {
        case .allowed:
            snapshot = FocusSnapshot(bundleId: bundleID, current: currentInfo, textReadable: matches != nil,
                                     caretMatchesTyped: matches, typedInto: recorded?.info, sameElement: sameElement,
                                     decision: "allowed", reason: nil)
        case .blocked(let why):
            snapshot = FocusSnapshot(bundleId: bundleID, current: currentInfo, textReadable: matches != nil,
                                     caretMatchesTyped: matches, typedInto: recorded?.info, sameElement: sameElement,
                                     decision: "blocked", reason: why)
        }
        return (decision, snapshot)
    }

    /// phraseQueue: the offline session for phrase re-checks, for the stream's
    /// current model and head, and the request options to use. Created inside
    /// `queue.sync`, as the file transcriber is: the model and the settings are `queue`'s.
    /// nil when `source` is given and is no longer the loaded model.
    private func phraseSession(for source: ModelRef? = nil) throws -> (OfflineTranscriber, (hotwords: String, language: String))? {
        let current = phraseTranscriber
        var keep = true
        let session: (OfflineTranscriber, (hotwords: String, language: String))? = try queue.sync {
            keep = !utteranceWanted  // no streaming now: a last fix uses it once, it is not kept
            // The settings, not the streaming session: a switch to "no streaming" right
            // after a dictation releases that session before its last phrase is fixed.
            guard let model, let config = currentConfig else { throw Problem.modelNotLoaded }
            if let source, source.model !== model { return nil }
            let head = config.head
            let request = (hotwords: self.hotwords, language: self.language)
            if let current, current.head == head, current.model === model { return (current, request) }
            // No VAD chunking: a phrase is at most maxPhraseSeconds and is
            // decoded in one piece, with its own edges. On Metal whatever the
            // dictation runs on: faster for such phrases (DictationOfflineBackend).
            let created = try OfflineTranscriber(model: model, head: head, vadModelPath: nil,
                                                 backend: Backend(name: DictationOfflineBackend.phraseFix))
            return (created, request)
        }
        if let session { phraseTranscriber = keep ? session.0 : nil }
        return session
    }

    /// phraseQueue: create the phrase session and run it once on silence.
    private func warmPhraseSession() {
        guard queue.sync(execute: { model != nil && engine != nil }) else { return }  // loads later and warms then
        do {
            let t = Date()
            guard let (transcriber, _) = try phraseSession() else { return }
            _ = try transcriber.transcribe(samples: [Float](repeating: 0, count: StreamingEngine.sampleRate))
            log(String(format: "phrase-fix session ready in %.2f s", Date().timeIntervalSince(t)))
        } catch {
            log("phrase-fix session warm-up failed: \(error)")
        }
    }

    private func emit(_ event: Event) {
        DispatchQueue.main.async { self.onEvent(event) }
    }

    // MARK: recordings

    /// main: the dictation's capture is complete; the keeper writes it.
    private func recordingFinished(_ gen: Int, capture: DictationCapture, streamText: String, divergence: Bool) {
        if gen == ledgerGeneration { keeper.ledger(ledger, generation: gen) }
        keeper.finished(generation: gen, capture: capture, streamText: streamText, divergence: divergence)
    }

    /// queue: the dictation failed; its recording is not kept.
    private func dropCapture(generation gen: Int) {
        guard recordingCapture != nil else { return }
        recordingCapture = nil
        DispatchQueue.main.async { self.keeper.abandon(generation: gen) }
    }

    /// The catalog entry of a model file ("custom" for any other GGUF).
    static func modelInfo(_ path: URL) -> RecordingRecord.ModelInfo {
        if let spec = ModelCatalog.all.first(where: { ModelStore.modelURL($0) == path }) { return .init(spec) }
        return .init(id: "custom", displayName: path.lastPathComponent, fileName: path.lastPathComponent, sha256: nil)
    }

    /// The loaded model when it is the file at `url` (a re-transcription shares it
    /// instead of loading a second copy), read on the engine queue.
    func loadedModel(at url: URL) -> GigaAMModel? {
        queue.sync { model?.path == url ? model : nil }
    }

    /// Runs `body` on the engine queue: sessions on the shared model are created
    /// there, as the phrase and file sessions are. Never call it from main.
    func onEngineQueue<T>(_ body: () throws -> T) rethrows -> T {
        dispatchPrecondition(condition: .notOnQueue(.main))
        return try queue.sync(execute: body)
    }

    // MARK: offline file transcription

    /// What "Transcribe a file…" is doing now.
    enum FileStage { case transcribing, findingSpeakers }

    /// A transcribed file, with speakers when they were asked for.
    struct FileTranscription {
        var transcript: OfflineTranscript
        var diarization: Diarization?
        /// The words attributed to the voices (nil without diarization).
        var speakers: SpeakerTranscript?
        /// Diarization was asked for but failed; the transcript is still there.
        var speakersError: String?
    }

    /// Decodes and transcribes a file off the dictation queue. The offline
    /// session is created on `queue` (it shares the model) and run on its own
    /// queue so a long file does not block dictation.
    /// It uses the model loaded now (the selected one) and the language hint it
    /// was given for it.
    ///
    /// `diarizationModel`: when given, the file is diarized after it is
    /// transcribed (Nemotron 3 Diarization, its own model and session on the same
    /// offline queue — one after the other, never at once) and the words are
    /// attributed to the voices. A failed diarization keeps the transcript.
    func transcribeFile(_ url: URL, head: String, hotwords: String, language: String, vadPath: String?,
                        diarizationModel: URL? = nil, stage: @escaping (FileStage) -> Void = { _ in },
                        completion: @escaping (Result<FileTranscription, Error>) -> Void) {
        offlineQueue.async { [self] in
            let result = Result<FileTranscription, Error> {
                DispatchQueue.main.async { stage(.transcribing) }
                let samples = try AudioFileDecoder.decode(url: url)
                guard !samples.isEmpty else { throw Problem.noAudio }
                let transcriber: OfflineTranscriber = try queue.sync {
                    guard let model else { throw Problem.modelNotLoaded }
                    if let offline, offline.head == head, offline.model === model { return offline }
                    let t = try OfflineTranscriber(model: model, head: head, vadModelPath: vadPath)
                    offline = t
                    return t
                }
                let transcript = try transcriber.transcribe(samples: samples, hotwords: hotwords, language: language)
                var out = FileTranscription(transcript: transcript)
                guard let diarizationModel else { return out }
                // Quitting: no new model now (AudioCppHandles is closed; this would only fail).
                guard !AudioCppHandles.shared.isClosed else {
                    out.speakersError = "the app is quitting"
                    return out
                }
                DispatchQueue.main.async { stage(.findingSpeakers) }
                do {
                    let diarizer = try loadedDiarizer(at: diarizationModel)
                    let d = try diarizer.diarize(samples: samples)
                    out.diarization = d
                    out.speakers = transcript.speakers(d)
                    log(String(format: "diarization: %d turns, %d voices, %.1f s for %.1f s of audio",
                               d.turns.count, d.voices.count, d.wallSeconds, d.audioSeconds))
                } catch {
                    log("diarization failed: \(error)")
                    out.speakersError = "\(error)"
                }
                return out
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    // offlineQueue-confined: loaded on the first file with speakers, kept until
    // "Speakers" is switched off.
    private var diarizer: Diarizer?

    /// offlineQueue
    private func loadedDiarizer(at url: URL) throws -> Diarizer {
        if let diarizer, diarizer.path == url { return diarizer }
        diarizer = nil
        let d = try Diarizer(path: url, backend: Backend(name: "metal"))
        log(String(format: "diarization model loaded in %.2f s", d.loadSeconds))
        diarizer = d
        return d
    }

    /// Frees the diarization model ("Speakers" switched off). A file being
    /// diarized now keeps it until it returns.
    func releaseDiarizer() {
        offlineQueue.async { [self] in
            if diarizer != nil { log("diarization model unloaded") }
            diarizer = nil
        }
    }
}
