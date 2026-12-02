import AVFoundation
import AppKit
import Foundation

/// Plain text out of the documents "Read aloud" opens: `.txt` (UTF-8), `.rtf`,
/// `.docx` and `.odt`, through AppKit's NSAttributedString readers (no
/// formatting is kept). Any other extension is refused. Reading a large
/// document takes a while: call it off the main thread.
public enum DocumentText {
    /// Read as UTF-8 plain text.
    public static let plainTextExtensions = ["txt", "text", "md", "markdown"]
    public static let fileExtensions = plainTextExtensions + ["rtf", "docx", "odt"]

    public enum Failure: Error, Equatable, CustomStringConvertible {
        /// Not valid UTF-8 (a plain-text file).
        case notUTF8(String)
        case unreadable(String, String)
        /// Not one of `fileExtensions`.
        case unsupported(String)
        /// A folder, not a file.
        case folder(String)

        public var description: String {
            switch self {
            case .notUTF8(let name): return "\(name) is not UTF-8 text"
            case .unreadable(let name, let why): return "\(name) could not be read: \(why)"
            case .unsupported(let name): return "\(name): unsupported file type (txt, text, md, markdown, docx, rtf or odt)"
            case .folder(let name): return "\(name) is a folder, not a file"
            }
        }
    }

    /// nil for an extension that is not supported.
    public static func documentType(for url: URL) -> NSAttributedString.DocumentType? {
        let ext = url.pathExtension.lowercased()
        if plainTextExtensions.contains(ext) { return .plain }
        switch ext {
        case "rtf": return .rtf
        case "docx": return .officeOpenXML
        case "odt": return .openDocument
        default: return nil
        }
    }

    /// The window's reader: only the supported extensions (`unsupported` otherwise).
    public static func read(_ url: URL) throws -> String {
        try refuseFolder(url)
        guard let type = documentType(for: url) else { throw Failure.unsupported(url.lastPathComponent) }
        return try read(url, as: type)
    }

    /// `say -f`'s reader, as say(1) reads any file: .rtf, .docx and .odt as
    /// documents, anything else — any extension or none, a pipe such as
    /// `/dev/fd/63` from `<(…)` — as strict UTF-8 text.
    public static func readAny(_ url: URL) throws -> String {
        try refuseFolder(url)
        let type = documentType(for: url)
        return try read(url, as: type == nil || type == .plain ? .plain : type!)
    }

    private static func refuseFolder(_ url: URL) throws {
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue {
            throw Failure.folder(url.lastPathComponent)
        }
    }

    /// Strict UTF-8 (a file in another encoding is refused, not misread); a BOM is dropped.
    public static func utf8Text(_ data: Data, name: String) throws -> String {
        guard var text = String(data: data, encoding: .utf8) else { throw Failure.notUTF8(name) }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text
    }

    private static func read(_ url: URL, as type: NSAttributedString.DocumentType) throws -> String {
        if type == .plain {
            // Read to the end through a handle: a pipe has no size to read by.
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            return try utf8Text(try handle.readToEnd() ?? Data(), name: url.lastPathComponent)
        }
        var options: [NSAttributedString.DocumentReadingOptionKey: Any] = [.documentType: type]
        options[.characterEncoding] = String.Encoding.utf8.rawValue
        do {
            let attributed = try NSAttributedString(url: url, options: options, documentAttributes: nil)
            return attributed.string.replacingOccurrences(of: "\u{FFFC}", with: "")
        } catch {
            throw Failure.unreadable(url.lastPathComponent, (error as NSError).localizedDescription)
        }
    }
}

/// Writes synthesized speech (mono float samples) to a file.
public enum SpeechAudioFile {
    public typealias Format = AudioFileFormat

