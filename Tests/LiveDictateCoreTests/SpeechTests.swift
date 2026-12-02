import AVFoundation
import AppKit
import Foundation
import Testing
@testable import LiveDictateCore

/// Read aloud's documents: plain text out of txt, rtf, docx and odt.
@Suite struct DocumentTextTests {
    static let text = "Первый абзац. Второе предложение!\n\nВторой абзац: «ёлка», 3.5 и т. д."

    static func write(_ attributed: NSAttributedString, _ type: NSAttributedString.DocumentType, ext: String,
                      in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("doc.\(ext)")
        let data = try attributed.data(from: NSRange(location: 0, length: attributed.length),
                                       documentAttributes: [.documentType: type])
        try data.write(to: url)
        return url
    }

    @Test func readsEveryFormatAsPlainText() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bold = NSMutableAttributedString(string: Self.text)
        bold.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: 14), range: NSRange(location: 0, length: 6))

        let txt = dir.appendingPathComponent("doc.txt")
        try Data(("\u{FEFF}" + Self.text).utf8).write(to: txt)  // a BOM is dropped
        #expect(try DocumentText.read(txt) == Self.text)

        for (type, ext) in [(NSAttributedString.DocumentType.rtf, "rtf"), (.officeOpenXML, "docx"), (.openDocument, "odt")] {
            let url = try Self.write(bold, type, ext: ext, in: dir)
            #expect(DocumentText.documentType(for: url) == type)
            let read = try DocumentText.read(url)
            // Paragraph ends may come back as \n or \n\n; the words and the order are what matter.
            #expect(SentenceSplitter.split(read).map(\.text) == SentenceSplitter.split(Self.text).map(\.text), "\(ext): \(read)")
        }
    }

    @Test func refusesTextThatIsNotUTF8() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("cp1251.txt")
        try "Привет".data(using: .windowsCP1251)!.write(to: url)
        #expect(throws: DocumentText.Failure.self) { try DocumentText.read(url) }
        let broken = dir.appendingPathComponent("broken.docx")
        try Data("not a zip".utf8).write(to: broken)
        #expect(throws: DocumentText.Failure.self) { try DocumentText.read(broken) }
        // An extension that is not a supported document is refused, not read as UTF-8.
        let pdf = dir.appendingPathComponent("book.pdf")
        try Data("Привет".utf8).write(to: pdf)
        #expect(throws: DocumentText.Failure.unsupported("book.pdf")) { try DocumentText.read(pdf) }
        #expect(DocumentText.documentType(for: dir.appendingPathComponent("noextension")) == nil)
    }
}

/// Saving the synthesized speech.
@Suite struct SpeechAudioFileTests {
    @Test(arguments: SpeechAudioFile.Format.allCases)
    func writesAFileOfTheSameLength(_ format: SpeechAudioFile.Format) throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rate = 24_000
        // 1.5 s of a 440 Hz tone, with one sample over full scale (clipped, not wrapped).
        var samples = (0..<(rate * 3 / 2)).map { Float(sin(2 * Double.pi * 440 * Double($0) / Double(rate))) * 0.5 }
        samples[100] = 1.7
        let url = dir.appendingPathComponent("out.\(format.fileExtension)")
        try SpeechAudioFile.write(samples, sampleRate: rate, to: url, format: format)
        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.sampleRate == Double(rate))
        #expect(file.fileFormat.channelCount == 1)
        switch format {
        case .wav, .aiff, .caf:
            #expect(file.fileFormat.settings[AVFormatIDKey] as? UInt32 == kAudioFormatLinearPCM)
            #expect(file.fileFormat.settings[AVLinearPCMIsBigEndianKey] as? Bool == (format == .aiff))
            #expect(file.fileFormat.settings[AVLinearPCMBitDepthKey] as? Int == 16)
            #expect(file.length == AVAudioFramePosition(samples.count))
            let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
            try file.read(into: buf)
            let back = buf.floatChannelData![0]
            #expect(abs(back[100] - 1) < 0.001, "clipped to full scale")
            #expect(abs(back[1000] - samples[1000]) < 0.001)
        case .m4a:
            #expect(file.fileFormat.settings[AVFormatIDKey] as? UInt32 == kAudioFormatMPEG4AAC)
            // AAC frames: within a frame or two of the input (priming is trimmed by the reader).
            #expect(abs(Int(file.length) - samples.count) <= 2048, "\(file.length) vs \(samples.count)")
        }
        // The file type follows the extension.
        let types: [SpeechAudioFile.Format: String] = [.wav: "WAVE", .aiff: "AIFC", .caf: "caff", .m4a: "m4af"]
        #expect(Self.fileType(url) == types[format], "\(Self.fileType(url) ?? "?")")
        // Writing again replaces the file.
        try SpeechAudioFile.write(Array(samples.prefix(rate)), sampleRate: rate, to: url, format: format)
        #expect(abs(Int(try AVAudioFile(forReading: url).length) - rate) <= 2048)
    }
}

