import Foundation

/// Grammar review by the assistant (Gemma 4 E2B, on the device), ported from Got It! for Windows.
///
/// The text goes in parts of about 1 200 characters, whole sentences, numbered. The model answers
/// only with the sentences that had a mistake, already corrected; the app compares word by word to
/// point out what changed (the passage, the correction and a short label). Large rewrites are
/// dropped. Writing the corrected sentence (instead of a JSON list with explanations) was measured
/// several times faster with the same findings (Windows, 26/11/2026: 248 s → 38 s on a text of
/// 3 543 characters, no false alarms). Nothing is changed without the person asking.
public enum Proofreading {
    public static let system = "Você é um revisor de textos em português do Brasil."
    /// Characters per request (whole sentences).
    public static let chunkSize = 1_200

    /// Abbreviations that do not end a sentence (Dr. Fulano, art. 186, p. 12, fls. 3…).
    static let abbreviations: Set<String> = [
        "dr", "dra", "drs", "dras", "sr", "sra", "srs", "sras", "srta", "prof", "profa", "exmo", "exma", "ilmo", "ilma",
        "art", "arts", "inc", "incs", "par", "p", "pp", "fl", "fls", "n", "nº", "no", "nos", "v", "vs", "obs", "ex",
        "min", "des", "rel", "proc", "ed", "vol", "cap", "cf", "etc", "ltda", "cia", "av", "r", "tel", "jan", "fev",
        "mar", "abr", "mai", "jun", "jul", "ago", "set", "out", "nov", "dez", "s.a", "dt", "sec", "séc", "pág", "págs",
    ]

    /// One correction found: `range` (UTF-16, in the reviewed text) holds `passage`, to become `correction`.
    public struct Finding: Equatable, Sendable, Identifiable {
        public var range: NSRange
        public var passage: String
        public var correction: String
        public var label: String
        public var id: String { "\(range.location):\(range.length):\(correction)" }
        public init(range: NSRange, passage: String, correction: String, label: String) {
            self.range = range; self.passage = passage; self.correction = correction; self.label = label
        }
    }

    /// A sentence to review: its text and where it starts in the whole text (UTF-16).
    public struct Sentence: Equatable, Sendable {
        public var text: String
        public var location: Int
        public init(text: String, location: Int) { self.text = text; self.location = location }
    }

    public static func prompt(_ sentences: [String]) -> String {
        "Abaixo há frases numeradas. Corrija os erros de ortografia, acentuação, concordância, regência, crase "
            + "e pontuação. Responda só com as frases que tinham erro, com o mesmo número, já corrigidas, sem mudar "
            + "mais nada (nem estilo, nem palavras certas). Se nenhuma frase tiver erro, escreva só: nenhum\n\n"
            + numbered(sentences)
    }

    public static func numbered(_ sentences: [String]) -> String {
        sentences.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
    }

    /// Output tokens for a part: the corrected sentences cannot be much longer than the part.
    public static func maxTokens(for sentences: [String]) -> Int {
        min(1_400, Int(Double(sentences.reduce(0) { $0 + $1.count }) / 2.2) + 120)
    }

    private static func isWord(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }

    /// Sentences of a paragraph as UTF-16 ranges, not cut at "Dr.", "art. 186" or "R$ 1.800,00".
    public static func sentences(in text: String) -> [NSRange] {
        let chars = Array(text)
        var offsets: [Int] = [], running = 0
        for c in chars { offsets.append(running); running += c.utf16.count }
        offsets.append(running)
        func blank(_ a: Int, _ b: Int) -> Bool { a >= b || chars[a..<b].allSatisfy { $0.isWhitespace } }
        var out: [NSRange] = []
        var start = 0, i = 0
        let n = chars.count
        while i < n {
            let ch = chars[i]
            if ".!?…".contains(ch) {
                var j = i + 1
                while j < n, ".!?…\"'”’)»".contains(chars[j]) { j += 1 }
                if j < n, chars[j] == " " {
                    var k = j
                    while k < n, chars[k] == " " { k += 1 }
                    var w = i
                    while w > start, isWord(chars[w - 1]) || chars[w - 1] == "." { w -= 1 }
                    var previous = String(chars[w..<i]).lowercased()
                    while previous.hasSuffix(".") { previous.removeLast() }
                    let next: Character? = k < n ? chars[k] : nil
                    let opens = next.map { $0.isUppercase || $0.isNumber || "\"“«(—–-".contains($0) } ?? false
                    let initial = previous.count == 1 && previous.first!.isLetter
                    if opens, !abbreviations.contains(previous), !initial {
                        if !blank(start, j) { out.append(NSRange(location: offsets[start], length: offsets[j] - offsets[start])) }
                        start = k; i = k
                        continue
                    }
                }
                i = j
                continue
            }
            i += 1
        }
        if !blank(start, n) {
            var end = n
            while end > start, chars[end - 1].isWhitespace { end -= 1 }
            out.append(NSRange(location: offsets[start], length: offsets[end] - offsets[start]))
        }
        return out
    }

