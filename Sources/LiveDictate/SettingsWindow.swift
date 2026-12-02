import AppKit
import LiveDictateCore
import SwiftUI

// MARK: - Settings window: toolbar tabs

/// A pane of the Settings window (the cases and their order: LiveDictateLogic's
/// SettingsTab). Adding a pane is a case there plus its label, symbol and view
/// here.
extension SettingsTab {
    /// The toolbar label, also the window title while the pane is shown (as in
    /// the system's own Settings windows).
    var label: String {
        switch self {
        case .general: return L10n.tr("settings.tab.general")
        case .recognition: return L10n.tr("settings.tab.recognition")
        case .models: return L10n.tr("settings.tab.models")
        case .speakers: return L10n.tr("settings.tab.speakers")
        case .corrections: return L10n.tr("settings.tab.corrections")
        case .recordings: return L10n.tr("settings.tab.recordings")
        }
    }

    /// SF Symbol of the toolbar item.
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .recognition: return "waveform"
        case .models: return "shippingbox"
        case .speakers: return "person.2.wave.2"
        case .corrections: return "text.badge.checkmark"
        case .recordings: return "tray.full"
        }
    }

    func view(_ context: SettingsContext) -> AnyView {
        switch self {
        case .general: return AnyView(GeneralSettings(settings: context.settings))
        case .recognition: return AnyView(RecognitionSettings(app: context.app, settings: context.settings,
                                                              vadAvailable: context.vadAvailable,
                                                              openModels: context.openModels))
        case .models: return AnyView(ModelsSettings(app: context.app, settings: context.settings))
        case .speakers: return AnyView(SpeakersSettings(app: context.app, settings: context.settings,
                                                        openModels: context.openModels))
        case .corrections: return AnyView(CorrectionsSettings(settings: context.settings,
                                                              vadAvailable: context.vadAvailable))
        case .recordings: return AnyView(RecordingsSettings(app: context.app, settings: context.settings,
                                                            openRecordings: context.openRecordings))
        }
    }
}

/// What the panes need from the app.
struct SettingsContext {
    let app: AppModel
    let settings: AppSettings
    let vadAvailable: Bool
    /// Selects the Models pane (where a model is downloaded or deleted).
    let openModels: () -> Void
    /// Opens the My Recordings window.
    let openRecordings: () -> Void
}

/// The Settings window's content: AppKit's toolbar-style tab controller, one
/// SwiftUI pane per tab. A SwiftUI `TabView` gets this look only in a SwiftUI
/// `Settings` scene; hosted in a plain NSWindow (which this LSUIElement app uses
/// so its windows come to the front from a menu-bar click) it is drawn as a
/// segmented control above the content. The window takes the selected pane's
/// height (each hosting controller publishes its SwiftUI size as
/// `preferredContentSize`, which the tab controller resizes the window to,
/// keeping its top edge), and its title follows the selected pane.
final class SettingsTabController: NSTabViewController {
    private let settings: AppSettings

    init(context: SettingsContext) {
        settings = context.settings
        super.init(nibName: nil, bundle: nil)
        tabStyle = .toolbar
        let remembered = settings.settingsTab  // read first: adding the first item selects it
        for tab in SettingsTab.allCases {
            let pane = InterfaceLanguageRoot(settings: context.settings) { tab.view(context) }
            let hosting = NSHostingController(rootView: pane)
            hosting.sizingOptions = [.preferredContentSize]
            let item = NSTabViewItem(viewController: hosting)
            item.identifier = tab.rawValue
            item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: nil)
            addTabViewItem(item)
        }
        relabel()
        select(remembered)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    var selectedTab: SettingsTab { tab(of: tabView.selectedTabViewItem) ?? .general }

    func select(_ tab: SettingsTab) {
        selectedTabViewItemIndex = SettingsTab.allCases.firstIndex(of: tab) ?? 0
    }

    /// Sets the toolbar labels and the window title in the current UI language
    /// (they are AppKit strings, set once, not re-rendered SwiftUI).
    func relabel() {
        for item in tabViewItems {
            guard let tab = tab(of: item) else { continue }
            item.label = tab.label
            item.viewController?.title = tab.label
        }
        viewIfLoaded?.window?.title = selectedTab.label
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        unfocus()
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        unfocus()
        guard let tab = tab(of: tabViewItem) else { return }
        settings.settingsTab = tab
        viewIfLoaded?.window?.title = tab.label
    }

    /// AppKit focuses a pane's first text field when the window opens or the pane
    /// is selected: on Recognition that is the hotwords field with all its text
    /// selected, so a stray keypress would replace the hotwords. Nothing is focused
    /// until a click or Tab (on the next turn: after AppKit's own choice).
    private func unfocus() {
        DispatchQueue.main.async { [weak self] in
            self?.viewIfLoaded?.window?.makeFirstResponder(nil)
        }
    }

