import Combine
import LiveDictateCore
import Foundation

/// User settings, persisted in UserDefaults (domain io.github.amx-community.live-dictate).
final class AppSettings: ObservableObject {
    private let defaults: UserDefaults

    @Published var hotkeyID: String { didSet { defaults.set(hotkeyID, forKey: Keys.hotkey) } }
    @Published var triggerMode: TriggerMode { didSet { defaults.set(triggerMode.rawValue, forKey: Keys.trigger) } }
    @Published var futureContextMs: Int { didSet { defaults.set(futureContextMs, forKey: Keys.context) } }
    @Published var endpointSilenceMs: Int { didSet { defaults.set(endpointSilenceMs, forKey: Keys.endpoint) } }
    @Published var head: String { didSet { defaults.set(head, forKey: Keys.head) } }
    @Published var hotwords: String { didSet { defaults.set(hotwords, forKey: Keys.hotwords) } }
    @Published var spaceBetweenDictations: Bool { didSet { defaults.set(spaceBetweenDictations, forKey: Keys.space) } }
    /// Re-check each phrase offline (full context) at the pause that ends it and
    /// correct it in place. On by default.
    @Published var fixPhrases: Bool { didSet { defaults.set(fixPhrases, forKey: Keys.fixPhrases) } }
    /// Keep each dictation's audio and what the app did with it ("My Recordings",
    /// the last 100). Off by default; turning it off keeps the existing ones.
    @Published var keepRecordings: Bool { didSet { defaults.set(keepRecordings, forKey: Keys.keepRecordings) } }
    /// "Transcribe a file…" also finds who spoke when (Nemotron 3 Diarization) and
    /// shows the text as replicas "A: …". Off by default; switching it on the first
    /// time downloads the diarization model.
    @Published var speakers: Bool { didSet { defaults.set(speakers, forKey: Keys.speakers) } }
    /// The catalog model dictation uses (ModelCatalog id). A change loads that
    /// model (after the current dictation); a model that is not downloaded is
    /// never replaced by the other one.
    @Published var modelID: String { didSet { defaults.set(modelID, forKey: Keys.model) } }
    /// Multilingual-v2 language hint ("" = automatic). Ignored for a model without one.
    @Published var languageHint: String { didSet { defaults.set(languageHint, forKey: Keys.languageHint) } }
    /// UI language override. Applies at once: L10n switches its strings here,
    /// before the views that observe these settings re-render. Also written to
    /// this app's `AppleLanguages`, for what macOS localizes itself (the
    /// microphone prompt, the Open panel), which follows from the next launch.
    @Published var interfaceLanguage: InterfaceLanguage {
        didSet {
            defaults.set(interfaceLanguage.rawValue, forKey: Keys.interfaceLanguage)
            L10n.select(interfaceLanguage)
            if let code = interfaceLanguage.code {
                defaults.set([code], forKey: Keys.appleLanguages)
            } else {
                defaults.removeObject(forKey: Keys.appleLanguages)  // back to the system order
            }
        }
    }

    /// Where live dictation runs (the streaming session and its VAD): CPU by
    /// default, for everyone (DictationBackend). A change recreates the session,
    /// after the dictation in progress.
    @Published var dictationBackend: DictationBackend {
        didSet { defaults.set(dictationBackend.rawValue, forKey: Keys.dictationBackend) }
    }

    /// false: "No streaming" in the chunk picker — the utterance is recognized as a
    /// whole when the key is released (DictationChunk). From the next dictation.
    @Published var streamingDictation: Bool {
        didSet { defaults.set(streamingDictation, forKey: Keys.streamingDictation) }
    }

    /// The chunk picker's option (a future context, or no streaming).
    var dictationChunk: DictationChunk {
        get { DictationChunk(futureContextMs: futureContextMs, streaming: streamingDictation) }
        set {
            let stored = newValue.stored(keepingContext: futureContextMs)
            if stored.futureContextMs != futureContextMs { futureContextMs = stored.futureContextMs }
            if stored.streaming != streamingDictation { streamingDictation = stored.streaming }
        }
    }

    /// Read aloud's voice (GigaEdge TTS `voice_id`).
    @Published var speechVoice: SpeechVoice { didSet { defaults.set(speechVoice.rawValue, forKey: Keys.speechVoice) } }