    /// The text's sentences, paragraph by paragraph, in parts of at most `chunkSize` characters.
    public static func parts(of text: String, size: Int = chunkSize) -> [[Sentence]] {
        let ns = text as NSString
        var parts: [[Sentence]] = [], current: [Sentence] = [], used = 0
        var location = 0
        while location < ns.length {
            let paragraph = ns.paragraphRange(for: NSRange(location: location, length: 0))
            var content = paragraph
            while content.length > 0, let scalar = UnicodeScalar(ns.character(at: NSMaxRange(content) - 1)),
                  CharacterSet.newlines.contains(scalar) { content.length -= 1 }
            let body = ns.substring(with: content)
            if !body.trimmingCharacters(in: .whitespaces).isEmpty {
                for range in sentences(in: body) {
                    let sentence = (body as NSString).substring(with: range)
                    if !current.isEmpty, used + sentence.count > size { parts.append(current); current = []; used = 0 }
                    current.append(Sentence(text: sentence, location: content.location + range.location))
                    used += sentence.count
                }
            }
            location = max(NSMaxRange(paragraph), location + 1)
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    /// "N. corrected sentence" lines of an answer (only numbers of sentences that exist), keyed
    /// by the sentence's index (0-based).
    public static func parseLines(_ answer: String, count: Int) -> [Int: String] {
        var out: [Int: String] = [:]
        for raw in answer.components(separatedBy: "\n") {
            var line = raw.trimmingCharacters(in: .whitespaces)
            while line.hasPrefix("*") { line.removeFirst() }
            line = line.trimmingCharacters(in: .whitespaces)
            let digits = line.prefix { $0.isASCII && $0.isNumber }
            guard (1...3).contains(digits.count), let number = Int(digits), (1...count).contains(number) else { continue }
            var rest = line.dropFirst(digits.count).drop { $0 == " " }
            guard let mark = rest.first, ".)-:".contains(mark) else { continue }
            rest = rest.dropFirst()
            var text = String(rest).trimmingCharacters(in: .whitespaces)
            while text.hasPrefix("*") { text.removeFirst() }
            while text.hasSuffix("*") { text.removeLast() }
            text = text.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            out[number - 1] = text
        }
        return out
    }

    // MARK: Comparing

    /// Lower case without accents.
    public static func fold(_ text: String) -> String {
        String(String.UnicodeScalarView(text.lowercased().decomposedStringWithCanonicalMapping.unicodeScalars.filter {
            $0.properties.generalCategory != .nonspacingMark
        }))
    }

    private static let quotes: [Character: Character] = ["“": "\"", "”": "\"", "‘": "'", "’": "'", "«": "\"", "»": "\""]
    private static func straightQuotes(_ text: String) -> String { String(text.map { quotes[$0] ?? $0 }) }

    private struct Token { var text: String; var location: Int; var length: Int }

    /// Words, runs of spaces and single other characters, with their UTF-16 places.
    private static func tokens(_ text: String) -> [Token] {
        var out: [Token] = [], location = 0
        var current = "", kind = -1, start = 0
        func flush() { if !current.isEmpty { out.append(Token(text: current, location: start, length: current.utf16.count)) }; current = "" }
        for c in text {
            let k = isWord(c) ? 0 : (c.isWhitespace ? 1 : 2)
            if k == 2 || k != kind { flush(); start = location; kind = k }
            current.append(c)
            location += c.utf16.count
            if k == 2 { flush(); kind = -1 }
        }
        flush()
        return out
    }

    /// A short label for the kind of mistake, from the difference between the passages.
    public static func label(wrong: String, right: String) -> String {
        if right.lowercased().contains("à") && !wrong.lowercased().contains("à") { return "Crase" }
        if fold(wrong) == fold(right) { return wrong.lowercased() != right.lowercased() ? "Acentuação" : "Maiúscula/minúscula" }
        let marks: (String) -> String = { String($0.filter { !isWord($0) && !$0.isWhitespace }) }
        let letters: (String) -> String = { String($0.filter { isWord($0) }) }
        if marks(wrong) != marks(right), letters(wrong) == letters(right) { return "Pontuação" }
        let ww = wrong.split(whereSeparator: { $0.isWhitespace }), rw = right.split(whereSeparator: { $0.isWhitespace })
        if ww.count == 1, rw.count == 1 {
            let a = Array(fold(String(ww[0]))), b = Array(fold(String(rw[0])))
            var common = 0
            while common < min(a.count, b.count), a[common] == b[common] { common += 1 }
            // Only the end of the word changed (plural, person of the verb): agreement.
            if common >= 3, common >= min(a.count, b.count) - 3, abs(a.count - b.count) <= 3, a != b, max(a.count, b.count) - common <= 3 {
                return "Concordância"
            }
            return "Ortografia"
        }
        return "Concordância ou regência"
    }

    /// What changed between a sentence and its corrected version, in small passages (word by
    /// word). Ranges are UTF-16 offsets in `original`. A rewrite (the model changed the sentence
    /// instead of correcting it) gives nothing.
    public static func differences(_ original: String, _ corrected: String) -> [Finding] {
        let fixed = corrected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SequenceMatcher.ratio(Array(fold(original)), Array(fold(fixed))) >= 0.72 else { return [] }
        let a = tokens(original), b = tokens(fixed)
        let ta = a.map { $0.text.first!.isWhitespace ? " " : straightQuotes($0.text) }
        let tb = b.map { $0.text.first!.isWhitespace ? " " : straightQuotes($0.text) }
        let ops = SequenceMatcher.opcodes(ta, tb).filter { $0.tag != .equal }
        func words(_ i1: Int, _ i2: Int) -> Int { ta[i1..<i2].filter { $0.first.map(isWord) ?? false }.count }
        // Neighbouring changes (only a space between them) become one passage of up to 3 words:
        // "Os cliente chegou" → "Os clientes chegaram" is one correction.
        var merged: [SequenceMatcher.Opcode] = []
        for op in ops {
            if let previous = merged.last, op.i1 - previous.i2 <= 1,
               ta[previous.i2..<op.i1].allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                let pure = previous.tag != .replace || op.tag != .replace
                if pure || words(previous.i1, op.i2) <= 3 {
                    merged[merged.count - 1] = .init(tag: .replace, i1: previous.i1, i2: op.i2, j1: previous.j1, j2: op.j2)
                    continue
                }
            }
            merged.append(op)
        }
        var out: [Finding] = []
        for var op in merged {
            // Whole words; a pure insertion takes the word before it (or after) as its anchor.
            if op.i1 == op.i2 {
                if op.i1 > 0 {
                    op.i1 -= 1; op.j1 -= 1
                    while op.i1 > 0, ta[op.i1].trimmingCharacters(in: .whitespaces).isEmpty { op.i1 -= 1; op.j1 -= 1 }
                } else if op.i2 < ta.count {
                    op.i2 += 1; op.j2 += 1
                }
            }
            op.j1 = max(0, op.j1)
            guard op.i1 < a.count, op.i2 > op.i1 else { continue }
            let start = a[op.i1].location, end = a[op.i2 - 1].location + a[op.i2 - 1].length
            let wrong = (original as NSString).substring(with: NSRange(location: start, length: end - start))
            let right = op.j2 > op.j1 ? b[op.j1..<min(op.j2, b.count)].map(\.text).joined() : ""
            let wrongTrimmed = wrong.trimmingCharacters(in: .whitespaces), rightTrimmed = right.trimmingCharacters(in: .whitespaces)
            // A final full stop the model left out, different spaces or quotes: not a mistake.
            if (wrongTrimmed == "." || wrongTrimmed.isEmpty), op.i2 >= ta.count - 1, rightTrimmed.isEmpty { continue }
            if straightQuotes(wrong).trimmingCharacters(in: .whitespaces) == straightQuotes(right).trimmingCharacters(in: .whitespaces) { continue }
            // A full stop added at the end (titles and list items have none): not a mistake.
            if op.i2 >= ta.count - 1, trimmingDots(right) == trimmingDots(wrong) { continue }
            let nw = wordCount(wrong), nr = wordCount(right)
            if nw > 4 || nr > 5 || wrong.count > 48 { continue }
            out.append(Finding(range: NSRange(location: start, length: end - start), passage: wrong, correction: right,
                               label: label(wrong: wrong, right: right)))
        }
        return out
    }

    private static func trimmingDots(_ text: String) -> String {
        var t = text
        while t.hasSuffix(".") { t.removeLast() }
        return t
    }
    private static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { !isWord($0) }).count
    }

    /// Findings of one answer for a part, in whole-text coordinates; passages that overlap a
    /// finding already in `taken` are left out.
    public static func findings(answer: String, part: [Sentence], final: Bool, taken: [Finding] = [], skip: Set<Int> = []) -> (findings: [Finding], read: Set<Int>) {
        let lines = answer.components(separatedBy: "\n")
        let ready = (final ? lines : Array(lines.dropLast())).joined(separator: "\n")
        var found: [Finding] = [], read: Set<Int> = []
        var all = taken
        for (index, fixed) in parseLines(ready, count: part.count).sorted(by: { $0.key < $1.key }) where !skip.contains(index) {
            read.insert(index)
            let sentence = part[index]
            for var finding in differences(sentence.text, fixed) {
                finding.range.location += sentence.location
                if all.contains(where: { NSIntersectionRange($0.range, finding.range).length > 0 }) { continue }
                all.append(finding); found.append(finding)
            }
        }
        return (found, read)
    }

    /// `text` with the findings applied (from the last to the first, so the places stay right);
    /// a finding whose passage is no longer there is skipped.
    public static func applying(_ findings: [Finding], to text: String) -> String {
        let result = NSMutableString(string: text)
        for finding in findings.sorted(by: { $0.range.location > $1.range.location }) {
            guard NSMaxRange(finding.range) <= result.length, result.substring(with: finding.range) == finding.passage else { continue }
            result.replaceCharacters(in: finding.range, with: finding.correction)
        }
        return result as String
    }
}

