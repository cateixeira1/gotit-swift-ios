import Foundation
import GotItDomain

/// Rich text as Got It! for Windows keeps it: the HTML that Qt writes (`QTextDocument.toHtml`) and
/// reads back (`setHtml`), after the Windows app's cleaning (`safehtml.clean`: only pictures of the
/// library, `gotit-asset:<sha256>`, and only http, https, mailto and gotit://nota links).
///
/// Reading turns it into the note's runs (`RichText`), one "\n" at the end of each paragraph, plus
/// the pictures and tables that sit in the text; writing does the opposite. Sizes are points on
/// both sides (Windows lays its pages out in points, so Qt's "px" are points there too).
public enum QtHTML {
    /// What the HTML holds.
    public struct Content: Equatable, Sendable {
        /// The text's own font (the `<body>` style); runs without a font or size use it.
        public var base: BlockStyle
        public var runs: [TextRun]
        /// Pictures and tables in the text, each at the start of the paragraph after it (UTF-16 offset).
        public var objects: [Object]
        public init(base: BlockStyle = .init(), runs: [TextRun] = [], objects: [Object] = []) {
            self.base = base; self.runs = runs; self.objects = objects
        }
        public var plainText: String { runs.map(\.text).joined() }
    }

    public struct Object: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            /// A picture of the library, with the size it has in the text (points), when given.
            case image(hash: String, width: Double?, height: Double?)
            case table(Table)
        }
        public var kind: Kind
        public var offset: Int
        public var alignment: TextAlignment
        public init(kind: Kind, offset: Int, alignment: TextAlignment = .leading) {
            self.kind = kind; self.offset = offset; self.alignment = alignment
        }
    }

    public struct Table: Equatable, Sendable {
        /// Row-major cells; every row has as many cells as the widest one.
        public var cells: [[TableCell]]
        /// Column widths as fractions of the table (sum ≈ 1); nil when the HTML does not say.
        public var columnFractions: [Double]?
        public var borderColor: String
        public var borderWidth: Double
        public init(cells: [[TableCell]], columnFractions: [Double]? = nil, borderColor: String = "#94A3B8", borderWidth: Double = 1) {
            self.cells = cells; self.columnFractions = columnFractions; self.borderColor = borderColor; self.borderWidth = borderWidth
        }
    }

    /// Qt's default indent step (`QTextDocument.indentWidth`), for `-qt-block-indent` and list levels.
    static let indentStep = 40.0
    /// The background Windows gives the header row of a new table.
    public static let headerBackground = "#EEF2F6"

    // MARK: - Reading

    public static func read(_ html: String) -> Content {
        var reader = Reader()
        reader.run(Tokenizer(html).tokens())
        return reader.finish()
    }

    /// Plain text (a note saved before it had formatting): one paragraph per line.
    public static func plain(_ text: String) -> Content {
        guard !text.isEmpty else { return Content() }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        return Content(runs: lines.map { TextRun(String($0) + "\n") })
    }

    // MARK: - Writing

    /// HTML that Qt reads into the same text (and that `safehtml.clean` leaves as it is).
    /// `images` gives each inline picture's place: pictures go in their own paragraph at that offset.
    public static func write(_ content: Content) -> String {
        Writer(content: content).html()
    }

    /// The body of a table cell or text box: paragraphs only (no `<html>` wrapper).
    static func paragraphs(_ runs: [TextRun], base: BlockStyle) -> String {
        var writer = Writer(content: Content(base: base, runs: runs))
        return writer.body()
    }
}

// MARK: - Tokens

struct HTMLToken: Equatable {
    enum Kind: Equatable { case text(String), start(String, [String: String], selfClosing: Bool), end(String) }
    var kind: Kind
}

/// A small, forgiving tokenizer for the HTML Qt writes: tags, attributes, text and entities.
/// Comments, `<!DOCTYPE>`, `<head>` content and `<style>` bodies produce nothing.
struct Tokenizer {
    let scalars: [Character]
    init(_ html: String) { scalars = Array(html) }

