import Foundation

// The app binary's headless commands (`live-dictate say|tts|asr …`): their
// arguments, parsed here without touching files, models or audio, so the rules
// are unit-tested. LiveDictateCore runs them.

/// A built-in voice of GigaEdge TTS (the `voice_id` request option).
public enum SpeechVoice: String, CaseIterable, Sendable {
    case female = "voice_1"
    case male = "voice_2"

    /// Names `-v` accepts besides the id, lowercased: English, the Russian UI
    /// labels («Женский», «Мужской») and short forms.
    public var aliases: [String] {
        switch self {
        case .female: return ["female", "f", "woman", "женский", "женщина", "ж"]
        case .male: return ["male", "m", "man", "мужской", "мужчина", "м"]
        }
    }

    /// A voice by its id or any alias, ignoring case.
    public static func named(_ name: String) -> SpeechVoice? {
        let n = name.trimmingCharacters(in: .whitespaces).lowercased()
        return allCases.first { $0.rawValue == n || $0.aliases.contains(n) }
    }

    /// `say -v '?'`-style lines: name, language, `# description`.
    public static var listing: String {
        allCases.map { v in
            let description = v == .female ? "Female voice of GigaEdge TTS" : "Male voice of GigaEdge TTS"
            return v.rawValue.padding(toLength: 20, withPad: " ", startingAt: 0) + "ru_RU    # "
                + description + " (also: " + v.aliases.prefix(4).joined(separator: ", ") + ")"
        }.joined(separator: "\n")
    }
}

/// `say -r` words per minute → GigaEdge TTS `speed`.
public enum SpeechRate {
    /// say's default rate; the model's own tempo (speed 1) is taken as this.
    public static let wordsPerMinuteAtSpeedOne = 175.0
    /// The model's `speed` range.
    public static let speedRange = 0.25...4.0

    public static func speed(wordsPerMinute: Double) -> Double {
        min(max(wordsPerMinute / wordsPerMinuteAtSpeedOne, speedRange.lowerBound), speedRange.upperBound)
    }
}

/// The formats spoken text is saved in, by file extension.
public enum AudioFileFormat: String, CaseIterable, Sendable {
    /// AAC in an MPEG-4 container.
    case m4a
    /// 16-bit PCM.
    case wav
    /// 16-bit PCM, big-endian (say's own default).
    case aiff
    /// Core Audio Format, 16-bit PCM.
    case caf

    public init?(fileExtension: String) {
        switch fileExtension.lowercased() {
        case "m4a": self = .m4a
        case "wav", "wave": self = .wav
        case "aiff", "aif": self = .aiff
        case "caf": self = .caf
        default: return nil
        }
    }

    public var fileExtension: String { rawValue }

    /// say's `--file-format`: its four-character codes (`AIFF`, `AIFC`, `WAVE`,
    /// `caff`, `m4af`, `mp4f`) or a format's name.
    public init?(fileFormatCode code: String) {
        switch code.trimmingCharacters(in: .whitespaces).lowercased() {
        case "aiff", "aifc", "aif": self = .aiff
        case "wave", "wav": self = .wav
        case "caff", "caf": self = .caf
        case "m4af", "mp4f", "m4a": self = .m4a
        default: return nil
        }
    }

    /// The extensions accepted, for messages.
    public static let acceptedExtensions = ".m4a, .wav, .aiff (.aif), .caf"
}

/// A command-line mistake: `help` asks for the usage (exit 0), `invalid` is an
/// error (exit 2).
public enum CommandLineError: Error, Equatable, CustomStringConvertible {
    case help
    case invalid(String)

    public var description: String {
        switch self {
        case .help: return "help"
        case .invalid(let why): return why
        }
    }
}

/// Splits `--name=value` and attached short values (`-vmale`) so both commands
/// read options the way getopt_long does.
struct OptionReader {
    private var args: [String]
    private var index = 0
    /// Everything after `--` is positional.
    private(set) var onlyPositional = false

    init(_ args: [String]) { self.args = args }

    mutating func next() -> String? {
        guard index < args.count else { return nil }
        defer { index += 1 }
        return args[index]
    }

    /// The value of `flag`: the text after `=` / after a short flag, or the next argument.
    mutating func value(of flag: String, inline: String?) throws -> String {
        if let inline { return inline }
        guard let v = next() else { throw CommandLineError.invalid("\(flag) needs a value") }
        return v
    }

