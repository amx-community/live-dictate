import Foundation

/// One downloadable model: a GGUF, plus the files that come with it
/// (`companions`, e.g. the TTS model's dictionaries). Pure data: where each
/// file comes from and how it is verified. Files, downloads and hashing live in
/// LiveDictateCore (ModelStore); the user-facing description is the app's
/// (localized by `id`).
public struct ModelSpec: Equatable, Hashable, Sendable, Identifiable {
    /// Stable id, stored in UserDefaults as the selected model.
    public let id: String
    /// Product name, shown as is in every language.
    public let displayName: String
    /// The file's path relative to the models directory (a companion may sit in a subdirectory).
    public let fileName: String
    /// Pinned to a repository revision (not `main`) so size and hash stay true.
    public let url: URL
    public let expectedSize: Int64
    /// SHA-256 of the file at `url` (the LFS oid on Hugging Face).
    public let expectedSHA256: String
    /// Language codes the checkpoint recognizes.
    public let languages: [String]
    /// Takes the `language` request option (Multilingual-v2's language prior).
    public let supportsLanguageHint: Bool
    /// Further files downloaded, counted and deleted with the model (each with its
    /// own source, size and hash; their own `companions` are ignored). Empty for
    /// a model that is one file.
    public let companions: [ModelSpec]

    public init(id: String, displayName: String, fileName: String, url: URL, expectedSize: Int64,
                expectedSHA256: String, languages: [String], supportsLanguageHint: Bool,
                companions: [ModelSpec] = []) {
        self.id = id
        self.displayName = displayName
        self.fileName = fileName
        self.url = url
        self.expectedSize = expectedSize
        self.expectedSHA256 = expectedSHA256
        self.languages = languages
        self.supportsLanguageHint = supportsLanguageHint
        self.companions = companions
    }

    /// Every file of the model, the main one first.
    public var files: [ModelSpec] { [self] + companions }

    /// The bytes of all its files.
    public var totalSize: Int64 { expectedSize + companions.reduce(0) { $0 + $1.expectedSize } }

    /// Size of all its files in whole decimal megabytes, as Finder shows it (271, 868).
    public var megabytes: Int { Int((Double(totalSize) / 1_000_000).rounded()) }
}

/// The models the app offers, smallest first, and the rules that tie the
/// selection, the files on disk and onboarding together.
public enum ModelCatalog {
    /// GigaAM-v4 RNN-T, Q8_0: Russian and English, the fast default.
    public static let small = ModelSpec(
        id: "gigaam-v4",
        displayName: "GigaAM-v4",
        fileName: "gigaam-v4-rnnt-q8_0.gguf",
        url: URL(string: "https://huggingface.co/amx-community/GigaAM-v4-GGUF/resolve/"
            + "395373afe9eae8f21834bb8f43c3623c9da3c220/gigaam-v4-rnnt-q8_0.gguf")!,
        expectedSize: 270_912_032,
        expectedSHA256: "14ad051b9e61a732aca2b7de8466553a64a6d6749341f2440cc5afa59c4ebe53",
        languages: ["ru", "en"],
        supportsLanguageHint: false)

    /// GigaAM Multilingual-v2 RNN-T, Q8_0: 21 languages, about 2× the compute of v4.
    public static let large = ModelSpec(
        id: "gigaam-multilingual-v2",
        displayName: "GigaAM Multilingual-v2",
        fileName: "gigaam-multilingual-v2-rnnt-q8_0.gguf",
        url: URL(string: "https://huggingface.co/audio-cpp/audio.cpp-gguf/resolve/"
            + "6ce7ba8b319aa35d385a9481d69fc03de14ac72f/GigaAM-ASR-GGUF/gigaam-multilingual-v2-rnnt-q8_0.gguf")!,
        expectedSize: 867_834_368,
        expectedSHA256: "8f51325379f1a82eb6b96af1c21e3e9ab1b93177ab95d7dd5e5d6af382ac9d3f",
        // The order of `language_conditioning.languages` in the GGUF's config.
        languages: ["ru", "en", "kk", "ky", "uz", "be", "fr", "es", "ba", "ka", "hy", "ro", "tk", "az", "tg",
                    "de", "it", "nl", "pl", "pt", "tt"],
        supportsLanguageHint: true)

    public static let all = [small, large]