    func tokens() -> [HTMLToken] {
        var out: [HTMLToken] = []
        var i = 0
        var text = ""
        var skipUntil: String?          // inside <style>, <script>, <title>: skip to the closing tag
        func flush() { if !text.isEmpty { out.append(.init(kind: .text(Entities.decode(text)))); text = "" } }
        while i < scalars.count {
            let c = scalars[i]
            if c == "<" {
                if let skip = skipUntil {
                    if let end = closing(at: i), end.name == skip { skipUntil = nil; i = end.next; continue }
                    i += 1; continue
                }
                if starts("<!--", at: i) {
                    flush()
                    i = find("-->", from: i + 4).map { $0 + 3 } ?? scalars.count
                    continue
                }
                if starts("<!", at: i) || starts("<?", at: i) {
                    flush()
                    i = find(">", from: i).map { $0 + 1 } ?? scalars.count
                    continue
                }
                if let end = closing(at: i) {
                    flush(); out.append(.init(kind: .end(end.name))); i = end.next; continue
                }
                if let tag = opening(at: i) {
                    flush()
                    out.append(.init(kind: .start(tag.name, tag.attributes, selfClosing: tag.selfClosing)))
                    if ["style", "script", "title"].contains(tag.name), !tag.selfClosing { skipUntil = tag.name }
                    i = tag.next
                    continue
                }
                if skipUntil == nil { text.append(c) }
                i += 1
            } else {
                if skipUntil == nil { text.append(c) }
                i += 1
            }
        }
        flush()
        return out
    }

    private func starts(_ s: String, at i: Int) -> Bool {
        let chars = Array(s)
        guard i + chars.count <= scalars.count else { return false }
        for (k, ch) in chars.enumerated() where scalars[i + k] != ch { return false }
        return true
    }

    private func find(_ s: String, from i: Int) -> Int? {
        var j = i
        while j < scalars.count { if starts(s, at: j) { return j }; j += 1 }
        return nil
    }

    private func closing(at i: Int) -> (name: String, next: Int)? {
        guard starts("</", at: i) else { return nil }
        var j = i + 2, name = ""
        while j < scalars.count, scalars[j].isLetter || scalars[j].isNumber { name.append(scalars[j]); j += 1 }
        guard !name.isEmpty, let close = find(">", from: j) else { return nil }
        return (name.lowercased(), close + 1)
    }

    private func opening(at i: Int) -> (name: String, attributes: [String: String], selfClosing: Bool, next: Int)? {
        var j = i + 1, name = ""
        while j < scalars.count, scalars[j].isLetter || scalars[j].isNumber { name.append(scalars[j]); j += 1 }
        guard !name.isEmpty, name.first!.isLetter else { return nil }
        var attributes: [String: String] = [:]
        var selfClosing = false
        while j < scalars.count {
            let c = scalars[j]
            if c == ">" { return (name.lowercased(), attributes, selfClosing, j + 1) }
            if c == "/" { selfClosing = true; j += 1; continue }
            if c.isWhitespace { j += 1; continue }
            var key = ""
            while j < scalars.count, !scalars[j].isWhitespace, !"=>/".contains(scalars[j]) { key.append(scalars[j]); j += 1 }
            while j < scalars.count, scalars[j].isWhitespace { j += 1 }
            var value = ""
            if j < scalars.count, scalars[j] == "=" {
                j += 1
                while j < scalars.count, scalars[j].isWhitespace { j += 1 }
                if j < scalars.count, scalars[j] == "\"" || scalars[j] == "'" {
                    let quote = scalars[j]; j += 1
                    while j < scalars.count, scalars[j] != quote { value.append(scalars[j]); j += 1 }
                    j += 1
                } else {
                    while j < scalars.count, !scalars[j].isWhitespace, scalars[j] != ">" { value.append(scalars[j]); j += 1 }
                }
            }
            if !key.isEmpty { attributes[key.lowercased()] = Entities.decode(value); selfClosing = false }
        }
        return nil
    }
}

enum Entities {
    static let named: [String: String] = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}"]

    static func decode(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "&", let semi = s[i...].prefix(12).firstIndex(of: ";") {
                let body = String(s[s.index(after: i)..<semi])
                var decoded: String?
                if body.hasPrefix("#x") || body.hasPrefix("#X") {
                    decoded = UInt32(body.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
                } else if body.hasPrefix("#") {
                    decoded = UInt32(body.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
                } else {
                    decoded = named[body.lowercased()]
                }
                if let decoded { out += decoded; i = s.index(after: semi); continue }
            }
            out.append(s[i]); i = s.index(after: i)
        }
        return out
    }

    static func encode(_ s: String, quotes: Bool = false) -> String {
        var out = ""
        for c in s {
            switch c {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"" where quotes: out += "&quot;"
            default: out.append(c)
            }
        }
        return out
    }
}

// MARK: - CSS

