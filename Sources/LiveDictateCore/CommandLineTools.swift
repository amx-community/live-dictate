import Foundation

// The app binary's headless commands. The app's entry point runs them before any
// app setup: no NSApplication, so no menu-bar item, window, Dock icon, hotkey
// tap or permission prompt, and a running copy of the app is not disturbed.
// Arguments: LiveDictateLogic (SayArguments, AsrArguments). Exit status: 0 done,
// 1 failed, 2 usage, 130 interrupted (Ctrl-C).

/// Where the commands write. Tests capture it; the app passes the real streams.
public struct CommandOutput: @unchecked Sendable {
    public var out: (String) -> Void
    public var err: (String) -> Void
    public var readInput: () -> Data

    public init(out: @escaping (String) -> Void, err: @escaping (String) -> Void, readInput: @escaping () -> Data) {
        self.out = out
        self.err = err
        self.readInput = readInput
    }

    public static let standard = CommandOutput(
        out: { FileHandle.standardOutput.write(Data($0.utf8)) },
        err: { FileHandle.standardError.write(Data(($0.hasSuffix("\n") ? $0 : $0 + "\n").utf8)) },
        readInput: { FileHandle.standardInput.readDataToEndOfFile() })
}

/// The headless commands of the app binary, by name.
public enum HeadlessCommand {
    public static let names: Set<String> = ["say", "tts", "asr"]

    /// The settings `asr` takes from the app (what Transcribe a File uses).
    public struct AppDefaults: Sendable {
        public var modelID: String?
        public var head: String
        public var hotwords: String
        public var languageHint: String

        public init(modelID: String?, head: String = "e2e", hotwords: String = "", languageHint: String = "") {
            self.modelID = modelID
            self.head = head
            self.hotwords = hotwords
            self.languageHint = languageHint
        }
    }

    /// `argv` without the program: `["say", …]`, `["asr", …]`. nil when argv[1] is not a command.
    public static func run(_ argv: [String], defaults: AppDefaults, io: CommandOutput = .standard) -> Int32? {
        guard let name = argv.first, names.contains(name) else { return nil }
        let rest = Array(argv.dropFirst())
        switch name {
        case "asr": return AsrCommand.run(rest, defaults: defaults, io: io)
        default: return SayCommand.run(rest, io: io)
        }
    }

    static func errorText(_ error: Error) -> String {
        if let e = error as? ConfigError { return e.description }
        if let e = error as? AudioCppError { return e.description }
        if let e = error as? DocumentText.Failure { return e.description }
        if let e = error as? DownloadError { return e.description }
        return (error as NSError).localizedDescription
    }

    /// Engine logs: warnings too with progress, errors only otherwise.
    static func routeEngineLogs(_ io: CommandOutput, progress: Bool) {
        AudioCppLibrary.setLogHandler({ io.err("audio.cpp: " + $0.trimmingCharacters(in: .newlines)) },
                                      minimumLevel: progress ? 3 : 4)
    }

    static func missingModelMessage(_ model: ModelSpec, purpose: String, directory: URL, downloadFlag: Bool) -> String {
        var lines = ["\(model.displayName) (\(purpose), \(model.megabytes) MB) is not downloaded.",
                     "  expected in \(directory.path):"]
        for f in model.files {
            let url = ModelStore.modelURL(f, in: directory)
            let state = ModelStore.fileSize(url) == f.expectedSize ? "present"
                : FileManager.default.fileExists(atPath: url.path) ? "incomplete" : "missing"
            lines.append("    \(f.fileName)  (\(f.expectedSize) bytes)  \(state)")
        }
        lines.append("  get it: open Live Dictate › Settings › Models › \(model.displayName) › Download"
                     + (downloadFlag ? ",\n          or add --download to this command." : "."))
        return lines.joined(separator: "\n")
    }
}

// MARK: - say / tts

