import Foundation

/// 16-bit PCM mono WAV (RIFF), the format of a recording's audio.
public enum WAV {
    /// A float sample in [-1, 1] as Int16 (clipped; NaN/inf → 0).
    @inline(__always)
    public static func int16(_ x: Float) -> Int16 {
        guard x.isFinite else { return 0 }
        return Int16((min(max(x, -1), 1) * 32767).rounded())
    }

    @inline(__always)
    public static func float(_ s: Int16) -> Float { Float(s) / 32767 }

    /// A canonical 44-byte header + little-endian samples.
    public static func encode(_ samples: [Int16], sampleRate: Int = 16_000) -> Data {
        let dataBytes = samples.count * 2
        var d = Data(capacity: 44 + dataBytes)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + dataBytes))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(1)                             // PCM
        u16(1)                             // mono
        u32(UInt32(sampleRate))
        u32(UInt32(sampleRate * 2))        // byte rate
        u16(2)                             // block align
        u16(16)                            // bits per sample
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(dataBytes))
        samples.map(\.littleEndian).withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }

    public struct Decoded: Equatable, Sendable {
        public var sampleRate: Int
        public var samples: [Int16]
    }

    /// Parses a 16-bit PCM mono WAV (the chunks may come in any order). Nil for anything else.
    public static func decode(_ data: Data) -> Decoded? {
        let bytes = [UInt8](data)
        guard bytes.count >= 12, bytes[0..<4].elementsEqual("RIFF".utf8), bytes[8..<12].elementsEqual("WAVE".utf8)
        else { return nil }
        func u32(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i + 1]) << 8 | Int(bytes[i + 2]) << 16 | Int(bytes[i + 3]) << 24 }
        func u16(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i + 1]) << 8 }
        var i = 12
        var rate: Int?
        while i + 8 <= bytes.count {
            let id = String(decoding: bytes[i..<i + 4], as: UTF8.self)
            let size = u32(i + 4)
            let body = i + 8
            guard body + size <= bytes.count || id == "data" else { return nil }
            if id == "fmt " {
                guard size >= 16, u16(body) == 1, u16(body + 2) == 1, u16(body + 14) == 16 else { return nil }
                rate = u32(body + 4)
            } else if id == "data" {
                guard let rate else { return nil }
                let n = min(size, bytes.count - body) / 2
                let out = bytes.withUnsafeBytes { raw in
                    (0..<n).map { Int16(littleEndian: raw.loadUnaligned(fromByteOffset: body + 2 * $0, as: Int16.self)) }
                }
                return Decoded(sampleRate: rate, samples: out)
            }
            i = body + size + (size & 1)
        }
        return nil
    }
}

public enum RecordingError: Error, CustomStringConvertible {
    case notFound(String)
    case badAudio(String)
    case unsupportedSchema(Int)

    public var description: String {
        switch self {
        case .notFound(let id): return "recording \(id) not found"
        case .badAudio(let id): return "recording \(id): audio.wav is not 16-bit mono PCM"
        case .unsupportedSchema(let v): return "record.json schema \(v) is newer than this app (\(RecordingRecord.currentSchemaVersion))"
        }
    }
}

