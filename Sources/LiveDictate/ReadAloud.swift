import AVFoundation
import AppKit
import LiveDictateCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Model

/// What Read aloud tells the user, kept as values so a language switch re-renders it.
enum ReadAloudProblem: Equatable {
    case nothingToSpeak
    case modelMissing
    /// The C API's message (model load, session creation, a run), shown as is.
    case engine(String)
    /// Playback (AVAudioEngine).
    case audio(String)

    var text: String {
        switch self {
        case .nothingToSpeak: return L10n.tr("speech.error.nothing")
        case .modelMissing: return L10n.tr("speech.error.modelMissing")
        case .engine(let d): return L10n.tr("speech.error.engine", d)
        case .audio(let d): return L10n.tr("speech.error.audio", d)
        }
    }
}

/// A document that could not be opened.
enum ReadAloudOpenProblem: Equatable {
    case notUTF8(String)
    case unreadable(String, String)
    case unsupported(String)
    case folder(String)

    var text: String {
        switch self {
        case .notUTF8(let name): return L10n.tr("speech.open.notUTF8", name)
        case .unreadable(let name, let why): return L10n.tr("speech.open.failed", name, why)
        case .unsupported(let name): return L10n.tr("speech.open.unsupported", name)
        case .folder(let name): return L10n.tr("speech.open.folder", name)
        }
    }
}

