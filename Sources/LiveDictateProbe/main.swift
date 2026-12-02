// live-dictate-probe — headless driver for the SAME LiveDictateCore code the app
// uses: model download, streaming in 20 ms packets, offline transcription.
//
//   live-dictate-probe download [--model-id ID] [--abort-after-mb N]
//   live-dictate-probe stream  <audio> [--context 160|320|640] [--endpoint MS] [--head e2e|raw]
//                                        [--hotwords "A, B"] [--realtime] [--quiet] [--fix-phrases] [--timestamps]
//   live-dictate-probe offline <audio> [--head e2e|raw] [--hotwords "A, B"] [--words]
//   live-dictate-probe bench   <audio>     (load once; stream at 160/320/640, then offline)
//   live-dictate-probe models              (the catalog and what is on disk)
//   live-dictate-probe replay <recording-dir> [--model-id ID] [--words]
//                                        (a kept recording: stream with its settings + phrase-fix
//                                         replay, and offline, side by side with what was recorded)
//   live-dictate-probe diarize  <audio> [--diar-model PATH] [--diar-mode streaming|offline] [--threads N]
//                                        (who spoke when, run twice: cold, warm)
//   live-dictate-probe speakers <audio> [--diar-model PATH] [--words]       (offline GigaAM + diarization → replicas)
//   live-dictate-probe download --model-id nemotron-3-diarization           (the diarization model)
//   live-dictate-probe phrase-bench <audio>... [--backend metal|cpu] [--threads N] [--repeat N] [--vad PATH|--no-vad]
//                                        (warm offline runs of short clips, as the phrase fix and the
//                                         no-streaming mode make them: median and min wall time per clip)
//   live-dictate-probe download --model-id gigaedge-tts                     (the speech model + its dictionaries)
//   live-dictate-probe tts --text-file F | --text "..." [--voice voice_1|voice_2] [--out out.wav]
//                          [--model PATH] [--text-data DIR | --no-text-data] [--max-chars N]
//                          [--markdown | --no-markdown]   (default: Markdown for a .md/.markdown file)
//                                        (Read aloud: split into sentences as the app does, synthesize
//                                         one request each, write the WAV with the app's pauses;
//                                         per-sentence and total wall time, audio seconds, RTF)
// Common: --model-id gigaam-v4|gigaam-multilingual-v2 (a catalog model in the app's
// models directory; default gigaam-v4), --model PATH (any GGUF), --language CODE
// (Multilingual-v2 hint, e.g. es or ru-en), --vad PATH, --backend metal|cpu, --threads N, --log
import LiveDictateCore
import Foundation

struct Args {
    var command = ""
    var input: String?
    var spec = ModelCatalog.default
    var specGiven = false
    var modelPath: String?
    var language = ""
    var vad = BundledResources.vadPath()
    var context = 160
    var endpoint = 500
    var head = "e2e"
    var hotwords = ""
    var realtime = false
    var quiet = false
    var words = false
    var backend = "metal"
    var log = false
    var abortAfterMB: Int?
    var fixPhrases = false
    var timestamps = false
    var diarModelPath: String?
    var threads = 4
    var diarMode = Diarizer.Mode.streaming
    var text: String?
    var textFile: String?
    var voice = SpeechVoice.female
    var out: String?
    var textDataPath: String?
    var noTextData = false
    var maxChars = SentenceSplitter.defaultMaxLength
    var markdown: Bool?
    var inputs: [String] = []
    var repeatCount = 5
    var backendGiven = false

    static func parse() -> Args {
        var a = Args()
        var it = CommandLine.arguments.dropFirst().makeIterator()
        func value(_ flag: String) -> String {
            guard let v = it.next() else { fail("\(flag) needs a value") }
            return v
        }
        while let arg = it.next() {
            switch arg {
            case "--model": a.modelPath = value(arg)
            case "--model-id":
                let id = value(arg)
                guard let m = ModelCatalog.downloadableModel(id: id) else {
                    fail("unknown model id \(id) (\(ModelCatalog.downloadable.map(\.id).joined(separator: ", ")))")
                }
                a.spec = m
                a.specGiven = true
            case "--language": a.language = value(arg)
            case "--vad": a.vad = value(arg)
            case "--no-vad": a.vad = nil
            case "--context": a.context = Int(value(arg)) ?? -1
            case "--endpoint": a.endpoint = Int(value(arg)) ?? -1
            case "--head": a.head = value(arg)
            case "--hotwords": a.hotwords = value(arg)
            case "--realtime": a.realtime = true
            case "--quiet": a.quiet = true
            case "--words": a.words = true
            case "--backend": a.backend = value(arg); a.backendGiven = true
            case "--repeat": a.repeatCount = max(1, Int(value(arg)) ?? 5)
            case "--log": a.log = true
            case "--abort-after-mb": a.abortAfterMB = Int(value(arg))
            case "--fix-phrases": a.fixPhrases = true
            case "--timestamps": a.timestamps = true
            case "--diar-model": a.diarModelPath = value(arg)
            case "--threads": a.threads = Int(value(arg)) ?? 4
            case "--text": a.text = value(arg)
            case "--text-file": a.textFile = value(arg)
            case "--voice":
                let v = value(arg)
                guard let voice = SpeechVoice(rawValue: v) else { fail("--voice voice_1|voice_2, got \(v)") }
                a.voice = voice
            case "--out": a.out = value(arg)
            case "--text-data": a.textDataPath = value(arg)
            case "--no-text-data": a.noTextData = true
            case "--max-chars": a.maxChars = Int(value(arg)) ?? SentenceSplitter.defaultMaxLength
            case "--markdown": a.markdown = true
            case "--no-markdown": a.markdown = false
            case "--diar-mode":
                let m = value(arg)
                guard let mode = Diarizer.Mode(rawValue: m) else { fail("--diar-mode streaming|offline, got \(m)") }
                a.diarMode = mode
            default:
                if a.command.isEmpty { a.command = arg } else if a.command == "phrase-bench" { a.inputs.append(arg) }
                else if a.input == nil { a.input = arg } else { fail("unexpected \(arg)") }
            }
        }
        return a
    }

