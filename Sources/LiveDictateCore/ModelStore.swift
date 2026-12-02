import CryptoKit
import Foundation

/// Where the models live (one directory, one file per catalog model, so the
/// models coexist; a model's companion files may sit in a subdirectory of it)
/// and how a file is checked.
public enum ModelStore {
    public static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("live-dictate/models", isDirectory: true)
    }

    public static func modelURL(_ model: ModelSpec, in directory: URL = directory) -> URL {
        directory.appendingPathComponent(model.fileName)
    }

    static func partialURL(_ model: ModelSpec, in directory: URL = directory) -> URL {
        modelURL(model, in: directory).appendingPathExtension("part")
    }

    /// Every file of the model (the main one and its companions) is present with
    /// the expected size. (The hash is verified once, right after the download,
    /// not on every launch: 868 MB takes ~3 s.)
    public static func isInstalled(_ model: ModelSpec, in directory: URL = directory) -> Bool {
        model.files.allSatisfy { fileSize(modelURL($0, in: directory)) == $0.expectedSize }
    }

    /// The directory of the speech model's dictionaries (its `text_data_path`).
    public static func speechTextDataURL(in directory: URL = directory) -> URL {
        directory.appendingPathComponent(ModelCatalog.speechTextDataDirectory, isDirectory: true)
    }

    /// Ids of the catalog models present on disk.
    public static func installedIDs(in directory: URL = directory) -> Set<String> {
        Set(ModelCatalog.all.filter { isInstalled($0, in: directory) }.map(\.id))
    }

    /// Bytes of the model already downloaded towards an install: what its `.part`
    /// files hold (a download to resume) and, while the model is not complete,
    /// its files already in place (a model of several files downloads them one
    /// by one). For a model of one file: its `.part`.
    public static func partialBytes(_ model: ModelSpec, in directory: URL = directory) -> Int64 {
        let complete = isInstalled(model, in: directory)
        return model.files.reduce(0) { sum, file in
            let done = !complete && fileSize(modelURL(file, in: directory)) == file.expectedSize ? file.expectedSize : 0
            return sum + (fileSize(partialURL(file, in: directory)) ?? 0) + done
        }
    }

    /// Removes the model's files and their `.part`s (downloads to resume),
    /// whichever exist, and a companions' subdirectory left empty; a missing file
    /// is not an error. Unlinking removes only the name: a file a loaded model
    /// still has open stays readable until it is released, but the app unloads
    /// such a model first (ModelCatalog.deletion).
    public static func delete(_ model: ModelSpec, in directory: URL = directory) throws {
        var subdirectories = Set<URL>()
        for file in model.files {
            for url in [modelURL(file, in: directory), partialURL(file, in: directory)] {
                do {
                    try FileManager.default.removeItem(at: url)
                } catch CocoaError.fileNoSuchFile {
                    continue
                }
            }
            let parent = modelURL(file, in: directory).deletingLastPathComponent().standardizedFileURL
            if parent != directory.standardizedFileURL { subdirectories.insert(parent) }
        }
        for dir in subdirectories {
            if let left = try? FileManager.default.contentsOfDirectory(atPath: dir.path), left.isEmpty {
                try? FileManager.default.removeItem(at: dir)
            }
        }
    }

    /// Takes the model's download lock (`.<id>.download.lock` in `directory`) without
    /// waiting: the descriptor while it is held, nil when another process holds it
    /// (`DownloadError.busy`). Downloads and deletes take it, so a Delete never
    /// removes the `.part` files a download in another process is writing.
    public static func lockDownload(_ model: ModelSpec, in directory: URL = directory) throws -> Int32? {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = downloadLockURL(model, in: directory).path
        for _ in 0..<8 {
            let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
            guard fd >= 0 else { throw ConfigError("cannot open the download lock: \(String(cString: strerror(errno)))") }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                close(fd)
                return nil
            }
            // The holder before us may have removed the file between our open and our
            // flock: then we hold a lock on a file nobody else sees. Only the file
            // still at the path counts; else open it again.
            var held = stat(), named = stat()
            if fstat(fd, &held) == 0, stat(path, &named) == 0, held.st_ino == named.st_ino, held.st_dev == named.st_dev {
                return fd
            }
            close(fd)
        }
        throw ConfigError("cannot take the download lock \(path)")
    }

    /// Releases the lock and removes its file, so the models folder holds only models.
    /// (A process that opened the old file just before it is removed finds, after its
    /// flock, that the path names another file or none, and opens it again.)
    public static func unlockDownload(_ fd: Int32, _ model: ModelSpec, in directory: URL = directory) {
        unlink(downloadLockURL(model, in: directory).path)
        flock(fd, LOCK_UN)
        close(fd)
    }

    static func downloadLockURL(_ model: ModelSpec, in directory: URL) -> URL {
        directory.appendingPathComponent(".\(model.id).download.lock")
    }

    /// `delete` under the download lock: `DownloadError.busy` while another process downloads it.
    public static func deleteUnlessDownloading(_ model: ModelSpec, in directory: URL = directory) throws {
        guard let fd = try lockDownload(model, in: directory) else { throw DownloadError.busy }
        defer { unlockDownload(fd, model, in: directory) }
        try delete(model, in: directory)
    }

    static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    public static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 4 << 20), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public enum DownloadError: Error, CustomStringConvertible {
    case http(Int)
    case sizeMismatch(expected: Int64, got: Int64)
    case hashMismatch(String)
    case cancelled
    /// Another process (the app, or `live-dictate say --download`) is downloading this model now.
    case busy

    public var description: String {
        switch self {
        case .http(let code): return "model download failed: HTTP \(code)"
        case .sizeMismatch(let e, let g): return "model download size \(g) bytes, expected \(e)"
        case .hashMismatch(let h): return "model download SHA-256 mismatch (\(h))"
        case .cancelled: return "model download cancelled"
        case .busy: return "this model is being downloaded by another process (the app or live-dictate say --download)"
        }
    }
}

