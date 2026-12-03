import AVFoundation
import AppKit
import LiveDictateCore
import SwiftUI
import UniformTypeIdentifiers

/// "My Recordings": the kept recordings, newest first, and re-transcription.
/// Main-confined. Reading the list and every file change go through the
/// store's own queue; a re-transcription runs on its own queue.
///
/// Re-transcription never touches the dictation's sessions. It makes its own
/// session(s) and frees them when done. When the chosen model is the one loaded
/// for dictation, it shares that model (no second copy in memory) and creates
/// its sessions on the engine queue, as the phrase-fix and file sessions are;
/// otherwise it loads the other model itself for the run and releases it after.
final class RecordingLibrary: ObservableObject {
    struct Job: Equatable {
        let token = UUID()
        var id: String
        var model: ModelSpec
        var mode: Retranscription.Mode
        /// 0…1 for a streaming re-run; nil (indeterminate) for offline.
        var progress: Double?
    }

    /// A failed re-transcription, kept as values so the text follows the UI language.
    struct Failure: Equatable {
        var id: String
        var detail: String
    }

    @Published private(set) var records: [RecordingRecord] = []
    @Published var selection: String? {
        didSet { if selection != oldValue { playback(.selected(selection)) } }
    }
    /// The recording playing now (Play/Stop in the detail pane).
    @Published private(set) var playingID: String?
    @Published private(set) var job: Job?
    @Published private(set) var failure: Failure?

    let store: RecordingStore
    private let controller: DictationController
    private let vadPath: String?
    private let queue = DispatchQueue(label: "io.github.amx-community.live-dictate.retranscribe", qos: .utility)
    private var cancelFlag: CancelFlag?
    private var state = RecordingPlayback()
    private var player: AVAudioPlayer?
    private let playerEnd = PlayerEnd()

    init(store: RecordingStore, controller: DictationController, vadPath: String?) {
        self.store = store
        self.controller = controller
        self.vadPath = vadPath
    }

    var selected: RecordingRecord? { records.first { $0.id == selection } }

    /// The window is open: the list follows the store. While it is closed, a
    /// change (a dictation saved, a phrase fix rewritten, a delete) reads nothing.
    private(set) var isWindowOpen = false

    func windowOpened() {
        isWindowOpen = true
        reload()
    }

    func windowClosed() {
        isWindowOpen = false
        playback(.windowClosed)
    }

    /// The store changed (called on main).
    func storeChanged() {
        if isWindowOpen { reload() }
    }

    func reload() {
        store.list { [weak self] list in
            DispatchQueue.main.async {
                guard let self else { return }
                self.records = list
                if let s = self.selection, !list.contains(where: { $0.id == s }) { self.selection = nil }
                if self.selection == nil { self.selection = list.first?.id }
            }
        }
    }

    func delete(_ id: String) {
        playback(.deleted(id))
        store.delete(id) { error in if let error { log("recording \(id) not deleted: \(error)") } }
    }

    func deleteAll() {
        playback(.deletedAll)
        store.deleteAll()
    }

    // MARK: playback

    /// Play / Stop of a recording's WAV on the default output, one at a time.
    func togglePlay(_ id: String) {
        playback(.toggle(id, dictating: controller.isRecording || controller.isRecognizing))
    }

    /// The app quits: silent during the wait for the engines.
    func stopForQuit() { playback(.quit) }

    /// Dictation is starting: the microphone must not hear a recording.
    func stopForDictation() { playback(.dictationStarted) }

    private func playback(_ event: RecordingPlayback.Event) {
        switch state.handle(event) {
        case .none: break
        case .refuse: NSSound.beep()
        case .stop: stopPlayer()
        case .play(let id):
            stopPlayer()
            do {
                let p = try AVAudioPlayer(contentsOf: store.audioURL(id))
                // The end of the player playing now only: one stopped or replaced meanwhile
                // may still deliver its end (the hop to main) after the next one started.
                playerEnd.onEnd = { [weak self] finished in
                    guard let self, self.player === finished else { return }
                    self.player = nil
                    self.playback(.finished(id))
                }
                p.delegate = playerEnd
                guard p.play() else { throw CocoaError(.fileReadCorruptFile) }
                player = p
            } catch {
                log("recording \(id): not played: \(error)")
                NSSound.beep()
                _ = state.handle(.finished(id))
            }
        }
        playingID = state.playing
    }