    /// `--name=value` → ("--name", "value"); `-vX` (for one of `shortWithValue`) → ("-v", "X").
    static func split(_ arg: String, shortWithValue: Set<Character>) -> (flag: String, inline: String?) {
        if arg.hasPrefix("--"), let eq = arg.firstIndex(of: "=") {
            return (String(arg[..<eq]), String(arg[arg.index(after: eq)...]))
        }
        if arg.count > 2, arg.hasPrefix("-"), !arg.hasPrefix("--"),
           let c = arg.dropFirst().first, shortWithValue.contains(c) {
            return ("-" + String(c), String(arg.dropFirst(2)))
        }
        return (arg, nil)
    }
}

/// `live-dictate say [-v voice] [-r rate] [-o outfile] [-f file | message ...]`,
/// compatible with macOS say(1): message words are joined by spaces; `-f file`
/// reads a .docx, .rtf or .odt as a document and any other file as UTF-8 text;
/// `-f -`, or neither a message nor
/// `-f`, reads standard input. Without `-o` the speech is played on the default
/// output device. GNU-style aliases `--voice=`, `--rate=`, `--output-file=`,
/// `--input-file=`. The output format follows `--file-format` when given (say's
/// codes `AIFF`, `AIFC`, `WAVE`, `caff`, `m4af`), else the extension; a name
/// without one is AIFF, as with say. A lone `-` message reads standard input.
/// say's options that do not apply here (`--data-format`, `--channels`,
/// `--bit-rate`, `--quality`, `-a`/`--audio-device`, `-i`/`--interactive`,
/// `-n`/`--network-send`) are accepted and ignored with a warning. Extra:
/// `--backend metal|cpu`, `--threads N`, `--download`.
public struct SayArguments: Equatable, Sendable {
    public enum Input: Equatable, Sendable {
        case message(String)
        case file(String)
        case standardInput
    }

    public var input: Input = .standardInput
    public var voice: SpeechVoice = .female
    /// `-v '?'`: list the voices and exit.
    public var listVoices = false
    /// `-r`: words per minute, nil for the model's own tempo.
    public var wordsPerMinute: Double?
    /// `-o`; nil plays the speech.
    public var outputPath: String?
    public var outputFormat: AudioFileFormat?
    public var progress = false
    public var backend = "metal"
    public var threads = 4
    /// Download the speech model first when it is missing.
    public var download = false
    /// `--markdown` / `--no-markdown`; nil: Markdown for a `-f` file named .md or .markdown.
    public var markdown: Bool?
    /// say options accepted and ignored, for warnings.
    public var ignored: [String] = []

    /// The text is read as Markdown (MarkdownSpeech): as `--markdown`/`--no-markdown`
    /// say, else for a `-f` file named .md or .markdown.
    public var readsMarkdown: Bool {
        if let markdown { return markdown }
        if case .file(let path) = input { return MarkdownSpeech.isMarkdownFile(path) }
        return false
    }

    /// The GigaEdge `speed` for `-r`, nil without it.
    public var speed: Double? { wordsPerMinute.map { SpeechRate.speed(wordsPerMinute: $0) } }

    public init() {}

    public static let usage = """
        usage: live-dictate say [-v voice] [-r rate] [-o outfile] [-f file | message ...] [--progress]
                                [--markdown | --no-markdown] [--backend metal|cpu] [--threads N] [--download]
          (also: live-dictate tts …; the same command)
          message        words to speak, joined by spaces; none and no -f: standard input
          -f, --input-file=FILE   .docx, .rtf, .odt as documents, any other file as UTF-8 text;
                                  - for standard input
          -o, --output-file=FILE  save instead of playing: .m4a (AAC), .wav, .aiff/.aif, .caf
                                  (no extension: AIFF); --file-format=AIFF|WAVE|caff|m4af decides it
          -v, --voice=VOICE       voice_1 (female, default) or voice_2 (male); -v '?' lists them
          -r, --rate=WPM          words per minute; 175 is the voice's own tempo (0.25×–4×)
          --progress              progress on standard error (otherwise quiet on success)
          --backend metal|cpu     where the model runs (default metal); --threads N for cpu
          --markdown, --no-markdown  read the text as Markdown (structure spoken, code skipped) or
                                  not; default: Markdown for a -f file named .md or .markdown
          --download              download the speech model first if it is missing (212 MB)
        """

    private static let ignoredWithValue: Set<String> = ["--data-format", "--channels", "--bit-rate",
                                                       "--quality", "-a", "--audio-device", "-n", "--network-send"]
    private static let ignoredFlags: Set<String> = ["-i", "--interactive"]