    private func tab(of item: NSTabViewItem?) -> SettingsTab? {
        (item?.identifier as? String).flatMap(SettingsTab.init(rawValue:))
    }
}

/// A pane's grouped form, as tall as its content: the window takes that height.
/// Each pane fits a 13" screen in both languages; on a shorter screen the form
/// is capped to it and scrolls itself.
private struct SettingsForm<Content: View>: View {
    @ViewBuilder let content: () -> Content

    static var width: CGFloat { 540 }

    var body: some View {
        Form(content: content)
            .formStyle(.grouped)
            .frame(width: Self.width)
            .frame(maxHeight: Self.maxHeight)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The screen's visible height minus the title bar with the tab toolbar and a margin.
    private static var maxHeight: CGFloat {
        max(300, (NSScreen.main?.visibleFrame.height ?? 800) - 140)
    }
}

// MARK: - Panes

struct GeneralSettings: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        SettingsForm {
            Section(L10n.tr("settings.hotkey")) {
                Picker(L10n.tr("settings.key"), selection: $settings.hotkeyID) {
                    ForEach(Hotkey.all, id: \.id) { Text($0.localizedLabel).tag($0.id) }
                }
                .id(L10n.language)  // its rows read nothing observed: rebuilt so a language switch relabels them
                Picker(L10n.tr("settings.mode"), selection: $settings.triggerMode) {
                    Text(L10n.tr("settings.mode.toggle")).tag(TriggerMode.toggle)
                    Text(L10n.tr("settings.mode.hold")).tag(TriggerMode.hold)
                }
            }
            Section(L10n.tr("settings.typing")) {
                Toggle(L10n.tr("settings.space"), isOn: $settings.spaceBetweenDictations)
            }
            Section(L10n.tr("settings.interface")) {
                Picker(L10n.tr("settings.appLanguage"), selection: $settings.interfaceLanguage) {
                    ForEach(InterfaceLanguage.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .id(L10n.language)  // "System" follows the language just chosen
                Text(L10n.tr("settings.appLanguage.note"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct RecognitionSettings: View {
    @ObservedObject var app: AppModel
    @ObservedObject var settings: AppSettings
    let vadAvailable: Bool
    let openModels: () -> Void

    var body: some View {
        SettingsForm {
            Section {
                Picker(L10n.tr("settings.model"), selection: $settings.modelID) {
                    ForEach(ModelCatalog.all) { m in
                        Text(app.installed.contains(m.id) ? m.displayName
                             : L10n.tr("settings.model.notDownloaded", m.displayName)).tag(m.id)
                    }
                }
                if app.installed.contains(settings.model.id) {
                    Text(settings.model.localizedDescription)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    HStack {
                        Text(L10n.tr("settings.model.missing"))
                            .font(.caption).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(L10n.tr("settings.models.open")) { openModels() }
                            .fixedSize()  // the note wraps instead (the Russian title is long)
                    }
                }
                if settings.model.supportsLanguageHint {
                    Picker(L10n.tr("settings.language"), selection: languageHint) {
                        ForEach(languageHints, id: \.self) { Text(languageLabel($0)).tag($0) }
                    }
                }
            }
            Section {
                Picker(L10n.tr("settings.backend"), selection: $settings.dictationBackend) {
                    Text(L10n.tr("settings.backend.cpu")).tag(DictationBackend.cpu)
                    Text(L10n.tr("settings.backend.metal")).tag(DictationBackend.metal)
                }
                .pickerStyle(.segmented)
                .id(L10n.language)  // the segments keep their first labels otherwise
                Text(L10n.tr("settings.backend.note"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Picker(L10n.tr("settings.chunk"), selection: $settings.dictationChunk) {
                    ForEach(DictationChunk.all, id: \.self) { chunk in
                        switch chunk {
                        case .streaming(let ms): Text(L10n.tr("settings.ms", ms)).tag(chunk)
                        case .wholeUtterance: Text(L10n.tr("settings.chunk.whole")).tag(chunk)
                        }
                    }
                }
                .pickerStyle(.segmented)
                .id(L10n.language)  // the segments keep their first labels otherwise
                .help(L10n.tr("settings.chunk.whole.note"))
                if !settings.streamingDictation {
                    Text(L10n.tr("settings.chunk.whole.note"))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Stepper(value: $settings.endpointSilenceMs, in: AppSettings.endpointRange, step: 100) {
                    Text(settings.endpointSilenceMs == 0 ? L10n.tr("settings.pause.off")
                         : L10n.tr("settings.pause.ms", settings.endpointSilenceMs))
                }
                .disabled(!vadAvailable)
                if !vadAvailable {
                    Text(L10n.tr("settings.vadMissing"))
                        .font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Picker(L10n.tr("settings.output"), selection: $settings.head) {
                    Text(L10n.tr("settings.output.e2e")).tag("e2e")
                    Text(L10n.tr("settings.output.raw")).tag("raw")
                }
            }
            Section(L10n.tr("settings.hotwords")) {
                // The section header names it: the field takes the whole row, the example is its placeholder.
                TextField(L10n.tr("settings.hotwords"), text: $settings.hotwords,
                          prompt: Text(L10n.tr("settings.hotwords.placeholder")), axis: .vertical)
                    .lineLimit(2...5)
                    .labelsHidden()
                Text(L10n.tr("settings.hotwords.note"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The stored hint, shown as "automatic" when this model does not offer it.
    private var languageHint: Binding<String> {
        Binding(get: { ModelCatalog.effectiveLanguage(settings.languageHint, for: settings.model) },
                set: { settings.languageHint = $0 })
    }

    /// Automatic, the mixes, Russian and English first; the other languages by name.
    private var languageHints: [String] {
        let all = ModelCatalog.languageHints(for: settings.model)
        let first = [ModelCatalog.automaticLanguage] + ModelCatalog.languageMixes + ["ru", "en"]
        let rest = all.filter { !first.contains($0) }.sorted { L10n.languageName($0) < L10n.languageName($1) }
        return first.filter(all.contains) + rest
    }

    private func languageLabel(_ hint: String) -> String {
        if hint == ModelCatalog.automaticLanguage { return L10n.tr("settings.language.auto") }
        return hint.split(separator: "-").map { L10n.languageName(String($0)) }.joined(separator: " + ")
    }
}

/// Every downloadable model in one list: the two recognition models, the
/// speaker model and the speech model (Read aloud; its dictionaries are part of it). Download (one at a time), Cancel, Delete…, and Use for a
/// downloaded recognition model that is not the selected one.
struct ModelsSettings: View {
    @ObservedObject var app: AppModel
    @ObservedObject var settings: AppSettings
    @ObservedObject private var library: RecordingLibrary
    /// Observed so the speech model's Delete follows Read Aloud's synthesis.
    @ObservedObject private var readAloud: ReadAloudModel
    /// The model whose Delete… asks for confirmation now.
    @State private var deleting: ModelSpec?

    init(app: AppModel, settings: AppSettings) {
        self.app = app
        self.settings = settings
        library = app.library
        readAloud = app.readAloud
    }

    var body: some View {
        SettingsForm {
            Section {
                ForEach(ModelCatalog.downloadable) { modelRow($0) }
            } footer: {
                Text(L10n.tr("settings.models.note", (ModelStore.directory.path as NSString).abbreviatingWithTildeInPath))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)  // a grouped form's footer is trailing-aligned
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .confirmationDialog(deleting.map { L10n.tr("settings.models.delete.confirm", $0.displayName) } ?? "",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            presenting: deleting) { m in
            Button(L10n.tr("settings.models.delete"), role: .destructive) { app.deleteModel(m) }
            Button(L10n.tr("model.cancel"), role: .cancel) {}
        } message: { m in
            Text(deleteMessage(m))
        }
    }

    @ViewBuilder
    private func modelRow(_ m: ModelSpec) -> some View {
        let installed = app.isInstalled(m)
        let downloading = app.download?.model == m
        let partial = !installed && !downloading && app.partialProgress(m) > 0
        let state = app.modelState(m)
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: installed ? "checkmark.circle.fill" : "arrow.down.circle")
                    .foregroundStyle(installed ? Color.green : Color.secondary)
                Text(m.displayName).font(.body.bold())
                Text(m.sizeLabel).foregroundStyle(.secondary)
                if let badge = badge(m, installed: installed) {
                    Text(badge.text)
                        .font(.caption.bold())
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(badge.color.opacity(0.2)))
                }
                Spacer(minLength: 0)
            }
            Text(m.localizedDescription)
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline) {
                Text(state.text)
                    .font(.caption)
                    .foregroundStyle(state.failed ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if downloading {
                    Button(L10n.tr("model.cancel")) { app.cancelDownload(m) }
                } else {
                    if installed, ModelCatalog.all.contains(m), settings.modelID != m.id {
                        Button(L10n.tr("model.use")) { settings.modelID = m.id }
                    }
                    if !installed {
                        Button(L10n.tr("model.download")) {
                            m == ModelCatalog.diarization ? app.downloadDiarization() : app.download(m)
                        }
                        .disabled(app.download != nil)
                        .help(app.download != nil ? L10n.tr("settings.models.oneAtATime") : "")
                    }
                    if installed || partial {
                        let blocked = deletion(m).blocked
                        Button(L10n.tr("settings.models.delete.button")) { deleting = m }
                            .disabled(blocked != nil)
                            .help(blocked.map(blockedHelp) ?? "")
                    }
                }
            }
            if downloading, let d = app.download {
                ProgressView(value: d.progress)
            }
        }
        .padding(.vertical, 2)
    }

    private func badge(_ m: ModelSpec, installed: Bool) -> (text: String, color: Color)? {
        if m == ModelCatalog.speech { return nil }
        if m == ModelCatalog.diarization {
            return settings.speakers && installed ? (L10n.tr("model.inUse"), .green) : nil
        }
        guard settings.model == m else { return nil }
        return installed ? (L10n.tr("model.inUse"), .green) : (L10n.tr("model.selected"), .orange)
    }

    private func deletion(_ m: ModelSpec) -> ModelCatalog.Deletion {
        app.deletion(of: m)
    }

    private func blockedHelp(_ b: ModelCatalog.Deletion.Blocked) -> String {
        switch b {
        case .downloading: return L10n.tr("settings.models.delete.blocked.downloading")
        case .dictating: return L10n.tr("settings.models.delete.blocked.dictating")
        case .retranscribing: return L10n.tr("settings.models.delete.blocked.retranscribing")
        case .speaking: return L10n.tr("settings.models.delete.blocked.speaking")
        }
    }

    private func deleteMessage(_ m: ModelSpec) -> String {
        let plan = deletion(m)
        var lines: [String]
        if m.files.count > 1 {  // the speech model: the GGUF and its dictionaries, whatever is there
            let files = L10n.plural(m.files.count, one: "settings.models.delete.files.one",
                                    few: "settings.models.delete.files.few", many: "settings.models.delete.files.many")
            lines = [app.isInstalled(m) ? L10n.tr(files, m.files.count, m.megabytes)
                     : L10n.tr("settings.models.delete.parts")]
        } else {
            lines = [app.isInstalled(m) ? L10n.tr("settings.models.delete.file", m.megabytes)
                     : L10n.tr("settings.models.delete.part")]
        }
        if plan.unloadsDictationModel { lines.append(L10n.tr("settings.models.delete.inUse")) }
        if plan.switchesSpeakersOff { lines.append(L10n.tr("settings.models.delete.speakersOff")) }
        return lines.joined(separator: " ")
    }
}

/// Speakers (who said what) in Transcribe a File: the switch and the speaker
/// model's state; the model itself is downloaded or deleted in Models.
struct SpeakersSettings: View {
    @ObservedObject var app: AppModel
    @ObservedObject var settings: AppSettings
    let openModels: () -> Void

    var body: some View {
        SettingsForm {
            Section {
                Toggle(L10n.tr("settings.speakers.toggle"), isOn: $settings.speakers)
                Text(L10n.tr("settings.speakers.note"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                HStack(alignment: .firstTextBaseline) {
                    let state = app.modelState(ModelCatalog.diarization)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.tr("settings.speakers.model", ModelCatalog.diarization.displayName,
                                     ModelCatalog.diarization.megabytes))
                        Text(state.text)
                            .font(.caption)
                            .foregroundStyle(state.failed ? Color.red : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button(L10n.tr("settings.models.open")) { openModels() }
                        .fixedSize()
                }
            }
        }
    }
}

struct CorrectionsSettings: View {
    @ObservedObject var settings: AppSettings
    let vadAvailable: Bool

    var body: some View {
        SettingsForm {
            Section {
                Toggle(L10n.tr("settings.fixPhrases"), isOn: $settings.fixPhrases)
                Text(fixPhrasesNote)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var fixPhrasesNote: String {
        var note = L10n.tr("settings.fixPhrases.note", DictationController.maxBackspaces)
        if settings.endpointSilenceMs == 0 || !vadAvailable {
            note += " " + L10n.tr("settings.fixPhrases.pauseOff")
        }
        return note
    }
}

struct RecordingsSettings: View {
    @ObservedObject var app: AppModel
    @ObservedObject var settings: AppSettings
    let openRecordings: () -> Void
    @State private var confirmDeleteAll = false

    var body: some View {
        SettingsForm {
            Section {
                Toggle(L10n.tr("settings.recordings.keep"), isOn: $settings.keepRecordings)
                Text(L10n.tr("settings.recordings.note",
                             (RecordingStore.defaultDirectory.path as NSString).abbreviatingWithTildeInPath))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                HStack {
                    Button(L10n.tr("settings.recordings.open")) { openRecordings() }
                    Spacer()
                    Button(L10n.tr("settings.recordings.deleteAll"), role: .destructive) { confirmDeleteAll = true }
                        .confirmationDialog(L10n.tr("settings.recordings.deleteAll.confirm"),
                                            isPresented: $confirmDeleteAll) {
                            Button(L10n.tr("settings.recordings.deleteAll"), role: .destructive) {
                                app.library.deleteAll()
                            }
                            Button(L10n.tr("recordings.cancel"), role: .cancel) {}
                        }
                }
            }
        }
    }
}
