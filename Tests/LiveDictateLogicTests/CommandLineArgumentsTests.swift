import Foundation
import Testing
@testable import LiveDictateLogic

/// `live-dictate say` (alias `tts`): say(1)-compatible arguments.
@Suite struct SayArgumentsTests {
    static func parse(_ s: [String]) throws -> SayArguments { try SayArguments.parse(s) }

    @Test func messageWordsAreJoinedAndNothingMeansStandardInput() throws {
        #expect(try Self.parse(["Привет,", "мир."]).input == .message("Привет, мир."))
        #expect(try Self.parse([]).input == .standardInput)
        #expect(try Self.parse(["-f", "-"]).input == .standardInput)
        #expect(try Self.parse(["-f", "book.docx"]).input == .file("book.docx"))
        #expect(try Self.parse(["--input-file=a b.txt"]).input == .file("a b.txt"))
        #expect(try Self.parse(["-fbook.rtf"]).input == .file("book.rtf"), "getopt-style attached value")
        // After --, words that look like options are words.
        #expect(try Self.parse(["--", "-5", "градусов"]).input == .message("-5 градусов"))
        #expect(throws: CommandLineError.invalid("give either -f FILE or a message, not both")) {
            try Self.parse(["-f", "a.txt", "и", "слова"])
        }
    }

    @Test func voices() throws {
        #expect(try Self.parse(["hi"]).voice == .female, "the default")
        for (name, voice) in [("voice_1", SpeechVoice.female), ("voice_2", .male), ("male", .male), ("Female", .female),
                              ("Мужской", .male), ("женский", .female), ("M", .male)] {
            #expect(try Self.parse(["-v", name, "hi"]).voice == voice, "\(name)")
        }
        #expect(try Self.parse(["--voice=male", "hi"]).voice == .male)
        #expect(try Self.parse(["--voice", "male", "hi"]).voice == .male)
        #expect(try Self.parse(["-vmale", "hi"]).voice == .male)
        #expect(throws: CommandLineError.self) { try Self.parse(["-v", "Alex", "hi"]) }
        let list = try Self.parse(["-v", "?"])
        #expect(list.listVoices)
        #expect(SpeechVoice.listing.split(separator: "\n").count == 2)
        #expect(SpeechVoice.listing.hasPrefix("voice_1             ru_RU    # Female"))
    }

    @Test func rateIsWordsPerMinuteMappedToSpeed() throws {
        #expect(try Self.parse(["hi"]).speed == nil)
        #expect(try Self.parse(["-r", "175", "hi"]).speed == 1)
        #expect(try Self.parse(["--rate=350", "hi"]).speed == 2)
        #expect(try Self.parse(["-r", "87.5", "hi"]).speed == 0.5)
        #expect(try Self.parse(["-r", "10", "hi"]).speed == 0.25, "clamped to the model's range")
        #expect(try Self.parse(["-r", "2000", "hi"]).speed == 4)
        for bad in ["0", "-3", "fast", "nan"] {
            #expect(throws: CommandLineError.self) { try Self.parse(["-r", bad, "hi"]) }
        }
    }

    @Test func outputFormatFollowsTheExtension() throws {
        #expect(try Self.parse(["hi"]).outputPath == nil, "no -o: play")
        for (name, format) in [("a.m4a", AudioFileFormat.m4a), ("a.WAV", .wav), ("a.aiff", .aiff), ("a.aif", .aiff),
                               ("a.caf", .caf)] {
            let a = try Self.parse(["-o", name, "hi"])
            #expect(a.outputFormat == format && a.outputPath == name, "\(name)")
        }
        #expect(try Self.parse(["--output-file=out.m4a", "hi"]).outputFormat == .m4a)
        for bad in ["a.mp3", "a.ogg", "a.txt"] {
            #expect(throws: CommandLineError.self) { try Self.parse(["-o", bad, "hi"]) }
        }
        // As say: a name without an extension is AIFF; --file-format decides when given.
        #expect(try Self.parse(["-o", "out", "hi"]).outputFormat == .aiff)
        #expect(try Self.parse(["-o", "dir.d/out", "hi"]).outputFormat == .aiff)
        for (code, format) in [("AIFF", AudioFileFormat.aiff), ("AIFC", .aiff), ("WAVE", .wav), ("caff", .caf),
                               ("m4af", .m4a), ("mp4f", .m4a)] {
            #expect(try Self.parse(["--file-format=\(code)", "-o", "speech.out", "hi"]).outputFormat == format, "\(code)")
        }
        #expect(try Self.parse(["-o", "a.mp3", "--file-format", "m4af", "hi"]).outputFormat == .m4a)
        #expect(throws: CommandLineError.self) { try Self.parse(["--file-format=MPG3", "-o", "a.mp3", "hi"]) }
    }

    @Test func theUsageSaysHowFilesAreRead() {
        #expect(SayArguments.usage.contains(".docx, .rtf, .odt as documents, any other file as UTF-8 text"))
    }

    @Test func markdownFollowsTheFileUnlessGiven() throws {
        #expect(try Self.parse(["-f", "README.md"]).readsMarkdown)
        #expect(try Self.parse(["-f", "notes.markdown"]).readsMarkdown)
        #expect(!(try Self.parse(["-f", "notes.txt"]).readsMarkdown))
        #expect(!(try Self.parse(["# Привет"]).readsMarkdown), "a message: plain unless asked")
        #expect(try Self.parse(["--markdown", "# Привет"]).readsMarkdown)
        #expect(!(try Self.parse(["--no-markdown", "-f", "README.md"]).readsMarkdown))
        #expect(try Self.parse(["--markdown"]).readsMarkdown, "standard input too")
    }

    @Test func aLoneDashIsStandardInput() throws {
        #expect(try Self.parse(["-"]).input == .standardInput)
        #expect(try Self.parse(["-v", "male", "-"]).input == .standardInput)
        #expect(try Self.parse(["a", "-", "b"]).input == .message("a - b"))
    }

    @Test func extrasAndIgnoredSayOptions() throws {
        let a = try Self.parse(["--progress", "--backend", "cpu", "--threads=8", "--download", "hi"])
        #expect(a.progress && a.backend == "cpu" && a.threads == 8 && a.download)
        #expect(try Self.parse(["hi"]).backend == "metal")
        #expect(throws: CommandLineError.self) { try Self.parse(["--backend", "vulkan", "hi"]) }
        let ignored = try Self.parse(["--file-format=AIFF", "--data-format", "LEI16", "-i", "-a", "1", "hi"])
        #expect(ignored.ignored == ["--data-format", "-i", "-a", "--file-format"], "--file-format without -o")
        #expect(ignored.input == .message("hi"))
        #expect(throws: CommandLineError.invalid("unknown option --bogus")) { try Self.parse(["--bogus", "hi"]) }
        #expect(throws: CommandLineError.help) { try Self.parse(["--help"]) }
        #expect(throws: CommandLineError.invalid("-o needs a value")) { try Self.parse(["-o"]) }
    }
}