extension SpeechAudioFileTests {
    /// The Core Audio file type of `url`, as a four-character code.
    static func fileType(_ url: URL) -> String? {
        var id: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &id) == noErr, let id else { return nil }
        defer { AudioFileClose(id) }
        var type: AudioFileTypeID = 0
        var size = UInt32(MemoryLayout<AudioFileTypeID>.size)
        guard AudioFileGetProperty(id, kAudioFilePropertyFileFormat, &size, &type) == noErr else { return nil }
        return String(bytes: [24, 16, 8, 0].map { UInt8((type >> $0) & 0xff) }, encoding: .ascii)
    }
}

/// The speech model on disk: a GGUF and two dictionaries in a subdirectory,
/// installed only when all three are there at their sizes.
@Suite struct SpeechModelStoreTests {
    @Test func installedOnlyWithEveryFile() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = ModelCatalog.speech
        #expect(ModelStore.speechTextDataURL(in: dir).lastPathComponent == "gigaedge-tts-text-ru")
        #expect(ModelStore.modelURL(m.companions[0], in: dir).deletingLastPathComponent().standardizedFileURL
            == ModelStore.speechTextDataURL(in: dir).standardizedFileURL)
        #expect(ModelStore.partialBytes(m, in: dir) == 0)

        try ModelStoreTests.makeFile(ModelStore.modelURL(m, in: dir), size: m.expectedSize)
        #expect(!ModelStore.isInstalled(m, in: dir), "the dictionaries are missing")
        #expect(ModelStore.partialBytes(m, in: dir) == m.expectedSize, "the GGUF in place counts towards the model")

        try FileManager.default.createDirectory(at: ModelStore.speechTextDataURL(in: dir), withIntermediateDirectories: true)
        try ModelStoreTests.makeFile(ModelStore.modelURL(m.companions[0], in: dir), size: m.companions[0].expectedSize)
        try ModelStoreTests.makeFile(ModelStore.partialURL(m.companions[1], in: dir), size: 1_000)
        #expect(!ModelStore.isInstalled(m, in: dir))
        #expect(ModelStore.partialBytes(m, in: dir) == m.expectedSize + m.companions[0].expectedSize + 1_000)
        #expect(ModelPackageDownloader(model: m, directory: dir).resumeOffset == ModelStore.partialBytes(m, in: dir))

        try ModelStoreTests.makeFile(ModelStore.modelURL(m.companions[1], in: dir), size: m.companions[1].expectedSize)
        #expect(ModelStore.isInstalled(m, in: dir))
        #expect(ModelStore.partialBytes(m, in: dir) == 1_000, "complete: only the stale .part")
        #expect(ModelStore.installedIDs(in: dir).isEmpty, "not a recognition model")

        // A wrong size of one dictionary: not installed.
        try ModelStoreTests.makeFile(ModelStore.modelURL(m.companions[1], in: dir), size: 5)
        #expect(!ModelStore.isInstalled(m, in: dir))

        // Delete removes the GGUF, the dictionaries, their .parts and the emptied subdirectory.
        let other = ModelCatalog.small
        try ModelStoreTests.makeFile(ModelStore.modelURL(other, in: dir), size: other.expectedSize)
        try ModelStore.delete(m, in: dir)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [other.fileName])
    }

    @Test func aDownloadOfACompleteModelFinishesWithoutTheNetwork() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = ModelCatalog.speech
        try FileManager.default.createDirectory(at: ModelStore.speechTextDataURL(in: dir), withIntermediateDirectories: true)
        for f in m.files { try ModelStoreTests.makeFile(ModelStore.modelURL(f, in: dir), size: f.expectedSize) }
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var outcome: Result<URL, Error>?
        ModelPackageDownloader(model: m, directory: dir).start(progress: { _, _ in }, completion: {
            outcome = $0
            done.signal()
        })
        #expect(done.wait(timeout: .now() + 10) == .success)
        #expect(try outcome?.get() == ModelStore.modelURL(m, in: dir))
    }

    /// The GGUF is in place and a dictionary's .part is complete but corrupt: the
    /// package goes on to that file, its hash is checked, the .part is dropped.
    @Test func eachFileIsVerifiedByItsOwnHash() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = ModelCatalog.speech
        try FileManager.default.createDirectory(at: ModelStore.speechTextDataURL(in: dir), withIntermediateDirectories: true)
        try ModelStoreTests.makeFile(ModelStore.modelURL(m, in: dir), size: m.expectedSize)
        let part = ModelStore.partialURL(m.companions[0], in: dir)
        try ModelStoreTests.makeFile(part, size: m.companions[0].expectedSize)  // zeros: wrong hash
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var outcome: Result<URL, Error>?
        ModelPackageDownloader(model: m, directory: dir).start(progress: { _, _ in }, completion: {
            outcome = $0
            done.signal()
        })
        #expect(done.wait(timeout: .now() + 30) == .success)
        guard case .failure(DownloadError.hashMismatch) = outcome else {
            Issue.record("expected a hash mismatch, got \(String(describing: outcome))")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: part.path), "a corrupt .part is never resumed")
        #expect(FileManager.default.fileExists(atPath: ModelStore.modelURL(m, in: dir).path), "the GGUF is kept")
    }
}

