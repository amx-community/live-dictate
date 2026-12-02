import AudioCpp
import Foundation

/// A non-OK `audiocpp_status`, with the thread-local detail read immediately
/// after the failing call (audiocpp_last_error is only valid until the next call
/// on the same thread).
public struct AudioCppError: Error, CustomStringConvertible, Sendable {
    public let operation: String
    public let status: Int32
    public let statusName: String
    public let detail: String

    public var description: String {
        detail.isEmpty ? "\(operation): \(statusName)" : "\(operation): \(statusName) — \(detail)"
    }

    /// The request itself was refused (AUDIOCPP_ERR_INVALID_ARGUMENT), e.g. a
    /// text with nothing to speak; the session is still usable for the next one.
    public var isInvalidInput: Bool { status == Int32(AUDIOCPP_ERR_INVALID_ARGUMENT.rawValue) }
}

@inline(__always)
func check(_ status: audiocpp_status, _ operation: @autoclosure () -> String) throws {
    guard status != AUDIOCPP_OK else { return }
    let detail = String(cString: audiocpp_last_error())
    let name = String(cString: audiocpp_status_string(status))
    throw AudioCppError(operation: operation(), status: Int32(status.rawValue), statusName: name, detail: detail)
}

/// RAII wrapper around audiocpp_options.
final class AudioCppOptions {
    let handle: OpaquePointer
    init(_ values: [String: String]) throws {
        guard let h = audiocpp_options_create() else {
            throw AudioCppError(operation: "audiocpp_options_create", status: -1, statusName: "NULL", detail: "")
        }
        handle = h
        for (key, value) in values.sorted(by: { $0.key < $1.key }) {
            try check(audiocpp_options_set(h, key, value), "options_set \(key)")
        }
    }
    deinit { audiocpp_options_free(handle) }
}

/// RAII wrapper around audiocpp_request.
final class AudioCppRequest {
    let handle: OpaquePointer
    init(options: [String: String]) throws {
        guard let h = audiocpp_request_create() else {
            throw AudioCppError(operation: "audiocpp_request_create", status: -1, statusName: "NULL", detail: "")
        }
        handle = h
        for (key, value) in options.sorted(by: { $0.key < $1.key }) {
            try check(audiocpp_request_set_option(h, key, value), "request_set_option \(key)")
        }
    }
    func setAudio(_ samples: [Float], sampleRate: Int) throws {
        try samples.withUnsafeBufferPointer { buf in
            try check(audiocpp_request_set_audio(handle, buf.baseAddress, buf.count, Int32(sampleRate), 1),
                      "request_set_audio")
        }
    }
    deinit { audiocpp_request_free(handle) }
}

public enum AudioCppLibrary {
    /// ABI major this code was written against (include/audiocpp.h at the pinned commit).
    public static let expectedMajor: UInt32 = UInt32(AUDIOCPP_ABI_VERSION_MAJOR)

    public static var abiVersion: UInt32 { audiocpp_abi_version() }
    public static var buildVersion: String { String(cString: audiocpp_build_version()) }

    /// Exits with `code` without hitting ggml's Metal teardown abort. New handles
    /// are refused from here on (`AudioCppHandles.close`), so "none alive" stays
    /// true: then a normal exit(); else `_exit` (stdout and stderr flushed first;
    /// no atexit handlers, no static destructors).
    public static func exitSafely(_ code: Int32) -> Never {
        AudioCppHandles.shared.close()
        fflush(stdout)
        fflush(stderr)
        if AudioCppHandles.shared.count == 0 { exit(code) }
        _exit(code)
    }

    /// Refuses a library built for another ABI major (docs/c_api.md "Versioning").
    public static func checkABI() throws {
        let v = abiVersion
        if v >> 16 != expectedMajor {
            throw AudioCppError(operation: "audiocpp_abi_version", status: -1, statusName: "ABI mismatch",
                                detail: "library \(v >> 16).\((v >> 8) & 0xff), expected major \(expectedMajor)")
        }
    }