    private func stopPlayer() {
        player?.stop()
        player = nil
    }


    func showInFinder(_ id: String) {
        NSWorkspace.shared.activateFileViewerSelecting([store.audioURL(id)])
    }

    /// Copies the WAV wherever the user picks.
    func saveAudio(_ id: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.nameFieldStringValue = "live-dictate-\(id).wav"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
            try FileManager.default.copyItem(at: store.audioURL(id), to: dest)
        } catch {
            log("recording \(id): audio not saved: \(error)")
            failure = Failure(id: id, detail: error.localizedDescription)
        }
    }

    // MARK: re-transcription

    func retranscribe(_ id: String, model spec: ModelSpec, mode: Retranscription.Mode) {
        guard job == nil else { return }
        playback(.retranscribing(id))
        let flag = CancelFlag()
        cancelFlag = flag
        let job = Job(id: id, model: spec, mode: mode, progress: mode == .stream ? 0 : nil)
        self.job = job
        failure = nil
        let store = self.store, controller = self.controller, vadPath = self.vadPath
        queue.async {
            let result = Result {
                try Self.run(id: id, spec: spec, mode: mode, store: store, controller: controller, vadPath: vadPath,
                             flag: flag) { p in
                    DispatchQueue.main.async { [weak self] in
                        if self?.job?.token == job.token { self?.job?.progress = p }
                    }
                }
            }
            if flag.isSet { return }  // cancelled while running: the result is dropped
            switch result {
            case .success(let r):
                // The flag is claimed on the store's queue right before the write, so a
                // Cancel pressed after the run but before the write still drops the result.
                store.appendRetranscription(r, to: id, unlessCancelled: flag) { outcome in
                    DispatchQueue.main.async { [weak self] in
                        switch outcome {
                        case .success(true): self?.finish(job, error: nil)
                        case .success(false): break  // cancelled: nothing written
                        case .failure(let error): self?.finish(job, error: error)
                        }
                    }
                }
            case .failure(let error):
                guard flag.commit() else { return }  // cancelled: the error is dropped too
                DispatchQueue.main.async { [weak self] in self?.finish(job, error: error) }
            }
        }
    }

    /// Stops waiting for the job. A streaming re-run stops at the next packet;
    /// an offline run cannot be interrupted and finishes in the background, its
    /// result dropped. When the result is already being written, the cancel is
    /// too late: the job ends as it finishes, a moment later.
    func cancelJob() {
        if let flag = cancelFlag, !flag.cancel() { return }
        cancelFlag = nil
        job = nil
    }

    private func finish(_ finished: Job, error: Error?) {
        guard job?.token == finished.token else { return }
        job = nil
        cancelFlag = nil
        if let error {
            log("recording \(finished.id): re-transcription with \(finished.model.id) failed: \(error)")
            failure = Failure(id: finished.id, detail: (error as? Problem)?.text ?? "\(error)")
        } else {
            log("recording \(finished.id): re-transcribed with \(finished.model.id) (\(finished.mode.rawValue))")
        }
    }

    /// Runs on `queue`.
    private static func run(id: String, spec: ModelSpec, mode: Retranscription.Mode, store: RecordingStore,
                            controller: DictationController, vadPath: String?, flag: CancelFlag,
                            progress: @escaping (Double) -> Void) throws -> Retranscription {
        // Cancelled while queued (or the app quits): no model is loaded for it.
        guard !flag.isSet, !AudioCppHandles.shared.isClosed else { throw ConfigError("cancelled") }
        let record = try store.loadNow(id)
        let samples = try store.samplesNow(id)
        guard !samples.isEmpty else { throw Problem.noAudio }
        guard ModelStore.isInstalled(spec) else { throw ConfigError("\(spec.id) is not downloaded") }
        var settings = record.settings
        // Multilingual-v2's hint means nothing to GigaAM-v4, and v4 recorded none.
        settings.language = ModelCatalog.effectiveLanguage(settings.language, for: spec)
        // A streaming re-run uses the backend the dictation ran on (settings.backend:
        // "cpu" or "metal"); an offline one is batch work, on Metal.
        let url = ModelStore.modelURL(spec)
        let shared = controller.loadedModel(at: url)
        let model = try shared ?? GigaAMModel(path: url)
        func session<T>(_ make: () throws -> T) throws -> T {
            shared != nil ? try controller.onEngineQueue(make) : try make()
        }
        switch mode {
        case .offline:
            let transcriber = try session {
                try OfflineTranscriber(model: model, head: settings.head, vadModelPath: vadPath, backend: Backend(name: "metal"))
            }
            let r = try transcriber.transcribe(samples: samples, hotwords: settings.hotwords, language: settings.language)
            return Replay.retranscription(r, model: .init(spec), settings: settings)
        case .stream:
            settings.returnTimestamps = true
            settings.streaming = nil  // a streaming re-run (also of a no-streaming dictation)
            let engine = try session { try StreamingEngine(model: model, config: settings.streamConfig(vadPath: vadPath)) }
            let fix = settings.fixPhrases
                ? try session {
                    try OfflineTranscriber(model: model, head: settings.head, vadModelPath: nil,
                                           backend: Backend(name: DictationOfflineBackend.phraseFix))
                } : nil
            let r = try Replay.stream(engine: engine, phraseFix: fix, samples: samples, hotwords: settings.hotwords,
                                      language: settings.language, isCancelled: { flag.isSet }, progress: progress)
            return Replay.retranscription(r, model: .init(spec), settings: settings, fixed: fix != nil)
        }
    }
}