/// Resumable download into `<file>.part`, verified (size + SHA-256), then
/// atomically renamed into place. A `.part` left by a crash or a cancel is
/// resumed with an HTTP Range request; a server that ignores the Range (200)
/// restarts from zero.
public final class ModelDownloader: NSObject, URLSessionDataDelegate {
    public typealias Progress = (_ received: Int64, _ total: Int64) -> Void

    private let source: URL
    private let destination: URL
    private let partial: URL
    private let expectedSize: Int64
    private let expectedSHA256: String?
    private var progress: Progress?
    private var completion: ((Result<URL, Error>) -> Void)?
    private var handle: FileHandle?
    private var received: Int64 = 0
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var failure: Error?
    /// Testing hook: cancel after this many bytes in this attempt.
    public var abortAfterBytes: Int64?
    private var attemptBytes: Int64 = 0

    /// Downloads a catalog model into `directory` (default: the app's models directory).
    public convenience init(model: ModelSpec, directory: URL = ModelStore.directory) {
        self.init(source: model.url, destination: ModelStore.modelURL(model, in: directory),
                  expectedSize: model.expectedSize, expectedSHA256: model.expectedSHA256)
    }

    public init(source: URL, destination: URL, expectedSize: Int64, expectedSHA256: String?) {
        self.source = source
        self.destination = destination
        self.partial = destination.appendingPathExtension("part")
        self.expectedSize = expectedSize
        self.expectedSHA256 = expectedSHA256
    }

    public var resumeOffset: Int64 { ModelStore.fileSize(partial) ?? 0 }

    public func start(progress: @escaping Progress, completion: @escaping (Result<URL, Error>) -> Void) {
        self.progress = progress
        self.completion = completion
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        } catch {
            completion(.failure(error)); return
        }
        var offset = resumeOffset
        if offset > expectedSize {  // garbage; start over
            try? FileManager.default.removeItem(at: partial)
            offset = 0
        }
        if offset == expectedSize {  // complete .part from an interrupted verify
            // Hashing 868 MB takes seconds: never on the caller's (main) thread.
            DispatchQueue.global(qos: .utility).async { self.finishVerified() }
            return
        }
        var request = URLRequest(url: source)
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        received = offset
        attemptBytes = 0
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let s = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        session = s
        task = s.dataTask(with: request)
        task?.resume()
    }

    public func cancel() {
        failure = DownloadError.cancelled
        task?.cancel()
    }

    // MARK: URLSessionDataDelegate (serial delegate queue)

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        do {
            switch code {
            case 206:
                if !FileManager.default.fileExists(atPath: partial.path) {
                    FileManager.default.createFile(atPath: partial.path, contents: nil)
                }
                let h = try FileHandle(forWritingTo: partial)
                try h.seekToEnd()
                handle = h
            case 200:  // full body: (re)start from zero
                FileManager.default.createFile(atPath: partial.path, contents: nil)
                handle = try FileHandle(forWritingTo: partial)
                received = 0
            case 416:  // range not satisfiable: our .part is already the whole file (or junk)
                rangeRestart = true
                completionHandler(.cancel)
                return
            default:
                failure = DownloadError.http(code)
                completionHandler(.cancel); return
            }
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    private var rangeRestart = false

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try handle?.write(contentsOf: data)
        } catch {
            failure = error
            dataTask.cancel()
            return
        }
        received += Int64(data.count)
        attemptBytes += Int64(data.count)
        progress?(received, expectedSize)
        if let limit = abortAfterBytes, attemptBytes >= limit {
            failure = DownloadError.cancelled
            dataTask.cancel()
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.synchronize()
        try? handle?.close()
        handle = nil
        session.finishTasksAndInvalidate()
        if rangeRestart {
            rangeRestart = false
            if resumeOffset == expectedSize { finishVerified() } else {
                try? FileManager.default.removeItem(at: partial)
                completion?(.failure(DownloadError.http(416)))
            }
            return
        }
        if let failure { completion?(.failure(failure)); return }
        if let error { completion?(.failure(error)); return }
        finishVerified()
    }

    private func finishVerified() {
        let size = resumeOffset
        guard size == expectedSize else {
            // Keep the .part: a short file resumes next time.
            completion?(.failure(DownloadError.sizeMismatch(expected: expectedSize, got: size)))
            return
        }
        if let expected = expectedSHA256 {
            do {
                let got = try ModelStore.sha256(of: partial)
                guard got == expected else {
                    try? FileManager.default.removeItem(at: partial)  // corrupt: never resume onto it
                    completion?(.failure(DownloadError.hashMismatch(got)))
                    return
                }
            } catch {
                completion?(.failure(error)); return
            }
        }
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: partial, to: destination)
            completion?(.success(destination))
        } catch {
            completion?(.failure(error))
        }
    }
}