    /// Routes engine/ggml logs. `minimumLevel` filters; nil restores stderr.
    /// Thread-safe: engines log from their own threads while the handler may be
    /// replaced (the headless commands install theirs).
    public static func setLogHandler(_ handler: ((String) -> Void)?, minimumLevel: Int = 3) {
        LogSink.set(handler, minimum: minimumLevel)
        if handler == nil {
            audiocpp_log_set(nil, nil)
        } else {
            audiocpp_log_set({ level, text, _ in
                guard let text else { return }
                guard let handler = LogSink.pass(level: Int(level.rawValue)) else { return }
                handler(String(cString: text))
            }, nil)
        }
    }
}

private enum LogSink {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: ((String) -> Void)?
    nonisolated(unsafe) private static var minimum = 3
    nonisolated(unsafe) private static var lastPassed = false

    static func set(_ h: ((String) -> Void)?, minimum m: Int) {
        lock.lock()
        handler = h
        minimum = m
        lock.unlock()
    }

    /// The handler to call for a line of `level`, nil to drop it. CONT (5)
    /// continues the previous line: kept only if that line passed the filter.
    static func pass(level: Int) -> ((String) -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        if level == 5 {
            if !lastPassed { return nil }
        } else {
            lastPassed = level >= minimum
            if !lastPassed { return nil }
        }
        return handler
    }
}

/// Every live wrapper of audiocpp handles (models and sessions), process-wide.
///
/// Why it exists: ggml's Metal backend keeps its devices in a static list whose
/// destructor runs in exit() and asserts that no Metal buffer is still alive
/// (`GGML_ASSERT([rsets->data count] == 0)` in ggml-metal-device.m). A process
/// that exits while a model or a session lives aborts. So every exit path frees
/// them first and checks here (`waitUntilEmpty`), or leaves with `_exit` and no
/// static destructors (`AudioCppLibrary.exitSafely`).
public final class AudioCppHandles: @unchecked Sendable {
    public static let shared = AudioCppHandles()

    private let condition = NSCondition()
    private var live: [Int: String] = [:]
    private var nextID = 0
    private var closed = false

    public init() {}

    /// Registers a wrapper about to create handles; throws once `close` was called
    /// (the process is exiting: a background job must not open a new session then).
    public func admit(_ kind: String) throws -> Int {
        condition.lock()
        defer { condition.unlock() }
        guard !closed else {
            throw AudioCppError(operation: kind, status: -1, statusName: "shutting down",
                                detail: "the process is exiting: no new model or session")
        }
        nextID += 1
        live[nextID] = kind
        return nextID
    }

    /// No new handles from now on. Then "empty" is final: safe for exit().
    public func close() {
        condition.lock()
        closed = true
        condition.broadcast()
        condition.unlock()
    }

    public var isClosed: Bool { condition.lock(); defer { condition.unlock() }; return closed }

    public func unregister(_ id: Int) {
        condition.lock()
        live[id] = nil
        condition.broadcast()
        condition.unlock()
    }

    public var count: Int { condition.lock(); defer { condition.unlock() }; return live.count }
    public func isLive(_ id: Int) -> Bool { condition.lock(); defer { condition.unlock() }; return live[id] != nil }
    /// What is alive, for a log line ("gigaam session, gigaedge tts").
    public var liveKinds: [String] { condition.lock(); defer { condition.unlock() }; return live.keys.sorted().map { live[$0]! } }

    /// Waits until nothing is alive; false when `timeout` passed first.
    public func waitUntilEmpty(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while !live.isEmpty {
            if !condition.wait(until: deadline) { return live.isEmpty }
        }
        return true
    }
}

/// Held by a wrapper for as long as it owns audiocpp handles: admitted before
/// its first handle is created (refused once the registry is closed),
/// unregistered after the wrapper's deinit freed them (stored properties are
/// destroyed after deinit).
final class AudioCppHandleToken {
    let id: Int
    private let registry: AudioCppHandles
    init(_ kind: String, registry: AudioCppHandles = .shared) throws {
        self.registry = registry
        id = try registry.admit(kind)
    }
    deinit { registry.unregister(id) }
}