    public static func settings(_ format: Format, sampleRate: Int) -> [String: Any] {
        let pcm: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Double(sampleRate),
                                  AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                                  AVLinearPCMIsNonInterleaved: false]
        switch format {
        case .wav, .caf:
            return pcm.merging([AVLinearPCMIsBigEndianKey: false]) { $1 }
        case .aiff:
            return pcm.merging([AVLinearPCMIsBigEndianKey: true]) { $1 }
        case .m4a:
            return [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Double(sampleRate),
                    AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000]
        }
    }

    /// The whole of `samples` in one go (SpeechAudioFileWriter: atomic, never into a folder).
    public static func write(_ samples: [Float], sampleRate: Int, to url: URL, format: Format) throws {
        let writer = try SpeechAudioFileWriter(url: url, format: format, sampleRate: sampleRate)
        do {
            try writer.append(samples)
            try writer.finish()
        } catch {
            writer.cancel()
            throw error
        }
    }
}

/// Writes speech to `url` as it comes, safely: the samples go to a temporary
/// file (named with the format's extension, from which AVAudioFile takes the
/// container) in a system "item replacement" folder on the same volume — never
/// next to the target, and cleaned by the system if the process dies — which
/// replaces `url` only in `finish`: an existing file is kept until then.
///
/// Checked up front, before any audio is made: a folder at `url`, a missing or
/// read-only folder for it, an existing target that is not writable — all for
/// the file a symbolic link at `url` points to, which is the one replaced (the
/// link stays; a dangling link's file is created; a loop is an error). `url` may have any name (say's `-o out` writes
/// AIFF to "out").
public final class SpeechAudioFileWriter: @unchecked Sendable {
    /// The file that is replaced (`url` with symbolic links resolved).
    public let url: URL
    public let format: SpeechAudioFile.Format
    public let sampleRate: Int
    /// Frames written so far.
    public private(set) var frames = 0
    /// The folder holding the temporary file; removed by `finish`, `cancel` and `abandon`.
    public let temporaryFolder: URL
    private let temporary: URL
    private let processing: AVAudioFormat
    private var file: AVAudioFile?

    public init(url requested: URL, format: SpeechAudioFile.Format, sampleRate: Int) throws {
        let fm = FileManager.default
        let url = try Self.resolveLinks(requested)
        var isFolder: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isFolder) {
            if isFolder.boolValue { throw ConfigError("\(url.path) is a folder, not a file") }
            guard access(url.path, W_OK) == 0 else { throw ConfigError("\(url.path) is not writable") }
        }
        let parent = url.deletingLastPathComponent()
        guard fm.fileExists(atPath: parent.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw ConfigError("the folder \(parent.path) does not exist")
        }
        guard access(parent.path, W_OK) == 0 else { throw ConfigError("cannot write in the folder \(parent.path)") }
        guard let processing = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate),
                                             channels: 1, interleaved: false) else {
            throw ConfigError("no audio format for \(sampleRate) Hz")
        }
        let folder: URL
        do {
            folder = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: parent, create: true)
        } catch {
            throw ConfigError("no temporary folder for \(url.path): \((error as NSError).localizedDescription)")
        }
        self.url = url
        self.format = format
        self.sampleRate = sampleRate
        self.processing = processing
        temporaryFolder = folder
        temporary = folder.appendingPathComponent("\(url.deletingPathExtension().lastPathComponent).\(format.fileExtension)")
        do {
            file = try AVAudioFile(forWriting: temporary, settings: SpeechAudioFile.settings(format, sampleRate: sampleRate),
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            try? fm.removeItem(at: folder)
            throw ConfigError("cannot write \(url.path): \((error as NSError).localizedDescription)")
        }
    }

    deinit { if file != nil { cancel() } }

    /// The file a write to `url` replaces: `url` itself, or — when it is a symbolic
    /// link — what the link points to, followed link by link (relative to the
    /// link's folder) even when it points nowhere yet (a dangling link: the file is
    /// created). More than 16 links in a row (a loop) is an error.
    public static func resolveLinks(_ url: URL) throws -> URL {
        var current = url.standardizedFileURL
        for _ in 0..<16 {
            var st = stat()
            guard lstat(current.path, &st) == 0, st.st_mode & S_IFMT == S_IFLNK else { return current }
            let destination: String
            do {
                destination = try FileManager.default.destinationOfSymbolicLink(atPath: current.path)
            } catch {
                throw ConfigError("cannot read the link \(current.path): \((error as NSError).localizedDescription)")
            }
            current = (destination.hasPrefix("/") ? URL(fileURLWithPath: destination)
                : current.deletingLastPathComponent().appendingPathComponent(destination)).standardizedFileURL
        }
        throw ConfigError("\(url.path): too many symbolic links (a loop?)")
    }

    /// Removes the temporary folder without touching the open file: for a quitting
    /// app or a signal, from any thread, while another thread may still be writing.
    public func abandon() {
        try? FileManager.default.removeItem(at: temporaryFolder)
    }

    public func append(_ samples: [Float]) throws {
        guard let file else { throw ConfigError("the file is already closed") }
        let block = 1 << 16
        var offset = 0
        while offset < samples.count {
            let n = min(block, samples.count - offset)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: processing, frameCapacity: AVAudioFrameCount(n)) else {
                throw ConfigError("cannot allocate an audio buffer")
            }
            buffer.frameLength = AVAudioFrameCount(n)
            samples.withUnsafeBufferPointer { src in
                // Clipped: a 16-bit file would wrap a sample past full scale.
                let dst = buffer.floatChannelData![0]
                for i in 0..<n { dst[i] = min(1, max(-1, src[offset + i])) }
            }
            try file.write(from: buffer)
            offset += n
        }
        frames += samples.count
    }

    /// Closes the file (an AAC file is finalized) and puts it in place of `url`.
    public func finish() throws {
        guard file != nil else { throw ConfigError("the file is already closed") }
        file = nil  // releasing the AVAudioFile closes it
        let fm = FileManager.default
        defer { try? fm.removeItem(at: temporaryFolder) }
        do {
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: temporary)
            } else {
                try fm.moveItem(at: temporary, to: url)
            }
        } catch {
            throw ConfigError("cannot save \(url.path): \((error as NSError).localizedDescription)")
        }
    }

    /// Drops what was written; `url` is left as it was.
    public func cancel() {
        file = nil
        abandon()
    }
}