/// GigaEdge TTS through the C API, read back by GigaAM (needs the downloaded
/// models: `live-dictate-probe download --model-id gigaedge-tts`, and gigaam-v4;
/// skipped without them).
@Suite(.serialized) struct SpeechIntegrationTests {
    static let available = ModelStore.isInstalled(ModelCatalog.speech)
    static let sentence = "Встреча назначена на 25 ноября в 14:30."

    static func synthesize(_ backend: Backend, voice: SpeechVoice) throws -> SynthesizedSpeech {
        AudioCppLibrary.setLogHandler({ _ in }, minimumLevel: 4)
        let synth = try SpeechSynthesizer(path: ModelStore.modelURL(ModelCatalog.speech),
                                          textDataPath: ModelStore.speechTextDataURL(), backend: backend)
        return try synth.synthesize(sentence, voice: voice)
    }

    @Test(.enabled(if: available), arguments: ["cpu", "metal"])
    func speaksASentenceThatGigaAMReadsBack(_ backend: String) throws {
        let speech = try Self.synthesize(Backend(name: backend), voice: .male)
        #expect(speech.sampleRate == SpeechSynthesizer.sampleRate)
        #expect(speech.audioSeconds > 2 && speech.audioSeconds < 6, "\(speech.audioSeconds) s")
        let peak = speech.samples.map(abs).max() ?? 0
        #expect(peak > 0.05 && peak <= 1.5, "peak \(peak)")
        guard EngineIntegrationTests.smallAvailable else { return }
        // Back to 16 kHz through a WAV, as a user's file would go.
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = dir.appendingPathComponent("speech.wav")
        try SpeechAudioFile.write(speech.samples, sampleRate: speech.sampleRate, to: wav, format: .wav)
        let model = try EngineIntegrationTests.load(ModelCatalog.small)
        let text = try OfflineTranscriber(model: model, backend: Backend(name: "cpu"))
            .transcribe(samples: try AudioFileDecoder.decode(url: wav)).text
        #expect(EngineIntegrationTests.wordsOnly(text) == EngineIntegrationTests.wordsOnly(Self.sentence), "\(text)")
    }

