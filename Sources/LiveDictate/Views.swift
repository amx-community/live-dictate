import AVFoundation
import AppKit
import LiveDictateCore
import SwiftUI
import UniformTypeIdentifiers

// Every user-visible string goes through L10n (Resources/{en,ru}.lproj). Text,
// Button, Picker and friends are given a String (not a literal), so SwiftUI
// shows it verbatim instead of looking it up a second time.

/// The root of the menu and of every window. Each view below observes
/// AppSettings itself, so a change of Settings › General › Language
/// re-renders it with the new strings in place (window state such as a file
/// transcription result is kept); this root also hands SwiftUI the matching
/// locale, for its own strings and formatters.
struct InterfaceLanguageRoot<Content: View>: View {
    @ObservedObject var settings: AppSettings
    @ViewBuilder let content: () -> Content

    var body: some View {
        content().environment(\.locale, L10n.locale)
    }
}

// MARK: - Menu

struct MenuContent: View {
    @ObservedObject var app: AppModel
    @ObservedObject var settings: AppSettings
    let windows: WindowManager

    var body: some View {
        Text(app.status.label)
        if case .modelMissing = app.status {
            Text(L10n.tr("missing.hint"))
        }
        if let t = app.loadTimes, app.status == .ready { Text(t.text) }
        Text(L10n.tr("menu.model", settings.model.displayName))
        Text(L10n.tr("menu.hotkey", settings.hotkey.localizedLabel,
                     L10n.tr(settings.triggerMode == .toggle ? "menu.mode.toggle" : "menu.mode.hold")))
        if !app.hotkeyActive { Text(L10n.tr("menu.hotkeyInactive")) }
        Divider()
        switch app.status {
        case .ready, .recording:
            Button(L10n.tr(app.status == .recording ? "menu.stop" : "menu.start")) { app.toggleDictation() }
        case .modelMissing:
            Button(L10n.tr("menu.openModels")) { windows.showSettings(.models) }
        case .error:
            Button(L10n.tr("menu.retry")) { app.clearError() }
        case .loading, .recognizing:
            EmptyView()
        }
        if let d = app.download {
            Text(L10n.tr("menu.downloading", d.model.displayName, Int(d.progress * 100)))
            Button(L10n.tr("menu.cancelDownload")) { app.cancelDownload() }
        }
        if let err = app.lastError {
            Text(L10n.tr("menu.lastError", err.text)).lineLimit(3)
            Button(L10n.tr("menu.clearError")) { app.clearError() }
        }
        Divider()
        Button(L10n.tr("menu.transcribeFile")) { windows.show(.dropZone) }
        Button(L10n.tr("menu.readAloud")) { windows.show(.readAloud) }
        Button(L10n.tr("menu.recordings")) { windows.show(.recordings) }
        Button(L10n.tr("menu.settings")) { windows.show(.settings) }.keyboardShortcut(",")
        Button(L10n.tr("menu.permissions")) { windows.show(.onboarding) }
        Divider()
        Button(L10n.tr("menu.quit")) { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

// MARK: - First run: permissions (and one model to start)

/// The startup screen: microphone, Accessibility and one recognition model —
/// what onboarding needs (ModelCatalog.onboardingComplete). Other models are
/// downloaded or deleted in Settings › Models.
struct OnboardingView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var settings: AppSettings
    /// Opens Settings › Models.
    let openModels: () -> Void
    let close: () -> Void
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    private let starter = ModelCatalog.small

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                // The bundle's AppIcon.icns (a generic app icon when run outside the .app).
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 48, height: 48)
                Text(verbatim: "Live Dictate").font(.title2.bold())
            }
            Text(L10n.tr("welcome.intro"))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            row(ok: app.microphone == .authorized, title: L10n.tr("welcome.mic.title"), detail: micDetail) {
                if app.microphone == .notDetermined {
                    Button(L10n.tr("welcome.allow")) { Permissions.requestMicrophone { _ in app.refreshPermissions() } }
                }
                Button(L10n.tr("welcome.openSettings")) { Permissions.openSettings("Privacy_Microphone") }
            }
            row(ok: app.accessibility, title: L10n.tr("welcome.ax.title"),
                detail: L10n.tr(app.accessibility ? "welcome.ax.granted" : "welcome.ax.needed")) {
                if !app.accessibility {
                    Button(L10n.tr("welcome.prompt")) { Permissions.promptAccessibility() }
                }
                Button(L10n.tr("welcome.openSettings")) { Permissions.openSettings("Privacy_Accessibility") }
            }
            row(ok: installedModel != nil, title: L10n.tr("welcome.model.title"), detail: modelDetail) {
                modelControls
            }
            HStack {
                Button(L10n.tr("welcome.otherModels")) { openModels() }
                    .buttonStyle(.link)
                Spacer()
                Button(L10n.tr("welcome.done")) { close() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 560)
        .onReceive(timer) { _ in
            app.refreshPermissions()
            app.refreshInstalled()
        }
    }