/// `live-dictate asr`.
@Suite struct AsrArgumentsTests {
    @Test func parsesTheOptions() throws {
        let a = try AsrArguments.parse(["meeting.m4a", "-o", "out.txt", "--model", "multilingual", "--language", "ru-en",
                                        "--speakers", "--words", "--backend=cpu", "--threads", "6", "--progress"])
        #expect(a.input == "meeting.m4a" && a.outputPath == "out.txt")
        #expect(a.modelID == ModelCatalog.large.id && a.language == "ru-en")
        #expect(a.speakers && a.words && a.progress && a.backend == "cpu" && a.threads == 6)

        let d = try AsrArguments.parse(["a.wav"])
        #expect(d.modelID == nil && d.language == nil && d.outputPath == nil && !d.speakers && d.backend == "metal")
        #expect(try AsrArguments.parse(["-"]).input == "-")
        #expect(try AsrArguments.parse(["a.wav", "-oout.txt"]).outputPath == "out.txt")
        #expect(try AsrArguments.parse(["a.wav", "--language", "auto"]).language == ModelCatalog.automaticLanguage)
    }

    @Test func modelNames() {
        for n in ["v4", "gigaam-v4", "V4"] { #expect(AsrArguments.modelID(named: n) == "gigaam-v4") }
        for n in ["multilingual", "gigaam-multilingual-v2", "v2"] {
            #expect(AsrArguments.modelID(named: n) == "gigaam-multilingual-v2")
        }
        #expect(AsrArguments.modelID(named: "whisper") == nil)
    }

    @Test func mistakes() {
        #expect(throws: CommandLineError.invalid("needs an audio file")) { try AsrArguments.parse([]) }
        #expect(throws: CommandLineError.invalid("one audio file at a time")) { try AsrArguments.parse(["a", "b"]) }
        #expect(throws: CommandLineError.self) { try AsrArguments.parse(["a.wav", "--model", "whisper"]) }
        #expect(throws: CommandLineError.self) { try AsrArguments.parse(["a.wav", "--backend", "cuda"]) }
        #expect(throws: CommandLineError.help) { try AsrArguments.parse(["-h"]) }
    }
}

/// What the app binary does with its arguments: only none (or macOS's own) start the app.
@Suite struct LaunchArgumentsTests {
    @Test func commandsHelpAndMistakes() {
        #expect(LaunchArguments.classify([]) == .app)
        #expect(LaunchArguments.classify(["say", "-v", "male", "Привет"]) == .command("say", ["-v", "male", "Привет"]))
        #expect(LaunchArguments.classify(["tts"]) == .command("tts", []))
        #expect(LaunchArguments.classify(["asr", "a.wav"]) == .command("asr", ["a.wav"]))
        for h in ["help", "-h", "--help"] { #expect(LaunchArguments.classify([h]) == .help) }
        #expect(LaunchArguments.classify(["sya", "hi"]) == .invalid("sya"))
        #expect(LaunchArguments.classify(["--version"]) == .invalid("--version"))
        #expect(LaunchArguments.classify(["file.txt"]) == .invalid("file.txt"))
    }

    @Test func whatMacOSAddsStillStartsTheApp() {
        #expect(LaunchArguments.classify(["-psn_0_123456"]) == .app)
        #expect(LaunchArguments.classify(["-NSDocumentRevisionsDebugMode", "YES"]) == .app)
        #expect(LaunchArguments.classify(["-AppleLanguages", "(ru)"]) == .app)
        #expect(LaunchArguments.classify(["--l10n-check", "-AppleLanguages", "(ru)", "--l10n-switch"]) == .app)
        #expect(LaunchArguments.classify(["-AppleLanguages", "(ru)", "extra"]) == .invalid("extra"))
        #expect(LaunchArguments.classify(["--l10n-switch"]) == .invalid("--l10n-switch"), "only with --l10n-check")
        #expect(LaunchArguments.classify(["--screenshots", "docs/images"]) == .screenshots("docs/images"))
        #expect(LaunchArguments.classify(["--screenshots"]) == .invalid("--screenshots"), "needs the folder")
        #expect(LaunchArguments.classify(["--screenshots", "a", "b"]) == .invalid("--screenshots"))
    }
}