    @Test(.enabled(if: available))
    func theTwoVoicesDifferAndABadTextIsRefusedWithoutBreakingTheSession() throws {
        let synth = try SpeechSynthesizer(path: ModelStore.modelURL(ModelCatalog.speech),
                                          textDataPath: ModelStore.speechTextDataURL(), backend: Backend(name: "cpu"))
        let female = try synth.synthesize("Привет.", voice: .female)
        let male = try synth.synthesize("Привет.", voice: .male)
        #expect(female.samples != male.samples)
        do {
            _ = try synth.synthesize("***", voice: .female)
            Issue.record("a text without words was accepted")
        } catch let e as AudioCppError {
            #expect(e.isInvalidInput, "\(e)")
        }
        #expect(try synth.synthesize("Ещё раз.", voice: .female).audioSeconds > 0.3, "the session still works")
    }

    @Test func aMissingModelFileIsAnError() {
        #expect(throws: AudioCppError.self) {
            _ = try SpeechSynthesizer(path: URL(fileURLWithPath: "/nonexistent/gigaedge.gguf"), textDataPath: nil)
        }
    }
}

/// Writing a file safely: never into a folder, never losing the old file before the new one is complete.
@Suite struct SpeechAudioFileWriterTests {
    static let tone = (0..<24_000).map { Float(sin(Double($0) / 10)) * 0.3 }

    @Test func aFolderAtTheTargetIsRefusedAndLeftAlone() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let victim = dir.appendingPathComponent("victim.wav")
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: victim.appendingPathComponent("inside.txt"))
        #expect(throws: ConfigError.self) { try SpeechAudioFile.write(Self.tone, sampleRate: 24_000, to: victim, format: .wav) }
        #expect(FileManager.default.fileExists(atPath: victim.appendingPathComponent("inside.txt").path))
        #expect(throws: ConfigError.self) {
            try SpeechAudioFile.write(Self.tone, sampleRate: 24_000, to: dir.appendingPathComponent("no/such/out.wav"), format: .wav)
        }
        do {
            _ = try SpeechAudioFileWriter(url: dir.appendingPathComponent("missing/out.m4a"), format: .m4a, sampleRate: 24_000)
            Issue.record("a missing folder was accepted")
        } catch let e as ConfigError {
            #expect(e.description.contains("does not exist"), "\(e)")
        }
    }

    @Test func theOldFileStaysUntilTheNewOneIsComplete() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("out.wav")
        try Data("old".utf8).write(to: out)
        let writer = try SpeechAudioFileWriter(url: out, format: .wav, sampleRate: 24_000)
        try writer.append(Self.tone)
        #expect(try Data(contentsOf: out) == Data("old".utf8), "untouched while writing")
        writer.cancel()
        #expect(try Data(contentsOf: out) == Data("old".utf8), "untouched after a cancel")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["out.wav"], "no temporary left")

        let second = try SpeechAudioFileWriter(url: out, format: .wav, sampleRate: 24_000)
        try second.append(Self.tone)
        try second.finish()
        #expect(try AVAudioFile(forReading: out).length == 24_000)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["out.wav"])
    }

    @Test func aNameWithoutAnExtensionGetsTheGivenFormat() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("out")
        try SpeechAudioFile.write(Self.tone, sampleRate: 24_000, to: out, format: .aiff)
        #expect(SpeechAudioFileTests.fileType(out) == "AIFC")
        #expect(try AVAudioFile(forReading: out).length == 24_000)
    }
}

