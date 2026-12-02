import Foundation
import Testing
@testable import LiveDictateCore

/// Kept recordings: the files (WAV, record.json, permissions, retention) and
/// the keeper that assembles a record from a dictation.
@Suite struct RecordingStoreTests {
    static func tempStore(maxCount: Int = RecordingStore.defaultMaxCount) -> RecordingStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-dictate-rec-\(UUID().uuidString)/recordings", isDirectory: true)
        return RecordingStore(directory: dir, maxCount: maxCount)
    }

    static func cleanup(_ store: RecordingStore) {
        try? FileManager.default.removeItem(at: store.directory.deletingLastPathComponent())
    }

    static let base = Date(timeIntervalSince1970: 1_796_000_000.25)

    static func record(id: String, samples: Int = 4, createdAt: Date = base) -> RecordingRecord {
        var ledger = PhraseLedger()
        ledger.typed("Okay.", inputCount: 0)
        ledger.closePhrase(endSample: 3)
        ledger.typed(" Привет", inputCount: 0)
        let phrases = RecordedPhrase.from(ledger: ledger, fixes: [0: PhraseFix(
            status: .skipped, reason: "offline result equals the screen", offlineText: "Okay.",
            offlineAudioSeconds: 0.5, offlineWallSeconds: 0.02)])
        return RecordingRecord(
            id: id, createdAt: createdAt, audio: .init(sampleCount: Int64(samples), truncated: false),
            app: .init(version: "0.1.0", build: "0.1.0", commit: "abc1234", audiocppVersion: "test"),
            model: .init(ModelCatalog.small),
            settings: RecordingSettings(futureContextMs: 160, endpointSilenceMs: 500, head: "e2e", hotwords: "Kubernetes",
                                        language: "", vadEnabled: true, fixPhrases: true, backend: "metal",
                                        returnTimestamps: true),
            targetBundleId: "com.apple.TextEdit", leadingSeparator: " ", typedText: " " + ledger.screenText,
            streamText: ledger.streamText, finalText: ledger.streamText, divergence: false,
            typedCharacters: 1 + ledger.streamText.count, backspaces: 0,
            deltas: [RecordedDelta(sample: 2, text: "Okay.")],
            voiceActivity: [VoiceActivity(kind: .speechStart, sample: 1, probability: 0.93),
                            VoiceActivity(kind: .speechSegment, sample: 3)],
            words: [WordTiming(word: "Okay.", startSample: 1, endSample: 3, confidence: 0.31)],
            phrases: phrases)
    }

    static func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    // MARK: WAV

    @Test func wavHeaderAndSamples() throws {
        let samples: [Int16] = [0, 1, -1, 32767, -32768, 1234]
        let data = WAV.encode(samples)
        #expect(data.count == 44 + samples.count * 2)
        let b = [UInt8](data)
        func u32(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24 }
        func u16(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        #expect(String(decoding: b[0..<4], as: UTF8.self) == "RIFF")
        #expect(u32(4) == 36 + samples.count * 2)
        #expect(String(decoding: b[8..<16], as: UTF8.self) == "WAVEfmt ")
        #expect(u32(16) == 16)
        #expect(u16(20) == 1)       // PCM
        #expect(u16(22) == 1)       // mono
        #expect(u32(24) == 16_000)
        #expect(u32(28) == 32_000)  // byte rate
        #expect(u16(32) == 2)       // block align
        #expect(u16(34) == 16)      // bits
        #expect(String(decoding: b[36..<40], as: UTF8.self) == "data")
        #expect(u32(40) == samples.count * 2)
        #expect(u16(44 + 6) == 32767 && u16(44 + 8) == 0x8000)
        let decoded = try #require(WAV.decode(data))
        #expect(decoded.sampleRate == 16_000)
        #expect(decoded.samples == samples)
        #expect(WAV.decode(Data("not a wav".utf8)) == nil)
    }

    /// AVFoundation (what "Transcribe a File" and other tools use) reads the file as 16 kHz mono.
    @Test func wavIsReadableByAVFoundation() throws {
        let store = Self.tempStore()
        defer { Self.cleanup(store) }
        let samples = (0..<16_000).map { WAV.int16(sin(Float($0) * 0.05) * 0.5) }
        try store.saveNow(Self.record(id: RecordingStore.makeID(), samples: samples.count), samples: samples)
        let id = try #require(store.idsNow().first)
        let floats = try AudioFileDecoder.decode(url: store.audioURL(id))
        #expect(floats.count == samples.count)
        #expect(zip(floats, samples).allSatisfy { abs($0 - WAV.float($1)) < 1e-3 })
        #expect(try store.samplesNow(id) == samples.map(WAV.float))
    }

    @Test func floatToInt16Clips() {
        #expect(WAV.int16(0) == 0)
        #expect(WAV.int16(1) == 32767)
        #expect(WAV.int16(2) == 32767)
        #expect(WAV.int16(-3) == -32767)
        #expect(WAV.int16(.nan) == 0)
        #expect(WAV.int16(.infinity) == 0)
    }

    // MARK: files

    @Test func jsonRoundTripWithSchemaVersionAndSnakeCase() throws {
        let store = Self.tempStore()
        defer { Self.cleanup(store) }
        let id = RecordingStore.makeID(date: Self.base)
        let r = Self.record(id: id)
        try store.saveNow(r, samples: [1, 2, 3, 4])
        let text = try String(contentsOf: store.recordURL(id), encoding: .utf8)
        #expect(text.contains("\"schema_version\" : 1"))
        #expect(text.contains("\"target_bundle_id\" : \"com.apple.TextEdit\""))
        #expect(text.contains("\"created_at\" : \"2026-11-30T"))
        #expect(text.contains(".250Z\""))
        #expect(text.contains("\"kind\" : \"speech_start\""))
        #expect(text.contains("\"status\" : \"skipped\""))
        let back = try store.loadNow(id)
        #expect(back == r)
        #expect(back.schemaVersion == RecordingRecord.currentSchemaVersion)
        #expect(back.durationSeconds == 4.0 / 16_000)
        #expect(back.phrases.map(\.fix.status) == [.skipped, .notChecked])
        #expect(back.phrases[1].endSample == nil)
    }

    @Test func aNewerSchemaIsRefused() throws {
        let store = Self.tempStore()
        defer { Self.cleanup(store) }
        let id = RecordingStore.makeID()
        try store.saveNow(Self.record(id: id), samples: [0])
        var json = try String(contentsOf: store.recordURL(id), encoding: .utf8)
        json = json.replacingOccurrences(of: "\"schema_version\" : 1", with: "\"schema_version\" : 99")
        #expect(throws: RecordingError.self) { try RecordingStore.decodeRecord(Data(json.utf8)) }
    }

    @Test func directoriesArePrivateAndFilesAreUserOnly() throws {
        let store = Self.tempStore()
        defer { Self.cleanup(store) }
        let id = RecordingStore.makeID()
        try store.saveNow(Self.record(id: id), samples: [0, 1])
        #expect(try Self.mode(store.directory) == 0o700)
        #expect(try Self.mode(store.folder(id)) == 0o700)
        #expect(try Self.mode(store.audioURL(id)) == 0o600)
        #expect(try Self.mode(store.recordURL(id)) == 0o600)
        try store.appendRetranscriptionNow(Self.retranscription(), to: id)
        #expect(try Self.mode(store.recordURL(id)) == 0o600)
        // No temporary files are left behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.folder(id).path).sorted()
                == [RecordingStore.audioFileName, RecordingStore.recordFileName])
        #expect(RecordingStore.defaultDirectory.path.hasSuffix("Application Support/live-dictate/recordings"))
    }

    @Test func theHundredAndFirstDeletesTheOldest() throws {
        let store = Self.tempStore()
        defer { Self.cleanup(store) }
        var ids: [String] = []
        for i in 0..<101 {
            let id = RecordingStore.makeID(date: Self.base.addingTimeInterval(Double(i)))
            ids.append(id)
            try store.saveNow(Self.record(id: id, samples: 1), samples: [Int16(i)])
            #expect(store.idsNow().count == min(i + 1, 100))
        }
        #expect(store.idsNow() == Array(ids.dropFirst()))
        #expect(!FileManager.default.fileExists(atPath: store.folder(ids[0]).path))
        #expect(store.listNow().map(\.id) == Array(ids.dropFirst().reversed()))  // newest first
        // A stray directory that is not a recording is never touched.
        try FileManager.default.createDirectory(at: store.directory.appendingPathComponent("notes"),
                                                withIntermediateDirectories: true)
        try store.saveNow(Self.record(id: RecordingStore.makeID(date: Self.base.addingTimeInterval(500)), samples: 1),
                          samples: [0])
        #expect(store.idsNow().count == 100)
        #expect(FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("notes").path))
    }

    static func retranscription() -> Retranscription {
        Retranscription(createdAt: base, model: .init(ModelCatalog.large), mode: .offline,
                        settings: record(id: "x").settings, text: "Okay.", screenText: nil,
                        words: [WordTiming(word: "Okay.", startSample: 0, endSample: 8, confidence: 0.4)],
                        phrases: nil, audioSeconds: 1, wallSeconds: 0.1)
    }

    @Test func appendingARetranscriptionKeepsTheRest() throws {
        let store = Self.tempStore()
        defer { Self.cleanup(store) }
        let id = RecordingStore.makeID()
        let r = Self.record(id: id)
        try store.saveNow(r, samples: [0])
        try store.appendRetranscriptionNow(Self.retranscription(), to: id)
        var second = Self.retranscription()
        second.mode = .stream
        second.screenText = "Okay!"
        try store.appendRetranscriptionNow(second, to: id)
        let back = try store.loadNow(id)
        #expect(back.retranscriptions.map(\.mode) == [.offline, .stream])
        #expect(back.retranscriptions[1].displayText == "Okay!")
        var withoutRuns = back
        withoutRuns.retranscriptions = []
        #expect(withoutRuns == r)
        // A late phrase-fix rewrite keeps the re-runs made meanwhile.
        try store.updateNow(r)
        #expect(try store.loadNow(id).retranscriptions.count == 2)
    }

    @Test func aCancelBeforeTheWriteDropsTheResultALaterOneIsTooLate() throws {
        let store = Self.tempStore()
        defer { Self.cleanup(store) }
        let id = RecordingStore.makeID()
        try store.saveNow(Self.record(id: id), samples: [0])

        // The run finished and its append is queued behind other store work; Cancel comes then.
        let gate = DispatchSemaphore(value: 0)
        store.queue.async { gate.wait() }
        let flag = CancelFlag()
        let done = DispatchSemaphore(value: 0)
        var outcome: Result<Bool, Error>?
        store.appendRetranscription(Self.retranscription(), to: id, unlessCancelled: flag) { outcome = $0; done.signal() }
        #expect(flag.cancel())
        gate.signal()
        done.wait()
        #expect((try? outcome?.get()) == false)
        #expect(try store.loadNow(id).retranscriptions.isEmpty)

        // Written first: the cancel is refused and the result stays.
        let late = CancelFlag()
        store.appendRetranscription(Self.retranscription(), to: id, unlessCancelled: late) { outcome = $0; done.signal() }
        done.wait()
        #expect((try? outcome?.get()) == true)
        #expect(!late.cancel())
        #expect(!late.isSet)
        #expect(try store.loadNow(id).retranscriptions.count == 1)
    }

    @Test func cancelAndCommitDecideOnce() {
        let a = CancelFlag()
        #expect(!a.isSet)
        #expect(a.cancel() && a.isSet)
        #expect(!a.commit())
        #expect(a.cancel())  // still cancelled
        let b = CancelFlag()
        #expect(b.commit())
        #expect(!b.cancel() && !b.isSet)
        #expect(b.commit())
        // Racing: exactly one side wins, every time.
        for _ in 0..<2000 {
            let f = CancelFlag()
            var committed = false, cancelled = false
            DispatchQueue.concurrentPerform(iterations: 2) { i in
                if i == 0 { committed = f.commit() } else { cancelled = f.cancel() }
            }
            #expect(committed != cancelled)
        }
    }

    @Test func deleteAndDeleteAll() throws {
        let store = Self.tempStore()
        defer { Self.cleanup(store) }
        let a = RecordingStore.makeID(date: Self.base), b = RecordingStore.makeID(date: Self.base.addingTimeInterval(1))
        try store.saveNow(Self.record(id: a), samples: [0])
        try store.saveNow(Self.record(id: b), samples: [0])
        try store.deleteNow(a)
        #expect(store.idsNow() == [b])
        #expect(throws: RecordingError.self) { try store.deleteNow("../models") }
        // The directory name is the id, whatever record.json says.
        let crafted = Self.record(id: "../../elsewhere")
        let c = RecordingStore.makeID(date: Self.base.addingTimeInterval(2))
        try store.saveNow(Self.record(id: c), samples: [0])
        try RecordingStore.writeFile(RecordingStore.encoder().encode(crafted), to: store.recordURL(c))
        #expect(try store.loadNow(c).id == c)
        #expect(store.listNow().map(\.id) == [c, b])
        store.deleteAllNow()
        #expect(store.idsNow().isEmpty)
    }

    // MARK: capture and keeper

    @Test func captureKeepsSamplesDeltasAndFlagsTruncation() {
        var c = DictationCapture(maxSamples: 5)
        c.pushed([0.5, -0.5, 0])
        c.absorb(StreamUpdate(delta: "Ok", voiceActivity: [VoiceActivity(kind: .speechStart, sample: 1, probability: 0.9)]))
        c.pushed([1, 1, 1])
        c.absorb(StreamUpdate(delta: "ay"))
        c.finished(StreamFinal(text: "Okay.", segments: [],
                               words: [WordTiming(word: "Okay.", startSample: 0, endSample: 6, confidence: 0.2)]))
        #expect(c.samples == [16384, -16384, 0, 32767, 32767])
        #expect(c.truncated)
        #expect(c.position == 6)
        #expect(c.deltas == [RecordedDelta(sample: 3, text: "Ok"), RecordedDelta(sample: 6, text: "ay"),
                             RecordedDelta(sample: 6, text: ".")])  // the finish tail
        #expect(c.voiceActivity.count == 1)
        #expect(c.words.count == 1 && c.finalText == "Okay.")
    }

    static func context(_ id: String) -> RecordingKeeper.Context {
        RecordingKeeper.Context(id: id, createdAt: base, model: .init(ModelCatalog.small),
                                settings: record(id: id).settings, app: record(id: id).app,
                                targetBundleId: "com.apple.Notes", leadingSeparator: "")
    }

    @Test func keeperOffWritesNothing() throws {
        let store = Self.tempStore()
        defer { Self.cleanup(store) }
        let keeper = RecordingKeeper(store: store)
        #expect(!keeper.enabled)  // off by default
        #expect(!keeper.begin(generation: 1, context: Self.context(RecordingStore.makeID())))
        var c = DictationCapture()
        c.pushed([Float](repeating: 0.1, count: 320))
        keeper.ledger(PhraseLedger(), generation: 1)
        keeper.phraseFix(PhraseFix(status: .applied), phrase: 0, generation: 1)
        keeper.finished(generation: 1, capture: c, streamText: "x", divergence: false)
        store.waitUntilIdle()
        #expect(!FileManager.default.fileExists(atPath: store.directory.path))
        // Turned off after a dictation started: that dictation is not written either.
        keeper.enabled = true
        let id = RecordingStore.makeID()
        #expect(keeper.begin(generation: 2, context: Self.context(id)))
        keeper.enabled = false
        keeper.finished(generation: 2, capture: c, streamText: "x", divergence: false)
        #expect(!keeper.isActive(2))
        #expect(!keeper.begin(generation: 3, context: Self.context(RecordingStore.makeID())))
        keeper.finished(generation: 3, capture: c, streamText: "x", divergence: false)
        // Turned back on: the dropped dictation stays dropped.
        keeper.enabled = true
        keeper.finished(generation: 2, capture: c, streamText: "x", divergence: false)
        store.waitUntilIdle()
        #expect(!FileManager.default.fileExists(atPath: store.directory.path))
    }

    static func capture(seconds: Double, text: String = "", speechStart: Bool = false) -> DictationCapture {
        var c = DictationCapture()
        c.pushed([Float](repeating: 0.01, count: Int(seconds * 16_000)))
        c.absorb(StreamUpdate(delta: text, voiceActivity: speechStart
            ? [VoiceActivity(kind: .speechStart, sample: 0, probability: 0.9)] : []))
        c.finished(StreamFinal(text: text, segments: []))
        return c
    }

    @Test func emptyDictationsAreNotKept() {
        func keep(_ c: DictationCapture, vad: Bool = true, typed: String? = nil) -> Bool {
            RecordingKeeper.isWorthKeeping(capture: c, streamText: c.finalText, typedText: typed ?? c.finalText,
                                           vadEnabled: vad)
        }
        // The hotkey pressed and released at once: no audio to speak of, no text.
        #expect(!keep(Self.capture(seconds: 0)))
        #expect(!keep(Self.capture(seconds: 0.29), vad: false))
        #expect(!keep(Self.capture(seconds: 0.29, speechStart: true)))
        // Any text keeps it, however short.
        #expect(keep(Self.capture(seconds: 0.1, text: "Да")))
        #expect(keep(Self.capture(seconds: 0.1), typed: " Да"))
        #expect(!keep(Self.capture(seconds: 0.1, text: " \n")))  // whitespace is not text
        // Longer silence: the VAD heard no speech start → dropped; it heard speech → kept (a missed recognition).
        #expect(!keep(Self.capture(seconds: 3)))
        #expect(keep(Self.capture(seconds: 3, speechStart: true)))
        // No VAD to tell silence from speech: kept from the threshold on.
        #expect(keep(Self.capture(seconds: 0.3), vad: false))
    }

    @Test func keeperWritesNothingForAnEmptyDictation() throws {
        let store = Self.tempStore()
        defer { Self.cleanup(store) }
        var lines: [String] = []
        store.log = { lines.append($0) }
        let keeper = RecordingKeeper(store: store)
        keeper.enabled = true
        let empty = RecordingStore.makeID()
        #expect(keeper.begin(generation: 1, context: Self.context(empty)))
        keeper.ledger(PhraseLedger(), generation: 1)
        keeper.finished(generation: 1, capture: Self.capture(seconds: 0.05), streamText: "", divergence: false)
        #expect(!keeper.isActive(1))
        // A short one with text is kept.
        let short = RecordingStore.makeID()
        #expect(keeper.begin(generation: 2, context: Self.context(short)))
        var ledger = PhraseLedger()
        ledger.typed("Да", inputCount: 0)
        keeper.ledger(ledger, generation: 2)
        keeper.finished(generation: 2, capture: Self.capture(seconds: 0.1, text: "Да"), streamText: "Да", divergence: false)
        store.waitUntilIdle()
        #expect(store.idsNow() == [short])
        #expect(try store.loadNow(short).typedText == "Да")
        #expect(lines.contains { $0.contains("\(empty) not kept") && !$0.contains("Да") })
    }

    @Test func keeperWritesAtFinishAndRewritesAsPhrasesReturn() throws {
        let store = Self.tempStore()
        defer { Self.cleanup(store) }
        let keeper = RecordingKeeper(store: store)
        keeper.enabled = true
        let id = RecordingStore.makeID()
        #expect(keeper.begin(generation: 7, context: Self.context(id)))
        var ledger = PhraseLedger()
        var c = DictationCapture()
        c.pushed([Float](repeating: 0.25, count: 640))
        c.absorb(StreamUpdate(delta: "Окей"))
        ledger.typed("Окей", inputCount: 0)
        ledger.closePhrase(endSample: 640)
        keeper.ledger(ledger, generation: 7)
        c.finished(StreamFinal(text: "Окей", segments: []))
        keeper.finished(generation: 7, capture: c, streamText: "Окей", divergence: false)
        store.waitUntilIdle()
        var saved = try store.loadNow(id)
        #expect(saved.audio.sampleCount == 640)
        #expect(saved.typedText == "Окей")
        #expect(saved.phrases.map(\.fix.status) == [.pending])
        #expect(try store.samplesNow(id).count == 640)
        #expect(keeper.isActive(7))

        // The re-check returns: the correction is applied and the record rewritten.
        let decision = ledger.plan(phrase: 0, offline: "Окей.", guards: .init(sameApp: true, inputCount: 0))
        guard case .edit(let e) = decision else { Issue.record("expected an edit"); return }
        ledger.apply(e)
        keeper.ledger(ledger, generation: 7)
        keeper.phraseFix(.decided(decision, offline: "Окей.", audioSeconds: 0.04, wallSeconds: 0.01), phrase: 0,
                         generation: 7)
        store.waitUntilIdle()
        saved = try store.loadNow(id)
        #expect(saved.phrases.map(\.fix.status) == [.applied])
        #expect(saved.typedText == "Окей.")
        #expect(saved.backspaces == 0 && saved.typedCharacters == 5)
        #expect(!keeper.isActive(7))  // complete: dropped
    }
}

