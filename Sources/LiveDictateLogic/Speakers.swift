import Foundation

// "Who said what" for a transcribed file: the diarizer says who spoke when (speaker
// turns, no text), offline GigaAM says which word was said when; each word goes to a
// voice, and consecutive words of one voice become one replica ("A: …").
//
// Pure: no C API, no Apple frameworks, unit-tested on Linux.

/// One turn of one voice from the diarizer (Nemotron 3 Diarization through audio.cpp).
/// Voice ids are the diarizer's ("speaker_0" … "speaker_7", numbered in order of
/// first appearance). Turns of different voices may overlap (overlapping speech).
public struct SpeakerTurn: Equatable, Sendable {
    public var start: Double  // seconds
    public var end: Double
    public var voice: String
    public var confidence: Float

    public init(start: Double, end: Double, voice: String, confidence: Float = 1) {
        self.start = start
        self.end = end
        self.voice = voice
        self.confidence = confidence
    }
}

/// A recognized word with its time in the file.
public struct TimedWord: Equatable, Sendable {
    public var start: Double  // seconds
    public var end: Double
    public var text: String

    public init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

/// Consecutive words of one speaker.
public struct Replica: Equatable, Sendable {
    /// "A", "B", … in order of first appearance in the transcript; "" when the
    /// diarizer gave no turns at all.
    public var speaker: String
    /// The diarizer's voice id behind `speaker` ("" without turns).
    public var voice: String
    public var start: Double
    public var end: Double
    public var text: String

    public init(speaker: String, voice: String, start: Double, end: Double, text: String) {
        self.speaker = speaker
        self.voice = voice
        self.start = start
        self.end = end
        self.text = text
    }
}

public struct SpeakerTranscript: Equatable, Sendable {
    public var replicas: [Replica]
    /// Speaker labels in order of first appearance (["A", "B"]); empty without turns.
    public var speakers: [String]

    public init(replicas: [Replica], speakers: [String]) {
        self.replicas = replicas
        self.speakers = speakers
    }

    /// One line per replica: "[mm:ss] A: text" ("[h:mm:ss]" from an hour on); a
    /// replica without a speaker is "[mm:ss] text".
    public func text() -> String {
        replicas.map { r in
            let label = r.speaker.isEmpty ? "" : r.speaker + ": "
            return "[\(Self.clock(r.start))] \(label)\(r.text)"
        }.joined(separator: "\n")
    }

    /// "mm:ss", or "h:mm:ss" from one hour on (seconds rounded down).
    public static func clock(_ seconds: Double) -> String {
        let s = Int(max(0, seconds).rounded(.down))
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }
}

/// Words → voices → replicas.
///
/// 1. **Overlap.** A word goes to the voice whose turns overlap the word's interval
///    the longest (summed over that voice's turns); a tie goes to the voice that
///    appeared first. A zero-length word counts as `pointWord` seconds long.
/// 2. **Outside every turn** (a pause, a breath the diarizer did not mark):
///    inside a sentence (the previous word does not end one) and at most
///    `maxInnerPause` after it, the word stays with the previous word's voice;
///    otherwise it goes to a turn that starts within `nextTurnWindow` after it
///    (a new sentence usually belongs to the turn that follows), else to the
///    nearest turn.
/// 3. **Sentence tail.** Word times drift by a few hundred milliseconds, so the
///    first words of a new speaker ("And I'm | Ajee Slater.") can land at the end
///    of the previous speaker's sentence. When the voice changes at most
///    `tailMaxWords` words (within `tailMaxSeconds`) after a sentence end of the
///    same voice, those words go to the new voice.
/// 4. **Short interjections are not split off.** A run of another voice shorter
///    than `minInterjection` between two runs of one voice joins them
///    (A … [B «угу» 0.2 s] … A stays one replica of A).
/// 5. Consecutive words of one voice are one replica; speakers are labelled
///    A, B, … in order of first appearance.
///
/// Steps 2 and 3 follow our earlier diarization pipeline (Nemotron 3 Diarization
/// over whisper words); step 4 and the overlap rule are this app's.
public enum SpeakerAttribution {
    public struct Options: Equatable, Sendable {
        public var minInterjection: Double = 0.3
        public var maxInnerPause: Double = 1.0
        public var nextTurnWindow: Double = 1.0
        public var tailMaxWords = 2
        public var tailMaxSeconds = 1.2
        public var pointWord = 0.02

        public init() {}
    }

    public static func transcript(words: [TimedWord], turns: [SpeakerTurn],
                                  options: Options = Options()) -> SpeakerTranscript {
        let words = words.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !words.isEmpty else { return SpeakerTranscript(replicas: [], speakers: []) }
        let voices = self.voices(for: words, turns: turns, options: options)
        var labels: [String: String] = [:]
        var order: [String] = []
        for v in voices.compactMap({ $0 }) where labels[v] == nil {
            labels[v] = speakerName(order.count)
            order.append(v)
        }
        var replicas: [Replica] = []
        var start = 0
        for i in 1...words.count {
            if i < words.count, voices[i] == voices[start] { continue }
            let run = words[start..<i]
            let voice = voices[start] ?? ""
            replicas.append(Replica(speaker: labels[voice] ?? "", voice: voice, start: run.first!.start,
                                    end: run.last!.end, text: join(run.map(\.text))))
            start = i
        }
        return SpeakerTranscript(replicas: replicas, speakers: order.map { labels[$0]! })
    }