    private var micDetail: String {
        switch app.microphone {
        case .authorized: return L10n.tr("welcome.mic.granted")
        case .notDetermined: return L10n.tr("welcome.mic.notDetermined")
        case .denied, .restricted: return L10n.tr("welcome.mic.denied")
        @unknown default: return L10n.tr("welcome.mic.unknown")
        }
    }

    /// The recognition model on disk to name: the selected one when it is there.
    private var installedModel: ModelSpec? {
        if app.installed.contains(settings.model.id) { return settings.model }
        return ModelCatalog.all.first { app.installed.contains($0.id) }
    }

    private var modelDetail: String {
        if let m = installedModel { return L10n.tr("welcome.model.installed", m.displayName) }
        return L10n.tr("welcome.model.needed", starter.displayName)
    }

    /// No model yet: one prominent download of the small model, its progress and
    /// Cancel (or whichever download runs now: they run one at a time).
    @ViewBuilder
    private var modelControls: some View {
        if installedModel == nil {
            if let d = app.download {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(L10n.tr("welcome.model.downloading", d.model.displayName, Int(d.progress * 100)))
                            .font(.callout)
                        Spacer()
                        Button(L10n.tr("model.cancel")) { app.cancelDownload(d.model) }
                    }
                    ProgressView(value: d.progress)
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Button(L10n.tr("welcome.model.download", starter.displayName, starter.megabytes)) {
                        app.download(starter)
                    }
                    .buttonStyle(.borderedProminent)
                    let state = app.modelState(starter)
                    if state.failed || app.partialProgress(starter) > 0 {
                        Text(state.text)
                            .font(.caption)
                            .foregroundStyle(state.failed ? Color.red : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func row<Buttons: View>(ok: Bool, title: String, detail: String,
                                    @ViewBuilder buttons: () -> Buttons) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(ok ? .green : .orange)
                .font(.title3)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack { buttons() }
            }
            Spacer(minLength: 0)
        }
    }
}

// Settings: SettingsWindow.swift.

// MARK: - Drop zone (offline transcription)

struct DropZoneView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var settings: AppSettings
    @State private var state: Phase
    @State private var targeted = false
    @State private var showWords = false

    /// `initial`: `.idle` in the app; a finished transcription for the README screenshots.
    init(app: AppModel, settings: AppSettings, initial: Phase = .idle) {
        self.app = app
        self.settings = settings
        _state = State(initialValue: initial)
    }

