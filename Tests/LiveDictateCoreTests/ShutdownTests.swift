import Foundation
import Testing
@testable import LiveDictateCore

/// Exiting without ggml's Metal teardown abort: every model and session is
/// registered while it lives, so the app's quit and the commands can wait for
/// none to be left (or `_exit`).
@Suite struct AudioCppHandlesTests {
    @Test func registeredUntilReleased() throws {
        let handles = AudioCppHandles()
        #expect(handles.count == 0 && handles.waitUntilEmpty(timeout: 0))
        var token: AudioCppHandleToken? = try AudioCppHandleToken("test session", registry: handles)
        let id = token!.id
        #expect(handles.isLive(id) && handles.count == 1 && handles.liveKinds == ["test session"])
        #expect(!handles.waitUntilEmpty(timeout: 0.1), "still alive: times out")
        // Released on another thread while this one waits, as the app's quit does.
        final class Holder: @unchecked Sendable { var token: AudioCppHandleToken? }
        let holder = Holder()
        holder.token = token
        token = nil
        #expect(handles.isLive(id), "the holder keeps it")
        Thread {
            Thread.sleep(forTimeInterval: 0.2)
            holder.token = nil
        }.start()
        #expect(handles.waitUntilEmpty(timeout: 5))
        #expect(!handles.isLive(id))
    }

    /// Quitting: once closed, nothing new is admitted (a background job's model load
    /// fails), what lives still counts, and "closed and empty" stays empty.
    @Test func aClosedRegistryAdmitsNothingNew() throws {
        let handles = AudioCppHandles()
        var old: AudioCppHandleToken? = try AudioCppHandleToken("running session", registry: handles)
        handles.close()
        #expect(handles.isClosed)
        #expect(throws: AudioCppError.self) { _ = try AudioCppHandleToken("late model", registry: handles) }
        #expect(handles.count == 1, "the running one still counts")
        old = nil
        #expect(handles.waitUntilEmpty(timeout: 1) && handles.count == 0)
        #expect(throws: AudioCppError.self) { _ = try AudioCppHandleToken("later", registry: handles) }
        _ = old
    }

    @Test(.enabled(if: SpeechIntegrationTests.available))
    func aSynthesizerIsLiveUntilItsHandlesAreFreed() throws {
        AudioCppLibrary.setLogHandler({ _ in }, minimumLevel: 4)
        var synth: SpeechSynthesizer? = try SpeechSynthesizer(
            path: ModelStore.modelURL(ModelCatalog.speech), textDataPath: ModelStore.speechTextDataURL(),
            backend: Backend(name: "metal"))
        let id = synth!.handleID
        #expect(AudioCppHandles.shared.isLive(id))
        synth = nil
        #expect(!AudioCppHandles.shared.isLive(id), "unregistered once its session and model are freed")
    }

    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    static let probe = root.appendingPathComponent(".build/debug/live-dictate-probe")

    /// A process that used a Metal session exits without the abort in ggml's teardown:
    /// normally once it is freed (0), and with `_exit` when it fails while the session
    /// is still alive (1: the probe reports a sentence the model refused at the end
    /// of its run, its Metal synthesizer still held).
    @Test(.enabled(if: SpeechIntegrationTests.available && FileManager.default.isExecutableFile(atPath: probe.path)))
    func aProcessThatUsedMetalExitsCleanly() throws {
        for (args, expected) in [(["tts", "--text", "Проверка.", "--backend", "metal"], Int32(0)),
                                 (["tts", "--text", "Проверка. 你好世界.", "--backend", "metal"], 1)] {
            let p = Process()
            p.executableURL = Self.probe
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            #expect(p.terminationReason == .exit, "\(args): ended by signal \(p.terminationStatus)")
            #expect(p.terminationStatus == expected, "\(args)")
        }
    }
}

/// audio.cpp's Silero VAD sessions must never be built at the same time (SileroGate):
/// the pattern that killed the parallel test run (docs/upstream-bugs.md).
@Suite(.serialized) struct SileroConcurrencyTests {
    @Test(.enabled(if: EngineIntegrationTests.smallAvailable && BundledResources.vadPath() != nil))
    func vadSessionsBuiltInParallelDoNotCrash() throws {
        AudioCppLibrary.setLogHandler({ _ in }, minimumLevel: 4)
        let vad = BundledResources.vadPath()!
        let samples = [Float](repeating: 0, count: 16_000)
        for _ in 0..<3 {
            let group = DispatchGroup()
            let failures = Locked<[String]>([])
            for i in 0..<4 {
                group.enter()
                Thread {
                    defer { group.leave() }
                    do {
                        // A model per thread, as the parallel suites had (the app creates the
                        // sessions of one model on one queue).
                        let model = try EngineIntegrationTests.load(ModelCatalog.small)
                        if i % 2 == 0 {
                            let t = try OfflineTranscriber(model: model, vadModelPath: vad, backend: Backend(name: "cpu"))
                            _ = try t.transcribe(samples: samples)
                        } else {
                            let config = StreamConfig(futureContextMs: 160, head: "e2e", vadModelPath: vad,
                                                      endpointSilenceMs: 300 + 100 * i, hotwords: "", language: "",
                                                      backend: Backend(name: "cpu"))
                            let e = try StreamingEngine(model: model, config: config)
                            try e.start()
                            _ = try e.push(Array(samples.prefix(e.chunkSamples)))
                            _ = try e.finish()
                        }
                    } catch {
                        failures.update { $0.append("\(i): \(error)") }
                    }
                }.start()
            }
            #expect(group.wait(timeout: .now() + 120) == .success)
            #expect(failures.value.isEmpty, "\(failures.value)")
        }
    }
}