enum CSS {
    /// `a:b; c:d` → ["a": "b", "c": "d"], names in lower case.
    static func declarations(_ style: String?) -> [String: String] {
        guard let style else { return [:] }
        var out: [String: String] = [:]
        for part in style.split(separator: ";") {
            guard let colon = part.firstIndex(of: ":") else { continue }
            let key = part[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = part[part.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { out[key] = value }
        }
        return out
    }

    /// "12px", "12pt", "1.5em" (of `size`), "12" → points.
    static func length(_ value: String?, em size: Double = 12) -> Double? {
        guard var v = value?.trimmingCharacters(in: .whitespaces).lowercased(), !v.isEmpty else { return nil }
        var factor = 1.0
        if v.hasSuffix("px") || v.hasSuffix("pt") { v.removeLast(2) }
        else if v.hasSuffix("em") { v.removeLast(2); factor = size }
        guard let n = Double(v), n.isFinite else { return nil }
        return n * factor
    }

    /// "#rgb", "#rrggbb", "#aarrggbb" (Qt), "rgb(r,g,b)", "rgba(r,g,b,a)" and a few names → "#RRGGBB" or "#RRGGBBAA".
    static func color(_ value: String?) -> String? {
        guard let raw = value?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty else { return nil }
        let names = ["black": "#000000", "white": "#FFFFFF", "red": "#FF0000", "green": "#008000", "blue": "#0000FF",
                     "yellow": "#FFFF00", "gray": "#808080", "grey": "#808080", "transparent": "#00000000"]
        if let named = names[raw] { return named }
        if raw.hasPrefix("#") {
            let hex = String(raw.dropFirst())
            guard hex.allSatisfy(\.isHexDigit) else { return nil }
            switch hex.count {
            case 3: return "#" + hex.map { "\($0)\($0)" }.joined().uppercased()
            case 6: return "#" + hex.uppercased()
            case 8: return "#" + String(hex.dropFirst(2)).uppercased() + String(hex.prefix(2)).uppercased()   // Qt: #AARRGGBB
            default: return nil
            }
        }
        if raw.hasPrefix("rgb"), let open = raw.firstIndex(of: "("), let close = raw.firstIndex(of: ")") {
            let parts = raw[raw.index(after: open)..<close].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 3 else { return nil }
            let rgb = parts.prefix(3).compactMap { Double($0) }.map { Int(max(0, min(255, $0)).rounded()) }
            guard rgb.count == 3 else { return nil }
            var hex = "#" + rgb.map { String(format: "%02X", $0) }.joined()
            if parts.count == 4, let a = Double(parts[3]) {
                let alpha = a <= 1 ? a * 255 : a
                let byte = Int(max(0, min(255, alpha)).rounded())
                if byte < 255 { hex += String(format: "%02X", byte) }
            }
            return hex
        }
        return nil
    }

    /// The first family of a `font-family` list, without quotes.
    static func family(_ value: String?) -> String? {
        guard let value else { return nil }
        let first = value.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let name = first.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        return name.isEmpty ? nil : name
    }
}

// MARK: - Reader

private struct Reader {
    var base = BlockStyle()
    var runs: [TextRun] = []
    var objects: [QtHTML.Object] = []
    var length = 0                       // UTF-16 length of the runs so far

    // Inline formatting: one entry per open element.
    var inline: [(name: String, style: BlockStyle)] = []
    // The paragraph being read.
    var paragraph: ParagraphFormat?
    var paragraphAlignment: TextAlignment?
    var paragraphStyle = BlockStyle()      // character formatting given on the block element itself
    var paragraphNamed: String?
    var pendingImages: [QtHTML.Object] = []
    var paragraphHasText = false
    var emptyParagraph = false
    // Lists: (kind, start, level) of each open <ul>/<ol>.
    var lists: [(kind: TextListKind, start: Int?, indent: Int)] = []
    var listItemsSeen: [Int] = []
    // Tables (nested ones are read as text of the outer cell).
    var table: TableBuilder?
    var tableDepth = 0

    struct TableBuilder {
        var rows: [[TableCell]] = []
        var widths: [Double?] = []
        var border = "#94A3B8"
        var borderWidth = 1.0
        var alignment: TextAlignment = .leading
        var cell: CellReader?
        var cellBackground: String?
        var offset: Int
    }

    /// A cell's own reader (a class, so the table can hold it).
    final class CellReader {
        var reader: Reader
        init(_ reader: Reader) { self.reader = reader }
        func handle(_ token: HTMLToken) { reader.handle(token) }
    }

    mutating func run(_ tokens: [HTMLToken]) {
        for token in tokens { handle(token) }
    }

    mutating func handle(_ token: HTMLToken) {
        // Inside a table cell, everything goes to the cell's own reader.
        if var t = table, t.cell != nil || tableDepth > 1 || isTableToken(token) {
            if routeTable(token, &t) { table = t; return }
            table = t
        }
        switch token.kind {
        case .text(let text):
            guard paragraph != nil else {
                // Text outside paragraphs: only whitespace between blocks counts as nothing.
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
                openParagraph(name: "p", attributes: [:])
                append(text)
                return
            }
            append(text)
        case .start(let name, let attributes, let selfClosing):
            start(name, attributes, selfClosing: selfClosing)
        case .end(let name):
            end(name)
        }
    }

    private func isTableToken(_ token: HTMLToken) -> Bool {
        switch token.kind {
        case .start(let name, _, _), .end(let name): return ["table", "tr", "td", "th", "thead", "tbody", "tfoot"].contains(name)
        case .text: return false
        }
    }

    /// Table tokens and cell content. Returns true when the token was used.
    private mutating func routeTable(_ token: HTMLToken, _ t: inout TableBuilder) -> Bool {
        switch token.kind {
        case .start(let name, let attributes, let selfClosing):
            if name == "table" {
                tableDepth += 1
                if tableDepth > 1 { t.cell?.handle(.init(kind: .start("br", [:], selfClosing: true))); return true }
                return false
            }
            guard tableDepth == 1 else { return t.cell.map { _ in true } ?? false }
            switch name {
            case "tr": t.rows.append([]); return true
            case "td", "th":
                if t.rows.isEmpty { t.rows.append([]) }
                var cell = Reader()
                cell.base = base
                t.cell = CellReader(cell)
                let css = CSS.declarations(attributes["style"])
                t.cellBackground = CSS.color(css["background-color"] ?? attributes["bgcolor"])
                let column = t.rows[t.rows.count - 1].count
                while t.widths.count <= column { t.widths.append(nil) }
                if let w = attributes["width"], w.hasSuffix("%"), let n = Double(w.dropLast()) { t.widths[column] = n / 100 }
                return true
            case "thead", "tbody", "tfoot": return true
            default:
                if t.cell != nil { t.cell?.handle(.init(kind: .start(name, attributes, selfClosing: selfClosing))); return true }
                return false
            }
        case .end(let name):
            if name == "table" {
                tableDepth -= 1
                if tableDepth >= 1 { return true }
                return false
            }
            guard tableDepth == 1 else { return t.cell.map { _ in true } ?? false }
            switch name {
            case "td", "th":
                if let cell = t.cell {
                    let content = cell.reader.finish()
                    var runs = content.runs
                    // Paragraphs of a cell end with "\n"; the cell's text does not end with one.
                    if var last = runs.popLast() {
                        if last.text.hasSuffix("\n") { last.text.removeLast() }
                        if !last.text.isEmpty || runs.isEmpty { runs.append(last) }
                    }
                    let text = runs.isEmpty ? RichText("") : RichText(runs: runs)
                    if t.rows.isEmpty { t.rows.append([]) }
                    t.rows[t.rows.count - 1].append(TableCell(text: text, background: t.cellBackground))
                }
                t.cell = nil; t.cellBackground = nil
                return true
            case "tr", "thead", "tbody", "tfoot": return true
            default:
                if t.cell != nil { t.cell?.handle(token); return true }
                return false
            }
        case .text:
            if t.cell != nil { t.cell?.handle(token); return true }
            return true     // whitespace between rows and cells
        }
    }

    mutating func start(_ name: String, _ attributes: [String: String], selfClosing: Bool) {
        switch name {
        case "body":
            let css = CSS.declarations(attributes["style"])
            base.fontName = CSS.family(css["font-family"])
            base.fontSize = CSS.length(css["font-size"])
            if let w = css["font-weight"], let n = Int(w), n >= 600 { base.bold = true }
            if css["font-style"] == "italic" { base.italic = true }
            if let color = CSS.color(css["color"]) { base.foreground = color }
        case "p", "h1", "h2", "h3", "h4", "h5", "h6", "li", "div", "blockquote", "pre":
            if paragraph != nil { closeParagraph() }
            openParagraph(name: name, attributes: attributes)
        case "ul", "ol":
            if paragraph != nil { closeParagraph() }
            let css = CSS.declarations(attributes["style"])
            var kind: TextListKind = name == "ol" ? .numbered : .bullet
            if name == "ol", let type = attributes["type"], type == "a" || type == "A" { kind = .lettered }
            if let listStyle = css["list-style"] ?? css["list-style-type"] {
                if listStyle.contains("alpha") { kind = .lettered }
                else if listStyle.contains("decimal") { kind = .numbered }
            }
            let indent = Int(css["-qt-list-indent"] ?? "") ?? lists.count + 1
            lists.append((kind, attributes["start"].flatMap { Int($0) }, indent))
            listItemsSeen.append(0)
        case "br":
            if paragraph == nil { openParagraph(name: "p", attributes: [:]) }
            if emptyParagraph { return }       // Qt's empty paragraph: <p style="-qt-paragraph-type:empty"><br /></p>
            append("\u{2028}")
        case "img":
            guard let src = attributes["src"], src.hasPrefix("gotit-asset:") else { return }
            let hash = String(src.dropFirst("gotit-asset:".count))
            guard hash.count == 64, hash.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return }
            if paragraph == nil { openParagraph(name: "p", attributes: [:]) }
            pendingImages.append(.init(kind: .image(hash: hash, width: attributes["width"].flatMap { Double($0) },
                                                    height: attributes["height"].flatMap { Double($0) }),
                                       offset: 0, alignment: paragraphAlignment ?? .leading))
        case "table":
            if paragraph != nil { closeParagraph() }
            tableDepth = 1
            var t = TableBuilder(offset: length)
            let css = CSS.declarations(attributes["style"])
            if let color = CSS.color(css["border-color"]) { t.border = color }
            if let border = attributes["border"].flatMap({ Double($0) }) { t.borderWidth = max(0, border) }
            if attributes["align"] == "center" { t.alignment = .center } else if attributes["align"] == "right" { t.alignment = .trailing }
            table = t
        default:
            var style = BlockStyle()
            let css = CSS.declarations(attributes["style"])
            apply(css, to: &style)
            switch name {
            case "b", "strong": style.bold = true
            case "i", "em": style.italic = true
            case "u": style.underline = true
            case "s", "strike", "del": style.strikethrough = true
            case "sup": style.baseline = .superscript
            case "sub": style.baseline = .subscript
            case "a":
                if let href = attributes["href"], NoteLinkRules.allowed(href) { style.link = href }
            default: break
            }
            if !selfClosing { inline.append((name, style)) }
        }
    }

    mutating func end(_ name: String) {
        switch name {
        case "p", "h1", "h2", "h3", "h4", "h5", "h6", "li", "div", "blockquote", "pre":
            if paragraph != nil { closeParagraph() }
        case "ul", "ol":
            if paragraph != nil { closeParagraph() }
            _ = lists.popLast(); _ = listItemsSeen.popLast()
        case "table":
            guard var t = table else { return }
            if t.cell != nil { _ = routeTable(.init(kind: .end("td")), &t) }
            let columns = t.rows.map(\.count).max() ?? 0
            if columns > 0 {
                let cells = t.rows.filter { !$0.isEmpty }.map { row in row + Array(repeating: TableCell(), count: columns - row.count) }
                var fractions: [Double]?
                let given = t.widths.prefix(columns)
                if given.count == columns, given.allSatisfy({ $0 != nil }) {
                    let values = given.map { $0! }
                    let total = values.reduce(0, +)
                    if total > 0 { fractions = values.map { $0 / total } }
                }
                objects.append(.init(kind: .table(.init(cells: cells, columnFractions: fractions, borderColor: t.border, borderWidth: t.borderWidth)),
                                     offset: length, alignment: t.alignment))
            }
            table = nil; tableDepth = 0
        case "body", "html", "head":
            if paragraph != nil { closeParagraph() }
        default:
            if let index = inline.lastIndex(where: { $0.name == name }) { inline.removeSubrange(index...) }
        }
    }

    private func apply(_ css: [String: String], to style: inout BlockStyle) {
        if let family = CSS.family(css["font-family"]) { style.fontName = family }
        if let size = CSS.length(css["font-size"], em: base.fontSize ?? 12) { style.fontSize = size }
        if let weight = css["font-weight"] { style.bold = (Int(weight) ?? (weight == "bold" ? 700 : 400)) >= 600 }
        if let fs = css["font-style"] { style.italic = fs == "italic" || fs == "oblique" }
        if let decoration = css["text-decoration"] {
            if decoration.contains("underline") { style.underline = true }
            if decoration.contains("line-through") { style.strikethrough = true }
            if decoration == "none" { style.underline = false; style.strikethrough = false }
        }
        if let color = CSS.color(css["color"]) { style.foreground = color }
        if let background = CSS.color(css["background-color"]) { style.background = background }
        switch css["vertical-align"] {
        case "super": style.baseline = .superscript
        case "sub": style.baseline = .subscript
        default: break
        }
    }

    private mutating func openParagraph(name: String, attributes: [String: String]) {
        let css = CSS.declarations(attributes["style"])
        var format = ParagraphFormat()
        let size = paragraphFontSize(css)
        let left = (CSS.length(css["margin-left"]) ?? 0) + Double(Int(css["-qt-block-indent"] ?? "") ?? 0) * QtHTML.indentStep
        let first = CSS.length(css["text-indent"]) ?? 0
        format.headIndent = max(0, left)
        format.firstLineIndent = max(0, left + first)
        if let right = CSS.length(css["margin-right"]), right > 0 { format.tailIndent = right }
        format.paragraphSpacing = max(0, min(200, CSS.length(css["margin-bottom"]) ?? 0))
        if let height = css["line-height"] {
            let natural = size * 1.2
            if height.hasSuffix("%"), let percent = Double(height.dropLast()) {
                format.lineSpacing = max(0, (percent / 100 - 1) * natural)
            } else if let fixed = CSS.length(height) {
                format.lineSpacing = max(0, fixed - natural)
            }
            format.lineSpacing = (format.lineSpacing * 10).rounded() / 10
        }
        if css["page-break-before"] == "always", length > 0 { format.pageBreakBefore = true }
        if let state = Int(css["-qt-user-state"] ?? ""), state > 0, state & 1 != 0 { format.keepWithNext = true }
        if name == "li", let list = lists.last {
            format.list = list.kind
            let level = max(1, list.indent)
            format.headIndent += Double(level - 1) * 24
            format.firstLineIndent += Double(level - 1) * 24
            let classes = (attributes["class"] ?? "").split(separator: " ").map(String.init)
            if classes.contains("checked") { format.list = .task; format.checked = true }
            else if classes.contains("unchecked") { format.list = .task; format.checked = false }
            let seen = listItemsSeen.last ?? 0
            if seen == 0, let start = list.start, start > 1, format.list == .numbered || format.list == .lettered { format.listStart = start }
            if !listItemsSeen.isEmpty { listItemsSeen[listItemsSeen.count - 1] += 1 }
        }
        var style = BlockStyle()
        apply(css, to: &style)
        if name.hasPrefix("h"), let level = Int(name.dropFirst()), (1...6).contains(level) {
            // Qt writes the heading's size and weight on the spans; the tag says which named style it is.
            paragraphNamed = level == 1 ? "heading1" : level == 2 ? "heading2" : nil
            if style.bold == nil, paragraphNamed != nil { style.bold = true }
            format.keepWithNext = true
        } else {
            paragraphNamed = nil
        }
        switch (attributes["align"] ?? css["text-align"])?.lowercased() {
        case "center": paragraphAlignment = .center
        case "right": paragraphAlignment = .trailing
        case "justify": paragraphAlignment = .justified
        default: paragraphAlignment = nil
        }
        paragraph = format
        paragraphStyle = style
        paragraphHasText = false
        emptyParagraph = (css["-qt-paragraph-type"] ?? "") == "empty"
    }

    private func paragraphFontSize(_ css: [String: String]) -> Double {
        CSS.length(css["font-size"]) ?? base.fontSize ?? 12
    }

    private mutating func append(_ raw: String) {
        // Qt writes each paragraph on one line; a newline inside one is only HTML formatting.
        let text = raw.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ")
        guard !text.isEmpty else { return }
        var style = inline.reduce(paragraphStyle) { $0.merging($1.style) }
        style.paragraph = paragraph
        style.alignment = paragraphAlignment
        style.namedStyle = paragraphNamed
        push(TextRun(text, style: style))
        paragraphHasText = true
    }

    private mutating func push(_ run: TextRun) {
        if let last = runs.last, last.style == run.style, !last.text.hasSuffix("\n") {
            runs[runs.count - 1].text += run.text
        } else {
            runs.append(run)
        }
        length += (run.text as NSString).length
    }

    private mutating func closeParagraph() {
        guard paragraph != nil else { return }
        var style = paragraphStyle
        if let last = runs.last, paragraphHasText { style = last.style }
        style.paragraph = paragraph
        style.alignment = paragraphAlignment
        style.namedStyle = paragraphNamed
        style.link = nil
        push(TextRun("\n", style: style))
        for var image in pendingImages {
            image.offset = length
            objects.append(image)
        }
        pendingImages = []
        paragraph = nil
        paragraphAlignment = nil
        paragraphStyle = .init()
        paragraphNamed = nil
        emptyParagraph = false
    }

    mutating func finish() -> QtHTML.Content {
        if paragraph != nil { closeParagraph() }
        if var t = table { _ = routeTable(.init(kind: .end("td")), &t); table = t; end("table") }
        // A text that ends with images and no paragraph after them keeps them at its end.
        return QtHTML.Content(base: base, runs: runs, objects: objects)
    }
}

/// The links Got It! keeps in a text (the same rule as Windows' `safehtml`).
public enum NoteLinkRules {
    public static func allowed(_ href: String) -> Bool {
        let lower = href.trimmingCharacters(in: .whitespaces).lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:") || lower.hasPrefix("gotit://nota/")
    }
}

// MARK: - Writer

private struct Writer {
    let content: QtHTML.Content