    /// Nemotron 3 Diarization, Q8_0 (audio.cpp's GGUF of NVIDIA's checkpoint, OpenMDW-1.1):
    /// who spoke when, up to 8 voices, any language. Not a recognition model, so it is
    /// not in `all` (never offered for dictation, never counted for onboarding); it is
    /// downloaded the same way, on demand, when "Speakers" is first switched on, or
    /// from Settings › Models (where it is also deleted).
    public static let diarization = ModelSpec(
        id: "nemotron-3-diarization",
        displayName: "Nemotron 3 Diarization",
        fileName: "nemotron-3-diarization-q8_0.gguf",
        url: URL(string: "https://huggingface.co/audio-cpp/Nemotron-3-Diarization-GGUF/resolve/"
            + "647d39feaa0e91dca5ce355a95403837b76dff56/nemotron-3-diarization-q8_0.gguf")!,
        expectedSize: 106_675_136,
        expectedSHA256: "9a737455bd10123bcf1e036d9a0b07b6e8c42e7d0dd1a5ee4141dc386db46d0b",
        languages: [],
        supportsLanguageHint: false)

    /// The subdirectory of the models directory that holds the TTS model's Russian
    /// dictionaries (its `text_data_path`).
    public static let speechTextDataDirectory = "gigaedge-tts-text-ru"

    /// One of the two CC BY-SA 4.0 dictionaries of GigaEdge TTS's text stage
    /// (`tts/model/text/ru` of ai-sage/GigaEdge-Models). Not in the GGUF, not
    /// bundled: downloaded with the model, from the original repository.
    private static func speechDictionary(_ name: String, size: Int64, sha256: String) -> ModelSpec {
        ModelSpec(
            id: "gigaedge-tts-text-ru/\(name)",
            displayName: name,
            fileName: "\(speechTextDataDirectory)/\(name)",
            url: URL(string: "https://huggingface.co/ai-sage/GigaEdge-Models/resolve/"
                + "d73a095e41605a0c943b3058d37b63e62c77fb5f/tts/model/text/ru/\(name)")!,
            expectedSize: size,
            expectedSHA256: sha256,
            languages: ["ru"],
            supportsLanguageHint: false)
    }

    /// GigaEdge TTS, F16 (audio.cpp family `gigaedge_tts`, MIT): Russian speech
    /// synthesis with two built-in voices, for "Read aloud". With its two CC BY-SA
    /// 4.0 dictionaries ('ё' and number agreement), which are downloaded, counted
    /// and deleted with it. Not a recognition model, so it is not in `all`.
    public static let speech = ModelSpec(
        id: "gigaedge-tts",
        displayName: "GigaEdge TTS",
        fileName: "gigaedge-tts-f16.gguf",
        url: URL(string: "https://huggingface.co/amx-community/GigaEdge-TTS-GGUF/resolve/"
            + "77a0cda3c61825fd146e2903a2590476188381ff/gigaedge-tts-f16.gguf")!,
        expectedSize: 207_949_472,
        expectedSHA256: "0017363fcf5738574f1f7e65e96d599868820d344387a235f60c58184181d770",
        languages: ["ru"],
        supportsLanguageHint: false,
        companions: [
            speechDictionary("yo.dict", size: 732_419,
                             sha256: "2d7af547e7d30393cb85fee248e75b350638d384bba34a4afdd4880bf430c52e"),
            speechDictionary("morph.dict", size: 3_473_259,
                             sha256: "20aa9dcf1d0d7fe0c6df78287933f0bdc577e50e01a021e43823e1bd79a04380"),
        ])

    /// Everything the app can download: the recognition models, the diarizer and
    /// the speech model (the order of Settings › Models).
    public static let downloadable = all + [diarization, speech]

    /// A downloadable model by id (recognition or diarization).
    public static func downloadableModel(id: String) -> ModelSpec? { downloadable.first { $0.id == id } }
    /// Selected when nothing (or an unknown id) is stored.
    public static let `default` = small

    public static func model(id: String) -> ModelSpec? { all.first { $0.id == id } }

    /// The stored selection, or the default for a missing or unknown id.
    public static func resolve(id: String?) -> ModelSpec { id.flatMap(model(id:)) ?? Self.default }

    /// Onboarding is complete with both permissions and at least one model on
    /// disk — any one: a missing *selected* model does not block, the app says
    /// where to download it instead.
    public static func onboardingComplete(microphone: Bool, accessibility: Bool, installed: Set<String>) -> Bool {
        microphone && accessibility && all.contains { installed.contains($0.id) }
    }

    // MARK: deleting a model (Settings › Models)

    /// What deleting a downloaded (or partly downloaded) model takes, decided
    /// before its file is removed.
    public struct Deletion: Equatable, Sendable {
        public enum Blocked: Equatable, Sendable {
            /// Its download runs now: cancel it first.
            case downloading
            /// A dictation is recording (it may be using this model): stop it first.
            case dictating
            /// A recording is being re-transcribed with it: wait or cancel.
            case retranscribing
            /// Read aloud is synthesizing with it: stop it first.
            case speaking
        }