/// The audio of a Read Aloud run, spooled to a temporary file of raw Float32
/// samples as it is synthesized instead of being kept in memory, so a long book
/// costs disk (345 MB per hour), not RAM. Appended from the synthesis queue,
/// read for Save from any thread (a reader sees the frames written before it
/// was opened). `discard` deletes it.
public final class SampleSpool: @unchecked Sendable {
    public static let filePrefix = "live-dictate-read-aloud-"
    public let url: URL
    public let sampleRate: Int
    private let lock = NSLock()
    private var handle: FileHandle?
    private var count = 0

    public init(sampleRate: Int, directory: URL = FileManager.default.temporaryDirectory) throws {
        url = directory.appendingPathComponent("\(Self.filePrefix)\(UUID().uuidString).f32")
        self.sampleRate = sampleRate
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw ConfigError("cannot create \(url.path)")
        }
        handle = try FileHandle(forWritingTo: url)
    }

    deinit { discard() }

    public var frameCount: Int { lock.lock(); defer { lock.unlock() }; return count }
    public var seconds: Double { Double(frameCount) / Double(sampleRate) }

    /// No-op after `discard`.
    public func append(_ samples: [Float]) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle, !samples.isEmpty else { return }
        try samples.withUnsafeBytes { try handle.write(contentsOf: Data($0)) }
        count += samples.count
    }

    /// A reader of the frames written so far, opened now (it keeps working after `discard`).
    public func reader() throws -> Reader {
        lock.lock()
        defer { lock.unlock() }
        return Reader(handle: try FileHandle(forReadingFrom: url), frames: count, sampleRate: sampleRate)
    }

    public func discard() {
        lock.lock()
        defer { lock.unlock() }
        try? handle?.close()
        if handle != nil { try? FileManager.default.removeItem(at: url) }
        handle = nil
    }

    /// Spools left by a run that never ended (the app was killed).
    public static func removeLeftovers(in directory: URL = FileManager.default.temporaryDirectory) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(filePrefix) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    public struct Reader {
        let handle: FileHandle
        public let frames: Int
        public let sampleRate: Int

        public func close() { try? handle.close() }

        /// Copies the frames to `writer` in blocks.
        public func copy(to writer: SpeechAudioFileWriter) throws {
            var left = frames
            let block = 1 << 16
            while left > 0 {
                let n = min(block, left)
                guard let data = try handle.read(upToCount: n * 4), data.count == n * 4 else {
                    throw ConfigError("the read-aloud audio ended early")
                }
                let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                try writer.append(samples)
                left -= n
            }
        }
    }
}