    func html() -> String {
        var w = self
        let base = content.base
        var body = " font-family:'\(cssName(base.fontName ?? "Segoe UI"))'; font-size:\(number(base.fontSize ?? 12))pt; font-weight:400; font-style:normal;"
        if let color = base.foreground { body += " color:\(cssColor(color));" }
        return """
        <!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 4.0//EN" "http://www.w3.org/TR/REC-html40/strict.dtd">
        <html><head><style type="text/css">
        p, li { white-space: pre-wrap; }
        hr { height: 1px; border-width: 0; }
        li.unchecked::marker { content: "\\2610"; }
        li.checked::marker { content: "\\2612"; }
        </style></head><body style="\(body)">
        \(w.body())</body></html>
        """
    }

    /// Paragraphs, lists, pictures and tables in order.
    mutating func body() -> String {
        let paragraphs = splitParagraphs()
        var out = ""
        var openList: (tag: String, kind: TextListKind, checked: Bool?)?
        let objects = content.objects.sorted { $0.offset < $1.offset }
        var nextObject = 0
        var offset = 0
        func closeList() { if let list = openList { out += "</\(list.tag)>\n"; openList = nil } }
        func emitObjects(upTo limit: Int, inclusive: Bool) {
            while nextObject < objects.count, objects[nextObject].offset < limit || (inclusive && objects[nextObject].offset == limit) {
                closeList()
                out += object(objects[nextObject])
                nextObject += 1
            }
        }
        for paragraph in paragraphs {
            emitObjects(upTo: offset, inclusive: true)
            let format = paragraph.format
            if format.list != .none {
                let tag = format.list == .numbered || format.list == .lettered ? "ol" : "ul"
                let continues = openList.map { $0.tag == tag && $0.kind == format.list } ?? false
                if !continues {
                    closeList()
                    var attributes = ""
                    if format.list == .lettered { attributes += " type=\"a\"" }
                    if let start = format.listStart, start > 1 { attributes += " start=\"\(start)\"" }
                    out += "<\(tag)\(attributes) style=\"margin-top: 0px; margin-bottom: 0px; margin-left: 0px; margin-right: 0px; -qt-list-indent: 1;\">"
                    openList = (tag, format.list, format.checked)
                }
                out += element("li", paragraph)
            } else {
                closeList()
                out += element(paragraph.heading.map { "h\($0)" } ?? "p", paragraph)
            }
            offset += paragraph.length
        }
        closeList()
        emitObjects(upTo: Int.max, inclusive: true)
        return out
    }