/// The kept recordings: `~/Library/Application Support/live-dictate/recordings/<id>/`
/// with `audio.wav` and `record.json`. The directories are 0700 and the files
/// 0600 (the user's own voice). At most `maxCount` are kept: saving one more
/// deletes the oldest (ids sort by time).
///
/// Every change runs on the store's own serial queue (utility QoS), never on
/// the caller's: writes are atomic (a temporary file, then rename) and a
/// failure is logged without any text, never thrown at dictation.
public final class RecordingStore: @unchecked Sendable {
    public static let audioFileName = "audio.wav"
    public static let recordFileName = "record.json"
    public static let defaultMaxCount = 100

    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("live-dictate/recordings", isDirectory: true)
    }

    public let directory: URL
    public let maxCount: Int
    public let queue = DispatchQueue(label: "io.github.amx-community.live-dictate.recordings", qos: .utility)
    /// Called on the store's queue after a change (saved, updated, deleted), with the id.
    public var onChange: ((String) -> Void)?
    /// Log lines (lengths, ids and reasons only).
    public var log: (String) -> Void = { _ in }

    public init(directory: URL = RecordingStore.defaultDirectory, maxCount: Int = RecordingStore.defaultMaxCount) {
        self.directory = directory
        self.maxCount = maxCount
    }

    // MARK: ids

    private static let idFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f
    }()

    /// "20261201-153012-345-a1b2c3": UTC time to the millisecond and 6 random hex digits.
    public static func makeID(date: Date = Date()) -> String {
        idFormatter.string(from: date) + "-" + String(format: "%06x", UInt32.random(in: 0...0xFF_FFFF))
    }

    static func isID(_ name: String) -> Bool {
        name.range(of: #"^\d{8}-\d{6}-\d{3}-[0-9a-f]{6}$"#, options: .regularExpression) != nil
    }

    public func folder(_ id: String) -> URL { directory.appendingPathComponent(id, isDirectory: true) }
    public func audioURL(_ id: String) -> URL { folder(id).appendingPathComponent(Self.audioFileName) }
    public func recordURL(_ id: String) -> URL { folder(id).appendingPathComponent(Self.recordFileName) }

    // MARK: JSON

    /// Dates are ISO 8601 in UTC with milliseconds ("2026-12-01T15:30:12.345Z").
    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(isoFormatter(fractional: true).string(from: date))
        }
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return e
    }

    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let s = try c.decode(String.self)
            guard let date = isoFormatter(fractional: true).date(from: s) ?? isoFormatter(fractional: false).date(from: s)
            else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "not an ISO 8601 date") }
            return date
        }
        return d
    }

    private static func isoFormatter(fractional: Bool) -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = fractional ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        return f
    }

    public static func decodeRecord(_ data: Data) throws -> RecordingRecord {
        // The version first: a newer schema may not decode as this one.
        struct Version: Decodable { var schemaVersion: Int }
        let v = try decoder().decode(Version.self, from: data).schemaVersion
        guard v <= RecordingRecord.currentSchemaVersion else { throw RecordingError.unsupportedSchema(v) }
        return try decoder().decode(RecordingRecord.self, from: data)
    }

    // MARK: synchronous file operations (call on `queue`, or from tests and the probe)

    /// Writes `data` to `url` with mode 0600 through a temporary file and rename.
    /// The temporary file is created 0600 by open(2) itself (O_EXCL, O_NOFOLLOW):
    /// FileManager.createFile writes with the umask's mode first and chmods
    /// after, ignoring a chmod failure.
    static func writeFile(_ data: Data, to url: URL) throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp").path
        func fail(_ code: Int32) -> POSIXError {
            unlink(tmp)
            return POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        unlink(tmp)
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var code: Int32 = 0
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    code = errno
                    return
                }
                offset += n
            }
        }
        if close(fd) != 0, code == 0 { code = errno }
        guard code == 0 else { throw fail(code) }
        guard rename(tmp, url.path) == 0 else { throw fail(errno) }
    }

    static func makePrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // An existing directory keeps its mode: make sure.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    /// Saves a new recording (audio, then record.json) and deletes the oldest beyond `maxCount`.
    public func saveNow(_ record: RecordingRecord, samples: [Int16]) throws {
        try Self.makePrivateDirectory(directory)
        let dir = folder(record.id)
        try Self.makePrivateDirectory(dir)
        try Self.writeFile(WAV.encode(samples, sampleRate: record.audio.sampleRate), to: audioURL(record.id))
        try Self.writeFile(Self.encoder().encode(record), to: recordURL(record.id))
        pruneNow()
    }

    /// Rewrites record.json. With `keepRetranscriptions`, the re-runs already on
    /// disk are kept (a late phrase-fix update must not drop one made meanwhile).
    public func updateNow(_ record: RecordingRecord, keepRetranscriptions: Bool = true) throws {
        var record = record
        if keepRetranscriptions, let existing = try? loadNow(record.id) {
            record.retranscriptions = existing.retranscriptions
        }
        guard FileManager.default.fileExists(atPath: folder(record.id).path) else { throw RecordingError.notFound(record.id) }
        try Self.writeFile(Self.encoder().encode(record), to: recordURL(record.id))
    }

    public func loadNow(_ id: String) throws -> RecordingRecord {
        guard Self.isID(id) else { throw RecordingError.notFound(id) }
        var record = try Self.decodeRecord(Data(contentsOf: recordURL(id)))
        // The directory name is the id: the window acts on `record.id` (Save Audio,
        // Show in Finder, Delete), so a record.json naming another path must not steer it.
        record.id = id
        return record
    }

    /// The recording's audio as floats (the values the replay pushes).
    public func samplesNow(_ id: String) throws -> [Float] {
        try Self.samples(wav: audioURL(id), id: id)
    }

    public static func samples(wav url: URL, id: String) throws -> [Float] {
        guard let decoded = WAV.decode(try Data(contentsOf: url)), decoded.sampleRate == 16_000 else {
            throw RecordingError.badAudio(id)
        }
        return decoded.samples.map(WAV.float)
    }

    public func appendRetranscriptionNow(_ r: Retranscription, to id: String) throws {
        var record = try loadNow(id)
        record.retranscriptions.append(r)
        try Self.writeFile(Self.encoder().encode(record), to: recordURL(id))
    }

    /// Ids on disk, oldest first.
    public func idsNow() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter(Self.isID).sorted()
    }

    /// Every readable record, newest first (unreadable ones are skipped and logged).
    public func listNow() -> [RecordingRecord] {
        idsNow().reversed().compactMap { id in
            do { return try loadNow(id) } catch {
                log("recording \(id) unreadable: \(error)")
                return nil
            }
        }
    }

    public func deleteNow(_ id: String) throws {
        guard Self.isID(id) else { throw RecordingError.notFound(id) }
        try FileManager.default.removeItem(at: folder(id))
    }

    public func deleteAllNow() {
        for id in idsNow() { try? FileManager.default.removeItem(at: folder(id)) }
    }

    /// Deletes the oldest recordings beyond `maxCount`.
    public func pruneNow() {
        let ids = idsNow()
        guard ids.count > maxCount else { return }
        for id in ids.prefix(ids.count - maxCount) {
            do { try FileManager.default.removeItem(at: folder(id)) } catch { log("could not delete old recording \(id): \(error)") }
        }
    }

    // MARK: asynchronous (on `queue`)

    public func save(_ record: RecordingRecord, samples: [Int16]) {
        queue.async { [self] in
            do {
                try saveNow(record, samples: samples)
                log("recording \(record.id) saved: \(samples.count) samples, \(record.phrases.count) phrases")
                onChange?(record.id)
            } catch {
                log("recording \(record.id) not saved: \(error)")
            }
        }
    }

    public func update(_ record: RecordingRecord) {
        queue.async { [self] in
            do {
                try updateNow(record)
                onChange?(record.id)
            } catch {
                log("recording \(record.id) not updated: \(error)")
            }
        }
    }

    public func delete(_ id: String, completion: @escaping (Error?) -> Void = { _ in }) {
        queue.async { [self] in
            do { try deleteNow(id); onChange?(id); completion(nil) } catch { completion(error) }
        }
    }

    public func deleteAll(completion: @escaping () -> Void = {}) {
        queue.async { [self] in
            deleteAllNow()
            onChange?("")
            completion()
        }
    }

    public func list(completion: @escaping ([RecordingRecord]) -> Void) {
        queue.async { [self] in completion(listNow()) }
    }

    /// Appends a re-run's result. With `flag`, the result is claimed (`commit`)
    /// on the store's queue right before the write: a cancel that comes first
    /// drops it (completion `.success(false)`); one that comes later is too late
    /// (the result is written, `.success(true)`).
    public func appendRetranscription(_ r: Retranscription, to id: String, unlessCancelled flag: CancelFlag? = nil,
                                      completion: @escaping (Result<Bool, Error>) -> Void) {
        queue.async { [self] in
            if let flag, !flag.commit() { completion(.success(false)); return }
            do { try appendRetranscriptionNow(r, to: id); onChange?(id); completion(.success(true)) } catch {
                completion(.failure(error))
            }
        }
    }

    /// Waits until every change queued so far is done (tests, the probe).
    public func waitUntilIdle() { queue.sync {} }
}

