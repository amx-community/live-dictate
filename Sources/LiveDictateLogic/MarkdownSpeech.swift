import Foundation

/// Markdown → the text Read Aloud speaks. The result is plain text for
/// `SentenceSplitter`: a blank line between blocks is a paragraph pause
/// (900 ms), a line break inside a block (list items, table rows) a sentence
/// pause (500 ms). The phrases are Russian whatever the UI language: the voice
/// is Russian.
///
/// - Headings (`#`…`######`, setext `===` / `---`): the text as a sentence of its
///   own, with a paragraph pause before and after.
/// - Ordered list: «Далее список.», then «Пункт 3: …» with the list's own
///   numbers. Unordered list: «Далее список из N пунктов.» (top-level items),
///   then each item. Nested items: «Подпункт 1: …» (ordered) or «Подпункт: …».
///   Task items: «сделано: …» / «не сделано: …». Every item its own sentence (a
///   period added if it has no end mark); what follows inside an item (more
///   paragraphs, quotes, code) is Markdown of its own, read after it.
/// - Emphasis, strikethrough (CommonMark delimiter runs and flanking rules) and
///   inline code: their content (`README.md` stays). Two deviations, for speech:
///   `*` between digits (`2*3*4`) and `_` runs touching a word or `.`+letter
///   on their outer side (`__init__.py`) stay as written.
/// - Links: their text; `<https://…>` and bare URLs: «ссылка» (a mail autolink
///   «адрес почты»); images (and `<img alt>`): «Рисунок: alt.» or «Рисунок.»;
///   reference links resolved to their text when the label is defined (else
///   the brackets stay text), definitions dropped (in quotes too).
/// - Code blocks (fenced or indented, also inside list items and quotes):
///   «Далее фрагмент кода, пропускаю.»
/// - Tables: «Далее таблица из N строк.», then each body row «Колонка — значение,
///   …» (the delimiter row dropped); a table without rows: «Далее таблица.» and
///   its header.
/// - Quotes: «Цитата: » before their first block; their content is Markdown too.
/// - Thematic breaks: a paragraph pause. Known HTML tags stripped (block tags
///   leave a space; `<style>`/`<script>` blocks dropped with their content),
///   other `<words>` kept as text; comments dropped (not inside code); YAML/TOML
///   front matter dropped.
/// - Footnote references dropped; footnote definitions read at the end, each as
///   «Примечание 1: …».
/// - Backslash escapes, hard line breaks and HTML entities decoded.
///
/// Linear in the size of the input; nesting deeper than a limit (quotes 16,
/// links 32) is read flat rather than recursed into. `speakableTextOnLargeStack`
/// runs it on a thread with a 16 MB stack.
public enum MarkdownSpeech {
    /// The extensions read as Markdown by default.
    public static let fileExtensions = ["md", "markdown"]