/// Keeps synthesis at most `limit` samples ahead of playback: the synthesis loop
/// waits in `waitForRoom` while that much is queued and not yet played; the
/// player's "played" callback releases it. `cancel` wakes it for good (Stop).
public final class PlaybackAhead: @unchecked Sendable {
    public let limit: Int
    private let condition = NSCondition()
    private var queued = 0
    private var cancelled = false

    public init(limitSamples: Int) { limit = limitSamples }

    public func add(_ samples: Int) {
        condition.lock()
        queued += samples
        condition.unlock()
    }

    public func played(_ samples: Int) {
        condition.lock()
        queued -= samples
        condition.broadcast()
        condition.unlock()
    }

    /// Blocks while `limit` or more is queued; false once cancelled.
    public func waitForRoom() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while queued >= limit, !cancelled { condition.wait() }
        return !cancelled
    }

    public func cancel() {
        condition.lock()
        cancelled = true
        condition.broadcast()
        condition.unlock()
    }

    public var queuedSamples: Int { condition.lock(); defer { condition.unlock() }; return queued }
}

/// AVAudioEngine + AVAudioPlayerNode: buffers are queued as they come and play
/// back to back. The engine is started with the first buffer and stopped by
/// `stop`, so the audio device is held only while speaking. Its methods may be
/// called from any thread (a lock serializes them): the app calls it from the
/// main thread, `live-dictate say` also from its Ctrl-C handler.
public final class SpeechPlayer: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var format: AVAudioFormat?
    private var paused = false
    /// `close` was called: nothing is played any more.
    private var closed = false
    private var configObserver: NSObjectProtocol?

    public init() {
        engine.attach(node)
        // An output device change stops the engine: restart it where it was.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in self?.restartAfterDeviceChange() }
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
    }

    private func restartAfterDeviceChange() {
        lock.lock()
        defer { lock.unlock() }
        guard format != nil, !closed, !engine.isRunning else { return }
        try? engine.start()
        if !paused, engine.isRunning { node.play() }
    }

    /// Queues `samples`; `played` is called (on an audio thread, or on the caller's
    /// at once for an empty buffer) once they have been played back, or when the
    /// player is stopped.
    public func schedule(_ samples: [Float], sampleRate: Int, played: @escaping () -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !samples.isEmpty, !closed else { played(); return }
        if format?.sampleRate != Double(sampleRate) {
            guard let f = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1) else {
                throw ConfigError("no audio format for \(sampleRate) Hz")
            }
            if engine.isRunning { engine.stop() }
            engine.disconnectNodeOutput(node)
            engine.connect(node, to: engine.mainMixerNode, format: f)
            format = f
        }
        guard let format, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            throw ConfigError("cannot allocate an audio buffer")
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            buffer.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in played() }
        if !paused, !node.isPlaying { node.play() }
    }

    public func pause() {
        lock.lock()
        defer { lock.unlock() }
        paused = true
        node.pause()
    }

    public func resume() {
        lock.lock()
        defer { lock.unlock() }
        paused = false
        if engine.isRunning { node.play() }
    }

    /// Drops everything queued (their `played` callbacks fire) and releases the device.
    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        paused = false
        node.stop()
        if engine.isRunning { engine.stop() }
    }

    /// Stops for good (Ctrl-C): a later `schedule` plays nothing and never restarts the device.
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        closed = true
        stop()
    }

    public func shutdown() {
        lock.lock()
        defer { lock.unlock() }
        stop()
        engine.reset()
    }
}