/// Python's difflib.SequenceMatcher without the junk heuristics (autojunk off), enough for
/// comparing a sentence with its corrected version: the longest matching blocks, recursively.
public enum SequenceMatcher {
    public enum Tag: Equatable, Sendable { case equal, replace, delete, insert }
    public struct Opcode: Equatable, Sendable {
        public var tag: Tag; public var i1: Int; public var i2: Int; public var j1: Int; public var j2: Int
        public init(tag: Tag, i1: Int, i2: Int, j1: Int, j2: Int) { self.tag = tag; self.i1 = i1; self.i2 = i2; self.j1 = j1; self.j2 = j2 }
    }

    /// The longest common run of `a[alo..<ahi]` and `b[blo..<bhi]`: the earliest in `a`, then in `b`.
    static func longestMatch<T: Equatable>(_ a: [T], _ b: [T], _ alo: Int, _ ahi: Int, _ blo: Int, _ bhi: Int) -> (Int, Int, Int) {
        var best = (alo, blo, 0)
        guard alo < ahi, blo < bhi else { return best }
        var previous = [Int](repeating: 0, count: bhi - blo + 1)
        for i in alo..<ahi {
            var current = [Int](repeating: 0, count: bhi - blo + 1)
            for j in blo..<bhi where a[i] == b[j] {
                let k = previous[j - blo] + 1
                current[j - blo + 1] = k
                if k > best.2 { best = (i - k + 1, j - k + 1, k) }
            }
            previous = current
        }
        return best
    }

