import AVFoundation
import AppKit
import Combine
import LiveDictateCore
import Foundation

enum AppStatus: Equatable {
    /// The selected model is not on disk: dictation is refused (never served by the other model).
    case modelMissing(ModelSpec)
    case loading
    case ready
    case recording
    /// A no-streaming dictation's whole utterance is being recognized (key released, text not typed yet).
    case recognizing
    /// Shown in the UI language of the moment it is read.
    case error(Problem)

    var label: String {
        switch self {
        case .modelMissing(let m): return L10n.tr("status.modelMissing", m.displayName)
        case .loading: return L10n.tr("status.loading")
        case .ready: return L10n.tr("status.ready")
        case .recording: return L10n.tr("status.recording")
        case .recognizing: return L10n.tr("status.recognizing")
        case .error(let p): return L10n.tr("status.error", p.text)
        }
    }

    /// English, for the log.
    var logLabel: String {
        switch self {
        case .modelMissing(let m): return "\(m.id) is not downloaded"
        case .loading: return "loading"
        case .ready: return "ready"
        case .recording: return "recording"
        case .recognizing: return "recognizing"
        case .error: return "error"
        }
    }

    var symbol: String {
        switch self {
        case .modelMissing: return "arrow.down.circle"
        case .loading: return "hourglass"
        case .ready: return "mic"
        case .recording: return "mic.fill"
        case .recognizing: return "ellipsis.circle"
        case .error: return "exclamationmark.triangle"
        }
    }
}

/// How long the model and its session took to load, for the menu.
struct LoadTimes: Equatable {
    var load: Double
    var session: Double
    var text: String { L10n.tr("menu.loadInfo", load, session) }
}

/// The one model download in progress (downloads run one at a time).
struct DownloadState: Equatable {
    var model: ModelSpec
    var progress: Double  // 0…1
}

/// App state and orchestration. Mutated on the main thread only. What it tells
/// the user is kept as values (Problem, LoadTimes, errors), never as localized
/// strings, so the views render it in the interface language of the moment.
final class AppModel: ObservableObject {
    @Published private(set) var status: AppStatus = .loading
    @Published private(set) var lastError: Problem?
    @Published private(set) var lastTranscript = ""
    @Published private(set) var microphone = Permissions.microphone
    @Published private(set) var accessibility = Permissions.accessibility
    @Published private(set) var hotkeyActive = false
    @Published private(set) var loadTimes: LoadTimes?
    /// Catalog ids of the recognition models on disk (the diarizer is not one of them).
    @Published private(set) var installed = ModelStore.installedIDs()
    /// The diarization model ("Speakers" in Transcribe a File) is on disk.
    @Published private(set) var diarizationInstalled = ModelStore.isInstalled(ModelCatalog.diarization)
    /// The speech model ("Read aloud") and its dictionaries are on disk.
    @Published private(set) var speechInstalled = ModelStore.isInstalled(ModelCatalog.speech)
    @Published private(set) var download: DownloadState?
    /// The last failed download per model id (`localizedDownloadError` shows it), until it is retried.
    @Published private(set) var downloadFailures: [String: Error] = [:]
    /// A Delete that failed, per model id (the file system's message), until the next try.
    @Published private(set) var deleteFailures: [String: String] = [:]

    let settings: AppSettings
    let controller: DictationController
    /// Kept recordings (Settings › Recordings) and the "My Recordings" window's state.
    let recordings: RecordingStore
    let library: RecordingLibrary
    /// "Read aloud": its text, synthesis queue and playback.
    let readAloud: ReadAloudModel
    private let hotkeys: HotkeyMonitor
    private var downloader: ModelPackageDownloader?
    private var cancellables = Set<AnyCancellable>()
    private var pollTimer: Timer?
    /// The selection changed during a dictation: switch when it stops.
    private var pendingModelSwitch = false
    /// The app quits (`prepareToQuit`): nothing starts, loads or switches any more.
    private var quitting = false
    let vadPath = BundledResources.vadPath()