    /// `args`: what follows `say` (or `tts`).
    public static func parse(_ args: [String]) throws -> SayArguments {
        var a = SayArguments()
        var reader = OptionReader(args)
        var words: [String] = []
        var file: String?
        var fileFormat: String?
        var rest = false
        while let arg = reader.next() {
            if rest || arg == "-" || !arg.hasPrefix("-") || arg.count == 1 {
                words.append(arg)
                continue
            }
            if arg == "--" { rest = true; continue }
            let (flag, inline) = OptionReader.split(arg, shortWithValue: ["v", "r", "o", "f", "a", "n"])
            switch flag {
            case "-h", "--help":
                throw CommandLineError.help
            case "-v", "--voice":
                let v = try reader.value(of: flag, inline: inline)
                if v == "?" {
                    a.listVoices = true
                } else if let voice = SpeechVoice.named(v) {
                    a.voice = voice
                } else {
                    throw CommandLineError.invalid("unknown voice \"\(v)\" (try -v '?')")
                }
            case "-r", "--rate":
                let v = try reader.value(of: flag, inline: inline)
                guard let wpm = Double(v), wpm > 0, wpm.isFinite else {
                    throw CommandLineError.invalid("the rate must be a positive number of words per minute, got \"\(v)\"")
                }
                a.wordsPerMinute = wpm
            case "-o", "--output-file":
                a.outputPath = try reader.value(of: flag, inline: inline)
            case "--file-format":
                fileFormat = try reader.value(of: flag, inline: inline)
            case "-f", "--input-file":
                file = try reader.value(of: flag, inline: inline)
            case "--progress":
                a.progress = true
            case "--backend":
                let b = try reader.value(of: flag, inline: inline)
                guard b == "metal" || b == "cpu" else { throw CommandLineError.invalid("--backend metal|cpu, got \"\(b)\"") }
                a.backend = b
            case "--threads":
                let t = try reader.value(of: flag, inline: inline)
                guard let n = Int(t), n > 0 else { throw CommandLineError.invalid("--threads needs a positive number, got \"\(t)\"") }
                a.threads = n
            case "--download":
                a.download = true
            case "--markdown":
                a.markdown = true
            case "--no-markdown":
                a.markdown = false
            case _ where ignoredWithValue.contains(flag):
                _ = try reader.value(of: flag, inline: inline)
                a.ignored.append(flag)
            case _ where ignoredFlags.contains(flag):
                a.ignored.append(flag)
            default:
                throw CommandLineError.invalid("unknown option \(arg)")
            }
        }
        if a.listVoices { return a }
        if let path = a.outputPath {
            if let code = fileFormat {
                guard let format = AudioFileFormat(fileFormatCode: code) else {
                    throw CommandLineError.invalid("unsupported --file-format \(code) (AIFF, AIFC, WAVE, caff, m4af)")
                }
                a.outputFormat = format
            } else {
                let ext = (path as NSString).pathExtension
                guard let format = ext.isEmpty ? .aiff : AudioFileFormat(fileExtension: ext) else {
                    throw CommandLineError.invalid("cannot save \"\((path as NSString).lastPathComponent)\": "
                        + "the file name must end in \(AudioFileFormat.acceptedExtensions) (or give --file-format)")
                }
                a.outputFormat = format
            }
        } else if fileFormat != nil {
            a.ignored.append("--file-format")  // nothing is saved
        }
        if words == ["-"] { words = [] }  // say's lone "-": standard input
        if let file {
            guard words.isEmpty else { throw CommandLineError.invalid("give either -f FILE or a message, not both") }
            a.input = file == "-" ? .standardInput : .file(file)
        } else if !words.isEmpty {
            a.input = .message(words.joined(separator: " "))
        }
        return a
    }
}

/// `live-dictate asr <audiofile> [-o out.txt] [--model v4|multilingual] [--language CODE]
/// [--speakers] [--backend metal|cpu] [--progress]`: offline transcription of a
/// whole file, as Transcribe a File does. `-` reads the audio from standard input.
public struct AsrArguments: Equatable, Sendable {
    public var input = ""
    public var outputPath: String?
    /// A catalog id; nil for the app's selection (or whichever model is downloaded).
    public var modelID: String?
    /// The language hint (Multilingual-v2); nil for the app's setting.
    public var language: String?
    public var speakers = false
    public var words = false
    public var backend = "metal"
    public var threads = 4
    public var progress = false

    public init() {}

    public static let usage = """
        usage: live-dictate asr <audiofile> [-o out.txt] [--model v4|multilingual] [--language CODE]
                                [--speakers] [--words] [--backend metal|cpu] [--threads N] [--progress]
          <audiofile>   wav, m4a, aiff, mp3, caf, flac… (anything Core Audio decodes); - for standard input
          -o FILE       write the text to FILE instead of standard output
          --model       v4 (GigaAM-v4) or multilingual (GigaAM Multilingual-v2); default: the model selected
                        in the app, else the one downloaded
          --language    Multilingual-v2's language hint: auto, ru-en, ru, en, es, …; default: the app's
          --speakers    who said what (Nemotron 3 Diarization): "[mm:ss] A: …" replicas
          --words       add the word lines (start time, word, confidence)
          --progress    progress on standard error
        """