    public static func isMarkdownFile(_ path: String) -> Bool {
        fileExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    public static let codeBlockPhrase = "Далее фрагмент кода, пропускаю."

    /// Quotes (and list items) nested deeper than this are read flat.
    static let maxBlockDepth = 16
    /// Links nested deeper than this are read as plain text.
    static let maxInlineDepth = 32

    /// The speakable text of `markdown`.
    public static func speakableText(_ markdown: String) -> String {
        let text = markdown.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var lines = text.components(separatedBy: "\n")
        lines = dropFrontMatter(lines)
        lines = dropHiddenHTML(lines)
        var parser = Parser(lines: lines)
        parser.collectDefinitions()
        parser.parse()
        var blocks = parser.blocks
        for (label, note) in parser.footnotes {
            blocks.append(ensureEnd("Примечание \(label): \(note)"))
        }
        return blocks.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// `speakableText` on a thread of its own with a 16 MB stack, waited for: what
    /// the app and `say` call, so no input can exhaust a queue's small stack.
    public static func speakableTextOnLargeStack(_ markdown: String) -> String {
        final class Box: @unchecked Sendable { var text = "" }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            box.text = speakableText(markdown)
            done.signal()
        }
        thread.stackSize = 16 << 20
        thread.start()
        done.wait()
        return box.text
    }

    // MARK: regexes (compiled once)

    private static let rxLock = NSLock()
    nonisolated(unsafe) private static var rxCache: [String: NSRegularExpression] = [:]

    static func rx(_ pattern: String) -> NSRegularExpression {
        rxLock.lock()
        defer { rxLock.unlock() }
        if let r = rxCache[pattern] { return r }
        let r = try! NSRegularExpression(pattern: pattern)
        rxCache[pattern] = r
        return r
    }

    /// `s` with every match of `pattern` replaced by `template` (a compiled, cached regex).
    static func replace(_ s: String, _ pattern: String, with template: String) -> String {
        rx(pattern).stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }

    static func matches(_ s: String, _ pattern: String) -> Bool {
        rx(pattern).firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// The capture groups of the first match ("" for a group that did not take part).
    static func groups(_ s: String, _ pattern: String) -> [String]? {
        guard let m = rx(pattern).firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (1..<m.numberOfRanges).map { k in Range(m.range(at: k), in: s).map { String(s[$0]) } ?? "" }
    }

    /// `line` without its quote markers: one `>` (with up to 3 spaces before it and
    /// one after it), or all of them (`all`). By hand: a regex over a line of a
    /// million `>` exhausts the stack.
    static func stripQuote(_ line: String, all: Bool) -> String {
        var rest = Substring(line)
        while true {
            var probe = rest
            var spaces = 0
            while probe.first == " ", spaces < 3 { probe = probe.dropFirst(); spaces += 1 }
            guard probe.first == ">" else { break }
            probe = probe.dropFirst()
            if probe.first == " " { probe = probe.dropFirst() }
            rest = probe
            if !all { break }
        }
        return String(rest)
    }

    /// The first character that is not a space or a tab.
    static func firstNonBlank(_ line: String) -> Character? {
        line.first { $0 != " " && $0 != "\t" }
    }

    // MARK: before the blocks

    /// YAML (`---` … `---`/`...`, with `key:` lines) or TOML (`+++` … `+++`) at the very top.
    static func dropFrontMatter(_ lines: [String]) -> [String] {
        guard let first = lines.first?.trimmingCharacters(in: .whitespaces), first == "---" || first == "+++" else {
            return lines
        }
        let closers: Set<String> = first == "---" ? ["---", "..."] : ["+++"]
        guard lines.count > 2,
              let end = (1..<lines.count).first(where: { closers.contains(lines[$0].trimmingCharacters(in: .whitespaces)) })
        else { return lines }
        let body = lines[1..<end]
        let looksLikeData = first == "+++"
            ? body.contains { matches($0, "^\\s*[A-Za-z0-9_.\"-]+\\s*=") }
            : body.contains { matches($0, "^\\s*[A-Za-z0-9_\"'-][A-Za-z0-9_ \"'-]*:(\\s|$)") }
        return looksLikeData ? Array(lines[(end + 1)...]) : lines
    }

    /// Outside fenced code: HTML comments and `<style>` / `<script>` dropped.
    /// - A line that starts with `<!--`, `<style` or `<script` (an HTML block) hides
    ///   everything up to the line with `-->` / the closing tag.
    /// - Elsewhere in a line (not inside a code span): a comment or a style/script
    ///   element closed on the same line is removed; an unclosed one loses only its
    ///   opening (`<!--`, the tag) — never the rest of the document.
    static func dropHiddenHTML(_ lines: [String]) -> [String] {
        var out: [String] = []
        out.reserveCapacity(lines.count)
        var fence: (Character, Int)?
        var closing: String?  // inside an HTML block: what ends it
        for line in lines {
            if let end = closing {
                if line.range(of: end, options: .caseInsensitive) != nil { closing = nil }
                out.append("")
                continue
            }
            let bare = line.contains(">") ? stripQuote(line, all: true) : line
            if let f = fence {
                if isFenceClose(bare, f) { fence = nil }
                out.append(line)
                continue
            }
            if let f = Parser.fence(bare) {
                fence = f
                out.append(line)
                continue
            }
            guard line.contains("<") else { out.append(line); continue }
            // An HTML block of hidden content starts the line.
            let start = bare.drop(while: { $0 == " " }).lowercased()
            if bare.prefix(while: { $0 == " " }).count <= 3 {
                if start.hasPrefix("<!--"), !start.dropFirst(4).contains("-->") {
                    closing = "-->"
                    out.append("")
                    continue
                }
                for tag in ["script", "style"] where isOpeningTag(Substring(start), tag) {
                    if start.range(of: "</\(tag)>") == nil {
                        closing = "</\(tag)>"
                        out.append("")
                    }
                    break
                }
                if closing != nil { continue }
            }
            out.append(stripInlineHidden(Array(line)))
        }
        return out
    }

    /// `s` starts with `<tag` followed by `>` or whitespace.
    private static func isOpeningTag(_ s: Substring, _ tag: String) -> Bool {
        guard s.hasPrefix("<\(tag)") else { return false }
        guard let after = s.dropFirst(tag.count + 1).first else { return false }
        return after == ">" || after == " " || after == "\t"
    }

    /// Positions inside code spans of `c` (backtick runs paired by length, as the tokenizer does).
    static func codeSpans(_ c: [Character]) -> [Range<Int>] {
        var starts: [(Int, Int)] = []
        var k = 0
        while k < c.count {
            if c[k] == "`" {
                var e = k
                while e < c.count, c[e] == "`" { e += 1 }
                starts.append((k, e - k))
                k = e
            } else if c[k] == "\\", k + 1 < c.count, c[k + 1] == "`" {
                k += 2
            } else {
                k += 1
            }
        }
        var spans: [Range<Int>] = []
        var nextSame: [Int: Int] = [:]
        var seen: [Int: Int] = [:]
        for (n, run) in starts.enumerated().reversed() {
            if let m = seen[run.1] { nextSame[n] = m }
            seen[run.1] = n
        }
        var n = 0
        while n < starts.count {
            if let m = nextSame[n] {
                spans.append(starts[n].0..<(starts[m].0 + starts[m].1))
                n = m + 1
            } else {
                n += 1
            }
        }
        return spans
    }

    /// A line without comments and style/script elements outside code spans.
    /// Linear: the positions of `-->`, `</script>`, `</style>` and `>` are found in
    /// one pass each and consumed in order.
    private static func stripInlineHidden(_ c: [Character]) -> String {
        let lower = c.map { Character($0.lowercased()) }
        func occurrences(_ p: String) -> [Int] {
            let a = Array(p)
            var out: [Int] = []
            guard a.count <= lower.count else { return out }
            var k = 0
            while k + a.count <= lower.count {
                if lower[k] == a[0] {
                    var n = 1
                    while n < a.count, lower[k + n] == a[n] { n += 1 }
                    if n == a.count { out.append(k) }
                }
                k += 1
            }
            return out
        }
        /// The first position in `list` at or after `k` (`cursor` only moves forward).
        func next(_ list: [Int], _ cursor: inout Int, from k: Int) -> Int? {
            while cursor < list.count, list[cursor] < k { cursor += 1 }
            return cursor < list.count ? list[cursor] : nil
        }
        let spans = codeSpans(c)
        let commentEnds = occurrences("-->"), scriptEnds = occurrences("</script>"), styleEnds = occurrences("</style>")
        let gts = occurrences(">")
        var cursors = [0, 0, 0, 0]
        var spanIndex = 0
        var out = ""
        var i = 0
        func starts(_ p: String, at k: Int) -> Bool {
            let a = Array(p)
            guard k + a.count <= lower.count else { return false }
            for n in 0..<a.count where lower[k + n] != a[n] { return false }
            return true
        }
        while i < c.count {
            while spanIndex < spans.count, spans[spanIndex].upperBound <= i { spanIndex += 1 }
            if spanIndex < spans.count, spans[spanIndex].contains(i) {
                let span = spans[spanIndex]
                out += String(c[i..<span.upperBound])
                i = span.upperBound
                continue
            }
            if c[i] == "<" {
                if starts("<!--", at: i) {
                    if let end = next(commentEnds, &cursors[0], from: i + 4) { i = end + 3 } else { i += 4 }
                    continue
                }
                let tag: (String, Int)? = starts("<script", at: i) ? ("script", 1) : starts("<style", at: i) ? ("style", 2) : nil
                if let (name, n) = tag, i + name.count + 1 < c.count,
                   [">", " ", "\t"].contains(String(lower[i + name.count + 1])) {
                    let ends = n == 1 ? scriptEnds : styleEnds
                    if let close = next(ends, &cursors[n], from: i) {
                        i = close + name.count + 3
                    } else if let gt = next(gts, &cursors[3], from: i) {
                        i = gt + 1  // only the opening tag
                    } else {
                        i += name.count + 1
                    }
                    continue
                }
            }
            out.append(c[i])
            i += 1
        }
        return out
    }

    static func isFenceClose(_ line: String, _ fence: (Character, Int)) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.count >= fence.1 && t.allSatisfy { $0 == fence.0 }
    }

    // MARK: blocks

    struct Parser {
        let lines: [String]
        let depth: Int
        var i = 0
        var blocks: [String] = []
        var footnotes: [(String, String)] = []
        var references = Set<String>()
        /// Lines of definitions (references, footnotes with their continuations): not blocks.
        var definitionLines = Set<Int>()

        init(lines: [String], references: Set<String> = [], depth: Int = 0) {
            self.lines = lines
            self.references = references
            self.depth = depth
        }

        static let footnotePattern = "^ {0,3}\\[\\^([^\\]]+)\\]:\\s*(.*)$"
        static let referencePattern = "^ {0,3}\\[([^\\]^][^\\]]{0,998})\\]:\\s*\\S"

        /// Reference definitions (dropped; their labels make `[text]` a link), also
        /// inside quotes, and footnote definitions (with their indented continuation lines).
        mutating func collectDefinitions() {
            var k = 0
            var raw: [(String, String)] = []
            var fence: (Character, Int)?
            while k < lines.count {
                let line = lines[k]
                if let f = fence {
                    if MarkdownSpeech.isFenceClose(line, f) { fence = nil }
                    k += 1; continue
                }
                guard line.contains("[") || line.contains("`") || line.contains("~") else { k += 1; continue }
                if let f = Self.fence(line) { fence = f; k += 1; continue }
                if let g = groups(line, Self.footnotePattern) {
                    var note = [g[1]]
                    definitionLines.insert(k)
                    k += 1
                    while k < lines.count, Self.indent(lines[k]) >= 2, !Self.isBlank(lines[k]) {
                        note.append(lines[k].trimmingCharacters(in: .whitespaces))
                        definitionLines.insert(k)
                        k += 1
                    }
                    raw.append((g[0], note.joined(separator: " ")))
                    continue
                }
                let bare = line.contains(">") ? stripQuote(line, all: true) : line
                if let g = groups(bare, "^ {0,3}\\[([^\\]^][^\\]]{0,998})\\]:\\s*\\S") {
                    references.insert(g[0].lowercased())
                    if bare == line { definitionLines.insert(k) }  // in a quote: the nested parser drops it
                }
                k += 1
            }
            footnotes = raw.map { ($0.0, inlineText($0.1)) }
        }

        mutating func parse() {
            var paragraph: [String] = []
            func flush() {
                if !paragraph.isEmpty {
                    blocks.append(inlineText(paragraph.joined(separator: "\n")))
                    paragraph = []
                }
            }
            while i < lines.count {
                let line = lines[i]
                let first = firstNonBlank(line)
                if first == nil || definitionLines.contains(i) {
                    flush(); i += 1; continue
                }
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                // Setext heading: a paragraph line, then === or ---.
                if !paragraph.isEmpty, first == "=" || first == "-", Self.isSetextUnderline(trimmed) {
                    let heading = inlineText(paragraph.joined(separator: "\n"))
                    paragraph = []
                    blocks.append(ensureEnd(heading))
                    i += 1; continue
                }
                if first == "`" || first == "~", let fence = Self.fence(line) {
                    flush(); skipFence(fence); blocks.append(MarkdownSpeech.codeBlockPhrase); continue
                }
                if paragraph.isEmpty, Self.indent(line) >= 4 {
                    skipIndentedCode(minimum: 4); blocks.append(MarkdownSpeech.codeBlockPhrase); continue
                }
                if first == "#", let heading = Self.atxHeading(line) {
                    flush(); blocks.append(ensureEnd(inlineText(heading))); i += 1; continue
                }
                if first == "-" || first == "*" || first == "_", Self.isThematicBreak(trimmed) {
                    flush(); i += 1; continue  // the blank lines around it are the pause
                }
                if paragraph.isEmpty, first == "[", depth > 0, matches(line, Self.referencePattern) {
                    i += 1; continue  // a definition inside a quote or an item
                }
                if line.contains("|"), isTableStart(i) {
                    flush(); blocks.append(table()); continue
                }
                if first == ">", Self.indent(line) <= 3 {
                    flush(); blocks += quote(); continue
                }
                if let f = first, f == "-" || f == "*" || f == "+" || f.isNumber, let item = Self.listItem(line),
                   paragraph.isEmpty || Self.mayInterruptParagraph(item) {
                    flush(); blocks.append(list()); continue
                }
                paragraph.append(trimmed)
                i += 1
            }
            flush()
        }

        // MARK: code

        static func fence(_ line: String) -> (Character, Int)? {
            var k = line.startIndex
            var spaces = 0
            while k < line.endIndex, line[k] == " ", spaces < 4 { spaces += 1; k = line.index(after: k) }
            guard spaces <= 3, k < line.endIndex, line[k] == "`" || line[k] == "~" else { return nil }
            let c = line[k]
            var n = 0
            var j = k
            while j < line.endIndex, line[j] == c { n += 1; j = line.index(after: j) }
            guard n >= 3 else { return nil }
            // A backtick fence's info string has no backticks.
            if c == "`", line[j...].contains("`") { return nil }
            return (c, n)
        }

        mutating func skipFence(_ fence: (Character, Int)) {
            i += 1
            while i < lines.count {
                let closes = MarkdownSpeech.isFenceClose(lines[i], fence)
                i += 1
                if closes { return }
            }
        }

        /// Lines indented by `minimum` columns or more (and blank lines between them).
        mutating func skipIndentedCode(minimum: Int) {
            while i < lines.count {
                if Self.isBlank(lines[i]) {
                    var j = i
                    while j < lines.count, Self.isBlank(lines[j]) { j += 1 }
                    if j < lines.count, Self.indent(lines[j]) >= minimum { i = j; continue }
                    return
                }
                if Self.indent(lines[i]) < minimum { return }
                i += 1
            }
        }

        // MARK: headings, breaks

        /// `# text`, `## text ##`: the text, or nil (no regex: linear on long lines).
        static func atxHeading(_ line: String) -> String? {
            var rest = Substring(line)
            var spaces = 0
            while rest.first == " ", spaces < 4 { rest = rest.dropFirst(); spaces += 1 }
            guard spaces <= 3 else { return nil }
            var hashes = 0
            while rest.first == "#" { rest = rest.dropFirst(); hashes += 1 }
            guard (1...6).contains(hashes) else { return nil }
            guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
            var text = rest.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            // A closing sequence of #s (after a space, or the whole text) is not part of it.
            if text.allSatisfy({ $0 == "#" }) { return "" }
            var end = text.endIndex
            while end > text.startIndex, text[text.index(before: end)] == "#" { end = text.index(before: end) }
            if end < text.endIndex, end > text.startIndex, " \t".contains(text[text.index(before: end)]) {
                text = String(text[..<end]).trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            }
            return text
        }

        static func isThematicBreak(_ trimmed: String) -> Bool {
            guard let c = trimmed.first, c == "-" || c == "*" || c == "_" else { return false }
            var n = 0
            for ch in trimmed {
                if ch == c { n += 1 } else if ch != " " && ch != "\t" { return false }
            }
            return n >= 3
        }

        static func isSetextUnderline(_ trimmed: String) -> Bool {
            guard let c = trimmed.first, c == "=" || c == "-" else { return false }
            return trimmed.allSatisfy { $0 == c }
        }

        // MARK: tables

        /// A header row with pipes followed by a delimiter row of the same number of
        /// cells, each `:?-+:?`.
        func isTableStart(_ k: Int) -> Bool {
            guard k + 1 < lines.count, lines[k].contains("|") else { return false }
            let delimiter = lines[k + 1].trimmingCharacters(in: .whitespaces)
            guard delimiter.contains("-"), delimiter.allSatisfy({ "|-: \t".contains($0) }) else { return false }
            let delimiterCells = Self.cells(delimiter)
            guard delimiterCells.allSatisfy({ cell in
                var t = Substring(cell)
                if t.hasPrefix(":") { t = t.dropFirst() }
                if t.hasSuffix(":") { t = t.dropLast() }
                return !t.isEmpty && t.allSatisfy { $0 == "-" }
            }) else { return false }
            let header = Self.cells(lines[k]).count
            return header == delimiterCells.count && (header > 1 || delimiter.contains("|"))
        }

        /// The cells of a row; an escaped `\|` is a pipe inside a cell (also in code).
        static func cells(_ line: String) -> [String] {
            var t = Substring(line.trimmingCharacters(in: .whitespaces))
            if t.hasPrefix("|") { t = t.dropFirst() }
            if t.hasSuffix("|"), !t.hasSuffix("\\|") { t = t.dropLast() }
            var out: [String] = []
            var cur = ""
            var escaped = false
            for c in t {
                if escaped {
                    if c != "|" { cur.append("\\") }
                    cur.append(c)
                    escaped = false
                    continue
                }
                if c == "\\" { escaped = true; continue }
                if c == "|" { out.append(cur); cur = ""; continue }
                cur.append(c)
            }
            if escaped { cur.append("\\") }
            out.append(cur)
            return out.map { $0.trimmingCharacters(in: .whitespaces) }
        }

        mutating func table() -> String {
            let header = Self.cells(lines[i]).map { inlineText($0) }
            i += 2
            var rows: [String] = []
            while i < lines.count {
                let line = lines[i]
                if Self.isBlank(line) || !line.contains("|") { break }
                let values = Self.cells(line).map { inlineText($0) }
                var pairs: [String] = []
                for (k, value) in values.enumerated() where !value.isEmpty {
                    let name = k < header.count ? header[k] : ""
                    pairs.append(name.isEmpty ? value : "\(name) — \(value)")
                }
                if !pairs.isEmpty { rows.append(ensureEnd(pairs.joined(separator: ", "))) }
                i += 1
            }
            if rows.isEmpty {
                let names = header.filter { !$0.isEmpty }.joined(separator: ", ")
                return names.isEmpty ? "Далее таблица." : "Далее таблица.\n" + ensureEnd(names)
            }
            let intro = "Далее таблица из \(rows.count) \(MarkdownSpeech.genitive(rows.count, one: "строки", other: "строк"))."
            return ([intro] + rows).joined(separator: "\n")
        }

        // MARK: quotes

        /// The quote's lines without one level of `>` (all levels past the depth
        /// limit), parsed as Markdown of its own; «Цитата: » before its first block.
        mutating func quote() -> [String] {
            let flat = depth >= MarkdownSpeech.maxBlockDepth
            var inner: [String] = []
            var lazyAllowed = false
            while i < lines.count {
                let line = lines[i]
                if firstNonBlank(line) == ">", Self.indent(line) <= 3 {
                    let content = stripQuote(line, all: flat)
                    inner.append(content)
                    lazyAllowed = !Self.isBlank(content) && Self.fence(content) == nil
                } else if lazyAllowed, !Self.isBlank(line), Self.listItem(line) == nil, Self.atxHeading(line) == nil,
                          Self.fence(line) == nil, !Self.isThematicBreak(line.trimmingCharacters(in: .whitespaces)) {
                    inner.append(line)  // a lazy continuation of the quoted paragraph
                } else {
                    break
                }
                i += 1
            }
            var nested = Parser(lines: inner, references: references, depth: depth + 1)
            nested.parse()
            var out = nested.blocks.filter { !$0.isEmpty }
            if !out.isEmpty, !out[0].hasPrefix("Цитата: ") { out[0] = "Цитата: " + out[0] }
            if out.count == 1 { out[0] = ensureEnd(out[0]) }
            return out
        }

        // MARK: lists

        struct Item {
            var ordered: Bool
            var number: Int
            /// The marker's column.
            var indent: Int
            /// The column where the item's text starts.
            var contentIndent: Int
            var text: String
            /// The item's further lines, without its indentation (Markdown of their own).
            var body: [String] = []
        }

        static func listItem(_ line: String) -> Item? {
            if let g = groups(line, "^([ \\t]*)([-*+])(?:([ \\t]+)(.*))?$") {
                let indent = columns(g[0])
                return Item(ordered: false, number: 0, indent: indent,
                            contentIndent: indent + 1 + min(max(columns(g[2], from: indent + 1), 1), 4), text: g[3])
            }
            if let g = groups(line, "^([ \\t]*)(\\d{1,9})([.)])(?:([ \\t]+)(.*))?$") {
                let indent = columns(g[0])
                let marker = g[1].count + 1
                return Item(ordered: true, number: Int(g[1]) ?? 0, indent: indent,
                            contentIndent: indent + marker + min(max(columns(g[3], from: indent + marker), 1), 4),
                            text: g[4])
            }
            return nil
        }

        /// CommonMark: a bullet item, or an ordered one starting at 1, may interrupt a
        /// paragraph (a hard-wrapped «… в\n1999. Год …» stays text); an empty item may not.
        static func mayInterruptParagraph(_ item: Item) -> Bool {
            !item.text.trimmingCharacters(in: .whitespaces).isEmpty && (!item.ordered || item.number == 1)
        }

        mutating func list() -> String {
            guard let first = Self.listItem(lines[i]) else { return "" }
            let base = first.indent
            var items: [Item] = []
            /// A blank line came before this line, inside the list.
            var afterBlank = false
            while i < lines.count {
                let line = lines[i]
                if Self.isBlank(line) {
                    var j = i
                    while j < lines.count, Self.isBlank(lines[j]) { j += 1 }
                    guard j < lines.count, !items.isEmpty else { break }
                    let next = lines[j]
                    if let item = Self.listItem(next), item.indent >= base,
                       item.indent >= base + 2 || item.ordered == first.ordered {
                        i = j; afterBlank = true; continue
                    }
                    if Self.indent(next) >= items[items.count - 1].contentIndent {
                        items[items.count - 1].body.append("")  // the item goes on, after a blank line
                        i = j; afterBlank = true; continue
                    }
                    break
                }
                let content = items.last?.contentIndent ?? first.contentIndent
                let indented = Self.indent(line) >= content
                let t = line.trimmingCharacters(in: .whitespaces)
                if !indented, Self.isThematicBreak(t) || isTableStart(i) { break }
                if let item = Self.listItem(line), !(indented && afterBlank && Self.indent(line) >= content + 4) {
                    // Another kind of list at the top level starts a list of its own.
                    if item.indent < base + 2, item.ordered != first.ordered { break }
                    if item.indent < base { break }
                    items.append(item)
                    afterBlank = false
                    i += 1
                    continue
                }
                guard !items.isEmpty else { break }
                if indented {
                    items[items.count - 1].body.append(Self.dropColumns(line, content))
                } else {
                    // Not indented: only a lazy continuation of the item's paragraph.
                    if afterBlank || Self.fence(line) != nil || Self.atxHeading(line) != nil
                        || firstNonBlank(line) == ">" { break }
                    items[items.count - 1].body.append(t)
                }
                afterBlank = false
                i += 1
            }
            let topLevel = items.filter { $0.indent < base + 2 }.count
            var out: [String] = []
            if first.ordered {
                out.append("Далее список.")
            } else {
                out.append("Далее список из \(topLevel) \(MarkdownSpeech.genitive(topLevel, one: "пункта", other: "пунктов")).")
            }
            for item in items {
                var text = item.text
                var task = ""
                if let g = groups(text, "^\\[([ xX])\\](?:[ \\t]+(.*))?$") {
                    task = g[0] == " " ? "не сделано" : "сделано"
                    text = g[1]
                }
                // The item's first paragraph is the item; the rest of its blocks follow it.
                var spokenBlocks: [String]
                if item.body.isEmpty || depth >= MarkdownSpeech.maxBlockDepth {
                    let joined = ([text] + item.body.filter { !Self.isBlank($0) }).joined(separator: "\n")
                    spokenBlocks = [inlineText(joined)]
                } else {
                    var nested = Parser(lines: [text] + item.body, references: references, depth: depth + 1)
                    nested.parse()
                    spokenBlocks = nested.blocks.filter { !$0.isEmpty }
                    if text.trimmingCharacters(in: .whitespaces).isEmpty { spokenBlocks.insert("", at: 0) }
                }
                let spoken = spokenBlocks.first ?? ""
                let body = task.isEmpty ? spoken : (spoken.isEmpty ? task : "\(task): \(spoken)")
                if !body.isEmpty {
                    let nested = item.indent >= base + 2
                    switch (item.ordered, nested) {
                    case (true, false): out.append(ensureEnd("Пункт \(item.number): \(body)"))
                    case (true, true): out.append(ensureEnd("Подпункт \(item.number): \(body)"))
                    case (false, true): out.append(ensureEnd("Подпункт: \(body)"))
                    case (false, false): out.append(ensureEnd(body))
                    }
                }
                out += spokenBlocks.dropFirst().filter { !$0.isEmpty }.map(ensureEnd)
            }
            return out.joined(separator: "\n")
        }

        // MARK: inline

        func inlineText(_ s: String) -> String {
            MarkdownSpeech.inline(s, references: references)
        }

        // MARK: helpers

        static func isBlank(_ line: String) -> Bool { line.allSatisfy { $0 == " " || $0 == "\t" } }

        /// Leading whitespace in columns (a tab to the next multiple of 4).
        static func indent(_ line: String) -> Int {
            var n = 0
            for c in line {
                if c == " " { n += 1 } else if c == "\t" { n += 4 - n % 4 } else { break }
            }
            return n
        }

        /// `line` without its first `n` columns of leading whitespace.
        static func dropColumns(_ line: String, _ n: Int) -> String {
            var col = 0
            var k = line.startIndex
            while k < line.endIndex, col < n {
                let c = line[k]
                if c == " " { col += 1 } else if c == "\t" { col += 4 - col % 4 } else { break }
                k = line.index(after: k)
            }
            return String(line[k...])
        }

        /// The columns `whitespace` takes when it starts at column `from`.
        static func columns(_ whitespace: String, from: Int = 0) -> Int {
            var n = from
            for c in whitespace { n += c == "\t" ? 4 - n % 4 : 1 }
            return n - from
        }
    }

    // MARK: words

    /// «Пункт» / «строка» after «из N»: genitive singular for 1, 21, 31…, genitive plural otherwise.
    static func genitive(_ n: Int, one: String, other: String) -> String {
        PluralForm.of(n, language: "ru") == .one ? one : other
    }

    /// Ends with an end mark: a period is added when it has none.
    static func ensureEnd(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard let last = t.last else { return t }
        return ".!?…:;".contains(last) ? t : t + "."
    }

    // MARK: inline text

    /// One unit of inline text: an opaque literal (code, escapes, entities, links
    /// turned to words, tags) or a character that may be markup.
    enum Tok: Equatable {
        case lit(String)
        case ch(Character)
    }

    private static let entities: [String: String] = [
        "nbsp": " ", "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "mdash": "—", "ndash": "–",
        "hellip": "…", "laquo": "«", "raquo": "»", "copy": "©", "reg": "®", "trade": "™", "times": "×",
        "minus": "−", "deg": "°", "euro": "€", "rarr": "→", "larr": "←", "bull": "•", "middot": "·",
        "shy": "", "thinsp": " ", "ensp": " ", "emsp": " ", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”",
    ]

    /// HTML elements whose tags are dropped (their text kept). Anything else in
    /// angle brackets (`<Enter>`, `Vec<u8>`) is text.
    static let htmlTags: Set<String> = [
        "a", "abbr", "address", "article", "aside", "b", "bdi", "bdo", "big", "blockquote", "body", "br", "caption",
        "center", "cite", "code", "col", "colgroup", "dd", "del", "details", "dfn", "div", "dl", "dt", "em",
        "figcaption", "figure", "font", "footer", "h1", "h2", "h3", "h4", "h5", "h6", "head", "header", "hr", "html",
        "i", "img", "ins", "kbd", "li", "main", "mark", "nav", "ol", "p", "picture", "pre", "q", "s", "samp",
        "section", "small", "source", "span", "strike", "strong", "sub", "summary", "sup", "table", "tbody", "td",
        "tfoot", "th", "thead", "time", "tr", "tt", "u", "ul", "var", "video", "wbr",
    ]

    /// Tags that separate words (they leave a space): blocks, cells, breaks.
    static let blockTags: Set<String> = [
        "address", "article", "aside", "blockquote", "body", "br", "caption", "center", "dd", "details", "div", "dl",
        "dt", "figcaption", "figure", "footer", "h1", "h2", "h3", "h4", "h5", "h6", "head", "header", "hr", "html", "li",
        "main", "nav", "ol", "p", "pre", "section", "summary", "table", "tbody", "td", "tfoot", "th", "thead", "tr", "ul",
    ]

    /// Inline Markdown → plain text, in two linear passes: tokens (code spans,
    /// escapes, entities, autolinks, HTML tags and bare URLs become literals),
    /// then links, images and emphasis over the tokens.
    static func inline(_ input: String, references: Set<String> = []) -> String {
        let toks = tokenize(Array(input))
        let text = Renderer(toks: toks, references: references).render()
        return text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func isPunct(_ c: Character) -> Bool {
        c.isPunctuation || c.isSymbol
    }

    // MARK: pass 1: tokens

    static func tokenize(_ c: [Character]) -> [Tok] {
        // The next backtick run of the same length, for each run (code spans, linear).
        var runLength: [Int: Int] = [:]
        var runStarts: [Int] = []
        var k = 0
        while k < c.count {
            if c[k] == "`" {
                var e = k
                while e < c.count, c[e] == "`" { e += 1 }
                runStarts.append(k)
                runLength[k] = e - k
                k = e
            } else if c[k] == "\\", k + 1 < c.count, c[k + 1] == "`" {
                k += 2  // an escaped backtick opens nothing
            } else {
                k += 1
            }
        }
        var nextSame: [Int: Int] = [:]
        var seen: [Int: Int] = [:]
        for start in runStarts.reversed() {
            let len = runLength[start]!
            if let n = seen[len] { nextSame[start] = n }
            seen[len] = start
        }

        var out: [Tok] = []
        out.reserveCapacity(c.count)
        var i = 0
        while i < c.count {
            let ch = c[i]
            if ch == "`", let len = runLength[i] {
                if let close = nextSame[i] {
                    var content = String(c[(i + len)..<close]).replacingOccurrences(of: "\n", with: " ")
                    if content.count >= 2, content.first == " ", content.last == " ", content.contains(where: { $0 != " " }) {
                        content = String(content.dropFirst().dropLast())
                    }
                    out.append(.lit(content))
                    i = close + len
                } else {
                    out.append(.lit(String(repeating: "`", count: len)))
                    i += len
                }
                continue
            }
            if ch == "\\" {
                if i + 1 < c.count, let a = c[i + 1].asciiValue,
                   (33...47).contains(a) || (58...64).contains(a) || (91...96).contains(a) || (123...126).contains(a) {
                    out.append(.lit(String(c[i + 1])))
                    i += 2
                    continue
                }
                if i + 1 >= c.count || c[i + 1] == "\n" {  // a hard line break
                    out.append(.lit(" "))
                    i += 1
                    continue
                }
            }
            if ch == "\n" {
                out.append(.ch(" "))
                i += 1
                continue
            }
            if ch == "&", let (text, end) = entity(c, i) {
                out.append(.lit(text))
                i = end
                continue
            }
            if ch == "<", let (tok, end) = angle(c, i) {
                if let tok { out.append(tok) }
                i = end
                continue
            }
            if ch == "h" || ch == "w" || ch == "f" || ch == "H" || ch == "W" || ch == "F", let end = bareURL(c, i) {
                out.append(.lit("ссылка"))
                i = end
                continue
            }
            out.append(.ch(ch))
            i += 1
        }
        return out
    }

    /// `&name;`, `&#123;`, `&#x1F;` → the text; `&#0;` and surrogates → nothing.
    static func entity(_ c: [Character], _ i: Int) -> (String, Int)? {
        var j = i + 1
        let limit = min(c.count, i + 12)
        while j < limit, c[j] != ";" { j += 1 }
        guard j < limit, c[j] == ";" else { return nil }
        let name = String(c[(i + 1)..<j])
        if name.hasPrefix("#x") || name.hasPrefix("#X") {
            guard name.count > 2, let v = UInt32(name.dropFirst(2), radix: 16) else { return nil }
            return (scalarText(v), j + 1)
        }
        if name.hasPrefix("#") {
            guard name.count > 1, let v = UInt32(name.dropFirst()) else { return nil }
            return (scalarText(v), j + 1)
        }
        guard let text = entities[name.lowercased()] else { return nil }
        return (text, j + 1)
    }

    private static func scalarText(_ v: UInt32) -> String {
        guard v != 0, let s = Unicode.Scalar(v) else { return "" }  // NUL and surrogates: nothing
        return String(Character(s))
    }

    /// At `<`: an autolink («ссылка» / «адрес почты»), a known HTML tag (dropped;
    /// a block tag a space; `<img alt>` «Рисунок: …»), or nil when it is text.
    static func angle(_ c: [Character], _ i: Int) -> (Tok?, Int)? {
        var j = i + 1
        let limit = min(c.count, i + 2_000)
        var whitespace = false
        while j < limit, c[j] != ">", c[j] != "<", c[j] != "\n" {
            if c[j].isWhitespace { whitespace = true }
            j += 1
        }
        guard j < limit, c[j] == ">" else { return nil }
        let inner = String(c[(i + 1)..<j])
        if !whitespace {  // autolinks have no whitespace
            if matches(inner, "^[A-Za-z][A-Za-z0-9+.-]{1,31}:[^\\s<>]*$") {
                return (.lit(inner.lowercased().hasPrefix("mailto:") ? "адрес почты" : "ссылка"), j + 1)
            }
            if matches(inner, "^[^\\s<>@]+@[^\\s<>@.]+(?:\\.[^\\s<>@.]+)+$") { return (.lit("адрес почты"), j + 1) }
        }
        var name = Substring(inner)
        if name.hasPrefix("/") { name = name.dropFirst() }
        name = name.prefix { $0.isLetter || $0.isNumber || $0 == "-" }
        let tag = name.lowercased()
        guard !tag.isEmpty, htmlTags.contains(tag) else { return nil }
        let rest = inner.dropFirst(inner.hasPrefix("/") ? tag.count + 1 : tag.count)
        guard rest.isEmpty || rest.first!.isWhitespace || rest == "/" else { return nil }
        if tag == "img", !inner.hasPrefix("/") {
            let alt = groups(inner, "\\balt\\s*=\\s*\"([^\"]*)\"")?[0] ?? groups(inner, "\\balt\\s*=\\s*'([^']*)'")?[0] ?? ""
            let words = alt.trimmingCharacters(in: .whitespaces)
            return (.lit(words.isEmpty ? " Рисунок. " : " Рисунок: \(ensureEnd(words)) "), j + 1)
        }
        return (blockTags.contains(tag) ? .lit(" ") : nil, j + 1)
    }

    /// A URL starting at `i` (`http://`, `https://`, `ftp://`, `www.`), not inside a
    /// word: its end. Balanced parentheses belong to it; end punctuation does not.
    static func bareURL(_ c: [Character], _ i: Int) -> Int? {
        if i > 0, c[i - 1].isLetter || c[i - 1].isNumber || c[i - 1] == "/" || c[i - 1] == "_" { return nil }
        func has(_ p: String) -> Bool {
            var k = i
            for ch in p {
                guard k < c.count, Character(c[k].lowercased()) == ch else { return false }
                k += 1
            }
            return true
        }
        guard has("http://") || has("https://") || has("ftp://") || has("www.") else { return nil }
        var j = i
        var depth = 0
        while j < c.count {
            let ch = c[j]
            if ch.isWhitespace || ch == "<" || ch == ">" || ch == "\"" || ch == "`" { break }
            if ch == "(" { depth += 1 } else if ch == ")" {
                if depth == 0 { break }
                depth -= 1
            }
            j += 1
        }
        while j > i, ".,;:!?»'*_".contains(c[j - 1]) { j -= 1 }
        return j > i + 4 ? j : nil
    }

    // MARK: pass 2: links, images, emphasis

    struct Renderer {
        let toks: [Tok]
        let references: Set<String>
        /// `[` → its `]`, `(` → its `)` (stack pairing, linear).
        var bracket: [Int: Int] = [:]
        var paren: [Int: Int] = [:]
        /// How many `[` and `]` come before each position: whether a range holds any.
        var bracketsBefore: [Int] = []

        init(toks: [Tok], references: Set<String>) {
            self.toks = toks
            self.references = references
            var brackets: [Int] = []
            var parens: [Int] = []
            bracketsBefore.reserveCapacity(toks.count + 1)
            var count = 0
            for (k, t) in toks.enumerated() {
                bracketsBefore.append(count)
                switch t {
                case .ch("["): brackets.append(k); count += 1
                case .ch("]"): if let o = brackets.popLast() { bracket[o] = k }; count += 1
                case .ch("("): parens.append(k)
                case .ch(")"): if let o = parens.popLast() { paren[o] = k }
                default: break
                }
            }
            bracketsBefore.append(count)
        }

        func render() -> String { render(0..<toks.count, depth: 0) }

        enum Element {
            case tok(Tok)
            case text(String)
        }

        /// A reference label: the text of a range without brackets, at most 999
        /// characters (CommonMark), lowercased; nil when it cannot be one.
        func label(_ range: Range<Int>) -> String? {
            guard !range.isEmpty, range.count <= 999,
                  bracketsBefore[range.upperBound] == bracketsBefore[range.lowerBound] else { return nil }
            return plain(range).lowercased()
        }

        /// Links and images in `range` become text (their inner text rendered in
        /// turn), then emphasis delimiters that pair are dropped. Past
        /// `maxInlineDepth` nested links the range is read as it is.
        func render(_ range: Range<Int>, depth: Int) -> String {
            if depth > MarkdownSpeech.maxInlineDepth { return plain(range) }
            var elements: [Element] = []
            var k = range.lowerBound
            while k < range.upperBound {
                let isImage = toks[k] == .ch("!") && k + 1 < range.upperBound && toks[k + 1] == .ch("[")
                let open = isImage ? k + 1 : k
                guard toks[open] == .ch("["), let close = bracket[open], close < range.upperBound else {
                    elements.append(.tok(toks[k]))
                    k += 1
                    continue
                }
                let inner = (open + 1)..<close
                // [^note]: a footnote reference.
                if !isImage, toks[inner.lowerBound...].first == .ch("^") {
                    k = close + 1
                    continue
                }
                var end: Int?
                let next = close + 1
                if next < range.upperBound, toks[next] == .ch("("), let p = paren[next], p < range.upperBound {
                    end = p  // [text](destination)
                } else if next < range.upperBound, toks[next] == .ch("["), let b = bracket[next], b < range.upperBound {
                    // [text][label] / [text][]: only a defined label makes it a link.
                    let name = b == next + 1 ? label(inner) : label((next + 1)..<b)
                    if let name, references.contains(name) { end = b }
                } else if let name = label(inner), references.contains(name) {
                    end = close  // [label]
                }
                guard let e = end else {
                    elements.append(.tok(toks[k]))
                    k += 1
                    continue
                }
                let text = render(inner, depth: depth + 1).trimmingCharacters(in: .whitespaces)
                if isImage {
                    elements.append(.text(text.isEmpty ? "Рисунок." : "Рисунок: \(MarkdownSpeech.ensureEnd(text))"))
                } else {
                    elements.append(.text(text))
                }
                k = e + 1
            }
            let dropped = emphasisDelimiters(elements)
            var out = ""
            for (n, el) in elements.enumerated() where !dropped.contains(n) {
                switch el {
                case .text(let s): out += s
                case .tok(.lit(let s)): out += s
                case .tok(.ch(let c)): out.append(c)
                }
            }
            return out
        }

        /// The raw characters of a range.
        func plain(_ range: Range<Int>) -> String {
            var s = ""
            for t in toks[range] {
                switch t {
                case .lit(let l): s += l
                case .ch(let c): s.append(c)
                }
            }
            return s
        }

        /// Indices of `*`, `_` and `~` characters that form emphasis and are dropped.
        /// CommonMark's delimiter runs: an opener is left-flanking, a closer
        /// right-flanking; `_` never inside a word; `~` only as `~~`; a closer takes
        /// openers until it is used up ("process emphasis"), with the rule of three.
        /// For speech, `*` between digits and `_` touching `.`+letter outside stay
        /// as they are. One stack per character, so it is linear.
        func emphasisDelimiters(_ elements: [Element]) -> Set<Int> {
            /// The character next to a run: the last one of the element before, the first of the one after.
            func char(_ n: Int, last: Bool) -> Character? {
                guard n >= 0, n < elements.count else { return nil }
                switch elements[n] {
                case .tok(.ch(let c)): return c
                case .tok(.lit(let s)), .text(let s): return (last ? s.last : s.first) ?? "a"
                }
            }
            struct Run { var start: Int; var length: Int; var char: Character; var bothWays: Bool; var original: Int }
            var dropped = Set<Int>()
            var stacks: [Character: [Run]] = [:]
            var n = 0
            while n < elements.count {
                guard case .tok(.ch(let c)) = elements[n], c == "*" || c == "_" || c == "~" else { n += 1; continue }
                var e = n
                while e < elements.count, case .tok(.ch(c)) = elements[e] { e += 1 }
                let length = e - n
                defer { n = e }
                if c == "~", length != 2 { continue }
                let before = char(n - 1, last: true), after = char(e, last: false)
                let beforeSpace = before.map { $0.isWhitespace } ?? true
                let afterSpace = after.map { $0.isWhitespace } ?? true
                let beforePunct = before.map(MarkdownSpeech.isPunct) ?? false
                let afterPunct = after.map(MarkdownSpeech.isPunct) ?? false
                let left = !afterSpace && (!afterPunct || beforeSpace || beforePunct)
                let right = !beforeSpace && (!beforePunct || afterSpace || afterPunct)
                var canOpen = left, canClose = right
                if c == "_" {
                    canOpen = left && (!right || beforePunct)
                    canClose = right && (!left || afterPunct)
                    // `__init__.py`: a run followed by `.`+letter is no closer (for speech).
                    if after == ".", let next = char(e + 1, last: false), next.isLetter { canClose = false }
                }
                if c == "*", before?.isNumber == true, after?.isNumber == true { canOpen = false; canClose = false }
                var run = Run(start: n, length: length, char: c, bothWays: canOpen && canClose, original: length)
                while canClose, run.length > 0, var openers = stacks[c], var opener = openers.last {
                    // The rule of three: a delimiter that can both open and close does not
                    // pair when the lengths add up to a multiple of 3 (unless both are).
                    if (opener.bothWays || run.bothWays), (opener.original + run.original) % 3 == 0,
                       !(opener.original % 3 == 0 && run.original % 3 == 0) { break }
                    openers.removeLast()
                    let used = min(opener.length, run.length) >= 2 ? 2 : 1
                    for k in 0..<used {
                        dropped.insert(opener.start + opener.length - 1 - k)
                        dropped.insert(run.start + k)
                    }
                    opener.length -= used
                    run.start += used
                    run.length -= used
                    if opener.length > 0 { openers.append(opener) }
                    stacks[c] = openers
                    // Openers of other characters inside the pair can no longer be closed
                    // (popped from the top: each run is pushed and popped once, linear).
                    for other in Array(stacks.keys) where other != c {
                        while let top = stacks[other]?.last, top.start > opener.start { stacks[other]!.removeLast() }
                    }
                }
                if canOpen, run.length > 0 { stacks[c, default: []].append(run) }
            }
            return dropped
        }
    }
}