    /// The app passes nothing. The README screenshots (`Screenshots`) pass settings
    /// in their own defaults domain, a store of invented recordings and a Read
    /// Aloud model that leaves the temporary folder alone; `launch()` is never
    /// called for them, so no hotkey tap, timer or model load starts.
    init(settings: AppSettings = AppSettings(), store: RecordingStore = RecordingStore(),
         readAloud: ReadAloudModel = ReadAloudModel()) {
        self.settings = settings
        self.readAloud = readAloud
        store.log = { log("recordings: \($0)") }
        recordings = store
        let keeper = RecordingKeeper(store: store)
        keeper.enabled = settings.keepRecordings
        controller = DictationController(keeper: keeper)
        library = RecordingLibrary(store: store, controller: controller, vadPath: vadPath)
        // Re-read the list only while the window shows it (each read decodes every record.json).
        store.onChange = { [weak library] _ in DispatchQueue.main.async { library?.storeChanged() } }
        hotkeys = HotkeyMonitor(hotkey: settings.hotkey, mode: settings.triggerMode)
        settings.$keepRecordings.dropFirst().sink { [weak keeper] on in keeper?.enabled = on }
            .store(in: &cancellables)
        hotkeys.onPress = { [weak self] in self?.hotkeyPressed() }
        hotkeys.onRelease = { [weak self] in self?.hotkeyReleased() }
        controller.onEvent = { [weak self] in self?.handle($0) }
        controller.externalInputCount = { [weak self] in
            guard let hotkeys = self?.hotkeys, hotkeys.isRunning else { return nil }
            return hotkeys.externalInputCount
        }
        controller.fixPhrases = settings.fixPhrases
        controller.streamingDictation = settings.streamingDictation
        settings.$streamingDictation.dropFirst().removeDuplicates()
            .sink { [weak self] on in self?.controller.streamingDictation = on }
            .store(in: &cancellables)
        settings.$fixPhrases.dropFirst().sink { [weak self] on in self?.controller.fixPhrases = on }
            .store(in: &cancellables)
        // "Speakers": the first switch-on downloads the diarization model; off frees it.
        settings.$speakers.dropFirst().removeDuplicates()
            .sink { [weak self] on in DispatchQueue.main.async { self?.speakersChanged(on) } }
            .store(in: &cancellables)

        settings.$hotkeyID.dropFirst().sink { [weak self] id in
            guard let self, !self.quitting else { return }  // quitting: the tap stays off
            // A held hold-to-talk key would never deliver its release for the old key.
            if self.controller.isRecording, self.settings.triggerMode == .hold { self.stopDictation() }
            self.hotkeys.hotkey = Hotkey(id: id)  // reinstalls the tap with the new key's event mask
            self.hotkeyActive = self.hotkeys.isRunning
        }
        .store(in: &cancellables)
        settings.$triggerMode.dropFirst().sink { [weak self] m in
            guard let self else { return }
            if self.controller.isRecording { self.stopDictation() }
            self.hotkeys.mode = m
        }.store(in: &cancellables)
        // Session-relevant settings: debounce so typing hotwords does not churn.
        Publishers.CombineLatest4(settings.$futureContextMs, settings.$endpointSilenceMs, settings.$head,
                                  settings.$hotwords)
            .dropFirst()
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.applySettings() }
            .store(in: &cancellables)
        // Where dictation runs: a new streaming session (after a dictation in progress).
        settings.$dictationBackend.dropFirst().removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.applySettings() } }
            .store(in: &cancellables)
        // The language hint is a request option: no new session, from the next dictation.
        settings.$languageHint.dropFirst()
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.applySettings() }
            .store(in: &cancellables)
        // @Published emits before the property is stored: read the settings
        // (model, streamConfig) only on the next main-queue turn.
        settings.$modelID.dropFirst().removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.selectedModelChanged() } }
            .store(in: &cancellables)

        if vadPath == nil { log("Silero VAD weights not found; endpointing disabled") }
    }

    /// Both permissions and at least one model (any): see ModelCatalog.onboardingComplete.
    var needsOnboarding: Bool {
        !ModelCatalog.onboardingComplete(microphone: microphone == .authorized, accessibility: accessibility,
                                         installed: installed)
    }

    var selectedModel: ModelSpec { settings.model }

    // MARK: lifecycle

    func launch() {
        refreshPermissions()
        refreshInstalled()
        startHotkeys()
        // Poll permissions (granted in System Settings, not in-app) and retry the
        // tap; also notice a model file that appeared or vanished.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.refreshPermissions()
            if !self.hotkeyActive { self.startHotkeys() }
            self.refreshInstalled()
            if case .modelMissing = self.status, self.installed.contains(self.selectedModel.id) {
                self.switchToSelectedModel()
            }
        }
        switchToSelectedModel()
    }

    func refreshPermissions() {
        let mic = Permissions.microphone
        if mic != microphone { microphone = mic }
        let ax = Permissions.accessibility
        if ax != accessibility { accessibility = ax }
    }

    func refreshInstalled() {
        let now = ModelStore.installedIDs()
        if now != installed { installed = now }
        let diar = ModelStore.isInstalled(ModelCatalog.diarization)
        if diar != diarizationInstalled { diarizationInstalled = diar }
        let speech = ModelStore.isInstalled(ModelCatalog.speech)
        if speech != speechInstalled { speechInstalled = speech }
    }

    private func startHotkeys() {
        guard !hotkeys.isRunning else { hotkeyActive = true; return }
        hotkeyActive = hotkeys.start()
    }

    // MARK: models

    /// Bytes of `model` already downloaded towards an install (its `.part` files and,
    /// for a model of several files, those in place), as a fraction (0 when none).
    func partialProgress(_ model: ModelSpec) -> Double {
        Double(ModelStore.partialBytes(model)) / Double(max(model.totalSize, 1))
    }

    /// Starts downloading `model` unless another download runs or it is on disk.
    func download(_ model: ModelSpec) {
        guard downloader == nil, !ModelStore.isInstalled(model) else { return }
        let d = ModelPackageDownloader(model: model)
        downloader = d
        downloadFailures[model.id] = nil
        deleteFailures[model.id] = nil
        download = DownloadState(model: model, progress: Double(d.resumeOffset) / Double(model.totalSize))
        log("downloading \(model.id) (resume from \(d.resumeOffset) bytes)")
        var lastReported = -1
        d.start(progress: { got, total in
            let permille = Int(got * 1000 / max(total, 1))
            guard permille != lastReported else { return }
            lastReported = permille
            DispatchQueue.main.async { [weak self] in
                guard let self, self.download?.model == model else { return }
                self.download?.progress = Double(permille) / 1000
            }
        }, completion: { result in
            DispatchQueue.main.async { [weak self] in self?.downloadFinished(model, result) }
        })
    }

    /// Cancels the running download (whichever model it is).
    func cancelDownload() {
        if let m = download?.model { cancelDownload(m) }
    }

    private func downloadFinished(_ model: ModelSpec, _ result: Result<URL, Error>) {
        downloader = nil
        guard !quitting else { return }
        download = nil
        refreshInstalled()
        defer { downloadDiarizationIfWanted() }
        if !ModelCatalog.all.contains(model) {  // the diarizer or the speech model: nothing to select or load
            switch result {
            case .success: log("downloaded \(model.id)")
            case .failure(DownloadError.cancelled): log("download of \(model.id) cancelled")
            case .failure(let e):
                log("download of \(model.id) failed: \(e)")
                downloadFailures[model.id] = e
            }
            return
        }
        switch result {
        case .success:
            log("downloaded \(model.id)")
            let selection = ModelCatalog.selectionAfterDownload(selectedID: settings.modelID, downloadedID: model.id,
                                                                installed: installed)
            if selection != settings.modelID {
                log("\(model.id) is the only model on disk: selected")
                settings.modelID = selection  // the $modelID sink switches
            } else if model.id == selectedModel.id {
                switch status {
                case .ready, .recording, .loading: break
                default: switchToSelectedModel()
                }
            }
        case .failure(DownloadError.cancelled):
            log("download of \(model.id) cancelled")
        case .failure(let e):
            log("download of \(model.id) failed: \(e)")
            downloadFailures[model.id] = e
        }
    }

    /// The model is on disk (recognition, diarization or speech), as last refreshed.
    func isInstalled(_ model: ModelSpec) -> Bool {
        switch model {
        case ModelCatalog.diarization: return diarizationInstalled
        case ModelCatalog.speech: return speechInstalled
        default: return installed.contains(model.id)
        }
    }

    /// One line of a model's state for Settings › Models, Permissions and
    /// Settings › Speakers; `failed` when it reports a failure.
    func modelState(_ model: ModelSpec) -> (text: String, failed: Bool) {
        if let d = download, d.model == model { return (L10n.tr("model.state.downloading", Int(d.progress * 100)), false) }
        if let failure = deleteFailures[model.id] { return (L10n.tr("model.state.deleteFailed", failure), true) }
        if isInstalled(model) { return (L10n.tr("model.state.installed"), false) }
        if let failure = downloadFailures[model.id].map(localizedDownloadError) {
            return (L10n.tr("model.state.failed", failure), true)
        }
        let partial = Int(partialProgress(model) * 100)
        return (partial > 0 ? L10n.tr("model.state.partial", partial) : L10n.tr("model.state.notInstalled"), false)
    }

    /// What deleting `model` now would take (ModelCatalog.deletion with the app's state).
    func deletion(of model: ModelSpec) -> ModelCatalog.Deletion {
        ModelCatalog.deletion(of: model, selectedID: settings.modelID, speakersOn: settings.speakers,
                              dictating: controller.isRecording || status == .recording || status == .recognizing,
                              downloadingID: download?.model.id, retranscribingID: library.job?.model.id,
                              speaking: readAloud.isSynthesizing)
    }

    /// Settings › Models › Delete…: removes the model's file and its `.part`.
    /// The selected dictation model is unloaded first and the app is left in the
    /// "selected model missing" state (never switched to the other model); the
    /// speaker model is freed and Speakers switched off; Read aloud's synthesizer
    /// is freed. Refused (with a beep) while it downloads, while a dictation
    /// records, while a recording is re-transcribed with it, or while Read aloud
    /// synthesizes with it — the pane disables the button then.
    func deleteModel(_ model: ModelSpec) {
        let plan = deletion(of: model)
        if let blocked = plan.blocked {
            NSSound.beep()
            log("delete of \(model.id) refused: \(blocked)")
            return
        }
        // The download lock first (`say --download` in another process may be fetching
        // it): refused, nothing of the plan below is applied.
        let lock: Int32
        do {
            guard let fd = try ModelStore.lockDownload(model) else {
                log("delete of \(model.id) refused: another process is downloading it")
                deleteFailures[model.id] = L10n.tr("download.busy")
                return
            }
            lock = fd
        } catch {
            log("delete of \(model.id) failed: \(error)")
            deleteFailures[model.id] = "\(error)"
            return
        }
        defer { ModelStore.unlockDownload(lock, model) }
        if plan.switchesSpeakersOff { settings.speakers = false }  // its sink frees the diarizer too
        if plan.releasesDiarizer { controller.releaseDiarizer() }
        if plan.releasesSynthesizer { readAloud.releaseSynthesizer() }
        if plan.unloadsDictationModel {
            // Queued on the engine queue before the file goes; a load in flight is
            // released after it, and its .loaded event no longer makes the app ready.
            status = .modelMissing(model)
            loadTimes = nil
            controller.unload()
        }
        do {
            try ModelStore.delete(model)
            deleteFailures[model.id] = nil
            log("deleted \(model.id)")
        } catch {
            log("delete of \(model.id) failed: \(error)")
            deleteFailures[model.id] = (error as NSError).localizedDescription
        }
        downloadFailures[model.id] = nil
        objectWillChange.send()  // a removed .part changes no published value
        refreshInstalled()
        if plan.unloadsDictationModel { switchToSelectedModel() }  // → .modelMissing, or loads it if deletion failed
    }

    // MARK: speakers (diarization)

    private func speakersChanged(_ on: Bool) {
        if on {
            // Switching it on (again) asks for the model: also a retry after a cancel or a failure.
            downloadFailures[ModelCatalog.diarization.id] = nil
            diarizationDownloadQueued = true
            downloadDiarizationIfWanted()
        } else {
            diarizationDownloadQueued = false
            controller.releaseDiarizer()
        }
    }

    /// "Speakers" was switched on in this run and its model is not on disk:
    /// download it now, or after the download that is running (downloads run one
    /// at a time). Only that switch-on queues it — never a persisted "on" at
    /// launch, a cancel, a failure or a file removed behind the app's back, so
    /// another model's download never chains a 107 MB one nobody asked for.
    private func downloadDiarizationIfWanted() {
        guard diarizationDownloadQueued else { return }
        guard settings.speakers, !diarizationInstalled, downloadFailures[ModelCatalog.diarization.id] == nil else {
            diarizationDownloadQueued = false
            return
        }
        guard downloader == nil else { return }  // still queued: downloadFinished calls again
        diarizationDownloadQueued = false
        download(ModelCatalog.diarization)
    }

    /// Speakers was switched on while another download ran: the speaker model follows it.
    private var diarizationDownloadQueued = false

    /// Starts (or retries) the diarization model download from a button.
    func downloadDiarization() {
        download(ModelCatalog.diarization)
    }

    func cancelDownload(_ model: ModelSpec) {
        if model == ModelCatalog.diarization { diarizationDownloadQueued = false }
        if download?.model == model { downloader?.cancel() }
    }

    /// Settings picked another model.
    private func selectedModelChanged() {
        if controller.isRecording || controller.isRecognizing {
            pendingModelSwitch = true
            log("model change waits for the dictation to stop")
            return
        }
        switchToSelectedModel()
    }

    /// Loads the selected model or, when it is not on disk, unloads the
    /// current one and says where to download it. Never falls back to the
    /// other model.
    private func switchToSelectedModel() {
        guard !quitting else { return }
        // A no-streaming recognition in flight: switch when its text is typed.
        if controller.isRecognizing { pendingModelSwitch = true; return }
        refreshInstalled()
        switch ModelCatalog.readiness(selectedID: settings.modelID, installed: installed) {
        case .ready(let model):
            status = .loading
            loadTimes = nil
            controller.load(modelURL: ModelStore.modelURL(model), config: settings.streamConfig(vadPath: vadPath))
        case .selectedMissing(let model, _):
            log("selected model \(model.id) is not downloaded")
            status = .modelMissing(model)
            loadTimes = nil
            controller.unload()
        }
    }

    private func applySettings() {
        controller.apply(config: settings.streamConfig(vadPath: vadPath))
    }

    // MARK: dictation

    private func hotkeyPressed() {
        switch settings.triggerMode {
        case .toggle: toggleDictation()
        case .hold: startDictation()
        }
    }

    private func hotkeyReleased() {
        if settings.triggerMode == .hold { stopDictation() }
    }

    func toggleDictation() {
        controller.isRecording ? stopDictation() : startDictation()
    }

    /// Refused with a beep unless the selected model is loaded; the menu's
    /// status line says why (for a missing model: where to download it).
    func startDictation() {
        guard !quitting else { return }
        guard !controller.isRecognizing else {  // one no-streaming recognition at a time
            NSSound.beep()
            return
        }
        guard status == .ready else {
            NSSound.beep()
            log("hotkey ignored: \(status.logLabel)")
            return
        }
        guard microphone == .authorized else {
            fail(.microphoneNotGranted)
            return
        }
        if !accessibility { fail(.accessibilityNotGranted) }
        library.stopForDictation()  // a recording playing would be heard by the microphone
        controller.start(leadingSpaceEnabled: settings.spaceBetweenDictations)
    }

    func stopDictation() {
        controller.stop()
    }

    private func handle(_ event: DictationController.Event) {
        switch event {
        case .loaded(let url, let load, let session):
            // A load the selection has since moved on from does not make it ready.
            guard status == .loading, url == ModelStore.modelURL(selectedModel) else { return }
            loadTimes = LoadTimes(load: load, session: session)
            status = .ready
        case .recording(let on):
            if on { status = .recording } else if status == .recording { status = .ready }
            if !on, pendingModelSwitch {
                pendingModelSwitch = false
                switchToSelectedModel()
            }
        case .recognizing(let on):
            // A no-streaming dictation: the key is released, its text is on its way.
            if on { status = .recognizing } else if status == .recognizing || status == .recording { status = .ready }
            if !on, pendingModelSwitch {
                pendingModelSwitch = false
                switchToSelectedModel()
            }
        case .notTyped(let text):
            // Another app came to the front: the text is shown here and kept in the recording.
            lastTranscript = text
            lastError = .notTyped(text)
        case .typed:
            break
        case .finished(let text, let divergence):
            lastTranscript = text
            if let divergence {
                let p = Problem.divergence(divergence)
                log(p.logText)
                lastError = p
            }
        case .phraseFixed(let screenText):
            lastTranscript = screenText
        case .error(let problem):
            fail(problem)
        case .engineFailed(let problem):
            fail(problem)
            if case .modelMissing = status { return }  // the model was unloaded meanwhile
            status = .error(problem)
        }
    }

    private func fail(_ problem: Problem) {
        log("error: \(problem.logText)")
        lastError = problem
        if status == .loading { status = .error(problem) }
    }

    // MARK: quit

    /// The app quits. ggml's Metal backend aborts in exit() if any Metal buffer is
    /// still alive (AudioCppHandles), so:
    /// 1. No new model or session may be created from here on (`close`): a queued
    ///    re-transcription or a speaker model about to load gets an error instead.
    /// 2. Everything is released — dictation (the one in progress is dropped, not
    ///    kept; nothing more is typed), phrase fix, file transcription, speakers,
    ///    re-transcription, Read Aloud — and this waits for them up to `timeout`
    ///    while spinning the main run loop, so work already queued on the main
    ///    thread (a finished dictation's recording, a phrase fix's record) still
    ///    reaches the recordings store.
    /// 3. The store's queued writes are waited for, the settings flushed.
    /// Closed and empty: the normal exit is safe. Still busy at the bound (a run in
    /// flight): `_exit(0)`, without the static destructors that would abort.
    func prepareToQuit(timeout: TimeInterval = 3) {
        // Nothing may start during the wait below (it spins the main run loop): no
        // hotkey (it would turn the microphone on), no poll, no download, no model switch.
        quitting = true
        hotkeys.stop()
        hotkeyActive = false
        pollTimer?.invalidate()
        pollTimer = nil
        downloader?.cancel()
        AudioCppHandles.shared.close()
        controller.shutdown()
        library.cancelJob()
        library.stopForQuit()
        readAloud.appWillTerminate()
        readAloud.releaseSynthesizer()
        let deadline = Date().addingTimeInterval(timeout)
        while AudioCppHandles.shared.count > 0, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))  // main work the releases queued last
        recordings.waitUntilIdle()
        UserDefaults.standard.synchronize()
        if AudioCppHandles.shared.count > 0 {
            log("quit: still in use after \(timeout) s: \(AudioCppHandles.shared.liveKinds.joined(separator: ", ")); leaving without static destructors")
            AudioCppLibrary.exitSafely(0)  // count > 0: fflush + _exit
        }
    }

    /// The README screenshots only (`Screenshots`): shows a state without
    /// loading, downloading or asking anything. Never called by the app.
    func stageForScreenshot(status: AppStatus, microphone: AVAuthorizationStatus = .authorized,
                            accessibility: Bool = true, installed: Set<String>, diarizationInstalled: Bool,
                            speechInstalled: Bool, download: DownloadState? = nil, loadTimes: LoadTimes? = nil) {
        self.status = status
        self.microphone = microphone
        self.accessibility = accessibility
        hotkeyActive = true
        self.installed = installed
        self.diarizationInstalled = diarizationInstalled
        self.speechInstalled = speechInstalled
        self.download = download
        self.loadTimes = loadTimes
        lastError = nil
    }

    /// Clears the error; from the error state, retries loading the selected model.
    func clearError() {
        lastError = nil
        guard case .error = status else { return }
        switchToSelectedModel()
    }
}