    var model: String { modelPath ?? ModelStore.modelURL(spec).path }
    var diarModel: String { diarModelPath ?? ModelStore.modelURL(ModelCatalog.diarization).path }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(("probe: " + message + "\n").data(using: .utf8)!)
    // Models and sessions of the caller may still be alive: a plain exit() would
    // abort in ggml's Metal teardown (AudioCppHandles).
    AudioCppLibrary.exitSafely(1)
}

func ms(_ seconds: Double) -> String { String(format: "%.1f ms", seconds * 1000) }

let args = Args.parse()
if args.command == "tts", !args.log {
    // Warnings too (e.g. an op a backend does not support), to stderr: the TTS check reads them.
    AudioCppLibrary.setLogHandler({ FileHandle.standardError.write(("audio.cpp: " + $0).data(using: .utf8)!) },
                                  minimumLevel: 3)
} else if !args.log {
    AudioCppLibrary.setLogHandler({ _ in }, minimumLevel: 4)
}
print("audio.cpp \(AudioCppLibrary.buildVersion), ABI \(AudioCppLibrary.abiVersion >> 16).\((AudioCppLibrary.abiVersion >> 8) & 0xff)")

// MARK: download

func runDownload() {
    let d = ModelPackageDownloader(model: args.spec)
    if let mb = args.abortAfterMB { d.abortAfterBytes = Int64(mb) << 20 }
    for f in args.spec.files {
        print("download \(f.url.absoluteString)\n  -> \(ModelStore.modelURL(f).path)")
    }
    print("  (\(args.spec.totalSize) bytes in \(args.spec.files.count) file(s); resume from \(d.resumeOffset) bytes)")
    let done = DispatchSemaphore(value: 0)
    var last = -1
    let started = Date()
    d.start(progress: { got, total in
        let pct = Int(Double(got) * 100 / Double(total))
        if pct / 10 != last / 10 { last = pct; print("  \(pct)% (\(got) / \(total))") }
    }, completion: { result in
        switch result {
        case .success(let url): print("ok: \(url.path), verified size+sha256, \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
        case .failure(let e): print("stopped: \(e) — .part keeps \(d.resumeOffset) bytes")
        }
        done.signal()
    })
    done.wait()
}

// MARK: stream / offline

func loadSamples() -> [Float] {
    guard let input = args.input else { fail("missing audio file") }
    do { return try AudioFileDecoder.decode(url: URL(fileURLWithPath: input)) } catch { fail("decode: \(error)") }
}

func loadModel() -> GigaAMModel {
    do {
        let m = try GigaAMModel(path: URL(fileURLWithPath: args.model))
        print("model load: \(ms(m.loadSeconds)) (\(m.family), \(URL(fileURLWithPath: args.model).lastPathComponent))")
        return m
    } catch { fail("\(error)") }
}

struct StreamStats {
    var context: Int
    var text: String
    var deltas: [(audioSec: Double, wallSec: Double, text: String)]
    var sessionCreate: Double
    var start: Double
    var pushTimes: [Double]
    var finish: Double
    var audioSec: Double
    var speechStartSec: Double?
    var segments: Int
    var divergence: String?
    /// With --fix-phrases: the text after the phrase corrections.
    var screen: String?
}

/// --fix-phrases: the app's phrase fix, synchronously (offline run right at
/// each endpoint, so no race) and with the guards passing (same app, no outside
/// input). The planned Delete/typing events are replayed on a simulated text
/// field, which must end up equal to the ledger's screen text.
struct PhraseFixer {
    let offline: OfflineTranscriber
    var ledger = PhraseLedger()
    var screen = SimulatedScreen()
    var audio = PhraseAudioBuffer(maxSamples: 30 * 16_000)
    let quiet: Bool

    mutating func typed(_ s: String) { screen.type(s); ledger.typed(s, inputCount: 0) }

    mutating func close(at end: Int64, skipFix: String? = nil) throws {
        let pcm = audio.takePhrase(endingAt: end)
        guard let i = ledger.closePhrase(endSample: end) else { return }
        if let skipFix { print("  [phrase \(i)] not re-checked: \(skipFix)"); return }
        guard let pcm else { print("  [phrase \(i)] longer than 30 s: not re-checked"); return }
        let r = try offline.transcribe(samples: pcm, hotwords: args.hotwords, language: args.language)
        let decision = ledger.plan(phrase: i, offline: r.text, guards: .init(sameApp: true, inputCount: 0))
        if !quiet {
            print("  [phrase \(i), " + String(format: "%.2f s, offline %.0f ms", r.audioSeconds, r.wallSeconds * 1000)
                + "] stream: \(ledger.phrases[i].stream.debugDescription)")
            print("                         offline: \(r.text.debugDescription)")
        }
        switch decision {
        case .edit(let e):
            screen.perform(e)
            ledger.apply(e)
            if !quiet { print("    fix: ⌫×\(e.backspaces) (\(e.phraseBackspaces) in the phrase), type \(e.text.debugDescription)") }
        case .skip(let why):
            if !quiet { print("    no fix: \(why)") }
        }
    }
}

func stream(model: GigaAMModel, samples: [Float], context: Int, quiet: Bool) throws -> StreamStats {
    let cfg = StreamConfig(futureContextMs: context, head: args.head, vadModelPath: args.vad,
                           endpointSilenceMs: args.endpoint, hotwords: args.hotwords, language: args.language,
                           backend: Backend(name: args.backend))
    var t = Date()
    let engine = try StreamingEngine(model: model, config: cfg)
    let sessionCreate = Date().timeIntervalSince(t)
    t = Date()
    // Word timestamps always, as the app asks for them (the finish tail is judged by
    // their confidences, FinishTail); --timestamps is kept as a no-op.
    try engine.start(returnTimestamps: true)
    let startCost = Date().timeIntervalSince(t)

    var packetizer = Packetizer(size: engine.chunkSamples)
    var plan = TypingPlan()
    var fixer: PhraseFixer?
    if args.fixPhrases {
        let offline = try OfflineTranscriber(model: model, head: args.head, vadModelPath: nil, backend: Backend(name: args.backend))
        fixer = PhraseFixer(offline: offline, quiet: quiet)
    }
    var deltas: [(Double, Double, String)] = []
    var pushTimes: [Double] = []
    var speechStart: Double?
    var speech = FinishTail.SpeechTracker(vadEnabled: engine.config.endpointEnabled)
    var segments = 0
    var fed = 0
    let wall0 = Date()
    for packet in packetizer.append(samples) + [packetizer.flush()].filter({ !$0.isEmpty }) {
        if args.realtime {  // pace like a microphone
            let due = Double(fed + packet.count) / 16_000
            let now = Date().timeIntervalSince(wall0)
            if due > now { Thread.sleep(forTimeInterval: due - now) }
        }
        fixer?.audio.append(packet)
        let p0 = Date()
        let u = try engine.push(packet)
        pushTimes.append(Date().timeIntervalSince(p0))
        fed += packet.count
        let audioNow = Double(fed) / 16_000
        if u.speechStarted, speechStart == nil { speechStart = audioNow }
        speech.absorb(u)
        if u.segmentEnded { segments += 1 }
        let typed = plan.accept(delta: u.delta)
        fixer?.typed(typed)
        if !typed.isEmpty {
            deltas.append((audioNow, Date().timeIntervalSince(wall0), typed))
            if !quiet { print(String(format: "  [audio %6.2f s | wall %6.2f s] +%@", audioNow, Date().timeIntervalSince(wall0), typed.debugDescription)) }
        }
        if u.segmentEnded, !quiet {
            let at = u.segmentEndSample.map { String(format: " at %.2f s", Double($0) / 16_000) } ?? ""
            print(String(format: "  [audio %6.2f s] -- endpoint%@ --", audioNow, at))
        }
        if let end = u.segmentEndSample { try fixer?.close(at: end, skipFix: FinishTail.phraseFixSkip(closedBy: speech)) }
    }
    t = Date()
    let final = try engine.finish()
    let finishCost = Date().timeIntervalSince(t)
    // As the app does: a finish tail with no VAD speech since the last endpoint is not typed.
    let check = FinishTail.check(final: final, plan: plan, tracker: speech)
    if let d = check.dropped, !quiet {
        print("  [finish] dropped \(d.text.debugDescription)"
              + (d.confidence.map { String(format: " (confidence %.2f)", $0) } ?? "") + ": \(d.reason)")
    }
    let tail = check.dropped == nil ? plan.accept(final: final.text) : ""
    if !tail.isEmpty, !quiet { print("  [finish] +\(tail.debugDescription)") }
    fixer?.typed(tail)
    if let position = fixer?.audio.position {
        try fixer?.close(at: position, skipFix: FinishTail.phraseFixSkip(lastPhrase: speech, tailDropped: check.dropped != nil))
    }
    if let f = fixer, f.screen.text != f.ledger.screenText {
        print("  REPLAY MISMATCH: simulated screen \(f.screen.text.debugDescription) vs ledger \(f.ledger.screenText.debugDescription)")
    }
    return StreamStats(context: context, text: final.text, deltas: deltas, sessionCreate: sessionCreate, start: startCost,
                       pushTimes: pushTimes, finish: finishCost, audioSec: Double(samples.count) / 16_000,
                       speechStartSec: speechStart, segments: segments, divergence: plan.divergence,
                       screen: fixer?.screen.text)
}

func quantile(_ xs: [Double], _ q: Double) -> Double {
    let s = xs.sorted()
    return s.isEmpty ? 0 : s[min(s.count - 1, Int(q * Double(s.count)))]
}

func report(_ s: StreamStats) {
    let compute = s.pushTimes.reduce(0, +) + s.finish
    print("stream \(s.context) ms | endpoint \(args.endpoint) ms | head \(args.head) | \(args.realtime ? "real-time paced" : "as fast as possible")")
    print("  session create \(ms(s.sessionCreate)), stream_start \(ms(s.start))")
    if let first = s.deltas.first {
        let onset = s.speechStartSec.map { String(format: "%.2f s", $0) } ?? "n/a"
        print(String(format: "  first text at audio %.2f s (VAD speech start %@), wall %.2f s", first.audioSec, onset, first.wallSec))
    }
    if args.realtime, !s.deltas.isEmpty {
        // Paced like a mic: how long after its packet was captured each delta came out.
        let lags = s.deltas.map { $0.wallSec - $0.audioSec }
        print("  delta lag behind capture: p50 \(ms(quantile(lags, 0.5))), p95 \(ms(quantile(lags, 0.95))), max \(ms(lags.max() ?? 0)) over \(lags.count) deltas")
    }
    print("  push p50 \(ms(quantile(s.pushTimes, 0.5))), p95 \(ms(quantile(s.pushTimes, 0.95))), max \(ms(s.pushTimes.max() ?? 0)) over \(s.pushTimes.count) packets")
    print("  finish (tail after stop) \(ms(s.finish)); endpoints \(s.segments)")
    print(String(format: "  compute %.2f s for %.2f s audio -> RTF %.3f", compute, s.audioSec, compute / s.audioSec))
    if let d = s.divergence { print("  DIVERGENCE: \(d)") }
    print("  text: \(s.text)")
    if let screen = s.screen { print("  after phrase fixes: \(screen)") }
}

func runOffline(model: GigaAMModel, samples: [Float]) throws {
    var t = Date()
    let tr = try OfflineTranscriber(model: model, head: args.head, vadModelPath: args.vad, backend: Backend(name: args.backend))
    let create = Date().timeIntervalSince(t)
    t = Date()
    let r = try tr.transcribe(samples: samples, hotwords: args.hotwords, language: args.language)
    _ = t
    print("offline | head \(args.head) | session create \(ms(create))")
    print(String(format: "  run %.2f s for %.2f s audio -> RTF %.3f; %d segments, %d words",
                 r.wallSeconds, r.audioSeconds, r.wallSeconds / r.audioSeconds, r.segments.count, r.words.count))
    print(r.timestampedText().split(separator: "\n").map { "  " + $0 }.joined(separator: "\n"))
    if args.words { print(r.wordLines()) }
}

// MARK: replay (a kept recording)

func q(_ s: String) -> String { s.debugDescription }
func secs(_ sample: Int64?) -> String { sample.map { String(format: "%.2f", Double($0) / 16_000) } ?? "end" }

func fixLine(_ f: PhraseFix) -> String {
    switch f.status {
    case .applied: return "applied, ⌫×\(f.backspaces ?? 0) (\(f.phraseBackspaces ?? 0) in the phrase), typed \(f.typedCharacters ?? 0)"
    default: return f.status.rawValue + (f.reason.map { ": \($0)" } ?? "")
    }
}

func sameMark(_ a: String?, _ b: String?) -> String { a == b ? "same" : "DIFFERENT" }

func lowConfidence(_ words: [WordTiming]) -> String {
    let low = words.filter { $0.confidence < 0.5 }
    if low.isEmpty { return "none" }
    return low.map { String(format: "%@ %.2f @%@ s", q($0.word), $0.confidence, secs($0.startSample)) }.joined(separator: ", ")
}

func printWords(_ label: String, _ words: [WordTiming]) {
    print("  \(label):")
    for w in words { print(String(format: "    %@–%@ s  %.2f  %@", secs(w.startSample), secs(w.endSample), w.confidence, q(w.word))) }
}

/// Re-runs a recording directory (…/recordings/<id>) with its settings: streaming
/// with the phrase fix replayed (synchronously, guards passing, the app's
/// 80-Delete limit) and offline over the whole recording, then prints each
/// phrase next to what was recorded. The audio is the 16-bit WAV, so the
/// stream input is the recorded one up to 16-bit rounding.
func runReplay() throws {
    guard let input = args.input else { fail("missing recording directory") }
    let dir = URL(fileURLWithPath: input, isDirectory: true)
    let record = try RecordingStore.decodeRecord(Data(contentsOf: dir.appendingPathComponent(RecordingStore.recordFileName)))
    let samples = try RecordingStore.samples(wav: dir.appendingPathComponent(record.audio.file), id: record.id)
    let spec: ModelSpec
    if args.specGiven || args.modelPath != nil { spec = args.spec } else {
        guard let s = record.model.spec else { fail("recorded model \(record.model.id) is not in the catalog: pass --model-id or --model") }
        spec = s
    }
    let modelPath = args.modelPath ?? ModelStore.modelURL(spec).path
    var settings = record.settings
    settings.language = ModelCatalog.effectiveLanguage(settings.language, for: spec)
    // The backend the dictation ran on, unless --backend asks for another.
    if args.backendGiven { settings.backend = args.backend }
    print("recording \(record.id): \(String(format: "%.2f", record.durationSeconds)) s, \(record.phrases.count) phrases, "
          + "app \(record.targetBundleId ?? "?"), recorded with \(record.model.id), app \(record.app.version ?? "?") "
          + "(\(record.app.commit ?? "no commit")), audio.cpp \(record.app.audiocppVersion)")
    print("settings: \(settings.futureContextMs) ms chunk, endpoint \(settings.vadEnabled ? "\(settings.endpointSilenceMs) ms" : "off"), "
          + "head \(settings.head), hotwords \(q(settings.hotwords)), language \(q(settings.language)), phrase fix \(settings.fixPhrases ? "on" : "off")")
    if settings.vadEnabled, args.vad == nil { print("  note: no Silero VAD file found: the replay has no endpoints") }
    let model = try GigaAMModel(path: URL(fileURLWithPath: modelPath))
    print("replay model: \(URL(fileURLWithPath: modelPath).lastPathComponent)\(spec.id == record.model.id ? "" : " (recorded with \(record.model.id))")")
    if !settings.isStreaming {
        // No streaming: the dictation was the offline pass over the whole utterance.
        let t = try WholeUtterance.transcriber(model: model, head: settings.head, vadPath: args.vad,
                                               backend: Backend(name: settings.backend))
        let r = try WholeUtterance.recognize(t, samples: samples, hotwords: settings.hotwords, language: settings.language)
        print("no streaming: the whole utterance offline on \(settings.backend)\(args.backendGiven ? " (--backend)" : " (as recorded)")"
              + String(format: ", %.2f s", r.wallSeconds))
        print("typed (recorded)    \(q(record.typedText))")
        print("final (recorded)    \(q(record.finalText))")
        print("offline (replay)    \(q(r.text))   [\(sameMark(record.finalText, r.text))]")
        if let f = record.focus { print("focus               \(f.summary)") }
        if args.words { printWords("words (recorded)", record.words) }
        return
    }
    print("backend: \(settings.backend)\(args.backendGiven ? " (--backend)" : " (as recorded)"), phrase fix on "
          + (args.backendGiven ? args.backend : DictationOfflineBackend.phraseFix))
    let engine = try StreamingEngine(model: model, config: settings.streamConfig(vadPath: args.vad))
    // The phrase fix runs where the app runs it (Metal), unless --backend asks for another.
    let fixBackend = args.backendGiven ? args.backend : DictationOfflineBackend.phraseFix
    let fixer = settings.fixPhrases || args.fixPhrases
        ? try OfflineTranscriber(model: model, head: settings.head, vadModelPath: nil, backend: Backend(name: fixBackend)) : nil
    let r = try Replay.stream(engine: engine, phraseFix: fixer, samples: samples, hotwords: settings.hotwords,
                              language: settings.language)
    print(String(format: "stream replay: %.2f s for %.2f s of audio", r.wallSeconds, r.audioSeconds))

    let count = max(record.phrases.count, r.phrases.count)
    if record.phrases.count != r.phrases.count {
        print("phrase count differs: recorded \(record.phrases.count), replay \(r.phrases.count) (compared by position)")
    }
    for i in 0..<count {
        let a = i < record.phrases.count ? record.phrases[i] : nil
        let b = i < r.phrases.count ? r.phrases[i] : nil
        print("#\(i + 1)  recorded \(a.map { "\(secs($0.startSample))–\(secs($0.endSample)) s" } ?? "—")"
              + "  |  replay \(b.map { "\(secs($0.startSample))–\(secs($0.endSample)) s" } ?? "—")")
        print("  stream   rec \(a.map { q($0.streamText) } ?? "—")")
        print("           new \(b.map { q($0.streamText) } ?? "—")   [\(sameMark(a?.streamText, b?.streamText))]")
        print("  offline  rec \(a?.fix.offlineText.map(q) ?? "—")   (\(a.map { fixLine($0.fix) } ?? "—"))")
        print("           new \(b?.fix.offlineText.map(q) ?? "—")   (\(b.map { fixLine($0.fix) } ?? "—"))   "
              + "[\(sameMark(a?.fix.offlineText, b?.fix.offlineText))]")
        if let f = a?.fix.focus { print("  focus    \(f.summary)") }
    }
    let offline = try WholeUtterance.recognize(
        try WholeUtterance.transcriber(model: model, head: settings.head, vadPath: args.vad, backend: Backend(name: args.backend)),
        samples: samples, hotwords: settings.hotwords, language: settings.language)
    print("typed (recorded)    \(q(record.typedText))")
    print("screen (replay)     \(q(record.leadingSeparator + r.screenText))   [\(sameMark(record.typedText, record.leadingSeparator + r.screenText))]")
    print("final (recorded)    \(q(record.finalText))")
    print("final (replay)      \(q(r.finalText))   [\(sameMark(record.finalText, r.finalText))]")
    for (label, d) in [("recorded", record.droppedTail), ("replay  ", r.droppedTail)] {
        guard let d else { continue }
        print("dropped tail (\(label)) \(q(d.text))" + (d.confidence.map { String(format: ", confidence %.2f", $0) } ?? "")
              + ": \(d.reason)")
    }
    print("offline, whole      \(q(offline.text))" + String(format: "   (%.2f s)", offline.wallSeconds))
    for t in record.retranscriptions {
        print("saved re-run        \(q(t.displayText))   (\(t.model.id), \(t.mode.rawValue))")
    }
    print("low-confidence words (<0.5): recorded \(lowConfidence(record.words)); replay \(lowConfidence(r.words)); "
          + "offline \(lowConfidence(offline.words.map { WordTiming($0) }))")
    let starts = record.voiceActivity.filter { $0.kind == .speechStart }
    print("speech starts (recorded): " + (starts.isEmpty ? "none" : starts.map {
        "\(secs($0.sample)) s" + ($0.probability.map { String(format: " p=%.2f", $0) } ?? "") }.joined(separator: ", ")))
    if args.words {
        printWords("words (recorded)", record.words)
        printWords("words (replay)", r.words)
    }
}

// MARK: tts (Read aloud)

func runTTS() throws {
    let text: String
    if let t = args.text {
        text = t
    } else if let f = args.textFile {
        text = try DocumentText.read(URL(fileURLWithPath: f))
    } else {
        fail("tts needs --text \"...\" or --text-file FILE")
    }
    let markdown = args.markdown ?? args.textFile.map(MarkdownSpeech.isMarkdownFile) ?? false
    let pieces = SentenceSplitter.split(markdown ? MarkdownSpeech.speakableTextOnLargeStack(text) : text,
                                        maxLength: args.maxChars)
    guard !pieces.isEmpty else { fail("nothing to speak in the text") }
    var outFormat: SpeechAudioFile.Format?
    if let out = args.out {
        let ext = URL(fileURLWithPath: out).pathExtension
        guard let f = SpeechAudioFile.Format(fileExtension: ext) else {
            fail("--out must end in \(AudioFileFormat.acceptedExtensions), got \"\(out)\"")
        }
        outFormat = f
    }
    let modelPath = args.modelPath ?? ModelStore.modelURL(ModelCatalog.speech).path
    var textData: URL?
    if !args.noTextData {
        textData = URL(fileURLWithPath: args.textDataPath ?? ModelStore.speechTextDataURL().path, isDirectory: true)
        let present = ["yo.dict", "morph.dict"].filter {
            FileManager.default.fileExists(atPath: textData!.appendingPathComponent($0).path)
        }
        print("text data: \(textData!.path) (\(present.isEmpty ? "NO dictionaries there: soft mode" : present.joined(separator: ", ")))")
    } else {
        print("text data: none (soft mode)")
    }
    let backend = Backend(name: args.backend, threads: args.threads)
    let synth = try SpeechSynthesizer(path: URL(fileURLWithPath: modelPath), textDataPath: textData, backend: backend)
    print("model load: \(ms(synth.loadSeconds)) (\(URL(fileURLWithPath: modelPath).lastPathComponent))")
    print("session create: \(ms(synth.sessionSeconds)) (\(args.backend), \(args.threads) threads, offline)")
    print("\(pieces.count) sentence(s), voice \(args.voice.rawValue)")
    var all: [Float] = []
    var rate = SpeechSynthesizer.sampleRate
    var wall = 0.0
    var speech = 0.0
    let started = Date()
    var skipped = 0
    try synth.speak(pieces, voice: args.voice) { spoken in
        let n = pieces.count, i = spoken.index
        if let e = spoken.refused {
            // As the app does: a refused sentence is skipped, the rest is read.
            skipped += 1
            print("  [\(i + 1)/\(n)] SKIPPED: \(e) — \(spoken.piece.text.debugDescription)")
            return true
        }
        rate = spoken.sampleRate
        wall += spoken.wallSeconds
        speech += spoken.speechSeconds
        all += spoken.samples
        print(String(format: "  [%d/%d] %.3f s wall, %.2f s audio, RTF %.3f, %d chars: %@", i + 1, n,
                     spoken.wallSeconds, spoken.speechSeconds, spoken.wallSeconds / max(spoken.speechSeconds, 0.001),
                     spoken.piece.text.count, spoken.piece.text.debugDescription))
        return true
    }
    let total = Date().timeIntervalSince(started)
    let audio = Double(all.count) / Double(rate)
    print(String(format: "total: %.3f s wall (%.3f s in session_run) for %.2f s of audio (%.2f s speech + pauses) "
                 + "-> RTF %.3f (speech only %.3f), %d Hz", total, wall, audio, speech, total / max(audio, 0.001),
                 wall / max(speech, 0.001), rate))
    if let out = args.out, let format = outFormat {
        let url = URL(fileURLWithPath: out)
        try SpeechAudioFile.write(all, sampleRate: rate, to: url, format: format)
        print("wrote \(url.path) (\(format.rawValue))")
    }
    if skipped > 0 { fail("\(skipped) of \(pieces.count) sentence(s) refused by the model (see above)") }
}

// MARK: phrase-bench

/// Warm offline runs of short clips on one backend: what a phrase fix (no VAD)
/// or a no-streaming dictation (with VAD chunking, --vad) costs after the user pauses.
func runPhraseBench() throws {
    guard !args.inputs.isEmpty else { fail("phrase-bench needs audio files") }
    let model = loadModel()
    let backend = Backend(name: args.backend, threads: args.threads)
    var t = Date()
    let tr = try OfflineTranscriber(model: model, head: args.head, vadModelPath: args.vad, backend: backend)
    let create = Date().timeIntervalSince(t)
    t = Date()
    _ = try tr.transcribe(samples: [Float](repeating: 0, count: 16_000))
    print(String(format: "%@, %d threads, VAD %@: session %.0f ms, warm-up on 1 s of silence %.0f ms", args.backend,
                 args.threads, args.vad == nil ? "off" : "on", create * 1000, Date().timeIntervalSince(t) * 1000))
    var totalAudio = 0.0, totalMedian = 0.0
    for path in args.inputs {
        let samples = try AudioFileDecoder.decode(url: URL(fileURLWithPath: path))
        var walls: [Double] = []
        var text = ""
        for _ in 0..<args.repeatCount {
            let r = try tr.transcribe(samples: samples, hotwords: args.hotwords, language: args.language)
            walls.append(r.wallSeconds)
            text = r.text
        }
        walls.sort()
        let median = walls[walls.count / 2]
        let audio = Double(samples.count) / 16_000
        totalAudio += audio
        totalMedian += median
        print(String(format: "  %5.2f s audio: median %4.0f ms, min %4.0f ms, RTF %.3f  %@", audio, median * 1000,
                     walls[0] * 1000, median / audio, (URL(fileURLWithPath: path).lastPathComponent as NSString)
                        .deletingPathExtension))
        _ = text
    }
    print(String(format: "  total: %.1f s of audio, sum of medians %.0f ms, RTF %.3f", totalAudio, totalMedian * 1000,
                 totalMedian / max(totalAudio, 0.001)))
}

// MARK: session-memory

/// The process's physical footprint (what Activity Monitor shows as Memory), in MB.
func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

/// What each session of the dictation pipeline adds to the footprint: the model,
/// a warm streaming session (the dictation backend), the no-streaming offline
/// session (VAD) and the Metal phrase-fix session.
func runSessionMemory() throws {
    func line(_ what: String, _ before: Double) -> Double {
        let now = footprintMB()
        print(String(format: "  %-44@ %7.1f MB  (+%.1f)", what as NSString, now, now - before))
        return now
    }
    var last = footprintMB()
    print(String(format: "start %.1f MB", last))
    let model = loadModel()
    last = line("model loaded", last)
    let backend = Backend(name: args.backend, threads: args.threads)
    let engine = try StreamingEngine(model: model, config: StreamConfig(futureContextMs: args.context, vadModelPath: args.vad,
                                                                       endpointSilenceMs: args.endpoint, backend: backend))
    try engine.start()
    var pk = Packetizer(size: engine.chunkSamples)
    for p in pk.append([Float](repeating: 0, count: 16_000)) { _ = try engine.push(p) }
    _ = try engine.finish()
    last = line("+ streaming session on \(args.backend), warm", last)
    let whole = try WholeUtterance.transcriber(model: model, head: "e2e", vadPath: args.vad, backend: backend)
    _ = try whole.transcribe(samples: [Float](repeating: 0.001, count: 48_000))
    last = line("+ no-streaming session (VAD) on \(args.backend), warm", last)
    let fix = try OfflineTranscriber(model: model, head: "e2e", vadModelPath: nil, backend: Backend(name: "metal"))
    _ = try fix.transcribe(samples: [Float](repeating: 0.001, count: 48_000))
    last = line("+ phrase-fix session on metal, warm", last)
    withExtendedLifetime((engine, whole, fix)) {}
}

// MARK: speakers

func loadDiarizer() -> Diarizer {
    do {
        let d = try Diarizer(path: URL(fileURLWithPath: args.diarModel), backend: Backend(name: args.backend, threads: args.threads),
                             mode: args.diarMode)
        print("diarization model load + session: \(ms(d.loadSeconds)) (\(URL(fileURLWithPath: args.diarModel).lastPathComponent), "
              + "\(args.backend), \(args.threads) threads, \(args.diarMode.rawValue))")
        return d
    } catch { fail("\(error)") }
}

func describe(_ d: Diarization, label: String) {
    print(String(format: "diarize %@: %.2f s for %.2f s audio -> RTF %.4f; %d turns, voices %@",
                 label, d.wallSeconds, d.audioSeconds, d.wallSeconds / d.audioSeconds, d.turns.count,
                 d.voices.joined(separator: " ")))
}

func runDiarize(samples: [Float]) throws {
    let diarizer = loadDiarizer()
    let cold = try diarizer.diarize(samples: samples)
    describe(cold, label: "cold")
    let warm = try diarizer.diarize(samples: samples)
    describe(warm, label: "warm")
    if warm.turns != cold.turns { print("  NOTE: the warm run's turns differ from the cold run's") }
    for t in warm.turns.prefix(20) {
        print(String(format: "  %@ – %@  %@  (%.3f)", OfflineTranscript.clock(t.start, decimals: 2),
                     OfflineTranscript.clock(t.end, decimals: 2), t.voice, t.confidence))
    }
    if warm.turns.count > 20 { print("  … \(warm.turns.count - 20) more") }
}

func runSpeakers(samples: [Float]) throws {
    let model = loadModel()
    let tr = try OfflineTranscriber(model: model, head: args.head, vadModelPath: args.vad, backend: Backend(name: args.backend))
    let r = try tr.transcribe(samples: samples, hotwords: args.hotwords, language: args.language)
    print(String(format: "offline: %.2f s for %.2f s audio -> RTF %.3f; %d words", r.wallSeconds, r.audioSeconds,
                 r.wallSeconds / r.audioSeconds, r.words.count))
    let d = try loadDiarizer().diarize(samples: samples)
    describe(d, label: "(cold)")
    let t = Date()
    let speakers = r.speakers(d)
    print(String(format: "attribution: %.1f ms; %d replicas, speakers %@", Date().timeIntervalSince(t) * 1000,
                 speakers.replicas.count, speakers.speakers.joined(separator: " ")))
    print(speakers.text())
    if args.words { print(r.wordLines()) }
}

do {
    switch args.command {
    case "download":
        runDownload()
    case "models":
        for m in ModelCatalog.downloadable {
            print("\(m.id)\t\(m.megabytes) MB\t\(ModelStore.isInstalled(m) ? "installed" : "not downloaded")\t\(ModelStore.modelURL(m).path)")
        }
    case "stream":
        let samples = loadSamples()
        print(String(format: "input: %@ (%.2f s at 16 kHz mono)", args.input!, Double(samples.count) / 16_000))
        let model = loadModel()
        report(try stream(model: model, samples: samples, context: args.context, quiet: args.quiet))
    case "offline":
        let samples = loadSamples()
        print(String(format: "input: %@ (%.2f s at 16 kHz mono)", args.input!, Double(samples.count) / 16_000))
        try runOffline(model: loadModel(), samples: samples)
    case "bench":
        let samples = loadSamples()
        print(String(format: "input: %@ (%.2f s at 16 kHz mono)", args.input!, Double(samples.count) / 16_000))
        let model = loadModel()
        for context in StreamConfig.allowedContexts {
            _ = try stream(model: model, samples: samples, context: context, quiet: true)  // warm-up (graph/cache build)
            let s = try stream(model: model, samples: samples, context: context, quiet: true)
            report(s)
        }
        try runOffline(model: model, samples: samples)  // includes its first-run prepare
        try runOffline(model: model, samples: samples)
    case "replay":
        try runReplay()
    case "diarize":
        let samples = loadSamples()
        print(String(format: "input: %@ (%.2f s at 16 kHz mono)", args.input!, Double(samples.count) / 16_000))
        try runDiarize(samples: samples)
    case "tts":
        try runTTS()
    case "phrase-bench":
        try runPhraseBench()
    case "session-memory":
        try runSessionMemory()
    case "speakers":
        let samples = loadSamples()
        print(String(format: "input: %@ (%.2f s at 16 kHz mono)", args.input!, Double(samples.count) / 16_000))
        try runSpeakers(samples: samples)
    default:
        fail("usage: live-dictate-probe download|models|stream|offline|bench|replay|diarize|speakers|tts <audio|recording-dir> [options]")
    }
} catch {
    fail("\(error)")
}
AudioCppLibrary.exitSafely(0)