/// "Read aloud": the text, the synthesis queue and the playback. Main-thread
/// state; the model (GigaEdge TTS, `SpeechSynthesizer`), the sentence splitting
/// and document reading run off the main thread.
///
/// A run splits the text into sentences (SentenceSplitter) and synthesizes them
/// one request each on `queue` (one session, reused); each is scheduled on the
/// player as soon as it is ready, so the first sentence plays while the rest are
/// synthesized. Synthesis stays at most `aheadSeconds` ahead of playback (a
/// paused or slow playback holds it). The run's audio, with the pauses, is
/// spooled to a temporary file for Save (`SampleSpool`), not kept in memory; it
/// is deleted by the next run, by closing the window and at quit. Stop cancels
/// both: playback at once, synthesis after the request in flight (a request
/// cannot be interrupted; sentences are capped at 300 characters).
final class ReadAloudModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        /// The text is split and the model loaded with its session (first run, or after a release).
        case loading
        case speaking
        case finished
        case stopped
        case failed(ReadAloudProblem)
    }

    enum SaveState: Equatable {
        case saving
        case saved(String)
        case failed(String)
    }

    /// How far synthesis may run ahead of playback.
    static let aheadSeconds = 60

    @Published var text = ""
    /// Speak the text as Markdown (MarkdownSpeech): its structure in words, code
    /// skipped. Set when a document is opened (on for .md / .markdown, off
    /// otherwise), else as the checkbox left it; not a setting. The editor always
    /// shows the text as it is: only what is spoken is converted.
    @Published var markdown = false
    /// The document the text came from (nil for typed or pasted text).
    @Published private(set) var documentName: String?
    @Published private(set) var openProblem: ReadAloudOpenProblem?
    /// A document is being read.
    @Published private(set) var opening = false
    @Published private(set) var phase: Phase = .idle
    /// The run's sentences.
    @Published private(set) var pieces: [String] = []
    /// Sentences done (synthesized or skipped).
    @Published private(set) var synthesized = 0
    /// Scheduled sentences that finished playing.
    @Published private(set) var played = 0
    @Published private(set) var paused = false
    /// Sentences the model refused (nothing to speak in them), with the last reason.
    @Published private(set) var skipped = 0
    @Published private(set) var lastSkip: String?
    /// Summed `session_run` time and the speech it produced (without the pauses).
    @Published private(set) var synthesisWall = 0.0
    @Published private(set) var synthesisSpeech = 0.0
    @Published private(set) var loadTimes: LoadTimes?
    /// Seconds of audio spooled for Save (with the pauses).
    @Published private(set) var audioSeconds = 0.0
    @Published private(set) var saveState: SaveState?
    /// Runs whose loop is still on `queue` (a stopped run finishes its request in flight).
    @Published private(set) var busyRuns = 0

    var isSynthesizing: Bool { busyRuns > 0 }
    var isActive: Bool { phase == .loading || phase == .speaking }
    var hasAudio: Bool { audioSeconds > 0 }
    /// Played and skipped sentences of the run, 0…1.
    var progress: Double { pieces.isEmpty ? 0 : min(1, Double(played + skipped) / Double(pieces.count)) }

    /// The sentence playing now (index into `pieces`), nil while waiting for synthesis.
    var currentPiece: Int? { played < scheduledPieces.count ? scheduledPieces[played] : nil }

    private let queue = DispatchQueue(label: "io.github.amx-community.live-dictate.tts", qos: .userInitiated)
    /// queue-confined
    private var synthesizer: SpeechSynthesizer?
    private let token = RunToken()
    private var generation = 0
    /// The piece index of each buffer scheduled in this run, in order.
    private var scheduledPieces: [Int] = []
    private var synthesisDone = false
    private let player = SpeechPlayer()
    /// The current run's audio (or the last run's, for Save).
    private var spool: SampleSpool?
    /// Changes whenever `spool` is replaced or discarded: a Save of older audio
    /// does not report over a newer run.
    private var audioGeneration = 0
    private var ahead: PlaybackAhead?
    private var openGeneration = 0
    /// The Save being written now (set and cleared on its background thread).
    private let saving = SaveSlot()

    /// `cleanLeftovers: false` for the README screenshots: the temporary folder is
    /// shared with a running copy of the app, whose audio must not be removed.
    init(cleanLeftovers: Bool = true) {
        if cleanLeftovers { SampleSpool.removeLeftovers() }  // a run's audio left by a copy of the app that was killed
    }

    /// The README screenshots only (`Screenshots`): a document open and a run in
    /// progress, without a model or audio. Never called by the app.
    func stageForScreenshot(text: String, documentName: String, markdown: Bool, pieces: [String],
                            synthesized: Int, played: Int, wall: Double, speech: Double) {
        self.text = text
        self.documentName = documentName
        self.markdown = markdown
        self.pieces = pieces
        scheduledPieces = Array(0..<synthesized)
        self.synthesized = synthesized
        self.played = played
        synthesisWall = wall
        synthesisSpeech = speech
        audioSeconds = speech
        loadTimes = LoadTimes(load: 0.68, session: 0.71)
        phase = .speaking
    }

    // MARK: text

    /// Reads the document off the main thread; the text replaces the editor's.
    func open(_ url: URL) {
        openGeneration += 1
        let g = openGeneration
        opening = true
        openProblem = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try DocumentText.read(url) }
            DispatchQueue.main.async { [self] in
                guard g == openGeneration else { return }
                opening = false
                switch result {
                case .success(let t):
                    text = t
                    documentName = url.lastPathComponent
                    markdown = MarkdownSpeech.isMarkdownFile(url.path)
                case .failure(DocumentText.Failure.notUTF8(let name)):
                    openProblem = .notUTF8(name)
                case .failure(DocumentText.Failure.unsupported(let name)):
                    openProblem = .unsupported(name)
                case .failure(DocumentText.Failure.folder(let name)):
                    openProblem = .folder(name)
                case .failure(DocumentText.Failure.unreadable(let name, let why)):
                    openProblem = .unreadable(name, why)
                case .failure(let error):
                    openProblem = .unreadable(url.lastPathComponent, (error as NSError).localizedDescription)
                }
            }
        }
    }

    /// The text was edited by hand: it no longer is the document's.
    func textEdited() {
        if openProblem != nil { openProblem = nil }
    }

    // MARK: run

    func speak(voice: SpeechVoice) {
        stop()
        saveState = nil
        guard ModelStore.isInstalled(ModelCatalog.speech) else { phase = .failed(.modelMissing); return }
        let modelURL = ModelStore.modelURL(ModelCatalog.speech)
        let textData = ModelStore.speechTextDataURL()
        discardAudio()
        let runSpool: SampleSpool
        do {
            runSpool = try SampleSpool(sampleRate: SpeechSynthesizer.sampleRate)
        } catch {
            phase = .failed(.audio(describe(error)))
            return
        }
        spool = runSpool
        let limiter = PlaybackAhead(limitSamples: Self.aheadSeconds * SpeechSynthesizer.sampleRate)
        ahead = limiter
        generation += 1
        let gen = generation
        token.set(gen)
        let text = self.text
        let markdown = self.markdown
        pieces = []
        synthesized = 0
        played = 0
        scheduledPieces = []
        skipped = 0
        lastSkip = nil
        paused = false
        synthesisWall = 0
        synthesisSpeech = 0
        synthesisDone = false
        phase = .loading
        busyRuns += 1
        queue.async { [self] in
            run(text, markdown: markdown, voice: voice, model: modelURL, textData: textData, spool: runSpool,
                ahead: limiter, generation: gen)
            DispatchQueue.main.async { self.runEnded(gen) }
        }
    }

    /// Stops playback now and the synthesis after its request in flight. The audio
    /// made so far stays for Save.
    func stop() {
        guard isActive else { return }
        generation += 1
        token.set(generation)
        ahead?.cancel()
        player.stop()
        paused = false
        phase = .stopped
        audioSeconds = spool?.seconds ?? 0
    }

    func togglePause() {
        guard phase == .speaking else { return }
        if paused { player.resume() } else { player.pause() }
        paused.toggle()
    }

    /// Frees the model (its file is being deleted, or the window closed). A run in
    /// flight keeps its own reference until its request returns.
    func releaseSynthesizer() {
        queue.async { [self] in synthesizer = nil }
    }

    /// The app quits: reading stops (the synthesis after its request in flight), a
    /// Save still being written leaves no temporary file behind (its target is not
    /// touched), and the run's audio is deleted.
    func appWillTerminate() {
        stop()
        player.shutdown()
        saving.abandon()
        discardAudio()
    }

    /// Deletes the run's spooled audio (a new run, the window closed, the app quits).
    func discardAudio() {
        spool?.discard()
        spool = nil
        audioGeneration += 1
        audioSeconds = 0
    }

    /// The window closed: stop, free the model, the audio device and the run's
    /// audio; the text stays.
    func windowClosed() {
        stop()
        player.shutdown()
        releaseSynthesizer()
        discardAudio()
        saveState = nil
    }

    // MARK: queue

    private func loadedSynthesizer(model: URL, textData: URL) throws -> SpeechSynthesizer {
        if let s = synthesizer, s.path == model, s.textDataPath == textData { return s }
        synthesizer = nil
        let s = try SpeechSynthesizer(path: model, textDataPath: textData, backend: Backend(name: "metal"))
        log(String(format: "read aloud: model %.2f s, session %.2f s (metal)", s.loadSeconds, s.sessionSeconds))
        synthesizer = s
        return s
    }

    private func run(_ text: String, markdown: Bool, voice: SpeechVoice, model: URL, textData: URL, spool: SampleSpool,
                     ahead: PlaybackAhead, generation gen: Int) {
        guard token.isCurrent(gen) else { return }
        // Here, not on the main thread: a book takes seconds. The sentences counted
        // ("sentence i of n") are those of the spoken (converted) text.
        let split = SentenceSplitter.split(markdown ? MarkdownSpeech.speakableTextOnLargeStack(text) : text)
        guard !split.isEmpty else {
            DispatchQueue.main.async { self.fail(.nothingToSpeak, generation: gen) }
            return
        }
        log("read aloud: \(split.count) sentences, \(voice.rawValue)")
        DispatchQueue.main.async { self.prepared(split.map(\.text), generation: gen) }
        let synth: SpeechSynthesizer
        do {
            synth = try loadedSynthesizer(model: model, textData: textData)
        } catch {
            log("read aloud: \(error)")
            DispatchQueue.main.async { self.fail(.engine("\(error)"), generation: gen) }
            return
        }
        let times = LoadTimes(load: synth.loadSeconds, session: synth.sessionSeconds)
        DispatchQueue.main.async { self.started(times, generation: gen) }
        guard token.isCurrent(gen) else { return }  // stopped while the model loaded
        do {
            try synth.speak(split, voice: voice) { spoken in
                guard token.isCurrent(gen) else { return false }
                if let e = spoken.refused {
                    log("read aloud: sentence \(spoken.index + 1) skipped: \(e)")
                    DispatchQueue.main.async {
                        self.skip(spoken.index, reason: e.detail.isEmpty ? e.description : e.detail, generation: gen)
                    }
                    return true
                }
                do {
                    try spool.append(spoken.samples)
                } catch {
                    DispatchQueue.main.async { self.fail(.audio(describe(error)), generation: gen) }
                    return false
                }
                ahead.add(spoken.samples.count)
                DispatchQueue.main.async {
                    self.append(spoken, ahead: ahead, generation: gen)
                }
                // At most `aheadSeconds` ahead of playback; Stop wakes it.
                return ahead.waitForRoom() && token.isCurrent(gen)
            }
        } catch {
            log("read aloud: \(error)")
            synthesizer = nil  // a failed run may have left the session unusable: the next run creates it anew
            DispatchQueue.main.async { self.fail(.engine("\(error)"), generation: gen) }
        }
    }

    // MARK: main

    private func prepared(_ texts: [String], generation gen: Int) {
        guard gen == generation else { return }
        pieces = texts
    }

    private func started(_ times: LoadTimes, generation gen: Int) {
        guard gen == generation, phase == .loading else { return }
        loadTimes = times
        phase = .speaking
    }

    private func append(_ spoken: SpokenPiece, ahead: PlaybackAhead, generation gen: Int) {
        let n = spoken.samples.count
        guard gen == generation, phase == .speaking else { ahead.played(n); return }
        guard spoken.sampleRate == SpeechSynthesizer.sampleRate else {
            ahead.played(n)
            fail(.audio("sample rate \(spoken.sampleRate) Hz, expected \(SpeechSynthesizer.sampleRate)"), generation: gen)
            return
        }
        audioSeconds = spool?.seconds ?? 0
        synthesisWall += spoken.wallSeconds
        synthesisSpeech += spoken.speechSeconds
        synthesized = spoken.index + 1
        do {
            try player.schedule(spoken.samples, sampleRate: spoken.sampleRate) { [weak self] in
                ahead.played(n)
                DispatchQueue.main.async { self?.playedOne(generation: gen) }
            }
            scheduledPieces.append(spoken.index)
        } catch {
            ahead.played(n)
            fail(.audio(describe(error)), generation: gen)
        }
    }

    private func skip(_ piece: Int, reason: String, generation gen: Int) {
        guard gen == generation, phase == .speaking else { return }
        skipped += 1
        lastSkip = reason
        synthesized = piece + 1
        checkFinished()
    }

    private func playedOne(generation gen: Int) {
        guard gen == generation, phase == .speaking else { return }
        played += 1
        checkFinished()
    }

    private func runEnded(_ gen: Int) {
        busyRuns -= 1
        guard gen == generation else { return }
        synthesisDone = true
        audioSeconds = spool?.seconds ?? 0
        checkFinished()
    }

    private func checkFinished() {
        guard phase == .speaking, synthesisDone, played >= scheduledPieces.count else { return }
        phase = .finished
        player.stop()
    }

    private func fail(_ problem: ReadAloudProblem, generation gen: Int) {
        guard gen == generation else { return }
        generation += 1
        token.set(generation)
        ahead?.cancel()
        player.stop()
        paused = false
        phase = .failed(problem)
        audioSeconds = spool?.seconds ?? 0
    }

    // MARK: save

    /// Writes the run's audio so far (all of it once the run is done), from the
    /// spool, off the main thread; the target is replaced only once it is complete.
    func save(to url: URL, format: SpeechAudioFile.Format) {
        guard let spool else { return }
        let reader: SampleSpool.Reader
        do {
            reader = try spool.reader()
        } catch {
            saveState = .failed(describe(error))
            return
        }
        let g = audioGeneration
        saveState = .saving
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result<Void, Error> {
                let writer = try SpeechAudioFileWriter(url: url, format: format, sampleRate: reader.sampleRate)
                self.saving.set(writer)
                defer { self.saving.set(nil) }
                do {
                    try reader.copy(to: writer)
                    try writer.finish()
                } catch {
                    writer.cancel()
                    throw error
                }
            }
            if case .failure(let e) = result { log("read aloud: save failed: \(e)") }
            reader.close()
            DispatchQueue.main.async {
                guard g == self.audioGeneration else { return }  // a newer run's status is not overwritten
                switch result {
                case .success: self.saveState = .saved(url.lastPathComponent)
                case .failure(let e): self.saveState = .failed(describe(e))
                }
            }
        }
    }
}