        /// nil: may be deleted now.
        public var blocked: Blocked?
        /// It is the selected dictation model: it is unloaded and the app is left
        /// in the "selected model missing" state (never switched to another model).
        public var unloadsDictationModel: Bool
        /// It is the diarization model: the loaded diarizer is freed and Speakers is
        /// switched off (left on, Transcribe a File would refuse every file for the
        /// missing model; switching it on again downloads the model).
        public var releasesDiarizer: Bool
        public var switchesSpeakersOff: Bool
        /// It is the speech model: Read aloud's loaded synthesizer is freed.
        public var releasesSynthesizer: Bool

        public init(blocked: Blocked? = nil, unloadsDictationModel: Bool = false,
                    releasesDiarizer: Bool = false, switchesSpeakersOff: Bool = false,
                    releasesSynthesizer: Bool = false) {
            self.blocked = blocked
            self.unloadsDictationModel = unloadsDictationModel
            self.releasesDiarizer = releasesDiarizer
            self.switchesSpeakersOff = switchesSpeakersOff
            self.releasesSynthesizer = releasesSynthesizer
        }
    }

    /// The plan for deleting `model`. `downloadingID`: the model downloading now;
    /// `retranscribingID`: the model a recording is being re-transcribed with;
    /// `speaking`: Read aloud is synthesizing now.
    public static func deletion(of model: ModelSpec, selectedID: String?, speakersOn: Bool, dictating: Bool,
                                downloadingID: String?, retranscribingID: String?,
                                speaking: Bool = false) -> Deletion {
        if downloadingID == model.id { return Deletion(blocked: .downloading) }
        if model == speech {
            return speaking ? Deletion(blocked: .speaking) : Deletion(releasesSynthesizer: true)
        }
        if model == diarization {
            return Deletion(releasesDiarizer: true, switchesSpeakersOff: speakersOn)
        }
        // Any recognition model while recording: the one loaded may still be the
        // previous selection (a model switch waits for the dictation to stop).
        if dictating { return Deletion(blocked: .dictating) }
        if retranscribingID == model.id { return Deletion(blocked: .retranscribing) }
        return Deletion(unloadsDictationModel: resolve(id: selectedID) == model)
    }

    /// What dictation can do with the current selection.
    public enum Readiness: Equatable, Sendable {
        /// The selected model is on disk: load it.
        case ready(ModelSpec)
        /// The selected model is not on disk. Dictation is refused (the other
        /// model is never used in its place); `othersInstalled` says whether
        /// switching in Settings would help.
        case selectedMissing(ModelSpec, othersInstalled: Bool)
    }

    public static func readiness(selectedID: String?, installed: Set<String>) -> Readiness {
        let selected = resolve(id: selectedID)
        if installed.contains(selected.id) { return .ready(selected) }
        return .selectedMissing(selected, othersInstalled: all.contains { $0 != selected && installed.contains($0.id) })
    }

    /// Selection after a download finished: the downloaded model becomes the
    /// selection only when the selected model is not on disk and the download
    /// is the only model there — the first model downloaded is the one that
    /// works, whichever it is. Otherwise the selection stays (it is never
    /// switched to a model the user did not pick while the picked one exists).
    public static func selectionAfterDownload(selectedID: String?, downloadedID: String,
                                              installed: Set<String>) -> String {
        let selected = resolve(id: selectedID)
        if installed.contains(selected.id) { return selected.id }
        let others = installed.subtracting([downloadedID])
        return others.isEmpty && model(id: downloadedID) != nil ? downloadedID : selected.id
    }

    // MARK: language hint (Multilingual-v2)

    /// "" = automatic language prior (no `language` option is sent).
    public static let automaticLanguage = ""
    /// The mixes offered besides single languages (equal weight per listed language).
    public static let languageMixes = ["ru-en"]

    /// Hints offered for `model`: automatic, the mixes, then every language. Empty
    /// for a model without a language prior.
    public static func languageHints(for model: ModelSpec) -> [String] {
        model.supportsLanguageHint ? [automaticLanguage] + languageMixes + model.languages : []
    }

    /// The `language` request option to send: the stored hint when `model`
    /// takes one and offers it, otherwise none ("").
    public static func effectiveLanguage(_ hint: String, for model: ModelSpec) -> String {
        let h = hint.trimmingCharacters(in: .whitespaces).lowercased()
        return languageHints(for: model).contains(h) ? h : automaticLanguage
    }
}