extension Retranscription.Mode {
    var label: String { L10n.tr(self == .offline ? "recordings.mode.offline" : "recordings.mode.stream") }
}

extension PhraseFix.Status {
    var label: String {
        switch self {
        case .pending: return L10n.tr("recordings.fix.pending")
        case .applied: return L10n.tr("recordings.fix.applied")
        case .skipped: return L10n.tr("recordings.fix.skipped")
        case .notChecked: return L10n.tr("recordings.fix.notChecked")
        case .failed: return L10n.tr("recordings.fix.failed")
        }
    }
}

// MARK: - Window

/// The window: the table of recordings on the left, the selected one on the right.
///
/// Layout: the table keeps fixed-ish columns (date, length, model, app) and
/// gives the rest to the text; it may not grow past `tableMaxWidth`, so the
/// detail pane always gets the remaining width. The detail pane lays out
/// within whatever width it gets (never wider): rows of buttons and pickers
/// fall back to stacked variants (`ViewThatFits`) and every text wraps, so
/// the longer Russian strings never push content out of the pane.
struct RecordingsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var library: RecordingLibrary
    let openModels: () -> Void
    let openSettings: () -> Void
    /// The recording waiting for the Delete confirmation (the table's context menu and the detail pane's button).
    @State private var pendingDelete: String?

    static let tableMinWidth: CGFloat = 400
    static let tableIdealWidth: CGFloat = 540
    static let tableMaxWidth: CGFloat = 680
    static let detailMinWidth: CGFloat = 340
    /// The window's content: minimum and default (the window remembers what the user makes it).
    static let minSize = CGSize(width: tableMinWidth + detailMinWidth + 1, height: 420)
    static let defaultSize = CGSize(width: 1000, height: 600)

    var body: some View {
        VStack(spacing: 0) {
            if !settings.keepRecordings {
                HStack {
                    Image(systemName: "info.circle")
                    Text(L10n.tr("recordings.off"))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button(L10n.tr("recordings.openSettings")) { openSettings() }
                        .fixedSize()
                }
                .padding(10)
                .background(Color.orange.opacity(0.12))
            }
            HSplitView {
                list.frame(minWidth: Self.tableMinWidth, idealWidth: Self.tableIdealWidth, maxWidth: Self.tableMaxWidth)
                Group {
                    if let r = library.selected {
                        RecordingDetail(record: r, settings: settings, library: library, openModels: openModels,
                                        requestDelete: { pendingDelete = $0 })
                            .id(r.id)
                    } else {
                        Text(L10n.tr(library.records.isEmpty ? "recordings.empty" : "recordings.noSelection"))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(minWidth: Self.detailMinWidth, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: Self.minSize.width, maxWidth: .infinity, minHeight: Self.minSize.height, maxHeight: .infinity)
        .confirmationDialog(L10n.tr("recordings.delete.confirm"),
                            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            presenting: pendingDelete) { id in
            Button(L10n.tr("recordings.delete"), role: .destructive) { library.delete(id) }
            Button(L10n.tr("recordings.cancel"), role: .cancel) {}
        } message: { id in
            if let r = library.records.first(where: { $0.id == id }) {
                Text(Self.date(r.createdAt) + " — " + Self.firstWords(r.typedText))
            }
        }
    }

    /// Narrow tables drop the app column, then the model column (both are in
    /// the detail pane's header too), so the text column always stays in view.
    private var list: some View {
        GeometryReader { geo in
            table(columns: Self.tableColumns(width: geo.size.width))
                .contextMenu(forSelectionType: String.self) { ids in
                    if let id = ids.first {
                        Button(L10n.tr("recordings.saveAudio")) { library.saveAudio(id) }
                        Button(L10n.tr("recordings.showInFinder")) { library.showInFinder(id) }
                        Divider()
                        Button(L10n.tr("recordings.delete"), role: .destructive) { pendingDelete = id }
                    }
                }
        }
    }

    enum TableColumns: Int, Comparable {
        case dateDurationText, plusModel, all
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    /// Which columns fit `width` with ~100 pt left for the text (each column
    /// costs its width plus ~17 pt of cell spacing).
    static func tableColumns(width: CGFloat) -> TableColumns {
        width >= 530 ? .all : width >= 450 ? .plusModel : .dateDurationText
    }

    /// One Table per column set (conditional table columns need macOS 14.4).
    @ViewBuilder
    private func table(columns: TableColumns) -> some View {
        switch columns {
        case .all:
            Table(library.records, selection: $library.selection) {
                dateColumn; durationColumn; modelColumn; appColumn; textColumn
            }
        case .plusModel:
            Table(library.records, selection: $library.selection) {
                dateColumn; durationColumn; modelColumn; textColumn
            }
        case .dateDurationText:
            Table(library.records, selection: $library.selection) {
                dateColumn; durationColumn; textColumn
            }
        }
    }

    typealias Column = TableColumn<RecordingRecord, Never, Text, Text>

    private var dateColumn: Column {
        TableColumn(L10n.tr("recordings.column.date")) { r in Text(Self.date(r.createdAt)) }
            .width(min: 100, ideal: 132, max: 170)
    }

    private var durationColumn: Column {
        TableColumn(L10n.tr("recordings.column.duration")) { r in
            Text(L10n.tr("recordings.seconds", r.durationSeconds)).monospacedDigit()
        }
        .width(min: 40, ideal: 52, max: 80)
    }

    private var modelColumn: Column {
        TableColumn(L10n.tr("recordings.column.model")) { r in Text(Self.shortModel(r.model)) }
            .width(min: 50, ideal: 96, max: 130)
    }

    private var appColumn: Column {
        TableColumn(L10n.tr("recordings.column.app")) { r in Text(Self.appName(r.targetBundleId)) }
            .width(min: 44, ideal: 70, max: 120)
    }

    /// No width: the text takes whatever the other columns leave.
    private var textColumn: Column {
        TableColumn(L10n.tr("recordings.column.text")) { r in
            Text(Self.firstWords(r.typedText)).foregroundStyle(r.typedText.isEmpty ? .secondary : .primary)
        }
    }

    static func date(_ d: Date) -> String {
        d.formatted(Date.FormatStyle(date: .numeric, time: .standard).locale(L10n.locale))
    }

    /// "GigaAM-v4" / "Multilingual-v2".
    static func shortModel(_ m: RecordingRecord.ModelInfo) -> String {
        m.displayName.replacingOccurrences(of: "GigaAM ", with: "")
    }

    /// The app's name as Finder shows it ("com.apple.mail" → "Mail"), or the last
    /// component of the bundle id when the app is not on this Mac (AppName).
    static func appName(_ bundleId: String?) -> String { AppNames.shared.name(bundleId) }

    static func firstWords(_ text: String, limit: Int = 60) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return L10n.tr("recordings.noText") }
        return t.count > limit ? String(t.prefix(limit)) + "…" : t
    }
}

/// AVAudioPlayer's end (or decode error), back on main, with the player that
/// ended: the receiver compares it with the one playing now.
private final class PlayerEnd: NSObject, AVAudioPlayerDelegate {
    var onEnd: (AVAudioPlayer) -> Void = { _ in }
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { self.onEnd(player) }
    }
    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        DispatchQueue.main.async { self.onEnd(player) }
    }
}