/// Assembles one record per dictation from what the engine queue captured and
/// what the main thread decided (the ledger, phrase-fix outcomes), and hands it
/// to the store. Call it from one thread (the app: main). When `enabled` is
/// false at a dictation's start or at its end, nothing about that dictation is
/// kept or written.
///
/// A record is written when its dictation finishes; phrase re-checks still
/// running then are `pending`, and record.json is rewritten as each returns.
public final class RecordingKeeper {
    public struct Context: Sendable {
        public var id: String
        public var createdAt: Date
        public var model: RecordingRecord.ModelInfo
        public var settings: RecordingSettings
        public var app: RecordingRecord.AppInfo
        public var targetBundleId: String?
        public var leadingSeparator: String

        public init(id: String = RecordingStore.makeID(), createdAt: Date = Date(), model: RecordingRecord.ModelInfo,
                    settings: RecordingSettings, app: RecordingRecord.AppInfo, targetBundleId: String?,
                    leadingSeparator: String) {
            self.id = id
            self.createdAt = createdAt
            self.model = model
            self.settings = settings
            self.app = app
            self.targetBundleId = targetBundleId
            self.leadingSeparator = leadingSeparator
        }
    }

    private struct Entry {
        var context: Context
        var ledger = PhraseLedger()
        var fixes: [Int: PhraseFix] = [:]
        var capture: DictationCapture?
        var streamText = ""
        var divergence = false
        var saved = false
        /// A no-streaming dictation: what was typed and deleted (nil: count from the stream).
        var typedCharacters: Int?
        var backspaces: Int?
        var failure: String?
        var focus: FocusSnapshot?
    }

