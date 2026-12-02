import AVFoundation
import Foundation
import Testing
@testable import LiveDictateCore

/// The app binary's headless commands, run in-process with captured streams.
/// Thread-safe: engine logs reach `err` from the engines' threads.
final class Captured: @unchecked Sendable {
    private let lock = NSLock()
    private var _out = ""
    private var _err = ""
    var input = Data()
    var out: String { lock.lock(); defer { lock.unlock() }; return _out }
    var err: String { lock.lock(); defer { lock.unlock() }; return _err }
    var io: CommandOutput {
        CommandOutput(out: { s in self.lock.lock(); self._out += s; self.lock.unlock() },
                      err: { s in self.lock.lock(); self._err += s + "\n"; self.lock.unlock() },
                      readInput: { self.input })
    }
}

/// The words of a "[mm:ss.s – mm:ss.s] text" output, without the timestamps.
func untimed(_ s: String) -> String {
    EngineIntegrationTests.wordsOnly(s.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression))
}

@Suite(.serialized) struct SayCommandTests {
    @Test func onlyTheCommandNamesAreHeadless() {
        let c = Captured()
        #expect(HeadlessCommand.run(["--l10n-check"], defaults: .init(modelID: nil), io: c.io) == nil)
        #expect(HeadlessCommand.run([], defaults: .init(modelID: nil), io: c.io) == nil)
        #expect(HeadlessCommand.run(["say", "-v", "?"], defaults: .init(modelID: nil), io: c.io) == 0)
        #expect(HeadlessCommand.run(["tts", "-v", "?"], defaults: .init(modelID: nil), io: c.io) == 0)
        #expect(c.out.components(separatedBy: "voice_2").count == 3, "listed by both names")
    }

    @Test func usageMistakesExitWith2() {
        let c = Captured()
        #expect(SayCommand.run(["-o", "out.mp3", "hi"], io: c.io) == 2)
        #expect(c.err.contains(".m4a, .wav, .aiff (.aif), .caf"))
        #expect(SayCommand.run(["--help"], io: c.io) == 0)
        #expect(c.out.hasPrefix("usage: live-dictate say"))
    }

    @Test func aMissingModelSaysWhereAndHowToGetIt() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Captured()
        #expect(SayCommand.run(["Привет."], modelsDirectory: dir, io: c.io) == 1)
        #expect(c.err.contains("GigaEdge TTS"))
        #expect(c.err.contains(dir.path))
        #expect(c.err.contains("gigaedge-tts-f16.gguf  (207949472 bytes)  missing"))
        #expect(c.err.contains("gigaedge-tts-text-ru/morph.dict"))
        #expect(c.err.contains("Settings › Models"))
        #expect(c.err.contains("--download"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty, "nothing downloaded without --download")
    }

    @Test(.enabled(if: SpeechIntegrationTests.available))
    func outputIntoAFolderIsRefusedBeforeTheModelLoads() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let victim = dir.appendingPathComponent("victim.wav")
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: victim.appendingPathComponent("inside.txt"))
        let c = Captured()
        #expect(SayCommand.run(["-o", victim.path, "Привет."], io: c.io) == 1)
        #expect(c.err.contains("is a folder"), "\(c.err)")
        #expect(FileManager.default.fileExists(atPath: victim.appendingPathComponent("inside.txt").path))
        let m = Captured()
        #expect(SayCommand.run(["-o", dir.appendingPathComponent("nope/out.m4a").path, "Привет."], io: m.io) == 1)
        #expect(m.err.contains("does not exist"), "\(m.err)")
        let a = Captured()
        #expect(AsrCommand.writeTextThrows(to: victim))
        _ = a
    }

    @Test func aFolderAsInputIsAClearError() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Captured()
        #expect(SayCommand.run(["-f", dir.path], io: c.io) == 1)
        #expect(c.err.contains("is a folder, not a file"), "\(c.err)")
    }

    @Test func nothingToSayIsAnError() {
        let c = Captured()
        c.input = Data(" … \n".utf8)
        #expect(SayCommand.run([], io: c.io) == 1)
        #expect(c.err.contains("nothing to say"))
        let missing = Captured()
        #expect(SayCommand.run(["-f", "/nonexistent/book.docx"], io: missing.io) == 1)
        #expect(missing.err.contains("no such file"))
    }

    @Test(.enabled(if: SpeechIntegrationTests.available))
    func savesQuietlyAndTheSpeechReadsBack() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("out.wav")
        let c = Captured()
        c.input = Data(SpeechIntegrationTests.sentence.utf8)
        #expect(SayCommand.run(["-v", "male", "--backend", "cpu", "-o", out.path], io: c.io) == 0, "\(c.err)")
        #expect(c.err.isEmpty && c.out.isEmpty, "quiet on success, like say: \(c.err)")
        let file = try AVAudioFile(forReading: out)
        #expect(file.fileFormat.sampleRate == 24_000)
        #expect(Double(file.length) / 24_000 > 2)
        guard EngineIntegrationTests.smallAvailable else { return }
        let a = Captured()
        #expect(AsrCommand.run([out.path, "--model", "v4", "--backend", "cpu"], defaults: .init(modelID: nil), io: a.io) == 0)
        #expect(untimed(a.out) == EngineIntegrationTests.wordsOnly(SpeechIntegrationTests.sentence),
                "\(a.out)")

        // A faster rate makes shorter speech.
        let fast = dir.appendingPathComponent("fast.caf")
        let f = Captured()
        #expect(SayCommand.run(["-v", "male", "-r", "350", "--backend", "cpu", "-o", fast.path,
                                SpeechIntegrationTests.sentence], io: f.io) == 0, "\(f.err)")
        let fastLength = Double(try AVAudioFile(forReading: fast).length)
        #expect(fastLength < Double(file.length) * 0.75, "\(fastLength) vs \(file.length)")
    }
}