/// Bundle id → the installed app's name in the interface language ("Mail" /
/// «Почта»), looked up once per id and language (main thread: the table asks per
/// row and redraw). Not installed: AppName.fallback.
final class AppNames {
    static let shared = AppNames()
    private var cache: [String: String] = [:]

    func name(_ bundleId: String?) -> String {
        guard let id = bundleId, !id.isEmpty else { return AppName.fallback(bundleId: bundleId) }
        let language = L10n.language
        let key = language + "|" + id
        if let hit = cache[key] { return hit }
        let name = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
            .flatMap { Self.localizedName(of: $0, language: language) } ?? AppName.fallback(bundleId: id)
        cache[key] = name
        return name
    }

    private static func localizedName(of app: URL, language: String) -> String? {
        let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        let loctable = (try? Data(contentsOf: resources.appendingPathComponent("InfoPlist.loctable")))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }?
            .compactMapValues { $0 as? [String: String] }
        let strings = NSDictionary(contentsOf: resources.appendingPathComponent("\(language).lproj/InfoPlist.strings"))
            as? [String: String]
        let info = Bundle(url: app)?.infoDictionary?.compactMapValues { $0 as? String }
        return AppName.pick(language: language, loctable: loctable, lprojStrings: strings, info: info,
                            finder: FileManager.default.displayName(atPath: app.path))
    }
}