    /// The voice of each word (nil for every word when there are no turns).
    public static func voices(for words: [TimedWord], turns: [SpeakerTurn],
                              options: Options = Options()) -> [String?] {
        let turns = turns.filter { $0.end > $0.start }.sorted { ($0.start, $0.end) < ($1.start, $1.end) }
        guard !turns.isEmpty else { return Array(repeating: nil, count: words.count) }
        // Order of first appearance breaks ties.
        var rank: [String: Int] = [:]
        for t in turns where rank[t.voice] == nil { rank[t.voice] = rank.count }
        // maxEnd[j] = the latest end among turns[0...j]: scanning back from the
        // last turn that starts before a word ends, stop once nothing earlier can
        // still overlap it.
        var maxEnd: [Double] = []
        maxEnd.reserveCapacity(turns.count)
        for t in turns { maxEnd.append(max(maxEnd.last ?? -.infinity, t.end)) }

        var out: [String?] = []
        out.reserveCapacity(words.count)
        for (i, w) in words.enumerated() {
            let s = w.start
            let e = w.end > w.start ? w.end : w.start + options.pointWord
            var acc: [String: Double] = [:]
            var j = firstIndex(in: turns, startingAtOrAfter: e) - 1
            while j >= 0, maxEnd[j] > s {
                let o = min(e, turns[j].end) - max(s, turns[j].start)
                if o > 0 { acc[turns[j].voice, default: 0] += o }
                j -= 1
            }
            if let best = acc.max(by: { a, b in a.value != b.value ? a.value < b.value : rank[a.key]! > rank[b.key]! }) {
                out.append(best.key)
                continue
            }
            if i > 0, let prev = out[i - 1], !endsSentence(words[i - 1].text),
               s - words[i - 1].end <= options.maxInnerPause {
                out.append(prev)
                continue
            }
            out.append(nearestVoice(turns, at: (s + e) / 2, nextWindow: options.nextTurnWindow))
        }
        snapSentenceTails(words, &out, options: options)
        absorbInterjections(words, &out, options: options)
        return out
    }

    // MARK: steps

    /// Step 3 (see the type's comment).
    static func snapSentenceTails(_ words: [TimedWord], _ v: inout [String?], options: Options) {
        guard words.count > 1 else { return }
        for i in 1..<words.count where v[i] != v[i - 1] && v[i] != nil && v[i - 1] != nil {
            var k = i - 1
            while k > 0, v[k - 1] == v[i - 1], !endsSentence(words[k - 1].text) { k -= 1 }
            // k == 0: the transcript's first words. There is no earlier sentence they
            // could have drifted to the end of (that pipeline counts the start of a
            // segment as one; for a whole file that would hand a speaker's first
            // short words to whoever talks next).
            let sentenceBefore = k > 0 && v[k - 1] == v[i - 1] && endsSentence(words[k - 1].text)
            if sentenceBefore, i - k <= options.tailMaxWords,
               words[i - 1].end - words[k].start <= options.tailMaxSeconds {
                for j in k..<i { v[j] = v[i] }
            }
        }
    }

    /// Step 4 (see the type's comment). Repeats until nothing changes: joining
    /// two runs can make a neighbouring short run an interjection too.
    static func absorbInterjections(_ words: [TimedWord], _ v: inout [String?], options: Options) {
        var changed = true
        while changed {
            changed = false
            let runs = self.runs(v)
            for r in runs.indices.dropFirst().dropLast() {
                let before = runs[r - 1], run = runs[r], after = runs[r + 1]
                guard v[before.lowerBound] == v[after.lowerBound],
                      words[run.upperBound - 1].end - words[run.lowerBound].start < options.minInterjection
                else { continue }
                for j in run { v[j] = v[before.lowerBound] }
                changed = true
                break  // the runs changed: compute them again
            }
        }
    }

    /// Maximal ranges of equal voices.
    static func runs(_ v: [String?]) -> [Range<Int>] {
        guard !v.isEmpty else { return [] }
        var out: [Range<Int>] = []
        var start = 0
        for i in 1..<v.count where v[i] != v[start] {
            out.append(start..<i)
            start = i
        }
        out.append(start..<v.count)
        return out
    }

    /// A turn that starts within `nextWindow` after `t`, else the turn nearest to `t`.
    static func nearestVoice(_ turns: [SpeakerTurn], at t: Double, nextWindow: Double) -> String {
        let next = firstIndex(in: turns, startingAtOrAfter: t)
        if next < turns.count, turns[next].start - t <= nextWindow { return turns[next].voice }
        var best = turns[0].voice
        var bestDistance = Double.infinity
        for turn in turns {
            let d = t < turn.start ? turn.start - t : (t > turn.end ? t - turn.end : 0)
            if d < bestDistance { best = turn.voice; bestDistance = d }
        }
        return best
    }

    /// Index of the first turn with `start >= t` (turns sorted by start).
    static func firstIndex(in turns: [SpeakerTurn], startingAtOrAfter t: Double) -> Int {
        var lo = 0, hi = turns.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if turns[mid].start < t { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// GigaAM e2e words carry their punctuation ("дела?"); a raw-head word never
    /// ends a sentence.
    static func endsSentence(_ word: String) -> Bool {
        let w = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = w.unicodeScalars.last else { return true }
        return ".?!…".unicodeScalars.contains(last)
    }

    /// 0 → A, 25 → Z, 26 → AA.
    public static func speakerName(_ index: Int) -> String {
        var i = index
        var s = ""
        while true {
            s = String(UnicodeScalar(UInt8(65 + i % 26))) + s
            i = i / 26 - 1
            if i < 0 { return s }
        }
    }

    static func join(_ words: [String]) -> String {
        words.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}