    enum Phase {
        case idle
        case working(String, DictationController.FileStage)
        case done(String, DictationController.FileTranscription)
        /// Kept as values, not text, so a language switch re-renders them.
        case notReady(AppStatus)
        /// "Speakers" is on but its model is not downloaded yet.
        case speakersNotReady
        case failed(String, Error)
    }

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8]))
                    .foregroundStyle(targeted ? Color.accentColor : .secondary)
                VStack(spacing: 6) {
                    Image(systemName: "waveform").font(.largeTitle)
                    Text(L10n.tr("drop.prompt"))
                    Button(L10n.tr("drop.choose")) { choose() }
                }
                .padding()
            }
            .frame(height: 140)
            .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
                guard let provider = providers.first else { return false }
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url { DispatchQueue.main.async { run(url) } }
                }
                return true
            }

            HStack(alignment: .top) {
                Toggle(L10n.tr("drop.speakers"), isOn: $settings.speakers).toggleStyle(.checkbox)
                Spacer()
            }
            if settings.speakers, !app.diarizationInstalled {
                SpeakerModelStatus(app: app)
            }

            switch state {
            case .idle:
                Text(L10n.tr(settings.speakers ? "drop.idleSpeakers" : "drop.idle", settings.model.displayName))
                    .foregroundStyle(.secondary)
                Spacer()
            case .working(let name, let stage):
                ProgressView(L10n.tr(stage == .transcribing ? "drop.working" : "drop.findingSpeakers", name))
                Spacer()
            case .speakersNotReady:
                Text(L10n.tr("drop.speakersNotReady")).foregroundStyle(.red).textSelection(.enabled)
                Spacer()
            case .notReady(let status):
                Text(L10n.tr("drop.notReady", status.label)).foregroundStyle(.red).textSelection(.enabled)
                Spacer()
            case .failed(let name, let error):
                Text(L10n.tr("drop.failed", name, (error as? Problem)?.text ?? "\(error)"))
                    .foregroundStyle(.red).textSelection(.enabled)
                Spacer()
            case .done(let name, let f):
                HStack {
                    Text(stats(name, f))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Toggle(L10n.tr("drop.words"), isOn: $showWords).toggleStyle(.checkbox)
                    Button(L10n.tr("drop.copy")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(output(f), forType: .string)
                    }
                }
                if let note = speakersNote(f) {
                    Text(note).font(.caption)
                        .foregroundStyle(f.speakersError != nil ? Color.red : Color.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                ScrollView {
                    Text(output(f))
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(16)
        .frame(minWidth: 560, minHeight: 420)
    }

    /// Replicas "[mm:ss] A: …" when two or more speakers were found, otherwise the
    /// timestamped segments; the word lines below either when "Words" is on.
    private func output(_ f: DictationController.FileTranscription) -> String {
        f.transcript.displayText(speakers: f.speakers, words: showWords)
    }

    private func stats(_ name: String, _ f: DictationController.FileTranscription) -> String {
        let r = f.transcript
        var line = L10n.tr("drop.stats", name, r.audioSeconds, r.wallSeconds, r.wallSeconds / max(r.audioSeconds, 0.001))
        if let speakers = f.speakers, let d = f.diarization, speakers.speakers.count >= 2 {
            line += " · " + L10n.tr("drop.speakersStats", speakers.speakers.count, d.wallSeconds)
        }
        return line
    }

    private func speakersNote(_ f: DictationController.FileTranscription) -> String? {
        if let error = f.speakersError { return L10n.tr("drop.speakersFailed", error) }
        if let speakers = f.speakers, speakers.speakers.count < 2 { return L10n.tr("drop.oneVoice") }
        return nil
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { run(url) }
    }

    private func run(_ url: URL) {
        if case .working = state { return }
        switch app.status {
        case .ready, .recording: break
        default:
            state = .notReady(app.status)
            return
        }
        var diarizationModel: URL?
        if settings.speakers {
            app.refreshInstalled()
            guard app.diarizationInstalled else {
                state = .speakersNotReady
                return
            }
            diarizationModel = ModelStore.modelURL(ModelCatalog.diarization)
        }
        let name = url.lastPathComponent
        state = .working(name, .transcribing)
        app.controller.transcribeFile(url, head: settings.head, hotwords: settings.hotwords,
                                      language: settings.effectiveLanguage, vadPath: app.vadPath,
                                      diarizationModel: diarizationModel,
                                      stage: { stage in if case .working = state { state = .working(name, stage) } }) { result in
            switch result {
            case .success(let r): state = .done(url.lastPathComponent, r)
            case .failure(let e): state = .failed(url.lastPathComponent, e)
            }
        }
    }
}

// MARK: - Speaker model (diarization) download state

/// The diarization model's state with its Download / Cancel button and progress,
/// in the Transcribe a File window while Speakers is on and the model is missing
/// (Settings › Models has the same row with Delete).
struct SpeakerModelStatus: View {
    @ObservedObject var app: AppModel
    private let model = ModelCatalog.diarization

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
                } else if !app.diarizationInstalled {
                    Button(L10n.tr("model.download")) { app.downloadDiarization() }
                        .disabled(app.download != nil)
                }
            }
            if downloading, let d = app.download {
                ProgressView(value: d.progress)
            }
        }
    }

    private func stateText(downloading: Bool, failure: String?) -> String {
        if downloading, let d = app.download { return L10n.tr("model.state.downloading", Int(d.progress * 100)) }
        if app.diarizationInstalled { return L10n.tr("model.diar.installed", model.megabytes) }
        if let failure { return L10n.tr("model.state.failed", failure) }
        let partial = Int(app.partialProgress(model) * 100)
        return partial > 0 ? L10n.tr("model.state.partial", partial) : L10n.tr("model.diar.notInstalled", model.megabytes)
    }
}