    struct Paragraph {
        var runs: [TextRun]          // without the closing "\n"
        var format: ParagraphFormat
        var alignment: TextAlignment?
        var heading: Int?
        var length: Int              // UTF-16, with the "\n"
    }

    func splitParagraphs() -> [Paragraph] {
        var out: [Paragraph] = []
        var current: [TextRun] = []
        var length = 0
        func close(with style: BlockStyle) {
            let format = style.paragraph ?? current.first?.style.paragraph ?? ParagraphFormat()
            let alignment = style.alignment ?? current.first?.style.alignment
            let named = style.namedStyle ?? current.first?.style.namedStyle
            let heading = named == "heading1" ? 1 : named == "heading2" ? 2 : nil
            out.append(Paragraph(runs: current, format: format, alignment: alignment, heading: heading, length: length + 1))
            current = []; length = 0
        }
        for run in content.runs {
            var pieces = run.text.split(separator: "\n", omittingEmptySubsequences: false)
            let endsParagraph = run.text.hasSuffix("\n")
            if endsParagraph { pieces.removeLast() }
            for (index, piece) in pieces.enumerated() {
                if !piece.isEmpty {
                    current.append(TextRun(String(piece), style: run.style))
                    length += (String(piece) as NSString).length
                }
                if index < pieces.count - 1 || endsParagraph { close(with: run.style) }
            }
        }
        if !current.isEmpty { close(with: current.last!.style) }
        return out
    }