/// A probe-fed dictation on the real model, recorded the way the app does it
/// (capture on the stream's thread, ledger and phrase fixes, the keeper) and
/// replayed from disk with its saved settings. Skipped without the model.
@Suite(.serialized) struct RecordingReplayIntegrationTests {
    static let available = EngineIntegrationTests.smallAvailable

    @Test(.enabled(if: available))
    func recordADictationAndReplayIt() throws {
        let store = RecordingStoreTests.tempStore()
        defer { RecordingStoreTests.cleanup(store) }
        let model = try EngineIntegrationTests.load(ModelCatalog.small)
        let vad = BundledResources.vadPath()
        let config = StreamConfig(futureContextMs: 320, vadModelPath: vad, endpointSilenceMs: 300)
        let engine = try StreamingEngine(model: model, config: config)
        let phraseFix = try OfflineTranscriber(model: model, head: "e2e")
        let samples = try AudioFileDecoder.decode(url: EngineIntegrationTests.sample)

        // The dictation, as DictationController drives it (synchronously here).
        let keeper = RecordingKeeper(store: store)
        keeper.enabled = true
        let id = RecordingStore.makeID()
        let settings = RecordingSettings(config: config, hotwords: "", language: "", fixPhrases: true, returnTimestamps: true)
        #expect(keeper.begin(generation: 1, context: .init(id: id, model: .init(ModelCatalog.small), settings: settings,
                                                            app: .current, targetBundleId: "com.apple.TextEdit",
                                                            leadingSeparator: "")))
        try engine.start(returnTimestamps: true)
        var plan = TypingPlan()
        var ledger = PhraseLedger()
        var audio = PhraseAudioBuffer(maxSamples: 30 * 16_000)
        var capture = DictationCapture()
        func close(at end: Int64) throws {
            let pcm = audio.takePhrase(endingAt: end)
            guard let i = ledger.closePhrase(endSample: end), let pcm else { return }
            keeper.ledger(ledger, generation: 1)
            let r = try phraseFix.transcribe(samples: pcm)
            let decision = ledger.plan(phrase: i, offline: r.text, guards: .init(sameApp: true, inputCount: 0))
            if case .edit(let e) = decision { ledger.apply(e) }
            keeper.ledger(ledger, generation: 1)
            keeper.phraseFix(.decided(decision, offline: r.text, audioSeconds: r.audioSeconds, wallSeconds: r.wallSeconds),
                             phrase: i, generation: 1)
        }
        var p = Packetizer(size: engine.chunkSamples)
        for packet in p.append(samples) + [p.flush()].filter({ !$0.isEmpty }) {
            audio.append(packet)
            capture.pushed(packet)
            let u = try engine.push(packet)
            capture.absorb(u)
            ledger.typed(plan.accept(delta: u.delta), inputCount: 0)
            if let end = u.segmentEndSample { try close(at: end) }
        }
        let final = try engine.finish()
        capture.finished(final)
        ledger.typed(plan.accept(final: final.text), inputCount: 0)
        try close(at: audio.position)
        keeper.ledger(ledger, generation: 1)
        keeper.finished(generation: 1, capture: capture, streamText: plan.streamText, divergence: plan.divergence != nil)
        store.waitUntilIdle()

        // What was written.
        let record = try store.loadNow(id)
        #expect(record.audio.sampleCount == Int64(samples.count))
        #expect(record.finalText == final.text)
        #expect(record.typedText == ledger.screenText)
        #expect(record.phrases.count >= 2)
        #expect(record.phrases.allSatisfy { $0.fix.status == .applied || $0.fix.status == .skipped })
        #expect(record.deltas.map(\.text).joined() == final.text)
        #expect(!record.words.isEmpty, "the stream's final result carries words when return_timestamps is on")
        #expect(record.words.allSatisfy { $0.confidence > 0 && $0.confidence <= 1 && $0.endSample >= $0.startSample })
        #expect(record.voiceActivity.contains { $0.kind == .speechStart })
        #expect(record.voiceActivity.filter { $0.kind == .speechSegment }.map(\.sample)
                == record.phrases.compactMap(\.endSample).filter { $0 < Int64(samples.count) })
        print("recorded words:", record.words.map { "\($0.word) \(String(format: "%.2f", $0.confidence))" })
        print("voice activity:", record.voiceActivity)

        // The replay from disk with the saved settings.
        let wav = try store.samplesNow(id)
        #expect(wav.count == samples.count)
        let replayEngine = try StreamingEngine(model: model, config: record.settings.streamConfig(vadPath: vad))
        let replay = try Replay.stream(engine: replayEngine, phraseFix: phraseFix, samples: wav,
                                       hotwords: record.settings.hotwords, language: record.settings.language)
        // 16-bit rounding of the input may in principle change a token; the words must match.
        #expect(EngineIntegrationTests.wordsOnly(replay.finalText) == EngineIntegrationTests.wordsOnly(record.finalText),
                "recorded \(record.finalText) / replay \(replay.finalText)")
        #expect(replay.phrases.count == record.phrases.count)
        #expect(replay.phrases.map(\.endSample) == record.phrases.map(\.endSample))
        #expect(replay.words.count == record.words.count)

        // A saved offline re-run.
        let offline = try OfflineTranscriber(model: model, head: "e2e", vadModelPath: vad)
            .transcribe(samples: wav, hotwords: "", language: "")
        try store.appendRetranscriptionNow(Replay.retranscription(offline, model: .init(ModelCatalog.small),
                                                                  settings: record.settings), to: id)
        try store.appendRetranscriptionNow(Replay.retranscription(replay, model: .init(ModelCatalog.small),
                                                                  settings: record.settings, fixed: true), to: id)
        let reloaded = try store.loadNow(id)
        #expect(reloaded.retranscriptions.map(\.mode) == [.offline, .stream])
        #expect(EngineIntegrationTests.wordsOnly(reloaded.retranscriptions[0].text)
                == EngineIntegrationTests.wordsOnly(EngineIntegrationTests.referenceText))
        #expect(!reloaded.retranscriptions[0].words.isEmpty)
        if let out = ProcessInfo.processInfo.environment["LIVE_DICTATE_RECORDING_SAMPLE"] {
            // Debug aid: keep a copy of the record.json this test produced.
            try? FileManager.default.removeItem(atPath: out)
            try FileManager.default.copyItem(at: store.recordURL(id), to: URL(fileURLWithPath: out))
        }
    }
}