/// audio.cpp builds a Silero VAD runtime from weights that a process-wide cache
/// shares between sessions, and each runtime frees the shared mapped storage
/// once it has uploaded it (SileroRuntime → SafeTensorSource::release_storage),
/// while another runtime being built at the same time may still be reading it:
/// EXC_GUARD (DEALLOC_GAP) in munmap, or EXC_BAD_ACCESS in the upload's memmove
/// (docs/upstream-bugs.md). Every call that can build one runs under this lock:
/// `audiocpp_stream_start` with an endpoint VAD, and the first `session_run` of an
/// offline session with VAD chunking (OfflineTranscriber builds it up front).
public enum SileroGate {
    private static let lock = NSLock()

    public static func run<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

/// A loaded GigaAM GGUF (registry + model). Load once, keep for the app lifetime.
public final class GigaAMModel {
    private let handle: AudioCppHandleToken
    let registry: OpaquePointer
    let model: OpaquePointer
    public let path: URL
    public let family: String
    public let loadSeconds: Double

    public init(path: URL) throws {
        try AudioCppLibrary.checkABI()
        guard FileManager.default.fileExists(atPath: path.path) else {
            throw AudioCppError(operation: "model_load", status: -1, statusName: "missing file", detail: path.path)
        }
        handle = try AudioCppHandleToken("gigaam model")
        let started = Date()
        var reg: OpaquePointer?
        try check(audiocpp_registry_create(nil, &reg), "registry_create")
        guard let reg else { throw AudioCppError(operation: "registry_create", status: -1, statusName: "NULL", detail: "") }
        var mdl: OpaquePointer?
        let status: audiocpp_status = "gigaam_asr".withCString { family in
            var cfg = audiocpp_model_config(family_hint: family, config_id: nil, weight_id: nil, model_spec_override: nil)
            return audiocpp_model_load(reg, path.path, &cfg, nil, &mdl)
        }
        if status != AUDIOCPP_OK {
            let err = AudioCppError(operation: "model_load", status: Int32(status.rawValue),
                                    statusName: String(cString: audiocpp_status_string(status)),
                                    detail: String(cString: audiocpp_last_error()))
            audiocpp_registry_free(reg)
            throw err
        }
        guard let mdl else {
            audiocpp_registry_free(reg)
            throw AudioCppError(operation: "model_load", status: -1, statusName: "NULL", detail: "")
        }
        registry = reg
        model = mdl
        self.path = path
        family = String(cString: audiocpp_model_family(mdl))
        loadSeconds = Date().timeIntervalSince(started)
        guard audiocpp_model_supports(mdl, "asr", "streaming") == 1 else {
            throw AudioCppError(operation: "model_supports", status: -1, statusName: "unsupported",
                                detail: "\(family) does not advertise asr/streaming (need GigaAM-v4 or Multilingual-v2)")
        }
    }

    deinit {
        audiocpp_model_free(model)
        audiocpp_registry_free(registry)
    }

    func createSession(mode: String, backend: Backend, options: [String: String]) throws -> OpaquePointer {
        let opts = try AudioCppOptions(options)
        var session: OpaquePointer?
        let status: audiocpp_status = backend.name.withCString { name in
            var cfg = audiocpp_backend_config(backend: name, device: 0, threads: Int32(backend.threads))
            return audiocpp_session_create(model, "asr", mode, &cfg, opts.handle, &session)
        }
        try check(status, "session_create \(mode) on \(backend.name)")
        guard let session else {
            throw AudioCppError(operation: "session_create", status: -1, statusName: "NULL", detail: "")
        }
        return session
    }
}

public struct Backend: Sendable, Equatable {
    public var name: String
    public var threads: Int
    public init(name: String = "metal", threads: Int = 4) {
        self.name = name
        self.threads = threads
    }
}