/// Downloads every missing file of a model (the main one, then its companions)
/// one after another, each through `ModelDownloader` (resumable, verified by size
/// and SHA-256). Progress is over the whole model. A model of one file is one
/// `ModelDownloader`. Files already in place at their size are not downloaded again.
public final class ModelPackageDownloader {
    public typealias Progress = ModelDownloader.Progress

    private let model: ModelSpec
    private let directory: URL
    private let lock = NSLock()
    private var current: ModelDownloader?
    private var cancelled = false
    /// Testing hook: each file's download is cancelled after this many bytes of its attempt.
    public var abortAfterBytes: Int64?

    public init(model: ModelSpec, directory: URL = ModelStore.directory) {
        self.model = model
        self.directory = directory
    }

    /// Bytes already on disk towards the model (in place or in `.part` files).
    public var resumeOffset: Int64 { ModelStore.partialBytes(model, in: directory) }

    /// `completion` gets the main file's URL once every file is in place. The
    /// model's `.part` files are shared by every process that downloads it (the
    /// app, `live-dictate say --download`): an exclusive lock on
    /// `.<id>.download.lock` in the models directory is held for the download,
    /// and a second downloader fails with `DownloadError.busy` instead of writing
    /// into the same files.
    public func start(progress: @escaping Progress, completion: @escaping (Result<URL, Error>) -> Void) {
        let lockFD: Int32
        do {
            guard let fd = try ModelStore.lockDownload(model, in: directory) else {
                completion(.failure(DownloadError.busy))
                return
            }
            lockFD = fd
        } catch {
            completion(.failure(error))
            return
        }
        let unlocking: (Result<URL, Error>) -> Void = { [model, directory] result in
            ModelStore.unlockDownload(lockFD, model, in: directory)
            completion(result)
        }
        let pending = model.files.filter {
            ModelStore.fileSize(ModelStore.modelURL($0, in: directory)) != $0.expectedSize
        }
        next(pending[...], progress: progress, completion: unlocking)
    }

    private func next(_ pending: ArraySlice<ModelSpec>, progress: @escaping Progress,
                      completion: @escaping (Result<URL, Error>) -> Void) {
        guard let file = pending.first else {
            completion(.success(ModelStore.modelURL(model, in: directory)))
            return
        }
        // Bytes of the other files already in place: the progress counts them.
        let before = model.files.filter { $0 != file }.reduce(Int64(0)) { sum, f in
            ModelStore.fileSize(ModelStore.modelURL(f, in: directory)) == f.expectedSize ? sum + f.expectedSize : sum
        }
        let total = model.totalSize
        let d = ModelDownloader(model: file, directory: directory)
        d.abortAfterBytes = abortAfterBytes
        lock.lock()
        if cancelled {
            lock.unlock()
            completion(.failure(DownloadError.cancelled))
            return
        }
        current = d
        lock.unlock()
        d.start(progress: { got, _ in progress(before + got, total) }, completion: { [self] result in
            switch result {
            case .success: next(pending.dropFirst(), progress: progress, completion: completion)
            case .failure(let e): completion(.failure(e))
            }
        })
        // A cancel between the check above and the start: the task exists now.
        lock.lock()
        let stop = cancelled
        lock.unlock()
        if stop { d.cancel() }
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        let d = current
        lock.unlock()
        d?.cancel()
    }
}