    func element(_ tag: String, _ p: Paragraph) -> String {
        let f = p.format
        var style = ""
        let empty = p.runs.isEmpty
        if empty { style += "-qt-paragraph-type:empty; " }
        let left = f.list == .none ? f.headIndent : max(0, f.headIndent)
        let indent = f.firstLineIndent - f.headIndent
        style += "margin-top:0px; margin-bottom:\(number(f.paragraphSpacing))px; margin-left:\(number(left))px; margin-right:\(number(f.tailIndent ?? 0))px; -qt-block-indent:0; text-indent:\(number(indent))px;"
        if f.lineSpacing > 0 {
            let size = p.runs.first?.style.fontSize ?? content.base.fontSize ?? 12
            let percent = (1 + f.lineSpacing / (size * 1.2)) * 100
            style += " line-height:\(number((percent).rounded()))%;"
        }
        if f.pageBreakBefore == true { style += " page-break-before:always;" }
        if f.keepWithNext == true, p.heading == nil { style += " -qt-user-state:1;" }
        var attributes = ""
        switch p.alignment {
        case .center: attributes += " align=\"center\""
        case .trailing: attributes += " align=\"right\""
        case .justified: attributes += " align=\"justify\""
        default: break
        }
        if tag == "li", f.list == .task { attributes += f.checked == true ? " class=\"checked\"" : " class=\"unchecked\"" }
        var inner = ""
        if empty { inner = "<br />" }
        for run in p.runs { inner += span(run) }
        return "<\(tag)\(attributes) style=\" \(style)\">\(inner)</\(tag)>\n"
    }