/// An error's text for the UI: our own messages as they are, the system's localized.
private func describe(_ error: Error) -> String {
    (error as? ConfigError)?.description ?? (error as NSError).localizedDescription
}

/// The writer of the Save in progress, for `appWillTerminate`.
private final class SaveSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var writer: SpeechAudioFileWriter?
    func set(_ w: SpeechAudioFileWriter?) { lock.lock(); writer = w; lock.unlock() }
    func abandon() { lock.lock(); let w = writer; lock.unlock(); w?.abandon() }
}

/// The current run's generation, read by the synthesis loop on its queue.
private final class RunToken: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    func set(_ generation: Int) { lock.lock(); current = generation; lock.unlock() }
    func isCurrent(_ generation: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return current == generation }
}

// MARK: - Window

struct ReadAloudView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var settings: AppSettings
    @ObservedObject var model: ReadAloudModel
    @State private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            dropZone
            if let problem = model.openProblem {
                Text(problem.text).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            ZStack(alignment: .topLeading) {
                TextEditor(text: Binding(get: { model.text }, set: { model.text = $0; model.textEdited() }))
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.3)))
                if model.text.isEmpty {
                    Text(L10n.tr("speech.placeholder"))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .allowsHitTesting(false)
                }
            }
            .frame(minHeight: 180)
            if !app.speechInstalled {
                SpeechModelStatus(app: app)
            }
            controls
            status
        }
        .padding(16)
        .frame(minWidth: 620, minHeight: 520)
    }

    private var dropZone: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8]))
                .foregroundStyle(targeted ? Color.accentColor : .secondary)
            HStack(spacing: 10) {
                Image(systemName: "doc.text").font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("speech.drop"))
                    if let name = model.documentName {
                        Text(L10n.tr("speech.document", name)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if model.opening { ProgressView().controlSize(.small) }
                Button(L10n.tr("speech.open")) { choose() }
                    .disabled(model.opening)
            }
            .padding(.horizontal, 14)
        }
        .frame(height: 64)
        .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { DispatchQueue.main.async { model.open(url) } }
            }
            return true
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            if model.isActive {
                Button(L10n.tr("speech.stop")) { model.stop() }
                    .keyboardShortcut(".", modifiers: .command)
                Button(L10n.tr(model.paused ? "speech.resume" : "speech.pause")) { model.togglePause() }
                    .disabled(model.phase != .speaking)
            } else {
                Button(L10n.tr("speech.speak")) { model.speak(voice: settings.speechVoice) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(!app.speechInstalled || model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Toggle(L10n.tr("speech.markdown"), isOn: $model.markdown)
                .toggleStyle(.checkbox)
                .help(L10n.tr("speech.markdown.help"))
            Picker(L10n.tr("speech.voice"), selection: $settings.speechVoice) {
                Text(L10n.tr("speech.voice.female")).tag(SpeechVoice.female)
                Text(L10n.tr("speech.voice.male")).tag(SpeechVoice.male)
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .id(L10n.language)  // the segments keep their first labels otherwise
            .help(L10n.tr("speech.voice.note"))
            Spacer()
            Button(L10n.tr("speech.saveM4A")) { save(.m4a) }
                .disabled(!model.hasAudio || model.saveState == .saving)
            Button(L10n.tr("speech.saveWAV")) { save(.wav) }
                .disabled(!model.hasAudio || model.saveState == .saving)
        }
    }

    @ViewBuilder
    private var status: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch model.phase {
            case .idle:
                Text(L10n.tr("speech.idle")).foregroundStyle(.secondary)
            case .loading:
                ProgressView(L10n.tr("speech.loading")).progressViewStyle(.linear)
            case .speaking:
                ProgressView(value: model.progress)
                HStack {
                    Text(progressLine)
                    Spacer()
                    Text(L10n.tr("speech.synthesized", model.synthesized, model.pieces.count))
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
                if let i = model.currentPiece, i < model.pieces.count {
                    Text(model.pieces[i]).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                        .textSelection(.enabled)
                }
            case .finished:
                Text(L10n.tr(L10n.plural(model.pieces.count, one: "speech.finished.one", few: "speech.finished.few",
                                         many: "speech.finished.many"), model.pieces.count))
            case .stopped:
                Text(L10n.tr("speech.stopped")).foregroundStyle(.secondary)
            case .failed(let problem):
                Text(problem.text).foregroundStyle(.red).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.skipped > 0 {
                Text(L10n.tr(L10n.plural(model.skipped, one: "speech.skipped.one", few: "speech.skipped.few",
                                         many: "speech.skipped.many"), model.skipped, model.lastSkip ?? ""))
                    .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            if model.synthesisSpeech > 0 {
                Text(statsLine).font(.caption).foregroundStyle(.secondary)
            }
            if let save = model.saveState {
                switch save {
                case .saving: Text(L10n.tr("speech.saving")).font(.caption).foregroundStyle(.secondary)
                case .saved(let name): Text(L10n.tr("speech.saved", name)).font(.caption).foregroundStyle(.secondary)
                case .failed(let why): Text(L10n.tr("speech.saveFailed", why)).font(.caption).foregroundStyle(.red)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var progressLine: String {
        let n = model.pieces.count
        if model.paused, let i = model.currentPiece { return L10n.tr("speech.paused", i + 1, n) }
        if let i = model.currentPiece { return L10n.tr("speech.playing", i + 1, n) }
        return L10n.tr("speech.waiting", min(model.synthesized + 1, n), n)
    }

    private var statsLine: String {
        var line = L10n.tr("speech.stats", model.synthesisWall, model.synthesisSpeech,
                           model.synthesisWall / max(model.synthesisSpeech, 0.001))
        if let t = model.loadTimes { line += " · " + t.text }
        return line
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = DocumentText.fileExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { model.open(url) }
    }

    private func save(_ format: SpeechAudioFile.Format) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format == .m4a ? .mpeg4Audio : .wav]
        let base = model.documentName.map { ($0 as NSString).deletingPathExtension } ?? L10n.tr("speech.defaultName")
        panel.nameFieldStringValue = base + "." + format.fileExtension
        if panel.runModal() == .OK, let url = panel.url { model.save(to: url, format: format) }
    }
}

/// The speech model's state with its Download / Cancel button and progress, in
/// the Read aloud window while the model is missing (Settings › Models has the
/// same row with Delete).
struct SpeechModelStatus: View {
    @ObservedObject var app: AppModel
    private let model = ModelCatalog.speech

    var body: some View {
        let downloading = app.download?.model == model
        let failure = app.downloadFailures[model.id].map(localizedDownloadError)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(stateText(downloading: downloading, failure: failure))
                    .font(.caption)
                    .foregroundStyle(failure != nil && !downloading ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if downloading {
                    Button(L10n.tr("model.cancel")) { app.cancelDownload(model) }
                } else if !app.speechInstalled {
                    Button(L10n.tr("model.download")) { app.download(model) }
                        .disabled(app.download != nil)
                        .help(app.download != nil ? L10n.tr("settings.models.oneAtATime") : "")
                }
            }
            if downloading, let d = app.download {
                ProgressView(value: d.progress)
            }
        }
    }

    private func stateText(downloading: Bool, failure: String?) -> String {
        if downloading, let d = app.download { return L10n.tr("model.state.downloading", Int(d.progress * 100)) }
        if let failure { return L10n.tr("model.state.failed", failure) }
        let partial = Int(app.partialProgress(model) * 100)
        return partial > 0 ? L10n.tr("model.state.partial", partial) : L10n.tr("model.speech.notInstalled", model.megabytes)
    }
}