    /// The Settings pane shown last; the window opens on it again. Not observed:
    /// the tab controller reads it once when the window opens.
    var settingsTab: SettingsTab { didSet { defaults.set(settingsTab.rawValue, forKey: Keys.settingsTab) } }

    enum Keys {
        static let hotkey = "hotkey"
        static let trigger = "triggerMode"
        static let context = "futureContextMs"
        static let endpoint = "endpointSilenceMs"
        static let head = "head"
        static let hotwords = "hotwords"
        static let space = "spaceBetweenDictations"
        static let fixPhrases = "fixPhrasesOffline"
        static let keepRecordings = "keepRecordings"
        static let speakers = "fileSpeakers"
        static let model = "modelID"
        static let languageHint = "languageHint"
        static let interfaceLanguage = "interfaceLanguage"
        static let settingsTab = "settingsTab"
        static let speechVoice = "speechVoice"
        static let dictationBackend = "dictationBackend"
        static let streamingDictation = "streamingDictation"
        static let appleLanguages = "AppleLanguages"
    }

    static let endpointRange = 0...3000  // 0 = endpointing off

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        hotkeyID = Hotkey(id: defaults.string(forKey: Keys.hotkey) ?? Hotkey.default.id).id
        triggerMode = TriggerMode(rawValue: defaults.string(forKey: Keys.trigger) ?? "") ?? .toggle
        let ctx = defaults.object(forKey: Keys.context) as? Int ?? 160
        futureContextMs = StreamConfig.allowedContexts.contains(ctx) ? ctx : 160
        let ep = defaults.object(forKey: Keys.endpoint) as? Int ?? 500
        endpointSilenceMs = min(max(ep, Self.endpointRange.lowerBound), Self.endpointRange.upperBound)
        let h = defaults.string(forKey: Keys.head) ?? "e2e"
        head = (h == "raw") ? "raw" : "e2e"
        hotwords = defaults.string(forKey: Keys.hotwords) ?? ""
        spaceBetweenDictations = defaults.object(forKey: Keys.space) as? Bool ?? true
        fixPhrases = defaults.object(forKey: Keys.fixPhrases) as? Bool ?? true
        keepRecordings = defaults.object(forKey: Keys.keepRecordings) as? Bool ?? false
        speakers = defaults.object(forKey: Keys.speakers) as? Bool ?? false
        modelID = ModelCatalog.resolve(id: defaults.string(forKey: Keys.model)).id
        languageHint = defaults.string(forKey: Keys.languageHint) ?? ModelCatalog.automaticLanguage
        interfaceLanguage = InterfaceLanguage(rawValue: defaults.string(forKey: Keys.interfaceLanguage) ?? "") ?? .system
        settingsTab = SettingsTab(rawValue: defaults.string(forKey: Keys.settingsTab) ?? "") ?? .general
        speechVoice = SpeechVoice(rawValue: defaults.string(forKey: Keys.speechVoice) ?? "") ?? .female
        dictationBackend = DictationBackend(stored: defaults.string(forKey: Keys.dictationBackend))
        streamingDictation = defaults.object(forKey: Keys.streamingDictation) as? Bool ?? true
    }

    var hotkey: Hotkey { Hotkey(id: hotkeyID) }
    var model: ModelSpec { ModelCatalog.resolve(id: modelID) }
    /// The `language` option to send for the selected model ("" = none).
    var effectiveLanguage: String { ModelCatalog.effectiveLanguage(languageHint, for: model) }

    func streamConfig(vadPath: String?) -> StreamConfig {
        StreamConfig(futureContextMs: futureContextMs, head: head, vadModelPath: vadPath,
                     endpointSilenceMs: endpointSilenceMs, hotwords: hotwords, language: effectiveLanguage,
                     backend: Backend(name: dictationBackend.backendName))
    }
}

/// The in-app UI language choice. The language names are endonyms, shown
/// untranslated so each is recognizable from the other language.
enum InterfaceLanguage: String, CaseIterable {
    case system, en, ru

    /// The `AppleLanguages` entry, nil for the system order.
    var code: String? { self == .system ? nil : rawValue }

    var label: String {
        switch self {
        case .system: return L10n.tr("settings.appLanguage.system")
        case .en: return "English"
        case .ru: return "Русский"
        }
    }
}