/// The window's run audio on disk, and synthesis held back by playback.
@Suite struct SpoolAndAheadTests {
    @Test func theSpoolKeepsTheSamplesOnDiskAndReadsThemBack() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let spool = try SampleSpool(sampleRate: 24_000, directory: dir)
        try spool.append(Array(repeating: 0.25, count: 30_000))
        try spool.append(Array(repeating: -0.5, count: 18_000))
        #expect(spool.frameCount == 48_000 && spool.seconds == 2)
        let reader = try spool.reader()
        try spool.append(Array(repeating: 0.9, count: 1_000))  // after the reader: not in it
        spool.discard()  // deleted; the open reader still works
        #expect(!FileManager.default.fileExists(atPath: spool.url.path))
        let out = dir.appendingPathComponent("saved.wav")
        let writer = try SpeechAudioFileWriter(url: out, format: .wav, sampleRate: 24_000)
        try reader.copy(to: writer)
        reader.close()
        try writer.finish()
        let file = try AVAudioFile(forReading: out)
        #expect(file.length == 48_000)
        let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48_000)!
        try file.read(into: buf)
        #expect(abs(buf.floatChannelData![0][100] - 0.25) < 0.001)
        #expect(abs(buf.floatChannelData![0][40_000] + 0.5) < 0.001)
        #expect(spool.frameCount == 49_000, "the append after the reader was spooled, not read")
        try spool.append([1, 2, 3])  // a no-op once discarded
        #expect(spool.frameCount == 49_000)
    }

    @Test func leftoversAreRemoved() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try SampleSpool(sampleRate: 24_000, directory: dir)  // released: deleted
        let kept = try SampleSpool(sampleRate: 24_000, directory: dir)
        try Data().write(to: dir.appendingPathComponent("other.txt"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 2)
        SampleSpool.removeLeftovers(in: dir)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["other.txt"])
        _ = kept
    }

    /// Runs `body` on a thread of its own (not a GCD worker, which a busy test run may start late).
    static func onThread(_ body: @escaping @Sendable () -> Bool) -> (DispatchSemaphore, () -> Bool) {
        let done = DispatchSemaphore(value: 0)
        let result = Locked(false)
        let started = DispatchSemaphore(value: 0)
        Thread {
            started.signal()
            result.value = body()
            done.signal()
        }.start()
        started.wait()
        return (done, { result.value })
    }

    @Test func synthesisWaitsForPlaybackAndStopWakesIt() {
        let ahead = PlaybackAhead(limitSamples: 100)
        ahead.add(60)
        #expect(ahead.waitForRoom(), "under the limit: no wait")
        ahead.add(60)
        let (released, first) = Self.onThread { ahead.waitForRoom() }
        #expect(released.wait(timeout: .now() + 0.2) == .timedOut, "120 queued ≥ 100: waits")
        ahead.played(60)
        #expect(released.wait(timeout: .now() + 5) == .success, "played back under the limit: goes on")
        #expect(first(), "not cancelled")

        ahead.add(100)
        let (cancelled, second) = Self.onThread { ahead.waitForRoom() }
        #expect(cancelled.wait(timeout: .now() + 0.2) == .timedOut)
        ahead.cancel()
        #expect(cancelled.wait(timeout: .now() + 5) == .success)
        #expect(!second(), "woken by the cancel")
    }
}

/// Two downloaders of one model (the app and `say --download`) never share the `.part` files.
@Suite struct DownloadLockTests {
    @Test func aSecondDownloaderIsRefusedWhileTheLockIsHeld() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = ModelCatalog.speech
        let fd = open(dir.appendingPathComponent(".\(m.id).download.lock").path, O_CREAT | O_RDWR, 0o644)
        #expect(fd >= 0)
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var outcome: Result<URL, Error>?
        ModelPackageDownloader(model: m, directory: dir).start(progress: { _, _ in }, completion: { outcome = $0; done.signal() })
        #expect(done.wait(timeout: .now() + 5) == .success)
        guard case .failure(DownloadError.busy) = outcome else {
            Issue.record("expected busy, got \(String(describing: outcome))")
            return
        }
        flock(fd, LOCK_UN)
        close(fd)
        // Released: a complete model "downloads" (nothing to fetch) and takes the lock itself.
        try FileManager.default.createDirectory(at: ModelStore.speechTextDataURL(in: dir), withIntermediateDirectories: true)
        for f in m.files { try ModelStoreTests.makeFile(ModelStore.modelURL(f, in: dir), size: f.expectedSize) }
        ModelPackageDownloader(model: m, directory: dir).start(progress: { _, _ in }, completion: { outcome = $0; done.signal() })
        #expect(done.wait(timeout: .now() + 5) == .success)
        #expect((try? outcome?.get()) != nil)
    }
}

