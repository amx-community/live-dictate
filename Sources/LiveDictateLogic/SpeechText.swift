import Foundation

/// One request of "Read aloud": a sentence (or a piece of a long one) and the
/// silence to put after it.
///
/// Each piece is synthesized by its own `session_run`, and GigaEdge TTS puts its
/// `sentence_pause_ms` only BETWEEN the sentences of one request, never after
/// the last: so the pauses between pieces are added here, with the model's own
/// values (500 ms after a sentence, 150 ms after a clause cut) and a longer one
/// at the end of a paragraph.
public struct SpeechPiece: Equatable, Sendable {
    public enum Pause: Int, Comparable, Sendable {
        /// The last piece, or a long sentence cut at a space.
        case none
        /// A long sentence cut at , ; : or a dash.
        case clause
        /// The end of a sentence or of a line.
        case sentence
        /// The end of a paragraph (a blank line).
        case paragraph

        public static func < (a: Pause, b: Pause) -> Bool { a.rawValue < b.rawValue }

        public var milliseconds: Int {
            switch self {
            case .none: return 0
            case .clause: return 150
            case .sentence: return 500
            case .paragraph: return 900
            }
        }
    }

    public var text: String
    public var pause: Pause

    public init(_ text: String, pause: Pause) {
        self.text = text
        self.pause = pause
    }

    /// The silence after this piece, in samples at `sampleRate`.
    public func pauseSamples(sampleRate: Int) -> Int { pause.milliseconds * sampleRate / 1000 }
}

/// Splits text for "Read aloud" into sentences, one synthesis request each, so
/// the first one plays while the rest are synthesized.
///
/// - Paragraphs are separated by blank lines. A single line break ends a
///   sentence too (headings, list items, verse), except where it hard-wraps one:
///   a line ending in a lowercase letter or a comma followed by a line starting
///   with a lowercase letter is joined with a space (after a hyphen, with no
///   space and the hyphen kept: «по-» + «русски» is «по-русски»).
/// - A sentence ends at `.`, `!`, `?`, `…` (and runs such as `?!`, `...`), with
///   closing quotes or brackets after them, when whitespace follows and the next
///   word does not start with a lowercase letter («— Куда? — спросил он.» stays
///   one sentence).
/// - A dot does not end a sentence when it is not followed by whitespace
///   (`3.5`, `т.е.`, `example.com`), after a single letter (initials, «т. е.»,
///   «т. д.» — except that «т. д.» and «т. п.» before a capital do end one),
///   after a number that is all the sentence has so far (list numbering
///   «1. Пункт»), and after abbreviations that are followed by a name or a
///   number («ул.», «проф.», «см.», «рис.», «стр.», «Mr.»). Other words and
///   abbreviations («руб.», «др.») end a sentence unless a lowercase word follows;
///   «г.»/«в.»/«гг.»/«вв.» only after a year or a Roman numeral and before a
///   capital («в 1999 г. Потом», «в XIX в. Тогда»), never after a word
///   («г. Москва»).
/// - A sentence longer than `maxLength` characters is cut at the last , ; : or
///   dash within the limit (a clause pause after it), else at the last space,
///   else hard at the limit.
/// - Whitespace runs become one space; pieces without a letter or a digit are
///   dropped (their pause, if longer, moves to the piece before).
public enum SentenceSplitter {
    public static let defaultMaxLength = 300

    public static func split(_ text: String, maxLength: Int = defaultMaxLength) -> [SpeechPiece] {
        let limit = max(maxLength, 20)
        var pieces: [SpeechPiece] = []
        for paragraph in paragraphs(of: text) {
            let units = lines(of: paragraph)
            for (u, unit) in units.enumerated() {
                let sentences = self.sentences(of: unit)
                for (s, sentence) in sentences.enumerated() {
                    let cuts = chunk(sentence, maxLength: limit)
                    for (c, cut) in cuts.enumerated() {
                        var pause = cut.pause
                        if c == cuts.count - 1 {
                            pause = s == sentences.count - 1 && u == units.count - 1 ? .paragraph : .sentence
                        }
                        pieces.append(SpeechPiece(cut.text, pause: pause))
                    }
                }
            }
        }
        // Nothing to speak in a piece: drop it, keeping the longer pause.
        var kept: [SpeechPiece] = []
        for piece in pieces {
            if piece.text.contains(where: { $0.isLetter || $0.isNumber }) {
                kept.append(piece)
            } else if !kept.isEmpty {
                kept[kept.count - 1].pause = max(kept[kept.count - 1].pause, piece.pause)
            }
        }
        if !kept.isEmpty { kept[kept.count - 1].pause = .none }
        return kept
    }

    // MARK: paragraphs and lines