/// `live-dictate say` (alias `tts`): macOS say(1)-compatible text to speech with
/// GigaEdge TTS — the same text reading, splitter and synthesis loop as Read
/// Aloud. Without `-o` it plays each sentence as soon as it is synthesized.
public enum SayCommand {
    public static func run(_ args: [String], modelsDirectory: URL = ModelStore.directory,
                           io: CommandOutput = .standard) -> Int32 {
        let a: SayArguments
        do {
            a = try SayArguments.parse(args)
        } catch CommandLineError.help {
            io.out(SayArguments.usage + "\n")
            return 0
        } catch {
            io.err("live-dictate say: \(error) (live-dictate say --help lists the options)")
            return 2
        }
        if a.listVoices {
            io.out(SpeechVoice.listing + "\n")
            return 0
        }
        func failed(_ message: String) -> Int32 {
            io.err("live-dictate say: " + message)
            return 1
        }
        for flag in a.ignored { io.err("live-dictate say: warning: \(flag) is not supported and was ignored") }

        let text: String
        switch a.input {
        case .message(let m):
            text = m
        case .file(let path):
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: url.path) else { return failed("no such file: \(path)") }
            do { text = try DocumentText.readAny(url) } catch { return failed(HeadlessCommand.errorText(error)) }
        case .standardInput:
            do { text = try DocumentText.utf8Text(io.readInput(), name: "standard input") } catch {
                return failed("standard input is not UTF-8 text")
            }
        }
        let pieces = SentenceSplitter.split(a.readsMarkdown ? MarkdownSpeech.speakableTextOnLargeStack(text) : text)
        guard !pieces.isEmpty else { return failed("there is nothing to say: the text has no words") }

        let model = ModelCatalog.speech
        if !ModelStore.isInstalled(model, in: modelsDirectory) {
            guard a.download else {
                return failed(HeadlessCommand.missingModelMessage(model, purpose: "the speech model with its dictionaries",
                                                                  directory: modelsDirectory, downloadFlag: true))
            }
            if let status = download(model, into: modelsDirectory, progress: a.progress, io: io) { return status }
        }

        // Signals first, before the output file and the model (whose first Metal
        // compile takes ~18 s): Ctrl-C stops the speech at once (the player is closed
        // for good), the loop ends after the sentence in flight and a partial -o file
        // is removed (exit 130). A second Ctrl-C, or SIGTERM / SIGHUP (a closed
        // terminal), removes the partial file and exits at once.
        let player: SpeechPlayer? = a.outputPath == nil ? SpeechPlayer() : nil
        let ahead = PlaybackAhead(limitSamples: aheadSeconds * SpeechSynthesizer.sampleRate)
        let interrupted = Flag()
        let playing = DispatchGroup()
        let partial = Locked<SpeechAudioFileWriter?>(nil)
        let signals = SignalWatch([SIGINT, SIGTERM, SIGHUP]) { signo, count in
            if signo == SIGINT, count == 1 {
                interrupted.set()
                player?.close()  // the queued buffers' callbacks fire: `playing` empties
                ahead.cancel()
                return
            }
            partial.value?.abandon()
            _exit(128 + signo)
        }
        defer { signals.stop() }

        // The output file before the model: a folder, a missing or read-only folder,
        // a read-only target fail before any audio is made.
        var writer: SpeechAudioFileWriter?
        if let path = a.outputPath, let format = a.outputFormat {
            do {
                writer = try SpeechAudioFileWriter(url: URL(fileURLWithPath: path), format: format,
                                                   sampleRate: SpeechSynthesizer.sampleRate)
                partial.value = writer
            } catch {
                return failed(HeadlessCommand.errorText(error))
            }
        }

        HeadlessCommand.routeEngineLogs(io, progress: a.progress)
        let synth: SpeechSynthesizer
        do {
            synth = try SpeechSynthesizer(path: ModelStore.modelURL(model, in: modelsDirectory),
                                          textDataPath: ModelStore.speechTextDataURL(in: modelsDirectory),
                                          backend: Backend(name: a.backend, threads: a.threads))
        } catch {
            writer?.cancel()
            return failed(HeadlessCommand.errorText(error))
        }
        if interrupted.isSet {  // Ctrl-C while the model loaded
            writer?.cancel()
            return 130
        }
        if a.progress {
            io.err(String(format: "model %.2f s, session %.2f s (%@); %@, %@%@", synth.loadSeconds,
                          synth.sessionSeconds, a.backend, sentences(pieces.count), a.voice.rawValue,
                          a.speed.map { String(format: ", speed %.2f", $0) } ?? ""))
        }