    func span(_ run: TextRun) -> String {
        let s = run.style
        var css = ""
        if let name = s.fontName, name != content.base.fontName { css += " font-family:'\(cssName(name))';" }
        if let size = s.fontSize, size != content.base.fontSize { css += " font-size:\(number(size))pt;" }
        if let bold = s.bold { css += bold ? " font-weight:700;" : (content.base.bold == true ? " font-weight:400;" : "") }
        if s.italic == true { css += " font-style:italic;" }
        var decorations: [String] = []
        if s.underline == true { decorations.append("underline") }
        if s.strikethrough == true { decorations.append("line-through") }
        if !decorations.isEmpty { css += " text-decoration: \(decorations.joined(separator: " "));" }
        if let color = s.foreground { css += " color:\(cssColor(color));" }
        if let background = s.background { css += " background-color:\(cssColor(background));" }
        switch s.baseline {
        case .superscript: css += " vertical-align:super;"
        case .subscript: css += " vertical-align:sub;"
        default: break
        }
        var text = Entities.encode(run.text).replacingOccurrences(of: "\u{2028}", with: "<br />").replacingOccurrences(of: "\u{2029}", with: "<br />")
        if !css.isEmpty { text = "<span style=\"\(css)\">\(text)</span>" }
        if let link = s.link, NoteLinkRules.allowed(link) { text = "<a href=\"\(Entities.encode(link, quotes: true))\">\(text)</a>" }
        return text
    }