@Suite(.serialized) struct AsrCommandTests {
    @Test func aMissingModelSaysWhereToGetIt() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Captured()
        #expect(AsrCommand.run(["a.wav"], defaults: .init(modelID: nil), modelsDirectory: dir, io: c.io) == 1)
        #expect(c.err.contains("GigaAM-v4") && c.err.contains("Settings › Models"))
        #expect(!c.err.contains("--download"))
        let m = Captured()
        #expect(AsrCommand.run(["a.wav", "--model", "multilingual"], defaults: .init(modelID: nil), modelsDirectory: dir,
                               io: m.io) == 1)
        #expect(m.err.contains("gigaam-multilingual-v2-rnnt-q8_0.gguf"))
    }

    @Test(.enabled(if: EngineIntegrationTests.smallAvailable))
    func printsWhatTranscribeAFileShows() throws {
        let sample = EngineIntegrationTests.sample.path
        let c = Captured()
        #expect(AsrCommand.run([sample, "--model", "v4"], defaults: .init(modelID: nil), io: c.io) == 0, "\(c.err)")
        #expect(c.err.isEmpty, "\(c.err)")
        #expect(c.out.hasPrefix("[00:00"))
        #expect(untimed(c.out) == EngineIntegrationTests.wordsOnly(EngineIntegrationTests.referenceText))

        // The same text through -o and through standard input.
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let txt = dir.appendingPathComponent("out.txt")
        let s = Captured()
        s.input = try Data(contentsOf: URL(fileURLWithPath: sample))
        #expect(AsrCommand.run(["-", "-o", txt.path, "--model", "v4"], defaults: .init(modelID: nil), io: s.io) == 0)
        #expect(try String(contentsOf: txt, encoding: .utf8) == c.out)
        #expect(s.out.isEmpty)
    }

    @Test(.enabled(if: EngineIntegrationTests.smallAvailable && DiarizationIntegrationTests.available))
    func speakersOfOneVoiceGiveThePlainText() throws {
        let c = Captured()
        #expect(AsrCommand.run([EngineIntegrationTests.sample.path, "--model", "v4", "--speakers", "--progress"],
                               defaults: .init(modelID: nil), io: c.io) == 0)
        #expect(c.out.hasPrefix("[00:00"))
        #expect(c.err.contains("one voice found"))
    }

    @Test func standardInputIsNamedByItsBytes() {
        func ext(_ s: String) -> String { AsrCommand.sniffExtension(Data(s.utf8)) }
        #expect(ext("RIFF....WAVE") == "wav")
        #expect(ext("FORM....AIFF") == "aiff")
        #expect(ext("caff....") == "caf")
        #expect(ext("fLaC....") == "flac")
        #expect(ext("....ftypM4A ") == "m4a")
        #expect(ext("ID3.....") == "mp3")
        #expect(AsrCommand.sniffExtension(Data([0xFF, 0xFB, 0x90, 0x00])) == "mp3")
    }
}

extension AsrCommand {
    /// For the tests: writing the text over a folder is refused and leaves it.
    static func writeTextThrows(to url: URL) -> Bool {
        do { try writeText("x", to: url); return false } catch { return true }
    }
}

/// Signals inherited as ignored (nohup's SIGHUP, a background job's SIGINT) stay ignored.
@Suite(.serialized) struct SignalWatchTests {
    static func disposition(_ signo: Int32) -> Int {
        var action = sigaction()
        sigaction(signo, nil, &action)
        return unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self)
    }

    @Test func theDecision() {
        #expect(!SignalWatch.shouldWatch(previous: SIG_IGN))
        #expect(SignalWatch.shouldWatch(previous: SIG_DFL))
        #expect(SignalWatch.shouldWatch(previous: nil))
    }

    /// SIGUSR1/SIGUSR2 stand in for SIGHUP/SIGINT: nothing else in the tests uses them.
    @Test func anInheritedIgnoreIsLeftAndEverythingIsRestored() {
        let ignored = SIGUSR1, normal = SIGUSR2
        let ign = unsafeBitCast(SIG_IGN, to: Int.self)
        signal(ignored, SIG_IGN)
        signal(normal, SIG_DFL)
        defer { signal(ignored, SIG_DFL) }
        let watch = SignalWatch([ignored, normal]) { _, _ in }
        #expect(watch.watched == [normal], "the ignored one is not watched")
        #expect(Self.disposition(ignored) == ign, "and stays ignored")
        #expect(Self.disposition(normal) == ign, "watched: ignored by the process, seen by the dispatch source")
        watch.stop()
        #expect(Self.disposition(ignored) == ign, "restored as found: ignored")
        #expect(Self.disposition(normal) == 0, "restored as found: default")
    }
}