    static func paragraphs(of text: String) -> [String] {
        // One cheap pass over the scalars says which replacements are needed at all.
        var crs = false, specials = false
        for u in text.unicodeScalars {
            switch u.value {
            case 0x0D: crs = true
            case 0x2029, 0x2028, 0xFFFC, 0x00AD: specials = true
            default: continue
            }
        }
        var t = text
        if crs { t = t.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") }
        if specials {
            t = t.replacingOccurrences(of: "\u{2029}", with: "\n\n")
                .replacingOccurrences(of: "\u{2028}", with: "\n")
                .replacingOccurrences(of: "\u{FFFC}", with: "")  // attachments of a rich-text document
                .replacingOccurrences(of: "\u{00AD}", with: "")  // soft hyphens
        }
        if t.utf8.contains(0x0A) {
            t = t.replacingOccurrences(of: "\n[ \t\u{00A0}]*(\n[ \t\u{00A0}]*)+", with: "\n\n", options: .regularExpression)
        }
        return t.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// The paragraph's lines, hard-wrapped ones joined (appended in place: a
    /// paragraph of thousands of wrapped lines stays linear).
    static func lines(of paragraph: String) -> [String] {
        var units: [String] = []
        var previousEnd: Character?
        for raw in paragraph.components(separatedBy: "\n") {
            let line = collapse(raw)
            guard let first = line.first else { continue }
            if let end = previousEnd, continues(end, with: first) {
                // After a hyphen the line goes on without a space and the hyphen stays:
                // «по-» + «русски» must stay «по-русски» (a typographic break «приме-чание» is rarer).
                if end != "-" { units[units.count - 1].append(" ") }
                units[units.count - 1].append(line)
            } else {
                units.append(line)
            }
            previousEnd = line.last
        }
        return units
    }

    private static func continues(_ end: Character, with start: Character) -> Bool {
        (end.isLowercase || end == "," || end == "-") && start.isLowercase
    }

    static func collapse(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    // MARK: sentences

    private static let terminators: Set<Character> = [".", "!", "?", "…"]
    private static let closers: Set<Character> = ["»", "\"", "”", "’", "'", ")", "]", "}"]
    /// Skipped when looking for the first letter of the next sentence.
    private static let openers: Set<Character> = ["«", "\"", "„", "“", "‘", "'", "(", "[", "—", "–", "-", " "]

    /// Followed by a name or a number: never the end of a sentence.
    static let continuingAbbreviations: Set<String> = [
        "им", "ул", "просп", "пр-т", "пер", "пл", "наб", "обл", "оз", "д", "кв", "корп", "тов", "г-н", "г-жа",
        "проф", "акад", "доц", "канд", "чл", "св", "ст", "см", "ср", "стр", "рис", "табл", "гл", "напр", "прим",
        "ред", "изд", "сб", "вып", "илл", "зам", "нач", "ген", "полк", "кап", "лейт", "серж",
        "mr", "mrs", "ms", "dr", "prof", "st", "vs", "fig", "no", "nr", "vol", "pp", "cf", "etc",
    ]

    static func sentences(of unit: String) -> [String] {
        // No . ! ? … at all: one sentence, without a pass over its characters.
        let hasMark = unit.unicodeScalars.contains { $0 == "." || $0 == "!" || $0 == "?" || $0 == "…" }
        if !hasMark { return unit.isEmpty ? [] : [unit] }
        let chars = Array(unit)
        var out: [String] = []
        var start = 0
        var i = 0
        while i < chars.count {
            guard terminators.contains(chars[i]) else { i += 1; continue }
            var runEnd = i
            while runEnd < chars.count, terminators.contains(chars[runEnd]) { runEnd += 1 }
            var j = runEnd
            while j < chars.count, closers.contains(chars[j]) { j += 1 }
            if j < chars.count, !chars[j].isWhitespace {  // "3.5", "т.е.", "example.com", "?»,"
                i = j
                continue
            }
            if endsSentence(chars, sentenceStart: start, run: i..<runEnd, after: j) {
                let s = String(chars[start..<j]).trimmingCharacters(in: .whitespaces)
                if !s.isEmpty { out.append(s) }
                start = j
            }
            i = j
        }
        let rest = String(chars[start...]).trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty { out.append(rest) }
        return out
    }

    private static func endsSentence(_ c: [Character], sentenceStart: Int, run: Range<Int>, after: Int) -> Bool {
        var k = after
        while k < c.count, openers.contains(c[k]) || c[k].isWhitespace { k += 1 }
        guard k < c.count else { return true }  // the end of the line
        let next = c[k]
        if next.isLowercase { return false }
        // Only a single dot can be an abbreviation's.
        guard run.count == 1, c[run.lowerBound] == "." else { return true }
        var tokenStart = run.lowerBound
        while tokenStart > sentenceStart, c[tokenStart - 1].isLetter || c[tokenStart - 1] == "-" { tokenStart -= 1 }
        let token = String(c[tokenStart..<run.lowerBound]).lowercased()
        if token.isEmpty {
            // "1. Пункт": a number that is all the sentence has so far.
            let before = String(c[sentenceStart..<run.lowerBound]).trimmingCharacters(in: .whitespaces)
            return before.isEmpty || !before.allSatisfy(\.isNumber)
        }
        let previous = previousToken(c, before: tokenStart, sentenceStart: sentenceStart)
        if token.count == 1 {
            // «т. д.» / «т. п.» end a sentence before a capital; other single letters are initials.
            if (token == "д" || token == "п"), previous.lowercased() == "т." { return next.isUppercase }
            // «в 1999 г. Потом», «в XIX в. Тогда» do; «г. Москва» (after a word) does not.
            if token == "г" || token == "в" { return isYearOrCentury(previous) && next.isUppercase }
            return false
        }
        if continuingAbbreviations.contains(token) { return false }
        if token == "гг" || token == "вв" { return isYearOrCentury(previous) && next.isUppercase }
        return true
    }

    /// «1999», «1990–2000», «XIX», «XIX–XX»: years, or uppercase Roman numerals —
    /// Latin, or typed with Cyrillic look-alikes («ХІХ»: Х, І, С, М; at least two of
    /// them, a lone «С» is a word) — that are well-formed numerals (not «MID», «CIVIL»).
    static func isYearOrCentury(_ token: String) -> Bool {
        let parts = token.split(whereSeparator: { "-–—".contains($0) }).map(String.init)
        guard !parts.isEmpty else { return false }
        return parts.allSatisfy { p in p.allSatisfy(\.isNumber) || isRomanNumeral(p) }
    }

    private static let cyrillicRoman: [Character: Character] = ["Х": "X", "І": "I", "С": "C", "М": "M"]

    static func isRomanNumeral(_ s: String) -> Bool {
        // A lone Cyrillic «С», «М», «Х» is far more often a word or an initial («С г. Москвой»).
        if s.count < 2, s.allSatisfy({ cyrillicRoman[$0] != nil }) { return false }
        let latin = String(s.map { cyrillicRoman[$0] ?? $0 })
        guard !latin.isEmpty, latin.allSatisfy({ "IVXLCDM".contains($0) }) else { return false }
        return latin.range(of: "^M{0,4}(CM|CD|D?C{0,3})(XC|XL|L?X{0,3})(IX|IV|V?I{0,3})$",
                           options: .regularExpression) != nil
    }

    /// The whitespace-separated token before `index` (with its punctuation, in its
    /// own case), "" at the sentence start.
    private static func previousToken(_ c: [Character], before index: Int, sentenceStart: Int) -> String {
        var end = index
        while end > sentenceStart, c[end - 1].isWhitespace { end -= 1 }
        var start = end
        while start > sentenceStart, !c[start - 1].isWhitespace { start -= 1 }
        return String(c[start..<end])
    }

    // MARK: long sentences

    private static func isClauseMark(_ c: Character) -> Bool {
        switch c {
        case ",", ";", ":", "—", "–": return true
        default: return false
        }
    }

    static func chunk(_ sentence: String, maxLength: Int) -> [(text: String, pause: SpeechPiece.Pause)] {
        // Index-based over one array: each cut looks at most `maxLength` back, so a
        // long text without punctuation is linear, not quadratic.
        let chars = Array(sentence)
        var start = 0
        var out: [(String, SpeechPiece.Pause)] = []
        while chars.count - start > maxLength {
            let end = start + maxLength  // exclusive
            var cut: Int?
            var pause = SpeechPiece.Pause.none
            // One pass back from the limit: the last clause mark followed by a space (not
            // in the first third) wins; else the last space.
            var lastSpace: Int?
            var i = end - 1
            while i > start {
                let c = chars[i]
                if c.isWhitespace {
                    if lastSpace == nil { lastSpace = i }
                } else if i > start + maxLength / 3, isClauseMark(c), i + 1 < chars.count, chars[i + 1].isWhitespace {
                    cut = i + 1
                    pause = .clause
                    break
                }
                if lastSpace != nil, i <= start + maxLength / 3 { break }  // no clause mark can win any more
                i -= 1
            }
            if cut == nil, let space = lastSpace { cut = space }
            let at = cut ?? end
            let piece = String(chars[start..<at]).trimmingCharacters(in: .whitespaces)
            if !piece.isEmpty { out.append((piece, pause)) }
            start = at
            while start < chars.count, chars[start].isWhitespace { start += 1 }
        }
        let last = String(chars[start...]).trimmingCharacters(in: .whitespaces)
        if !last.isEmpty { out.append((last, .none)) }
        return out
    }
}

/// Which plural form a count takes, for the UI strings (`.one`, `.few`, `.many`
/// keys). English has two forms (`few` = `many`); Russian three: 1, 21, 101 →
/// one; 2–4, 22–24 → few; 0, 5–20, 25… → many.
public enum PluralForm: Equatable, Sendable {
    case one, few, many

    public static func of(_ n: Int, language: String) -> PluralForm {
        let a = abs(n)
        if language == "ru" {
            let ten = a % 10, hundred = a % 100
            if ten == 1, hundred != 11 { return .one }
            if (2...4).contains(ten), !(12...14).contains(hundred) { return .few }
            return .many
        }
        return a == 1 ? .one : .many
    }
}