/// Wrapping text: as wide as offered, as tall as it needs (never truncated, never wider than its column).
private extension View {
    func wrapping() -> some View {
        fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct RecordingDetail: View {
    let record: RecordingRecord
    @ObservedObject var settings: AppSettings
    @ObservedObject var library: RecordingLibrary
    let openModels: () -> Void
    let requestDelete: (String) -> Void
    @State private var modelID = ModelCatalog.default.id
    @State private var mode: Retranscription.Mode = .offline

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                header
                actions
                retranscribeBox
                textBlock(title: L10n.tr("recordings.typed"), text: record.typedText)
                ForEach(Array(record.retranscriptions.enumerated().reversed()), id: \.offset) { _, r in
                    textBlock(title: L10n.tr("recordings.retranscription", RecordingsView.shortModel(r.model),
                                             r.mode.label, RecordingsView.date(r.createdAt), r.wallSeconds),
                              text: r.displayText)
                }
                if !record.phrases.isEmpty { phrases }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { modelID = record.model.spec?.id ?? settings.modelID }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(RecordingsView.date(record.createdAt)).font(.headline).wrapping()
            Text(L10n.tr("recordings.info", record.model.displayName, record.durationSeconds,
                         RecordingsView.appName(record.targetBundleId)))
                .font(.callout).foregroundStyle(.secondary).wrapping()
            Text(settingsLine).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).wrapping()
            if record.audio.truncated {
                Text(L10n.tr("recordings.truncated")).font(.caption).foregroundStyle(.orange).wrapping()
            }
        }
    }

    private var settingsLine: String {
        let s = record.settings
        var parts = [L10n.tr("settings.ms", s.futureContextMs),
                     s.vadEnabled ? L10n.tr("recordings.pause", s.endpointSilenceMs) : L10n.tr("recordings.pauseOff"),
                     s.head]
        if !s.language.isEmpty { parts.append(s.language) }
        if !s.hotwords.isEmpty { parts.append(L10n.tr("recordings.hotwords", s.hotwords)) }
        parts.append(L10n.tr(s.fixPhrases ? "recordings.fixOn" : "recordings.fixOff"))
        return parts.joined(separator: " · ")
    }

    /// Save / Show in Finder / Delete: one row when it fits, else stacked.
    private var actions: some View {
        let playing = library.playingID == record.id
        let play = Button(L10n.tr(playing ? "recordings.stop" : "recordings.play")) { library.togglePlay(record.id) }
        let save = Button(L10n.tr("recordings.saveAudio")) { library.saveAudio(record.id) }
        let finder = Button(L10n.tr("recordings.showInFinder")) { library.showInFinder(record.id) }
        let delete = Button(L10n.tr("recordings.delete"), role: .destructive) { requestDelete(record.id) }
        return ViewThatFits(in: .horizontal) {
            HStack {
                play.fixedSize()
                save.fixedSize()
                finder.fixedSize()
                Spacer(minLength: 12)
                delete.fixedSize()
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack { play.fixedSize(); save.fixedSize(); finder.fixedSize() }
                delete.fixedSize()
            }
            VStack(alignment: .leading, spacing: 6) {
                play
                save
                finder
                delete
            }
        }
    }

    private var chosenModel: ModelSpec { ModelCatalog.resolve(id: modelID) }
    private var chosenInstalled: Bool { ModelStore.isInstalled(chosenModel) }

    private var modelPicker: some View {
        Picker(L10n.tr("recordings.retranscribe.model"), selection: $modelID) {
            ForEach(ModelCatalog.all) { m in
                Text(ModelStore.isInstalled(m) ? m.displayName
                     : L10n.tr("settings.model.notDownloaded", m.displayName)).tag(m.id)
            }
        }
        .id(L10n.language)  // AppKit-backed: rebuilt so a language switch relabels its items
    }

    private var modePicker: some View {
        Picker(L10n.tr("recordings.retranscribe.mode"), selection: $mode) {
            ForEach(Retranscription.Mode.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
        .id(L10n.language)  // the segments keep their first labels otherwise
    }

    private var retranscribeBox: some View {
        GroupBox(L10n.tr("recordings.retranscribe.title")) {
            VStack(alignment: .leading, spacing: 8) {
                // Model and mode side by side when they fit, else one under the other.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        modelPicker.fixedSize()
                        modePicker.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        modelPicker.fixedSize()
                        modePicker.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        modelPicker
                        modePicker
                    }
                }
                if let job = library.job {
                    VStack(alignment: .leading, spacing: 6) {
                        if job.id == record.id {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                if job.progress == nil { ProgressView().controlSize(.small) }
                                Text(L10n.tr("recordings.retranscribe.running", job.model.displayName))
                                    .font(.callout).wrapping()
                            }
                            if let p = job.progress { ProgressView(value: p) }
                        } else {
                            Text(L10n.tr("recordings.retranscribe.busy")).font(.callout).foregroundStyle(.secondary)
                                .wrapping()
                        }
                        Button(L10n.tr("recordings.cancel")) { library.cancelJob() }
                    }
                } else {
                    Button(L10n.tr("recordings.retranscribe.run")) {
                        library.retranscribe(record.id, model: chosenModel, mode: mode)
                    }
                    .disabled(!chosenInstalled)
                    if !chosenInstalled {
                        Text(L10n.tr("settings.model.missing")).font(.caption).foregroundStyle(.orange).wrapping()
                        Button(L10n.tr("settings.models.open")) { openModels() }
                    }
                }
                Text(L10n.tr(mode == .offline ? "recordings.mode.offline.note" : "recordings.mode.stream.note"))
                    .font(.caption).foregroundStyle(.secondary).wrapping()
                if let f = library.failure, f.id == record.id {
                    Text(L10n.tr("recordings.retranscribe.failed", f.detail))
                        .font(.caption).foregroundStyle(.red).textSelection(.enabled).wrapping()
                }
            }
            .padding(4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func textBlock(title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.subheadline.bold()).wrapping()
                Button(L10n.tr("recordings.copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .fixedSize()
                .disabled(text.isEmpty)
            }
            Text(text.isEmpty ? L10n.tr("recordings.noText") : text)
                .foregroundStyle(text.isEmpty ? .secondary : .primary)
                .textSelection(.enabled)
                .wrapping()
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
        }
    }

    private var phrases: some View {
        DisclosureGroup(L10n.tr("recordings.phrases", record.phrases.count)) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(record.phrases, id: \.index) { p in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(phraseHeader(p)).font(.caption.bold()).wrapping()
                        Text(L10n.tr("recordings.phrase.stream", p.streamText)).font(.caption).textSelection(.enabled)
                            .wrapping()
                        if let offline = p.fix.offlineText {
                            Text(L10n.tr("recordings.phrase.offline", offline)).font(.caption).textSelection(.enabled)
                                .wrapping()
                        }
                    }
                }
            }
            .padding(.top, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func phraseHeader(_ p: RecordedPhrase) -> String {
        let start = Double(p.startSample) / 16_000
        let end = Double(p.endSample ?? record.audio.sampleCount) / 16_000
        var line = L10n.tr("recordings.phrase.header", p.index + 1, start, end, p.fix.status.label)
        if let reason = p.fix.reason, p.fix.status != .applied { line += " — " + reason }
        return line
    }
}