    public let store: RecordingStore
    public var enabled = false
    /// Dictations whose record is still being assembled or waits for phrase re-checks.
    private var entries: [Int: Entry] = [:]
    /// Entries kept at most (a dictation that never finished is dropped eventually).
    static let maxEntries = 8

    public init(store: RecordingStore) { self.store = store }

    /// A dictation starts. False (and nothing is kept) when recordings are off.
    @discardableResult
    public func begin(generation: Int, context: Context) -> Bool {
        guard enabled else { return false }
        entries[generation] = Entry(context: context)
        while entries.count > Self.maxEntries, let oldest = entries.keys.min() { entries[oldest] = nil }
        return true
    }

    public func isActive(_ generation: Int) -> Bool { entries[generation] != nil }

    /// The dictation's ledger as it is now. Not written by itself: after the
    /// record is saved, the ledger changes only together with a phrase fix,
    /// which the caller reports next (`phraseFix` rewrites the record).
    public func ledger(_ ledger: PhraseLedger, generation: Int) {
        guard entries[generation] != nil else { return }
        entries[generation]?.ledger = ledger
    }

    /// A phrase re-check returned (or will not run).
    public func phraseFix(_ fix: PhraseFix, phrase: Int, generation: Int) {
        guard entries[generation] != nil else { return }
        entries[generation]?.fixes[phrase] = fix
        rewriteIfSaved(generation)
    }

    /// The dictation was dropped (an error): nothing is written.
    public func abandon(generation: Int) { entries[generation] = nil }