/// The dictation backend is what a recording keeps, and what its replay uses.
@Suite struct RecordedBackendTests {
    @Test func theSessionsBackendIsRecordedAndReplayed() throws {
        for name in ["cpu", "metal"] {
            let config = StreamConfig(futureContextMs: 320, backend: Backend(name: name))
            let settings = RecordingSettings(config: config, hotwords: "", language: "", fixPhrases: true,
                                             returnTimestamps: true)
            #expect(settings.backend == name)
            #expect(settings.streamConfig(vadPath: nil).backend.name == name, "replayed where it ran")
            #expect(settings.streamConfig(vadPath: nil, backend: "metal").backend.name == "metal", "unless overridden")
            let data = try JSONEncoder().encode(settings)
            #expect(try JSONDecoder().decode(RecordingSettings.self, from: data).backend == name)
        }
    }
}

/// A no-streaming dictation's record, and its offline pass.
@Suite(.serialized) struct NoStreamingRecordTests {
    @Test func theStreamingFlagIsWrittenOnlyForNoStreaming() throws {
        let config = StreamConfig(backend: Backend(name: "cpu"))
        let streaming = RecordingSettings(config: config, hotwords: "", language: "", fixPhrases: true, returnTimestamps: true)
        let whole = RecordingSettings(config: config, hotwords: "", language: "", fixPhrases: false, returnTimestamps: true,
                                      streaming: false)
        #expect(streaming.isStreaming && streaming.streaming == nil)
        #expect(!whole.isStreaming && whole.streaming == false)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        #expect(!String(decoding: try encoder.encode(streaming), as: UTF8.self).contains("streaming"),
                "a streaming record is written as before")
        let json = String(decoding: try encoder.encode(whole), as: UTF8.self)
        #expect(json.contains("\"streaming\":false"))
        #expect(try !decoder.decode(RecordingSettings.self, from: Data(json.utf8)).isStreaming)
        // An older record (no key) is a streaming one.
        let old = json.replacingOccurrences(of: ",\"streaming\":false", with: "").replacingOccurrences(of: "\"streaming\":false,", with: "")
        #expect(!old.contains("streaming"))
        #expect(try decoder.decode(RecordingSettings.self, from: Data(old.utf8)).isStreaming)
    }

    @Test func aKeptNoStreamingDictation() throws {
        let store = RecordingStoreTests.tempStore()
        defer { RecordingStoreTests.cleanup(store) }
        let keeper = RecordingKeeper(store: store)
        keeper.enabled = true
        let id = RecordingStore.makeID()
        var context = RecordingStoreTests.context(id)
        context.settings.streaming = false
        context.settings.fixPhrases = false
        #expect(keeper.begin(generation: 1, context: context))
        var capture = DictationCapture()
        capture.pushed([Float](repeating: 0.01, count: 32_000))
        let text = "Привет, мир."
        capture.finishedOffline(OfflineTranscript(text: text, segments: [],
                                                  words: [TimedText(start: 0.1, end: 0.6, text: "Привет,", confidence: 0.9)],
                                                  audioSeconds: 2, wallSeconds: 0.1))
        var ledger = PhraseLedger()
        ledger.typed(text, inputCount: 0)
        let closed = ledger.closePhrase(endSample: 32_000)
        let index = try #require(closed)
        var fix = PhraseFix(status: .notChecked, reason: "no streaming: the whole utterance offline")
        let snapshot = FocusSnapshot(bundleId: "com.apple.TextEdit",
                                     current: ElementInfo(role: "AXTextArea", subrole: nil, hasStringValue: true,
                                                          hasSelectedRange: true, valueSettable: true),
                                     textReadable: true, caretMatchesTyped: true, typedInto: nil, sameElement: true,
                                     decision: "replace", reason: nil)
        fix.focus = snapshot
        keeper.phraseFix(fix, phrase: index, generation: 1)
        keeper.ledger(ledger, generation: 1)
        keeper.finished(generation: 1, capture: capture, streamText: "", divergence: false,
                        typedCharacters: text.count, backspaces: 1, focus: snapshot)
        store.waitUntilIdle()
        let record = try store.loadNow(id)
        #expect(record.focus == snapshot && record.phrases.first?.fix.focus == snapshot, "the diagnostics are kept")
        #expect(record.typedCharacters == text.count && record.backspaces == 1)
        #expect(!record.settings.isStreaming)
        #expect(record.finalText == text && record.typedText == text && record.streamText.isEmpty)
        #expect(record.phrases.count == 1 && record.phrases[0].screenText == text)
        #expect(record.phrases[0].fix.status == .notChecked)
        #expect(record.words.count == 1 && record.words[0].startSample == 1_600)
        #expect(!keeper.isActive(1), "nothing pending: done")
    }

    /// A missed recognition (no text) and a failed one are kept, with what happened.
    @Test func emptyAndFailedNoStreamingDictationsAreKept() throws {
        let store = RecordingStoreTests.tempStore()
        defer { RecordingStoreTests.cleanup(store) }
        let keeper = RecordingKeeper(store: store)
        keeper.enabled = true
        var ids: [String] = []
        for (gen, failure) in [(1, nil), (2, "session_run: runtime error")] as [(Int, String?)] {
            let id = RecordingStore.makeID()
            ids.append(id)
            var context = RecordingStoreTests.context(id)
            context.settings.streaming = false
            context.settings.vadEnabled = true  // the streaming VAD setting: no events in this mode
            #expect(keeper.begin(generation: gen, context: context))
            var capture = DictationCapture()
            capture.pushed([Float](repeating: 0.01, count: 16_000))
            if failure == nil {
                capture.finishedOffline(OfflineTranscript(text: "", segments: [], words: [], audioSeconds: 1, wallSeconds: 0.1))
            }
            keeper.finished(generation: gen, capture: capture, streamText: "", divergence: false,
                            typedCharacters: 0, backspaces: 1, failure: failure)
        }
        store.waitUntilIdle()
        let empty = try store.loadNow(ids[0]), failed = try store.loadNow(ids[1])
        #expect(empty.finalText.isEmpty && empty.failure == nil && empty.backspaces == 1)
        #expect(failed.failure == "session_run: runtime error" && failed.audio.sampleCount == 16_000)
        // A streaming dictation with no text and no speech heard is still not kept.
        let id = RecordingStore.makeID()
        #expect(keeper.begin(generation: 3, context: RecordingStoreTests.context(id)))
        var c = DictationCapture()
        c.pushed([Float](repeating: 0.01, count: 16_000))
        keeper.finished(generation: 3, capture: c, streamText: "", divergence: false)
        store.waitUntilIdle()
        #expect((try? store.loadNow(id)) == nil)
    }

    static let probe = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent(".build/debug/live-dictate-probe")

    /// The probe replays a kept no-streaming dictation as its offline pass, on the
    /// recorded backend, and finds the recorded text again.
    @Test(.enabled(if: EngineIntegrationTests.smallAvailable && BundledResources.vadPath() != nil
                   && FileManager.default.isExecutableFile(atPath: probe.path)))
    func theProbeReplaysANoStreamingRecording() throws {
        AudioCppLibrary.setLogHandler({ _ in }, minimumLevel: 4)
        let model = try EngineIntegrationTests.load(ModelCatalog.small)
        let samples = try AudioFileDecoder.decode(url: EngineIntegrationTests.sample)
        let r = try WholeUtterance.recognize(
            try WholeUtterance.transcriber(model: model, head: "e2e", vadPath: BundledResources.vadPath(),
                                           backend: Backend(name: "cpu")),
            samples: samples, hotwords: "", language: "")
        let store = RecordingStoreTests.tempStore()
        defer { RecordingStoreTests.cleanup(store) }
        let keeper = RecordingKeeper(store: store)
        keeper.enabled = true
        let id = RecordingStore.makeID()
        var context = RecordingStoreTests.context(id)
        context.settings = RecordingSettings(config: StreamConfig(backend: Backend(name: "cpu")), hotwords: "",
                                             language: "", fixPhrases: false, returnTimestamps: true, streaming: false)
        #expect(keeper.begin(generation: 1, context: context))
        var capture = DictationCapture()
        capture.pushed(samples)
        capture.finishedOffline(r)
        keeper.finished(generation: 1, capture: capture, streamText: "", divergence: false)
        store.waitUntilIdle()
        let p = Process()
        p.executableURL = Self.probe
        p.arguments = ["replay", store.directory.appendingPathComponent(id).path, "--model-id", "gigaam-v4"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        #expect(p.terminationStatus == 0, "\(out)")
        #expect(out.contains("no streaming: the whole utterance offline on cpu (as recorded)"), "\(out)")
        #expect(out.contains("[same]"), "\(out)")
    }

    /// The no-streaming path (WholeUtterance, on CPU as dictation runs by default)
    /// gives the reference text and the same text as the probe's offline whole.
    @Test(.enabled(if: EngineIntegrationTests.smallAvailable && BundledResources.vadPath() != nil))
    func theWholeUtteranceGivesTheOfflineText() throws {
        AudioCppLibrary.setLogHandler({ _ in }, minimumLevel: 4)
        let model = try EngineIntegrationTests.load(ModelCatalog.small)
        let samples = try AudioFileDecoder.decode(url: EngineIntegrationTests.sample)
        let vad = BundledResources.vadPath()
        let cpu = try WholeUtterance.recognize(
            try WholeUtterance.transcriber(model: model, head: "e2e", vadPath: vad, backend: Backend(name: "cpu")),
            samples: samples, hotwords: "", language: "")
        #expect(EngineIntegrationTests.wordsOnly(cpu.text) == EngineIntegrationTests.wordsOnly(EngineIntegrationTests.referenceText),
                "\(cpu.text)")
        let probeStyle = try OfflineTranscriber(model: model, head: "e2e", vadModelPath: vad, backend: Backend(name: "cpu"))
            .transcribe(samples: samples, hotwords: "", language: "")
        #expect(cpu.text == probeStyle.text)
        let none = try WholeUtterance.recognize(
            try WholeUtterance.transcriber(model: model, head: "e2e", vadPath: vad, backend: Backend(name: "cpu")),
            samples: [], hotwords: "", language: "")
        #expect(none.text.isEmpty, "no audio: no text, no run")
    }
}