    func object(_ object: QtHTML.Object) -> String {
        let align: String
        switch object.alignment {
        case .center: align = " align=\"center\""
        case .trailing: align = " align=\"right\""
        default: align = ""
        }
        switch object.kind {
        case .image(let hash, let width, let height):
            var size = ""
            if let width { size += " width=\"\(number(width))\"" }
            if let height { size += " height=\"\(number(height))\"" }
            return "<p\(align) style=\" margin-top:0px; margin-bottom:0px; margin-left:0px; margin-right:0px; -qt-block-indent:0; text-indent:0px;\"><img src=\"gotit-asset:\(hash)\"\(size) /></p>\n"
        case .table(let table):
            var out = "<table border=\"\(number(table.borderWidth))\"\(align) style=\" border-color:\(cssColor(table.borderColor)); border-style:solid; border-collapse:collapse;\" width=\"100%\" cellspacing=\"0\" cellpadding=\"5\">\n"
            for (r, row) in table.cells.enumerated() {
                out += "<tr>\n"
                for (c, cell) in row.enumerated() {
                    var attributes = ""
                    if r == 0, let fractions = table.columnFractions, c < fractions.count { attributes += " width=\"\(Int((fractions[c] * 100).rounded()))%\"" }
                    if let background = cell.background { attributes += " style=\" background-color:\(cssColor(background));\"" }
                    var runs = cell.text.runs
                    if !(runs.last?.text.hasSuffix("\n") ?? false) { runs.append(TextRun("\n", style: runs.last?.style ?? .init())) }
                    var inner = Writer(content: .init(base: content.base, runs: runs))
                    out += "<td\(attributes)>\n\(inner.body())</td>"
                }
                out += "</tr>\n"
            }
            return out + "</table>\n"
        }
    }

    func number(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        let rounded = (value * 100).rounded() / 100
        if rounded == rounded.rounded() { return String(Int(rounded)) }
        return String(rounded)
    }

    func cssName(_ name: String) -> String { name.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "<", with: "").replacingOccurrences(of: ">", with: "") }

    /// "#RRGGBBAA" (the note's colours) → Qt's "rgba(r,g,b,a)"; "#RRGGBB" stays.
    func cssColor(_ hex: String) -> String {
        let h = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard h.allSatisfy(\.isHexDigit) else { return "#000000" }
        if h.count == 8, let v = UInt32(h, radix: 16) {
            let r = (v >> 24) & 0xFF, g = (v >> 16) & 0xFF, b = (v >> 8) & 0xFF, a = v & 0xFF
            return "rgba(\(r),\(g),\(b),\(a))"
        }
        return h.count == 6 ? "#" + h.lowercased() : "#000000"
    }
}