/// Round 2: links, read-only targets, the temporary file's place, say's reading of any file.
@Suite struct SaveTargetTests {
    static let tone = SpeechAudioFileWriterTests.tone

    @Test func aSymbolicLinkIsFollowedAndKept() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real.wav")
        try Data("old".utf8).write(to: real)
        let link = dir.appendingPathComponent("link.wav")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        try SpeechAudioFile.write(Self.tone, sampleRate: 24_000, to: link, format: .wav)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == real.path, "the link stays")
        #expect(try AVAudioFile(forReading: real).length == 24_000, "the file it points to is replaced")
    }

    @Test func aReadOnlyTargetFailsBeforeAnyAudio() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let target = dir.appendingPathComponent("ro.m4a")
        try Data("old".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: target.path)
        do {
            _ = try SpeechAudioFileWriter(url: target, format: .m4a, sampleRate: 24_000)
            Issue.record("a read-only target was accepted")
        } catch let e as ConfigError {
            #expect(e.description.contains("not writable"), "\(e)")
        }
        let sub = dir.appendingPathComponent("ro-folder")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: sub.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sub.path) }
        #expect(throws: ConfigError.self) {
            _ = try SpeechAudioFileWriter(url: sub.appendingPathComponent("out.wav"), format: .wav, sampleRate: 24_000)
        }
    }

    @Test func theTemporaryFileIsNeverNextToTheTargetAndIsCleanedUp() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("out.wav")
        let w = try SpeechAudioFileWriter(url: out, format: .wav, sampleRate: 24_000)
        try w.append(Self.tone)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty, "nothing beside the target")
        #expect(FileManager.default.fileExists(atPath: w.temporaryFolder.path))
        try w.finish()
        #expect(!FileManager.default.fileExists(atPath: w.temporaryFolder.path))
        let c = try SpeechAudioFileWriter(url: out, format: .wav, sampleRate: 24_000)
        c.abandon()  // what a signal or a quitting app does
        #expect(!FileManager.default.fileExists(atPath: c.temporaryFolder.path))
        c.cancel()
        #expect(try AVAudioFile(forReading: out).length == 24_000, "the target is untouched")
    }

    @Test func sayReadsAnyFileAsUTF8ButTheWindowOnlyItsTypes() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let notes = dir.appendingPathComponent("notes")
        try Data("Привет.".utf8).write(to: notes)
        #expect(try DocumentText.readAny(notes) == "Привет.")
        #expect(throws: DocumentText.Failure.unsupported("notes")) { try DocumentText.read(notes) }
        let log = dir.appendingPathComponent("chapter.log")
        try Data("Глава.".utf8).write(to: log)
        #expect(try DocumentText.readAny(log) == "Глава.")
        let bad = dir.appendingPathComponent("cp1251")
        try "Привет".data(using: .windowsCP1251)!.write(to: bad)
        #expect(throws: DocumentText.Failure.notUTF8("cp1251")) { try DocumentText.readAny(bad) }

        // A pipe, as `say -f <(echo Привет.)` passes it: /dev/fd/N, no size, no extension.
        let pipe = Pipe()
        pipe.fileHandleForWriting.write(Data("Из канала.".utf8))
        try pipe.fileHandleForWriting.close()
        let url = URL(fileURLWithPath: "/dev/fd/\(pipe.fileHandleForReading.fileDescriptor)")
        #expect(try DocumentText.readAny(url) == "Из канала.")
    }

    @Test func deleteWaitsForNoDownload() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = ModelCatalog.small
        try ModelStoreTests.makeFile(ModelStore.modelURL(m, in: dir), size: m.expectedSize)
        let held = try #require(try ModelStore.lockDownload(m, in: dir))
        #expect(throws: DownloadError.self) { try ModelStore.deleteUnlessDownloading(m, in: dir) }
        #expect(ModelStore.isInstalled(m, in: dir), "kept while another process downloads it")
        #expect(try ModelStore.lockDownload(m, in: dir) == nil, "held")
        ModelStore.unlockDownload(held, m, in: dir)
        try ModelStore.deleteUnlessDownloading(m, in: dir)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty, "no file left, lock file included")
    }
}