    /// The stream finished: write the record (audio + JSON) on the store's queue.
    /// Recordings turned off while it ran, or an empty dictation (`isWorthKeeping`):
    /// nothing is written.
    /// A no-streaming dictation gives `typedCharacters` and `backspaces` (the text
    /// and the indicator's Delete) and, when its offline pass failed, `failure`.
    public func finished(generation: Int, capture: DictationCapture, streamText: String, divergence: Bool,
                         typedCharacters: Int? = nil, backspaces: Int? = nil, failure: String? = nil,
                         focus: FocusSnapshot? = nil) {
        guard enabled else { entries[generation] = nil; return }
        guard var e = entries[generation] else { return }
        e.capture = capture
        e.streamText = streamText
        e.divergence = divergence
        e.typedCharacters = typedCharacters
        e.backspaces = backspaces
        e.failure = failure
        e.focus = focus
        let record = Self.record(e)
        // A no-streaming dictation has no stream VAD events to tell silence from a
        // missed recognition: kept unless it is too short.
        guard Self.isWorthKeeping(capture: capture, streamText: streamText, typedText: record.typedText,
                                  vadEnabled: record.settings.vadEnabled && record.settings.isStreaming) else {
            entries[generation] = nil
            let seconds = Double(capture.position) / Double(StreamingEngine.sampleRate)
            store.log(String(format: "dictation %@ not kept: %.2f s of audio, no text, %@", record.id, seconds,
                             seconds < Self.minimumSecondsWithoutText ? "too short" : "no speech detected"))
            return
        }
        e.saved = true
        entries[generation] = e
        store.save(record, samples: capture.samples)
        dropIfComplete(generation)
    }

    /// Shortest audio kept for a dictation that produced no text.
    public static let minimumSecondsWithoutText = 0.3

    /// Whether a finished dictation gets a record. Any text (streamed, final or
    /// typed, not only whitespace) keeps it, however short. Without text it is
    /// dropped when it is shorter than `minimumSecondsWithoutText` (the hotkey
    /// pressed and released at once) or when the VAD ran and heard no speech
    /// start (silence). A text-less dictation the VAD heard speech in, or one
    /// that ran without a VAD, is kept: a missed recognition is what the
    /// recordings are for.
    public static func isWorthKeeping(capture: DictationCapture, streamText: String, typedText: String,
                                      vadEnabled: Bool, sampleRate: Int = StreamingEngine.sampleRate) -> Bool {
        let hasText = [streamText, capture.finalText, typedText]
            .contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if hasText { return true }
        if Double(capture.position) < minimumSecondsWithoutText * Double(sampleRate) { return false }
        if vadEnabled && !capture.voiceActivity.contains(where: { $0.kind == .speechStart }) { return false }
        return true
    }

    private func rewriteIfSaved(_ generation: Int) {
        guard let e = entries[generation], e.saved else { return }
        store.update(Self.record(e))
        dropIfComplete(generation)
    }

    private func dropIfComplete(_ generation: Int) {
        guard let e = entries[generation], e.saved else { return }
        let phrases = RecordedPhrase.from(ledger: e.ledger, fixes: e.fixes)
        if !phrases.contains(where: { $0.fix.status == .pending }) { entries[generation] = nil }
    }

    private static func record(_ e: Entry) -> RecordingRecord {
        let capture = e.capture ?? DictationCapture()
        let phrases = RecordedPhrase.from(ledger: e.ledger, fixes: e.fixes)
        let edits = phrases.filter { $0.fix.status == .applied }
        let retyped = edits.reduce(0) { $0 + ($1.fix.typedCharacters ?? 0) }
        let backspaces = edits.reduce(0) { $0 + ($1.fix.backspaces ?? 0) }
        let typedText = e.ledger.screenText.isEmpty && !e.streamText.isEmpty
            ? e.context.leadingSeparator + e.streamText : e.ledger.screenText
        let separatorTyped = e.streamText.isEmpty ? 0 : e.context.leadingSeparator.count
        return RecordingRecord(
            id: e.context.id, createdAt: e.context.createdAt,
            audio: .init(sampleCount: Int64(capture.samples.count), truncated: capture.truncated),
            app: e.context.app, model: e.context.model, settings: e.context.settings,
            targetBundleId: e.context.targetBundleId, leadingSeparator: e.context.leadingSeparator,
            typedText: typedText, streamText: e.streamText, finalText: capture.finalText, divergence: e.divergence,
            typedCharacters: e.typedCharacters ?? (separatorTyped + e.streamText.count + retyped),
            backspaces: e.backspaces ?? backspaces,
            deltas: capture.deltas, voiceActivity: capture.voiceActivity, words: capture.words, phrases: phrases,
            failure: e.failure, focus: e.focus, droppedTail: capture.droppedTail)
    }
}