    /// `--model` names: the catalog ids and short forms.
    public static func modelID(named name: String) -> String? {
        switch name.lowercased() {
        case "v4", "gigaam-v4", "small": return ModelCatalog.small.id
        case "multilingual", "multilingual-v2", "v2", "gigaam-multilingual-v2", "large": return ModelCatalog.large.id
        default: return nil
        }
    }

    /// `args`: what follows `asr`.
    public static func parse(_ args: [String]) throws -> AsrArguments {
        var a = AsrArguments()
        var reader = OptionReader(args)
        var positional: [String] = []
        var rest = false
        while let arg = reader.next() {
            if rest || arg == "-" || !arg.hasPrefix("-") || arg.count == 1 {
                positional.append(arg)
                continue
            }
            if arg == "--" { rest = true; continue }
            let (flag, inline) = OptionReader.split(arg, shortWithValue: ["o"])
            switch flag {
            case "-h", "--help": throw CommandLineError.help
            case "-o", "--output-file", "--output": a.outputPath = try reader.value(of: flag, inline: inline)
            case "--model":
                let m = try reader.value(of: flag, inline: inline)
                guard let id = modelID(named: m) else {
                    throw CommandLineError.invalid("unknown model \"\(m)\" (v4 or multilingual)")
                }
                a.modelID = id
            case "--language":
                let l = try reader.value(of: flag, inline: inline).trimmingCharacters(in: .whitespaces).lowercased()
                a.language = l == "auto" ? ModelCatalog.automaticLanguage : l
            case "--speakers": a.speakers = true
            case "--words": a.words = true
            case "--progress": a.progress = true
            case "--backend":
                let b = try reader.value(of: flag, inline: inline)
                guard b == "metal" || b == "cpu" else { throw CommandLineError.invalid("--backend metal|cpu, got \"\(b)\"") }
                a.backend = b
            case "--threads":
                let t = try reader.value(of: flag, inline: inline)
                guard let n = Int(t), n > 0 else { throw CommandLineError.invalid("--threads needs a positive number, got \"\(t)\"") }
                a.threads = n
            default:
                throw CommandLineError.invalid("unknown option \(arg)")
            }
        }
        guard positional.count == 1 else {
            throw CommandLineError.invalid(positional.isEmpty ? "needs an audio file" : "one audio file at a time")
        }
        a.input = positional[0]
        return a
    }
}

/// What the app binary was started for: the app, a headless command, or a
/// mistake. Arguments macOS itself may add are passed through to the app: a
/// `-psn_…` process serial number, `-NS…` / `-Apple…` defaults with their
/// values (e.g. `-AppleLanguages '(ru)'`), and the hidden `--l10n-check` (with
/// its modifier `--l10n-switch`, which alone is a mistake). Anything else is not a way to start the app: without this,
/// `live-dictate --help` or a typo would start a second menu-bar instance.
public enum LaunchArguments {
    public enum Mode: Equatable, Sendable {
        case app
        case command(String, [String])
        case help
        case invalid(String)
        /// Hidden, for the README: `--screenshots <dir>` renders the windows
        /// offscreen with synthetic content into `<dir>` (scripts/screenshots.sh).
        case screenshots(String)
    }

    public static let commands = ["say", "tts", "asr"]

    public static let usage = """
        usage: live-dictate                     start the menu-bar app
               live-dictate say [options] [message ...]   speak Russian text (like say(1)); also: tts
               live-dictate asr <audiofile> [options]     transcribe a file
               live-dictate <command> --help              the command's options
        """

    /// `args`: argv without the program.
    public static func classify(_ args: [String]) -> Mode {
        guard let first = args.first else { return .app }
        if commands.contains(first) { return .command(first, Array(args.dropFirst())) }
        if ["help", "-h", "--help"].contains(first) { return .help }
        if first == "--screenshots" {
            return args.count == 2 && !args[1].isEmpty ? .screenshots(args[1]) : .invalid(first)
        }
        // --l10n-switch is a modifier of the hidden --l10n-check, nothing alone.
        let check = args.contains("--l10n-check")
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg.hasPrefix("-psn_") || arg == "--l10n-check" || (check && arg == "--l10n-switch") {
                i += 1
            } else if arg.hasPrefix("-NS") || arg.hasPrefix("-Apple") {
                i += 2  // a defaults pair: the key and its value
            } else {
                return .invalid(arg)
            }
        }
        return .app
    }
}