        var refused = 0
        var spoken = 0
        var stopError: Error?
        let started = Date()
        do {
            try synth.speak(pieces, voice: a.voice, speed: a.speed) { piece in
                if interrupted.isSet { return false }
                let n = "\(piece.index + 1)/\(pieces.count)"
                if let e = piece.refused {
                    refused += 1
                    io.err("live-dictate say: warning: \(n) skipped, the model refused it (\(e.detail.isEmpty ? e.description : e.detail)): \(piece.piece.text)")
                    return true
                }
                if let writer {
                    do { try writer.append(piece.samples) } catch { stopError = error; return false }
                } else if let player {
                    playing.enter()
                    ahead.add(piece.samples.count)
                    let count = piece.samples.count
                    do {
                        try player.schedule(piece.samples, sampleRate: piece.sampleRate) {
                            ahead.played(count)
                            playing.leave()
                        }
                    } catch {
                        ahead.played(count)
                        playing.leave()
                        stopError = error
                        return false
                    }
                }
                spoken += 1
                if a.progress {
                    io.err(String(format: "%@  %.1f s in %.2f s  %@", n, piece.speechSeconds, piece.wallSeconds,
                                  preview(piece.piece.text)))
                }
                // Playing: at most `aheadSeconds` ahead of the speech.
                return player == nil || (ahead.waitForRoom() && !interrupted.isSet)
            }
        } catch {
            player?.close()
            writer?.cancel()
            return failed(HeadlessCommand.errorText(error))
        }
        if let stopError {
            player?.close()
            writer?.cancel()
            return failed((writer == nil ? "playback failed: " : "could not write: ") + HeadlessCommand.errorText(stopError))
        }
        if let player {
            playing.wait()  // to the end of the speech, or until Ctrl-C closes the player
            player.shutdown()
        }
        if interrupted.isSet {
            writer?.cancel()
            return 130
        }
        guard spoken > 0 else {
            writer?.cancel()
            return failed("the model refused every sentence: nothing was " + (writer == nil ? "said" : "written"))
        }
        let skippedNote = refused > 0 ? ", \(sentences(refused)) skipped" : ""
        if let writer {
            do {
                try writer.finish()
            } catch {
                return failed(HeadlessCommand.errorText(error))
            }
            if a.progress {
                let audio = Double(writer.frames) / Double(writer.sampleRate)
                let total = Date().timeIntervalSince(started)
                io.err(String(format: "wrote %@ (%@): %.1f s of audio in %.1f s (RTF %.3f)%@", writer.url.path,
                              writer.format.rawValue, audio, total, total / max(audio, 0.001), skippedNote))
            }
        } else if a.progress {
            io.err(String(format: "done: %@ in %.1f s%@", sentences(spoken), Date().timeIntervalSince(started), skippedNote))
        }
        return 0
    }

    /// How far synthesis may run ahead of playback.
    static let aheadSeconds = 60

    static func sentences(_ n: Int) -> String { n == 1 ? "1 sentence" : "\(n) sentences" }

    /// Downloads `model` synchronously, progress on stderr; nil when done, else the exit status.
    static func download(_ model: ModelSpec, into directory: URL, progress: Bool, io: CommandOutput) -> Int32? {
        let d = ModelPackageDownloader(model: model, directory: directory)
        io.err("downloading \(model.displayName) (\(model.megabytes) MB) into \(directory.path)")
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var outcome: Result<URL, Error>?
        nonisolated(unsafe) var lastTenth = -1
        d.start(progress: { got, total in
            let tenth = Int(got * 10 / max(total, 1))
            if progress, tenth != lastTenth {
                lastTenth = tenth
                io.err("  \(tenth * 10)%")
            }
        }, completion: {
            outcome = $0
            done.signal()
        })
        done.wait()
        if case .failure(let e) = outcome {
            io.err("live-dictate say: download failed: \(HeadlessCommand.errorText(e))")
            return 1
        }
        return nil
    }

    private static func preview(_ s: String) -> String {
        s.count <= 70 ? s : String(s.prefix(69)) + "…"
    }
}