/// Round 3: links resolved by hand, before any audio.
@Suite struct LinkTargetTests {
    static let tone = SpeechAudioFileWriterTests.tone

    @Test func aDanglingLinkCreatesTheFileItPointsTo() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appendingPathComponent("dangling.wav")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "nowhere.wav")  // relative
        let w = try SpeechAudioFileWriter(url: link, format: .wav, sampleRate: 24_000)
        #expect(w.url.lastPathComponent == "nowhere.wav")
        try w.append(Self.tone)
        try w.finish()
        #expect(try AVAudioFile(forReading: dir.appendingPathComponent("nowhere.wav")).length == 24_000)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "nowhere.wav", "the link stays")
        #expect(try AVAudioFile(forReading: link).length == 24_000, "and now leads to the speech")
    }

    @Test func aLinkIntoAReadOnlyFolderIsRefusedUpFront() throws {
        let dir = try ModelStoreTests.tempDirectory()
        let ro = dir.appendingPathComponent("ro")
        try FileManager.default.createDirectory(at: ro, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: ro.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ro.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let link = dir.appendingPathComponent("toro.wav")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "ro/new.wav")
        do {
            _ = try SpeechAudioFileWriter(url: link, format: .wav, sampleRate: 24_000)
            Issue.record("a link into a read-only folder was accepted")
        } catch let e as ConfigError {
            #expect(e.description.contains("cannot write in the folder"), "\(e)")
        }
    }

    @Test func aLinkLoopIsAnError() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("a.wav").path, withDestinationPath: "b.wav")
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("b.wav").path, withDestinationPath: "a.wav")
        do {
            _ = try SpeechAudioFileWriter(url: dir.appendingPathComponent("a.wav"), format: .wav, sampleRate: 24_000)
            Issue.record("a link loop was accepted")
        } catch let e as ConfigError {
            #expect(e.description.contains("too many symbolic links"), "\(e)")
        }
        // An absolute link chain resolves.
        let real = dir.appendingPathComponent("real.wav")
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("c.wav").path, withDestinationPath: real.path)
        #expect(try SpeechAudioFileWriter.resolveLinks(dir.appendingPathComponent("c.wav")).path
            == real.standardizedFileURL.path)
    }

    @Test func aFolderGivenAsTextIsAClearError() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: DocumentText.Failure.folder(dir.lastPathComponent)) { try DocumentText.readAny(dir) }
        #expect(throws: DocumentText.Failure.folder(dir.lastPathComponent)) { try DocumentText.read(dir) }
    }
}

/// The download lock: only the file still at the lock's path counts.
@Suite struct DownloadLockFileTests {
    @Test func aLockOnARemovedFileDoesNotBlock() throws {
        let dir = try ModelStoreTests.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = ModelCatalog.small
        let first = try #require(try ModelStore.lockDownload(m, in: dir))
        // The holder releases (its file removed), as unlockDownload does…
        ModelStore.unlockDownload(first, m, in: dir)
        // …while another process still had the old file open and locked: simulated by
        // locking a removed file of our own. The path's file is free: we get it.
        let stale = open(dir.appendingPathComponent("stale").path, O_CREAT | O_RDWR, 0o644)
        #expect(flock(stale, LOCK_EX | LOCK_NB) == 0)
        unlink(dir.appendingPathComponent("stale").path)
        let second = try #require(try ModelStore.lockDownload(m, in: dir))
        #expect(try ModelStore.lockDownload(m, in: dir) == nil, "held by the second")
        ModelStore.unlockDownload(second, m, in: dir)
        close(stale)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }
}