    public static func matchingBlocks<T: Equatable>(_ a: [T], _ b: [T]) -> [(Int, Int, Int)] {
        var queue = [(0, a.count, 0, b.count)], blocks: [(Int, Int, Int)] = []
        while let (alo, ahi, blo, bhi) = queue.popLast() {
            let (i, j, k) = longestMatch(a, b, alo, ahi, blo, bhi)
            guard k > 0 else { continue }
            blocks.append((i, j, k))
            if alo < i && blo < j { queue.append((alo, i, blo, j)) }
            if i + k < ahi && j + k < bhi { queue.append((i + k, ahi, j + k, bhi)) }
        }
        blocks.sort { ($0.0, $0.1) < ($1.0, $1.1) }
        // Adjacent blocks joined, as difflib does.
        var joined: [(Int, Int, Int)] = []
        for block in blocks {
            if let last = joined.last, last.0 + last.2 == block.0, last.1 + last.2 == block.1 {
                joined[joined.count - 1].2 += block.2
            } else { joined.append(block) }
        }
        joined.append((a.count, b.count, 0))
        return joined
    }

    public static func opcodes<T: Equatable>(_ a: [T], _ b: [T]) -> [Opcode] {
        var i = 0, j = 0, out: [Opcode] = []
        for (ai, bj, size) in matchingBlocks(a, b) {
            let tag: Tag? = i < ai && j < bj ? .replace : (i < ai ? .delete : (j < bj ? .insert : nil))
            if let tag { out.append(.init(tag: tag, i1: i, i2: ai, j1: j, j2: bj)) }
            i = ai + size; j = bj + size
            if size > 0 { out.append(.init(tag: .equal, i1: ai, i2: i, j1: bj, j2: j)) }
        }
        return out
    }

    public static func ratio<T: Equatable>(_ a: [T], _ b: [T]) -> Double {
        let matches = matchingBlocks(a, b).reduce(0) { $0 + $1.2 }
        let total = a.count + b.count
        return total == 0 ? 1 : 2.0 * Double(matches) / Double(total)
    }
}