/// Watches signals on a queue (they are ignored by the process meanwhile) and
/// calls `handler` with the signal and how many of that signal came so far. A
/// signal the process inherited as ignored — `nohup` ignores SIGHUP, a
/// background job of a non-interactive shell SIGINT — stays ignored and is not
/// watched. `stop` restores the dispositions found at the start.
final class SignalWatch: @unchecked Sendable {
    /// The signals watched (those not inherited as ignored).
    let watched: [Int32]
    private var previous: [Int32: sig_t?] = [:]
    private var sources: [DispatchSourceSignal] = []
    private let counts = Locked<[Int32: Int]>([:])

    /// Whether a signal found with disposition `previous` is to be watched: not when it was ignored.
    static func shouldWatch(previous: sig_t?) -> Bool {
        guard let previous else { return true }  // SIG_DFL is a null pointer
        return unsafeBitCast(previous, to: Int.self) != unsafeBitCast(SIG_IGN, to: Int.self)
    }

    init(_ signals: [Int32], handler: @escaping @Sendable (Int32, Int) -> Void) {
        var watched: [Int32] = []
        for signo in signals {
            let old = signal(signo, SIG_IGN)
            guard Self.shouldWatch(previous: old) else { continue }  // inherited as ignored: leave it so
            previous[signo] = old
            watched.append(signo)
            let source = DispatchSource.makeSignalSource(signal: signo, queue: .global(qos: .userInitiated))
            source.setEventHandler { [counts] in
                var n = 0
                counts.update { $0[signo, default: 0] += 1; n = $0[signo]! }
                handler(signo, n)
            }
            source.resume()
            sources.append(source)
        }
        self.watched = watched
    }

    func stop() {
        for source in sources { source.cancel() }
        sources = []
        for (signo, old) in previous { signal(signo, old) }
        previous = [:]
    }
}

/// A value shared between threads.
final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
    func update(_ body: (inout T) -> Void) { lock.lock(); body(&_value); lock.unlock() }
}

/// A flag set from a signal handler's queue and read by the synthesis loop.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

// MARK: - asr

/// `live-dictate asr`: offline transcription of a whole file, with the same code
/// and the same text as Transcribe a File (the app's selected model, output
/// mode, hotwords and language hint unless given; `--speakers` adds Nemotron 3
/// Diarization's replicas).
public enum AsrCommand {
    public static func run(_ args: [String], defaults: HeadlessCommand.AppDefaults,
                           modelsDirectory: URL = ModelStore.directory, vadPath: String? = BundledResources.vadPath(),
                           io: CommandOutput = .standard) -> Int32 {
        let a: AsrArguments
        do {
            a = try AsrArguments.parse(args)
        } catch CommandLineError.help {
            io.out(AsrArguments.usage + "\n")
            return 0
        } catch {
            io.err("live-dictate asr: \(error) (live-dictate asr --help lists the options)")
            return 2
        }
        func failed(_ message: String) -> Int32 {
            io.err("live-dictate asr: " + message)
            return 1
        }
        func note(_ message: String) { if a.progress { io.err(message) } }

        // The model: the one asked for, else the app's selection if downloaded, else any downloaded.
        let installed = ModelStore.installedIDs(in: modelsDirectory)
        let model: ModelSpec
        if let id = a.modelID ?? defaults.modelID.flatMap({ installed.contains($0) ? $0 : nil })
            ?? ModelCatalog.all.first(where: { installed.contains($0.id) })?.id {
            model = ModelCatalog.model(id: id) ?? ModelCatalog.default
        } else {
            model = ModelCatalog.resolve(id: defaults.modelID)
        }
        guard installed.contains(model.id) else {
            return failed(HeadlessCommand.missingModelMessage(model, purpose: "a recognition model",
                                                              directory: modelsDirectory, downloadFlag: false))
        }
        let diarizer = ModelCatalog.diarization
        if a.speakers, !ModelStore.isInstalled(diarizer, in: modelsDirectory) {
            return failed(HeadlessCommand.missingModelMessage(diarizer, purpose: "the speaker model for --speakers",
                                                              directory: modelsDirectory, downloadFlag: false))
        }
        let hint = a.language ?? defaults.languageHint
        let language = ModelCatalog.effectiveLanguage(hint, for: model)
        if let asked = a.language, asked != language {
            io.err("live-dictate asr: warning: --language \(asked) is not offered by \(model.displayName); not used")
        }

        // The audio.
        let samples: [Float]
        do {
            var url = URL(fileURLWithPath: a.input)
            var temporary: URL?
            if a.input == "-" {
                let data = io.readInput()
                let t = FileManager.default.temporaryDirectory
                    .appendingPathComponent("live-dictate-asr-\(UUID().uuidString).\(sniffExtension(data))")
                try data.write(to: t)
                temporary = t
                url = t
            } else if !FileManager.default.fileExists(atPath: url.path) {
                return failed("no such file: \(a.input)")
            }
            defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
            samples = try AudioFileDecoder.decode(url: url)
        } catch {
            return failed("cannot decode \(a.input): \(HeadlessCommand.errorText(error))")
        }
        guard !samples.isEmpty else { return failed("no audio in \(a.input)") }
        let audioSeconds = Double(samples.count) / 16_000
        note(String(format: "%@: %.1f s of audio; %@%@", a.input, audioSeconds, model.displayName,
                    language.isEmpty ? "" : ", language \(language)"))

        HeadlessCommand.routeEngineLogs(io, progress: a.progress)
        let backend = Backend(name: a.backend, threads: a.threads)
        let transcript: OfflineTranscript
        do {
            let loaded = try GigaAMModel(path: ModelStore.modelURL(model, in: modelsDirectory))
            let transcriber = try OfflineTranscriber(model: loaded, head: defaults.head, vadModelPath: vadPath,
                                                     backend: backend)
            note("transcribing…")
            transcript = try transcriber.transcribe(samples: samples, hotwords: defaults.hotwords, language: language)
        } catch {
            return failed(HeadlessCommand.errorText(error))
        }
        note(String(format: "transcribed in %.1f s (RTF %.3f)", transcript.wallSeconds,
                    transcript.wallSeconds / max(audioSeconds, 0.001)))

        var speakers: SpeakerTranscript?
        var speakersFailed: String?
        if a.speakers {
            note("finding speakers…")
            do {
                let d = try Diarizer(path: ModelStore.modelURL(diarizer, in: modelsDirectory), backend: backend)
                    .diarize(samples: samples)
                let s = transcript.speakers(d)
                speakers = s
                note(String(format: "%d speakers, found in %.1f s", s.speakers.count, d.wallSeconds))
                if s.speakers.count < 2 { note("one voice found: the text is shown without speaker labels") }
            } catch {
                speakersFailed = HeadlessCommand.errorText(error)
            }
        }

        let text = transcript.displayText(speakers: speakers, words: a.words) + "\n"
        if let path = a.outputPath {
            do {
                try writeText(text, to: URL(fileURLWithPath: path))
            } catch {
                return failed("could not write \(path): \(HeadlessCommand.errorText(error))")
            }
            note("wrote \(path)")
        } else {
            io.out(text)
        }
        // The text is out either way; a failed --speakers still fails the command.
        if let speakersFailed { return failed("speakers could not be found: \(speakersFailed)") }
        return 0
    }

    /// Writes `text` atomically, refusing a folder at `url` or a missing folder for it.
    static func writeText(_ text: String, to url: URL) throws {
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue {
            throw ConfigError("\(url.path) is a folder, not a file")
        }
        let parent = url.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw ConfigError("the folder \(parent.path) does not exist")
        }
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    /// An extension Core Audio can open standard input's bytes by (it goes by the file name).
    static func sniffExtension(_ data: Data) -> String {
        let b = [UInt8](data.prefix(12))
        func at(_ offset: Int, _ s: String) -> Bool {
            let p = Array(s.utf8)
            return b.count >= offset + p.count && Array(b[offset..<offset + p.count]) == p
        }
        if at(0, "RIFF") { return "wav" }
        if at(0, "FORM") { return "aiff" }
        if at(0, "caff") { return "caf" }
        if at(0, "fLaC") { return "flac" }
        if at(4, "ftyp") { return "m4a" }
        if at(0, "ID3") || (b.count >= 2 && b[0] == 0xFF && b[1] & 0xE0 == 0xE0) { return "mp3" }
        return "wav"
    }
}
