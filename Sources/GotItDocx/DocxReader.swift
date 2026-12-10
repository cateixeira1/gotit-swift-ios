import Foundation
import GotItDomain

/// Reads a .docx into `DocxContent`. Formatting is resolved the way Word resolves it: document
/// defaults, then the table's style, the paragraph's style (and the styles it is based on), the
/// character style, and last what was set by hand on the text.
public enum DocxReader {
    public static let maxFileBytes = 200 << 20
    public static let maxImages = 400
    public static let maxImageBytes = 40 << 20

    public static func read(_ data: Data) throws -> DocxContent {
        guard data.count <= maxFileBytes else { throw DocxError.refused("O arquivo tem mais de 200 MB.") }
        var zip = try ZipReader(data)
        var parser = try Parser(zip: &zip)
        return try parser.run()
    }
}

// MARK: Units and values

enum Units {
    static func twips(_ s: String?) -> Double? { s.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }.map { $0 / 20 } }
    static func emu(_ s: String?) -> Double? { s.flatMap { Double($0) }.map { $0 / 12_700 } }
    /// Word's on/off values: absent value means on.
    static func flag(_ node: XNode?) -> Bool? {
        guard let node else { return nil }
        guard let v = node.attr(NS.w, "val")?.lowercased() else { return true }
        return !(v == "0" || v == "false" || v == "off" || v == "none")
    }
    static func color(_ s: String?) -> String? {
        guard let s, s.count == 6, s.lowercased() != "auto", UInt32(s, radix: 16) != nil else { return nil }
        return "#" + s.uppercased()
    }
    static let highlights: [String: String] = [
        "yellow": "#FFFF00", "green": "#00FF00", "cyan": "#00FFFF", "magenta": "#FF00FF", "blue": "#0000FF", "red": "#FF0000",
        "darkBlue": "#000080", "darkCyan": "#008080", "darkGreen": "#008000", "darkMagenta": "#800080", "darkRed": "#800000",
        "darkYellow": "#808000", "darkGray": "#808080", "lightGray": "#C0C0C0", "black": "#000000", "white": "#FFFFFF",
    ]
}

// MARK: Formatting as Word defines it (before it becomes Got It!'s)

struct RunProps {
    var font: String?
    var size: Double?
    var bold: Bool?
    var italic: Bool?
    var underline: Bool?
    var strike: Bool?
    var color: String?
    var background: String?
    var baseline: TextBaseline?
    var caps: Bool?
    var hidden: Bool?

    mutating func apply(_ rPr: XNode?, theme: Theme) {
        guard let rPr else { return }
        if let f = rPr.child(NS.w, "rFonts") {
            if let name = f.attr(NS.w, "ascii") ?? f.attr(NS.w, "hAnsi") { font = name }
            else if let t = f.attr(NS.w, "asciiTheme") ?? f.attr(NS.w, "hAnsiTheme") { font = theme.font(t) ?? font }
        }
        if let v = rPr.child(NS.w, "sz")?.attr(NS.w, "val"), let half = Double(v), half > 0 { size = half / 2 }
        if let v = Units.flag(rPr.child(NS.w, "b")) { bold = v }
        if let v = Units.flag(rPr.child(NS.w, "i")) { italic = v }
        if let u = rPr.child(NS.w, "u") { underline = (u.attr(NS.w, "val") ?? "single") != "none" }
        if let v = Units.flag(rPr.child(NS.w, "strike")) { strike = v }
        if let v = Units.flag(rPr.child(NS.w, "dstrike")), v { strike = true }
        if let c = rPr.child(NS.w, "color") { color = Units.color(c.attr(NS.w, "val")) }
        if let h = rPr.child(NS.w, "highlight")?.attr(NS.w, "val") { background = Units.highlights[h] }
        else if let fill = rPr.child(NS.w, "shd")?.attr(NS.w, "fill"), let c = Units.color(fill) { background = c }
        if let v = rPr.child(NS.w, "vertAlign")?.attr(NS.w, "val") {
            baseline = v == "superscript" ? .superscript : v == "subscript" ? .subscript : .normal
        }
        if let v = Units.flag(rPr.child(NS.w, "caps")) { caps = v }
        if let v = Units.flag(rPr.child(NS.w, "vanish")) { hidden = v }
    }
}

struct ParaProps {
    var align: TextAlignment?
    var left: Double?
    var right: Double?
    var firstLine: Double?
    var before: Double?
    var after: Double?
    var line: Double?
    var lineRule: String?
    var contextual: Bool?
    var keepNext: Bool?
    var pageBreakBefore: Bool?
    var tabs: [Double: Bool] = [:]   // position → set (false: cleared)
    var numID: String?
    var level: Int?

    mutating func apply(_ pPr: XNode?) {
        guard let pPr else { return }
        if let jc = pPr.child(NS.w, "jc")?.attr(NS.w, "val") {
            switch jc {
            case "center": align = .center
            case "right", "end": align = .trailing
            case "both", "distribute", "lowKashida", "mediumKashida", "highKashida", "thaiDistribute": align = .justified
            default: align = .leading
            }
        }
        if let ind = pPr.child(NS.w, "ind") {
            if let v = Units.twips(ind.attr(NS.w, "left") ?? ind.attr(NS.w, "start")) { left = v }
            if let v = Units.twips(ind.attr(NS.w, "right") ?? ind.attr(NS.w, "end")) { right = v }
            if let v = Units.twips(ind.attr(NS.w, "hanging")) { firstLine = -v }
            else if let v = Units.twips(ind.attr(NS.w, "firstLine")) { firstLine = v }
        }
        if let s = pPr.child(NS.w, "spacing") {
            if let v = Units.twips(s.attr(NS.w, "before")) { before = v }
            if let v = Units.twips(s.attr(NS.w, "after")) { after = v }
            if s.attr(NS.w, "beforeAutospacing") == "1" { before = 14 }
            if s.attr(NS.w, "afterAutospacing") == "1" { after = 14 }
            if let v = s.attr(NS.w, "line"), let n = Double(v) { line = n; lineRule = s.attr(NS.w, "lineRule") ?? "auto" }
        }
        if let v = Units.flag(pPr.child(NS.w, "contextualSpacing")) { contextual = v }
        if let v = Units.flag(pPr.child(NS.w, "keepNext")) { keepNext = v }
        if let v = Units.flag(pPr.child(NS.w, "pageBreakBefore")) { pageBreakBefore = v }
        if let tabsNode = pPr.child(NS.w, "tabs") {
            for tab in tabsNode.all(NS.w, "tab") {
                guard let pos = Units.twips(tab.attr(NS.w, "pos")) else { continue }
                tabs[pos] = tab.attr(NS.w, "val") != "clear"
            }
        }
        if let num = pPr.child(NS.w, "numPr") {
            if let id = num.child(NS.w, "numId")?.attr(NS.w, "val") { numID = id }
            if let l = num.child(NS.w, "ilvl")?.attr(NS.w, "val").flatMap({ Int($0) }) { level = l }
        }
    }
}

struct Theme {
    var major: String?
    var minor: String?
    func font(_ key: String) -> String? { key.lowercased().hasPrefix("major") ? major : minor }
}

struct Style {
    var type: String
    var name: String
    var basedOn: String?
    var pPr: XNode?
    var rPr: XNode?
    var tblPr: XNode?
}

struct Styles {
    var defaultsP: XNode?
    var defaultsR: XNode?
    var byID: [String: Style] = [:]
    var defaultParagraph: String?
    var defaultTable: String?

    init(_ root: XNode?) {
        guard let root else { return }
        if let defaults = root.child(NS.w, "docDefaults") {
            defaultsP = defaults.child(NS.w, "pPrDefault")?.child(NS.w, "pPr")
            defaultsR = defaults.child(NS.w, "rPrDefault")?.child(NS.w, "rPr")
        }
        for s in root.all(NS.w, "style") {
            guard let id = s.attr(NS.w, "styleId") else { continue }
            let type = s.attr(NS.w, "type") ?? "paragraph"
            byID[id] = Style(type: type, name: s.child(NS.w, "name")?.attr(NS.w, "val") ?? id,
                             basedOn: s.child(NS.w, "basedOn")?.attr(NS.w, "val"),
                             pPr: s.child(NS.w, "pPr"), rPr: s.child(NS.w, "rPr"), tblPr: s.child(NS.w, "tblPr"))
            if s.attr(NS.w, "default") == "1" || s.attr(NS.w, "default") == "true" {
                if type == "paragraph" { defaultParagraph = id }
                if type == "table" { defaultTable = id }
            }
        }
    }

    /// The style and the ones it is based on, outermost first.
    func chain(_ id: String?) -> [Style] {
        var result: [Style] = []
        var seen: Set<String> = []
        var current = id
        while let c = current, let style = byID[c], seen.insert(c).inserted, result.count < 32 {
            result.insert(style, at: 0)
            current = style.basedOn
        }
        return result
    }
}

struct Level {
    var format: String
    var text: String
    var start: Int
    var pPr: XNode?
}

struct Numbering {
    var abstracts: [String: [Int: Level]] = [:]
    var nums: [String: (abstract: String, starts: [Int: Int])] = [:]

    init(_ root: XNode?) {
        guard let root else { return }
        for a in root.all(NS.w, "abstractNum") {
            guard let id = a.attr(NS.w, "abstractNumId") else { continue }
            var levels: [Int: Level] = [:]
            for l in a.all(NS.w, "lvl") {
                guard let i = l.attr(NS.w, "ilvl").flatMap({ Int($0) }) else { continue }
                levels[i] = Level(format: l.child(NS.w, "numFmt")?.attr(NS.w, "val") ?? "decimal",
                                  text: l.child(NS.w, "lvlText")?.attr(NS.w, "val") ?? "",
                                  start: l.child(NS.w, "start")?.attr(NS.w, "val").flatMap { Int($0) } ?? 1,
                                  pPr: l.child(NS.w, "pPr"))
            }
            abstracts[id] = levels
        }
        for n in root.all(NS.w, "num") {
            guard let id = n.attr(NS.w, "numId"), let abstract = n.child(NS.w, "abstractNumId")?.attr(NS.w, "val") else { continue }
            var starts: [Int: Int] = [:]
            for o in n.all(NS.w, "lvlOverride") {
                if let i = o.attr(NS.w, "ilvl").flatMap({ Int($0) }), let s = o.child(NS.w, "startOverride")?.attr(NS.w, "val").flatMap({ Int($0) }) { starts[i] = s }
            }
            nums[id] = (abstract, starts)
        }
    }

    func level(_ numID: String, _ level: Int) -> Level? {
        guard let num = nums[numID], var l = abstracts[num.abstract]?[level] else { return nil }
        if let s = num.starts[level] { l.start = s }
        return l
    }
}

struct Relationship {
    var type: String
    var target: String
    var external: Bool
}

// MARK: Paragraphs before they become runs

struct Paragraph {
    var runs: [TextRun] = []
    var markStyle = BlockStyle()
    var props = ParaProps()
    var styleID: String?
    var namedStyle: String?
    var list: TextListKind = .none
    var listKey: String?
    var listNumber = 0
    var checked: Bool?
    var headIndent = 0.0
    var firstIndent = 0.0
    var objectsBefore: [DocxObject] = []
    var hasContent: Bool { runs.contains { !$0.text.isEmpty } }
}

struct Parser {
    var zip: ZipReader
    var styles: Styles
    var numbering: Numbering
    var theme: Theme
    var rels: [String: Relationship] = [:]
    var mainPath: String
    var losses: Set<DocxLoss> = []
    var paragraphs: [Paragraph] = []
    var pending: [DocxObject] = []
    var footnotes: [String: XNode] = [:]
    var endnotes: [String: XNode] = [:]
    var notes: [(number: Int, paragraphs: [XNode])] = []
    var textBoxes: [XNode] = []
    var imageCount = 0
    var counters: [String: [Int: Int]] = [:]
    var page = DocxPage()
    var title: String?
    /// Relationships of the part being read (document, header or footer).
    var partRels: [String: Relationship] = [:]
    var partPath = ""

    init(zip: inout ZipReader) throws {
        self.zip = zip
        // The main part, as the package says (usually word/document.xml).
        var main = "word/document.xml"
        if zip.contains("_rels/.rels"), let root = try? XML.parse(zip.read("_rels/.rels")) {
            for r in root.all(NS.rel, "Relationship") where r.attr("", "Type")?.hasSuffix("/officeDocument") == true {
                if let t = r.attr("", "Target") { main = Parser.resolve(t, from: "") }
            }
        }
        guard zip.contains(main) else { throw DocxError.notDocx("Não é um documento do Word (.docx).") }
        mainPath = main
        let rels = try Parser.relationships(&zip, for: main)
        self.rels = rels
        func part(_ suffix: String) -> String? { rels.values.first { $0.type.hasSuffix("/" + suffix) && !$0.external }?.target }
        styles = Styles(try part("styles").flatMap { zip.contains($0) ? try XML.parse(zip.read($0)) : nil })
        numbering = Numbering(try part("numbering").flatMap { zip.contains($0) ? try XML.parse(zip.read($0)) : nil })
        theme = Theme()
        if let t = part("theme"), zip.contains(t), let root = try? XML.parse(zip.read(t)) {
            theme.major = root.descendants(NS.a, "majorFont").first?.child(NS.a, "latin")?.attr("", "typeface")
            theme.minor = root.descendants(NS.a, "minorFont").first?.child(NS.a, "latin")?.attr("", "typeface")
        }
        if let f = part("footnotes"), zip.contains(f), let root = try? XML.parse(zip.read(f)) {
            for n in root.all(NS.w, "footnote") { if let id = n.attr(NS.w, "id") { footnotes[id] = n } }
        }
        if let f = part("endnotes"), zip.contains(f), let root = try? XML.parse(zip.read(f)) {
            for n in root.all(NS.w, "endnote") { if let id = n.attr(NS.w, "id") { endnotes[id] = n } }
        }
        if zip.contains("docProps/core.xml"), let root = try? XML.parse(zip.read("docProps/core.xml")) {
            let t = root.child(NS.dc, "title")?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !t.isEmpty { title = String(t.prefix(200)) }
        }
        if part("comments") != nil { losses.insert(.comments) }
        self.zip = zip
    }

    static func resolve(_ target: String, from base: String) -> String {
        if target.hasPrefix("/") { return String(target.dropFirst()) }
        var parts = base.split(separator: "/").map(String.init)
        for piece in target.split(separator: "/") {
            if piece == ".." { _ = parts.popLast() } else if piece != "." { parts.append(String(piece)) }
        }
        return parts.joined(separator: "/")
    }

    static func relationships(_ zip: inout ZipReader, for part: String) throws -> [String: Relationship] {
        let folder = part.split(separator: "/").dropLast().joined(separator: "/")
        let name = part.split(separator: "/").last.map(String.init) ?? part
        let path = (folder.isEmpty ? "" : folder + "/") + "_rels/" + name + ".rels"
        guard zip.contains(path) else { return [:] }
        let root = try XML.parse(zip.read(path))
        var result: [String: Relationship] = [:]
        for r in root.all(NS.rel, "Relationship") {
            guard let id = r.attr("", "Id"), let target = r.attr("", "Target") else { continue }
            let external = r.attr("", "TargetMode") == "External"
            result[id] = Relationship(type: r.attr("", "Type") ?? "", target: external ? target : resolve(target, from: folder), external: external)
        }
        return result
    }

    mutating func run() throws -> DocxContent {
        let root = try XML.parse(zip.read(mainPath))
        guard root.is(NS.w, "document"), let body = root.child(NS.w, "body") else { throw DocxError.notDocx("Não é um documento do Word (.docx).") }
        partRels = rels; partPath = mainPath
        // Page setup first: floating objects are placed against the page and its margins.
        let sections = body.descendants(NS.w, "sectPr")
        if let last = body.child(NS.w, "sectPr") ?? sections.last { try readSection(last) }
        if sections.count > 1 {
            let sizes = Set(sections.map { s in [s.child(NS.w, "pgSz")?.attr(NS.w, "w") ?? "", s.child(NS.w, "pgSz")?.attr(NS.w, "h") ?? "",
                                                s.child(NS.w, "pgMar")?.attr(NS.w, "left") ?? "", s.child(NS.w, "pgMar")?.attr(NS.w, "top") ?? ""].joined(separator: ",") })
            if sizes.count > 1 { losses.insert(.sections) }
        }
        try readBlocks(body.children, inTable: nil)
        flushPending()
        // Footnotes and endnotes, then text that was in text boxes, at the end.
        if !notes.isEmpty {
            var heading = Paragraph()
            heading.runs = [TextRun("Notas", style: BlockStyle(fontSize: 14, bold: true))]
            heading.props.before = 18; heading.props.after = 6
            heading.markStyle = BlockStyle(fontSize: 14)
            paragraphs.append(heading)
            for note in notes {
                for (index, p) in note.paragraphs.enumerated() {
                    var paragraph = try readParagraph(p, inTable: nil)
                    if index == 0 { paragraph.runs.insert(TextRun("\(note.number). ", style: paragraph.runs.first?.style ?? paragraph.markStyle), at: 0) }
                    paragraphs.append(paragraph)
                }
            }
        }
        if !textBoxes.isEmpty {
            losses.insert(.textBoxes)
            for box in textBoxes { try readBlocks(box.children, inTable: nil) }
            flushPending()
        }
        return finish()
    }

    // MARK: Section, header, footer

    mutating func readSection(_ s: XNode) throws {
        if let size = s.child(NS.w, "pgSz"), let w = Units.twips(size.attr(NS.w, "w")), let h = Units.twips(size.attr(NS.w, "h")),
           w >= 72, h >= 72, w <= 6000, h <= 6000 {
            page.size = CanvasSize(width: w, height: h)
        }
        if let m = s.child(NS.w, "pgMar") {
            func v(_ n: String, _ fallback: Double) -> Double { max(0, min(1000, Units.twips(m.attr(NS.w, n)).map(abs) ?? fallback)) }
            page.margins = PageMargins(top: v("top", page.margins.top), bottom: v("bottom", page.margins.bottom),
                                       left: v("left", page.margins.left), right: v("right", page.margins.right))
        }
        if let cols = s.child(NS.w, "cols"), let n = cols.attr(NS.w, "num").flatMap({ Int($0) }), n > 1 { losses.insert(.columns) }
        func reference(_ kind: String) -> String? {
            let refs = s.all(NS.w, kind + "Reference")
            return (refs.first { $0.attr(NS.w, "type") == "default" } ?? refs.first)?.attr(NS.r, "id")
        }
        if let id = reference("header"), let rel = rels[id], !rel.external, zip.contains(rel.target) {
            page.header = try readBand(rel.target, place: .header, height: max(12, page.margins.top - 6))
        }
        if let id = reference("footer"), let rel = rels[id], !rel.external, zip.contains(rel.target) {
            page.footer = try readBand(rel.target, place: .footer, height: max(12, page.margins.bottom - 6))
        }
        if let start = s.child(NS.w, "pgNumType")?.attr(NS.w, "start").flatMap({ Int($0) }), var numbers = page.pageNumbers {
            numbers.startAt = start; page.pageNumbers = numbers
        }
        if Units.flag(s.child(NS.w, "titlePg")) == true, var numbers = page.pageNumbers {
            // A different first page usually means no number on the cover.
            numbers.skipFirstPage = true; page.pageNumbers = numbers
        }
    }

    mutating func readBand(_ path: String, place: PageNumbering.Place, height: Double) throws -> DocxBand? {
        let root = try XML.parse(zip.read(path))
        let savedRels = partRels, savedPath = partPath
        partRels = try Parser.relationships(&zip, for: path); partPath = path
        defer { partRels = savedRels; partPath = savedPath }
        var lines: [String] = []
        var alignment: BandAlignment?
        var image: DocxImage?
        for p in root.descendants(NS.w, "p") {
            let instructions = p.descendants(NS.w, "instrText").map(\.text).joined() + p.descendants(NS.w, "fldSimple").compactMap { $0.attr(NS.w, "instr") }.joined()
            let words = instructions.uppercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
            let jc = p.child(NS.w, "pPr")?.child(NS.w, "jc")?.attr(NS.w, "val")
            let bandAlignment: BandAlignment = jc == "center" ? .center : (jc == "right" || jc == "end") ? .trailing : .leading
            if words.contains("PAGE") {
                page.pageNumbers = PageNumbering(place: place, alignment: bandAlignment, format: words.contains("NUMPAGES") || words.contains("SECTIONPAGES") ? .pageOfTotal : .number)
                continue
            }
            // Plain text of the paragraph (fields' results included).
            var text = ""
            for t in p.descendants(NS.w, "t") { text += t.text }
            for _ in p.descendants(NS.w, "tab") { text += " " }
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { lines.append(trimmed); if alignment == nil { alignment = bandAlignment } }
            if image == nil, let blip = p.descendants(NS.a, "blip").first, let id = blip.attr(NS.r, "embed") {
                let extent = p.descendants(NS.wp, "extent").first
                image = try loadImage(id, width: Units.emu(extent?.attr("", "cx")) ?? 100, height: Units.emu(extent?.attr("", "cy")) ?? 40)
                if alignment == nil { alignment = bandAlignment }
            }
        }
        guard !lines.isEmpty || image != nil else { return nil }
        return DocxBand(text: lines.joined(separator: "\n"), alignment: alignment ?? .center, image: image, height: height)
    }

    // MARK: Body

    mutating func readBlocks(_ nodes: [XNode], inTable table: Style?) throws {
        for node in nodes {
            guard node.ns == NS.w || node.ns == NS.mc else { continue }
            switch node.name {
            case "p":
                var paragraph = try readParagraph(node, inTable: table)
                paragraph.objectsBefore = pending + paragraph.objectsBefore
                pending = []
                appendSplitting(paragraph)
            case "tbl":
                if let object = try readTable(node) { pending.append(object) }
            case "sdt": if let content = node.child(NS.w, "sdtContent") { try readBlocks(content.children, inTable: table) }
            case "customXml", "smartTag", "ins": try readBlocks(node.children, inTable: table)
            case "AlternateContent":
                if let choice = node.child(NS.mc, "Fallback") ?? node.child(NS.mc, "Choice") { try readBlocks(choice.children, inTable: table) }
            case "del", "moveFrom": losses.insert(.revisions)
            default: break
            }
        }
    }

    /// Tables at the very end (no paragraph after them) still need a place in the text.
    mutating func flushPending() {
        guard !pending.isEmpty else { return }
        var holder = Paragraph()
        holder.objectsBefore = pending
        pending = []
        paragraphs.append(holder)
    }

    /// A page break in the middle of a paragraph ends it there; the rest starts on a new page.
    mutating func appendSplitting(_ paragraph: Paragraph) {
        var current = paragraph
        current.runs = []
        for run in paragraph.runs {
            let pieces = run.text.components(separatedBy: "\u{0C}")
            for (i, piece) in pieces.enumerated() {
                if i > 0 {
                    paragraphs.append(current)
                    current = paragraph
                    current.runs = []; current.objectsBefore = []
                    current.props.pageBreakBefore = true
                    current.list = .none
                }
                if !piece.isEmpty { current.runs.append(TextRun(piece, style: run.style)) }
            }
        }
        paragraphs.append(current)
    }

    mutating func readParagraph(_ p: XNode, inTable table: Style?) throws -> Paragraph {
        var paragraph = Paragraph()
        let pPr = p.child(NS.w, "pPr")
        let styleID = pPr?.child(NS.w, "pStyle")?.attr(NS.w, "val") ?? styles.defaultParagraph
        paragraph.styleID = styleID
        let chain = styles.chain(styleID)
        if let name = chain.last?.name { paragraph.namedStyle = DocxNamedStyle.gotIt(wordName: name) }
        // Paragraph properties: defaults → table style → paragraph style chain → direct.
        var props = ParaProps()
        props.apply(styles.defaultsP)
        if let table { props.apply(table.pPr) }
        for s in chain { props.apply(s.pPr) }
        // A list's own indents come before the paragraph's own.
        var direct = ParaProps(); direct.apply(pPr)
        let numID = direct.numID ?? props.numID
        let level = direct.level ?? props.level ?? 0
        if let numID, numID != "0", let l = numbering.level(numID, level) { props.apply(l.pPr) }
        props.apply(pPr)
        paragraph.props = props
        // Run defaults of this paragraph (also the style of the paragraph mark).
        var base = RunProps()
        base.apply(styles.defaultsR, theme: theme)
        if let table { base.apply(table.rPr, theme: theme) }
        for s in chain { base.apply(s.rPr, theme: theme) }
        var mark = base; mark.apply(pPr?.child(NS.w, "rPr"), theme: theme)
        paragraph.markStyle = style(mark, link: nil)
        // Lists.
        if let numID, numID != "0", let l = numbering.level(numID, level) {
            switch l.format {
            case "bullet": paragraph.list = .bullet
            case "none": paragraph.list = .none
            case "lowerLetter": paragraph.list = .lettered
            default: paragraph.list = .numbered
            }
            if paragraph.list != .none {
                var levels = counters[numID] ?? [:]
                let n = (levels[level] ?? (l.start - 1)) + 1
                levels[level] = n
                for deeper in levels.keys where deeper > level { levels[deeper] = nil }
                counters[numID] = levels
                paragraph.listKey = numID + ":" + String(level)
                paragraph.listNumber = n
            }
        }
        var state = RunState()
        try readInline(p.children, base: base, link: nil, into: &paragraph, state: &state)
        // A box ☐/☑ at the start of the paragraph makes it a to-do item.
        if let first = paragraph.runs.first, let mark = first.text.first, "☐☑☒".contains(mark) {
            let checked = state.checkbox ?? (mark != "☐")
            var text = first.text
            text.removeFirst()
            if text.isEmpty { paragraph.runs.removeFirst() } else { paragraph.runs[0].text = text }
            // The space after the box (in the same run or the next ones).
            while let next = paragraph.runs.first, let c = next.text.first, c == " " || c == "\t" || c == "\u{00A0}" {
                var t = next.text
                t.removeFirst()
                if t.isEmpty { paragraph.runs.removeFirst() } else { paragraph.runs[0].text = t }
            }
            paragraph.list = .task
            paragraph.checked = checked ? true : nil
            paragraph.listKey = nil
        }
        return paragraph
    }

    struct RunState {
        var field: [(instr: String, separated: Bool)] = []
        var checkbox: Bool?
    }

    func style(_ r: RunProps, link: String?) -> BlockStyle {
        BlockStyle(fontName: r.font, fontSize: r.size ?? 10, bold: r.bold ?? false, italic: r.italic ?? false,
                   foreground: r.color, background: r.background, underline: r.underline ?? false, strikethrough: r.strike ?? false,
                   baseline: r.baseline ?? .normal, link: link)
    }

    static func linkTarget(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = t.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:") else { return nil }
        return t
    }

    mutating func readInline(_ nodes: [XNode], base: RunProps, link: String?, into paragraph: inout Paragraph, state: inout RunState) throws {
        for node in nodes {
            if node.ns == NS.m {
                if node.name == "oMath" || node.name == "oMathPara" {
                    losses.insert(.equations)
                    let text = node.descendants(NS.m, "t").map(\.text).joined()
                    if !text.isEmpty { paragraph.runs.append(TextRun(text, style: style(base, link: link))) }
                }
                continue
            }
            if node.ns == NS.mc, node.name == "AlternateContent" {
                // The drawing (wps/wpg) when Word wrote one, else the old VML fallback.
                let choice = node.all(NS.mc, "Choice").first { !$0.descendants(NS.wp, "inline").isEmpty || !$0.descendants(NS.wp, "anchor").isEmpty }
                if let picked = choice ?? node.child(NS.mc, "Fallback") { try readInline(picked.children, base: base, link: link, into: &paragraph, state: &state) }
                continue
            }
            if node.ns == NS.w14, node.name == "checkbox" { continue }
            guard node.ns == NS.w else { continue }
            switch node.name {
            case "r": try readRun(node, base: base, link: link, into: &paragraph, state: &state)
            case "hyperlink":
                var target = link
                if let id = node.attr(NS.r, "id"), let rel = partRels[id], rel.external { target = Parser.linkTarget(rel.target) }
                try readInline(node.children, base: base, link: target, into: &paragraph, state: &state)
            case "ins", "smartTag", "customXml", "moveTo", "bdo", "dir": try readInline(node.children, base: base, link: link, into: &paragraph, state: &state)
            case "del", "moveFrom": losses.insert(.revisions)
            case "sdt":
                if let box = node.child(NS.w, "sdtPr")?.child(NS.w14, "checkbox") {
                    let value = box.child(NS.w14, "checked")?.attr(NS.w14, "val")
                    state.checkbox = value == "1" || value == "true"
                    // The box glyph itself is the content; the paragraph becomes a to-do item.
                    if paragraph.runs.isEmpty { paragraph.runs.append(TextRun(state.checkbox == true ? "☑" : "☐", style: style(base, link: nil))) }
                    continue
                }
                if let content = node.child(NS.w, "sdtContent") { try readInline(content.children, base: base, link: link, into: &paragraph, state: &state) }
            case "fldSimple":
                let instr = node.attr(NS.w, "instr") ?? ""
                var target = link
                if let url = Parser.hyperlink(instr) { target = url }
                else if Parser.isPlainField(instr) == false { losses.insert(.fields) }
                try readInline(node.children, base: base, link: target, into: &paragraph, state: &state)
            case "commentRangeStart", "commentRangeEnd": losses.insert(.comments)
            default: break
            }
        }
    }

    static func hyperlink(_ instr: String) -> String? {
        let words = instr.trimmingCharacters(in: .whitespaces)
        guard words.uppercased().hasPrefix("HYPERLINK") else { return nil }
        guard let open = words.firstIndex(of: "\""), let close = words[words.index(after: open)...].firstIndex(of: "\"") else { return nil }
        return linkTarget(String(words[words.index(after: open)..<close]))
    }

    /// Fields whose result is ordinary text (dates, references); others (TOC, INDEX) are noted.
    static func isPlainField(_ instr: String) -> Bool {
        let word = instr.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map { $0.uppercased() } ?? ""
        return !["TOC", "INDEX", "TOA"].contains(word)
    }

    mutating func readRun(_ r: XNode, base: RunProps, link: String?, into paragraph: inout Paragraph, state: inout RunState) throws {
        var props = base
        let rPr = r.child(NS.w, "rPr")
        if let id = rPr?.child(NS.w, "rStyle")?.attr(NS.w, "val") { for s in styles.chain(id) { props.apply(s.rPr, theme: theme) } }
        props.apply(rPr, theme: theme)
        if props.hidden == true { return }
        // Inside a field's instructions nothing is shown; its result (after "separate") is.
        let fieldLink = state.field.last.flatMap { Parser.hyperlink($0.instr) }
        let runStyle = style(props, link: fieldLink ?? link)
        var text = ""
        func flush() {
            guard !text.isEmpty else { return }
            paragraph.runs.append(TextRun(props.caps == true ? text.uppercased() : text, style: runStyle)); text = ""
        }
        let hiding = state.field.last.map { !$0.separated } ?? false
        for c in r.children {
            if c.ns == NS.mc, c.name == "AlternateContent" {
                flush()
                let choice = c.all(NS.mc, "Choice").first { !$0.descendants(NS.wp, "inline").isEmpty || !$0.descendants(NS.wp, "anchor").isEmpty }
                if let picked = choice ?? c.child(NS.mc, "Fallback") {
                    for d in picked.children { try readDrawingLike(d, into: &paragraph) }
                }
                continue
            }
            guard c.ns == NS.w else { continue }
            switch c.name {
            case "fldChar":
                flush()
                switch c.attr(NS.w, "fldCharType") {
                case "begin": state.field.append(("", false))
                case "separate": if !state.field.isEmpty { state.field[state.field.count - 1].separated = true }
                case "end": _ = state.field.popLast()
                default: break
                }
            case "instrText":
                if !state.field.isEmpty {
                    state.field[state.field.count - 1].instr += c.text
                    if !Parser.isPlainField(state.field[state.field.count - 1].instr) { losses.insert(.fields) }
                }
            case "t", "delText":
                if c.name == "delText" { losses.insert(.revisions); continue }
                if !hiding { text += c.text }
            case "tab": if !hiding { text += "\t" }
            case "br", "cr":
                if hiding { continue }
                if c.attr(NS.w, "type") == "page" { text += "\u{0C}" }
                else if c.attr(NS.w, "type") == "column" { text += "\u{2028}" }
                else { text += "\u{2028}" }
            case "noBreakHyphen": if !hiding { text += "\u{2011}" }
            case "softHyphen": if !hiding { text += "\u{00AD}" }
            case "sym":
                if !hiding, let code = c.attr(NS.w, "char").flatMap({ UInt32($0, radix: 16) }) {
                    let font = (c.attr(NS.w, "font") ?? "").lowercased()
                    // Wingdings boxes used as check boxes in many forms.
                    if font.hasPrefix("wingdings") {
                        switch code & 0xFF { case 0xA8, 0x6F, 0x71: text += "☐"; case 0xFE, 0x78, 0xFD: text += "☑"; default: break }
                    } else if let scalar = Unicode.Scalar(code), !(0xF000...0xF0FF).contains(code) { text.unicodeScalars.append(scalar) }
                }
            case "drawing", "pict", "object":
                flush()
                try readDrawingLike(c, into: &paragraph)
            case "footnoteReference", "endnoteReference":
                flush()
                guard let id = c.attr(NS.w, "id"), let note = (c.name == "footnoteReference" ? footnotes[id] : endnotes[id]) else { continue }
                let number = notes.count + 1
                notes.append((number, note.all(NS.w, "p")))
                var mark = runStyle; mark.baseline = .superscript
                paragraph.runs.append(TextRun(String(number), style: mark))
            case "commentReference": losses.insert(.comments)
            default: break
            }
        }
        flush()
    }

    /// A picture (inline or floating), a VML picture, or what Word draws that the note does not have.
    mutating func readDrawingLike(_ node: XNode, into paragraph: inout Paragraph) throws {
        if node.ns == NS.w, node.name == "drawing" || node.name == "pict" || node.name == "object" {
            if node.name == "object" { losses.insert(.embedded) }
            for child in node.children { try readDrawingLike(child, into: &paragraph) }
            if node.name != "drawing" {
                // VML (old Word): a picture is a v:imagedata inside a v:shape; text boxes too.
                for box in node.descendants(NS.w, "txbxContent") { textBoxes.append(box) }
                if node.name == "object" { return }
                for data in node.descendants(NS.v, "imagedata") {
                    guard let id = data.attr(NS.r, "id") ?? data.attr(NS.r, "pict") else { continue }
                    let shape = node.descendants(NS.v, "shape").first
                    let (w, h) = Parser.vmlSize(shape?.attr("", "style") ?? "")
                    if let image = try loadImage(id, width: w ?? 120, height: h ?? 90) {
                        paragraph.objectsBefore.append(DocxObject(kind: .image(image), placement: .inline(paragraph.props.align ?? .leading), offset: 0))
                    }
                }
            }
            return
        }
        guard node.ns == NS.wp, node.name == "inline" || node.name == "anchor" else {
            if node.ns == NS.mc || node.ns == NS.w { for child in node.children { try readDrawingLike(child, into: &paragraph) } }
            return
        }
        let extent = node.child(NS.wp, "extent")
        let width = Units.emu(extent?.attr("", "cx")) ?? 100, height = Units.emu(extent?.attr("", "cy")) ?? 100
        guard let graphic = node.child(NS.a, "graphic")?.child(NS.a, "graphicData") else { return }
        let uri = graphic.attr("", "uri") ?? ""
        if uri.hasSuffix("/picture") {
            guard let blip = graphic.descendants(NS.a, "blip").first, let id = blip.attr(NS.r, "embed") else { return }
            // The description (alternative text) is not a visible caption: it is not shown.
            guard let image = try loadImage(id, width: width, height: height) else { return }
            let placement: DocxObject.Placement = node.name == "inline" ? .inline(paragraph.props.align ?? .leading) : floating(node, width: width, height: height)
            paragraph.objectsBefore.append(DocxObject(kind: .image(image), placement: placement, offset: 0))
        } else if uri.hasSuffix("/chart") || uri.contains("diagram") {
            losses.insert(.charts)
        } else {
            let boxes = graphic.descendants(NS.w, "txbxContent")
            if !boxes.isEmpty { textBoxes.append(contentsOf: boxes) } else { losses.insert(.shapes) }
        }
    }

    static func vmlSize(_ style: String) -> (Double?, Double?) {
        var w: Double?, h: Double?
        for part in style.split(separator: ";") {
            let kv = part.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2 else { continue }
            func points(_ s: String) -> Double? {
                if s.hasSuffix("pt") { return Double(s.dropLast(2)) }
                if s.hasSuffix("in") { return Double(s.dropLast(2)).map { $0 * 72 } }
                if s.hasSuffix("cm") { return Double(s.dropLast(2)).map { $0 * 72 / 2.54 } }
                if s.hasSuffix("px") { return Double(s.dropLast(2)).map { $0 * 0.75 } }
                return Double(s).map { $0 * 0.75 }
            }
            if kv[0] == "width" { w = points(kv[1]) } else if kv[0] == "height" { h = points(kv[1]) }
        }
        return (w, h)
    }

    func floating(_ anchor: XNode, width: Double, height: Double) -> DocxObject.Placement {
        let area = LogicalRect(x: page.margins.left, y: page.margins.top, width: page.size.width - page.margins.left - page.margins.right,
                               height: page.size.height - page.margins.top - page.margins.bottom)
        var wrap = TextWrapMode.bounds
        if anchor.child(NS.wp, "wrapNone") != nil { wrap = .none }
        else if anchor.child(NS.wp, "wrapTopAndBottom") != nil { wrap = .topAndBottom }
        var x = 0.0, xFrom = DocxObject.Origin.margin
        if let h = anchor.child(NS.wp, "positionH") {
            let from = h.attr("", "relativeFrom") ?? "column"
            let pageBased = from == "page" || from == "leftMargin" || from == "insideMargin" || from == "outsideMargin" || from == "rightMargin"
            xFrom = pageBased ? .page : .margin
            if let offset = Units.emu(h.child(NS.wp, "posOffset")?.text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                x = offset + (from == "rightMargin" ? page.size.width - page.margins.right : 0)
            } else if let align = h.child(NS.wp, "align")?.text.trimmingCharacters(in: .whitespacesAndNewlines) {
                let span = pageBased ? page.size.width : area.width
                switch align { case "center": x = (span - width) / 2; case "right", "outside": x = span - width; default: x = 0 }
            }
        }
        var y = 0.0, yFrom = DocxObject.Origin.paragraph
        if let v = anchor.child(NS.wp, "positionV") {
            let from = v.attr("", "relativeFrom") ?? "paragraph"
            switch from {
            case "page", "topMargin", "bottomMargin", "insideMargin", "outsideMargin": yFrom = .page
            case "margin": yFrom = .margin
            default: yFrom = .paragraph
            }
            if let offset = Units.emu(v.child(NS.wp, "posOffset")?.text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                y = offset + (from == "bottomMargin" ? page.size.height - page.margins.bottom : 0)
            } else if let align = v.child(NS.wp, "align")?.text.trimmingCharacters(in: .whitespacesAndNewlines) {
                let span = yFrom == .page ? page.size.height : yFrom == .margin ? area.height : height
                switch align { case "center": y = (span - height) / 2; case "bottom", "outside": y = span - height; default: y = 0 }
            }
        }
        return .floating(x: x, xFrom: xFrom, y: y, yFrom: yFrom, wrap: wrap)
    }

    mutating func loadImage(_ id: String, width: Double, height: Double) throws -> DocxImage? {
        guard let rel = partRels[id], !rel.external, zip.contains(rel.target) else { return nil }
        let lower = rel.target.lowercased()
        if lower.hasSuffix(".emf") || lower.hasSuffix(".wmf") || lower.hasSuffix(".emz") || lower.hasSuffix(".wmz") { losses.insert(.oldImages); return nil }
        guard imageCount < DocxReader.maxImages else { losses.insert(.tooManyImages); return nil }
        guard let entry = zip.entries[ZipReader.key(rel.target)], entry.size <= DocxReader.maxImageBytes else { losses.insert(.tooManyImages); return nil }
        let data = try zip.read(rel.target)
        guard let type = Parser.imageType(data) else { losses.insert(.oldImages); return nil }
        imageCount += 1
        let w = width.isFinite && width > 0 ? min(width, 4000) : 100, h = height.isFinite && height > 0 ? min(height, 4000) : 100
        return DocxImage(data: data, mediaType: type, width: w, height: h)
    }

    /// The picture's format from its first bytes (the name or the package may lie).
    static func imageType(_ data: Data) -> String? {
        let b = [UInt8](data.prefix(12))
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if b.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if b.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
        if b.starts(with: [0x42, 0x4D]) { return "image/bmp" }
        if b.starts(with: [0x49, 0x49, 0x2A, 0x00]) || b.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) { return "image/tiff" }
        if b.count >= 12, b[0...3] == [0x52, 0x49, 0x46, 0x46], b[8...11] == [0x57, 0x45, 0x42, 0x50] { return "image/webp" }
        return nil
    }

    // MARK: Tables

    mutating func readTable(_ tbl: XNode) throws -> DocxObject? {
        let tblPr = tbl.child(NS.w, "tblPr")
        let styleID = tblPr?.child(NS.w, "tblStyle")?.attr(NS.w, "val") ?? styles.defaultTable
        let chain = styles.chain(styleID)
        // The table style's paragraph and run formatting (the nearest style in its chain that has them).
        let tableStyle: Style? = chain.last.map { last in
            var s = last
            // Only the innermost pPr/rPr are kept; tables based on others are rare in practice.
            if s.pPr == nil { s.pPr = chain.reversed().first { $0.pPr != nil }?.pPr }
            if s.rPr == nil { s.rPr = chain.reversed().first { $0.rPr != nil }?.rPr }
            return s
        }
        var columns = tbl.child(NS.w, "tblGrid")?.all(NS.w, "gridCol").compactMap { Units.twips($0.attr(NS.w, "w")) } ?? []
        let rows = tbl.all(NS.w, "tr")
        guard !rows.isEmpty else { return nil }
        var gridCount = columns.count
        for row in rows {
            let span = row.all(NS.w, "tc").reduce(0) { $0 + ($1.child(NS.w, "tcPr")?.child(NS.w, "gridSpan")?.attr(NS.w, "val").flatMap { Int($0) } ?? 1) }
            gridCount = max(gridCount, span)
        }
        gridCount = min(max(1, gridCount), CanvasTable.maximumColumns)
        let textWidth = page.size.width - page.margins.left - page.margins.right
        if columns.count < gridCount || columns.contains(where: { $0 <= 0 }) {
            columns = Array(repeating: textWidth / Double(gridCount), count: gridCount)
        }
        columns = Array(columns.prefix(gridCount)).map { max(CanvasTable.minimumColumnWidth, $0) }
        var table = CanvasTable(rows: min(rows.count, CanvasTable.maximumRows), columns: gridCount, width: columns.reduce(0, +))
        table.columnWidths = columns
        table.headerRow = rows.first?.child(NS.w, "trPr")?.child(NS.w, "tblHeader").map { Units.flag($0) == true } ?? false
        // Borders: the table's own, else its style's.
        let borders = tblPr?.child(NS.w, "tblBorders") ?? chain.reversed().compactMap { $0.tblPr?.child(NS.w, "tblBorders") }.first
        if let borders, let edge = borders.child(NS.w, "insideH") ?? borders.child(NS.w, "top") ?? borders.children.first {
            let kind = edge.attr(NS.w, "val") ?? "single"
            if kind == "nil" || kind == "none" { table.borderWidth = 0 }
            else {
                table.borderWidth = max(0.5, min(6, (edge.attr(NS.w, "sz").flatMap(Double.init) ?? 4) / 8))
                table.borderColor = Units.color(edge.attr(NS.w, "color")) ?? "#000000"
            }
        } else {
            table.borderWidth = 0
        }
        var align = TextAlignment.leading
        if let jc = tblPr?.child(NS.w, "jc")?.attr(NS.w, "val") { align = jc == "center" ? .center : (jc == "right" || jc == "end") ? .trailing : .leading }
        for (r, row) in rows.prefix(CanvasTable.maximumRows).enumerated() {
            if let h = Units.twips(row.child(NS.w, "trPr")?.child(NS.w, "trHeight")?.attr(NS.w, "val")) {
                table.rowHeights[r] = max(CanvasTable.minimumRowHeight, min(CanvasTable.maximumLineSize, h))
            }
            var column = 0
            for cell in row.all(NS.w, "tc") {
                guard column < gridCount else { break }
                let tcPr = cell.child(NS.w, "tcPr")
                let span = max(1, tcPr?.child(NS.w, "gridSpan")?.attr(NS.w, "val").flatMap { Int($0) } ?? 1)
                if span > 1 { losses.insert(.mergedCells) }
                let vMerge = tcPr?.child(NS.w, "vMerge")
                if vMerge != nil { losses.insert(.mergedCells) }
                let continuing = vMerge != nil && (vMerge?.attr(NS.w, "val") ?? "continue") == "continue"
                if let fill = tcPr?.child(NS.w, "shd")?.attr(NS.w, "fill"), let c = Units.color(fill) { table.cells[r][column].background = c }
                if !continuing { table.cells[r][column].text = try cellText(cell, style: tableStyle) }
                column += span
            }
        }
        return DocxObject(kind: .table(table), placement: .inline(align), offset: 0)
    }

    mutating func cellText(_ cell: XNode, style: Style?) throws -> RichText {
        var runs: [TextRun] = []
        func add(_ paragraph: Paragraph) {
            if !runs.isEmpty, var last = runs.popLast() { last.text += "\n"; runs.append(last) }
            var p = paragraph.runs
            if p.isEmpty { p = [TextRun("", style: paragraph.markStyle)] }
            for var run in p {
                run.style.alignment = paragraph.props.align ?? .leading
                run.text = run.text.replacingOccurrences(of: "\u{0C}", with: "")
                runs.append(run)
            }
        }
        for node in cell.children where node.ns == NS.w {
            switch node.name {
            case "p":
                let p = try readParagraph(node, inTable: style)
                if !p.objectsBefore.isEmpty { losses.insert(.cellImages) }
                add(p)
            case "tbl":
                losses.insert(.nestedTables)
                for row in node.all(NS.w, "tr") {
                    var line = Paragraph()
                    let texts = row.all(NS.w, "tc").map { $0.descendants(NS.w, "t").map(\.text).joined() }
                    line.runs = [TextRun(texts.joined(separator: "\t"), style: BlockStyle(fontSize: 10))]
                    add(line)
                }
            case "sdt":
                for p in node.child(NS.w, "sdtContent")?.all(NS.w, "p") ?? [] { add(try readParagraph(p, inTable: style)) }
            default: break
            }
        }
        // Empty runs only kept when the cell has no text at all.
        let kept = runs.filter { !$0.text.isEmpty }
        return RichText(runs: kept.isEmpty ? [TextRun("", style: runs.first?.style ?? .init())] : kept)
    }

    // MARK: Story

    func finish() -> DocxContent {
        var runs: [TextRun] = []
        var objects: [DocxObject] = []
        var length = 0
        var previous: Paragraph?
        // Paragraphs that only held pictures or tables disappear: the objects take their place,
        // at the start of the next paragraph.
        var carried: [DocxObject] = []
        let all = paragraphs.filter { $0.hasContent || $0.objectsBefore.isEmpty || $0.list != .none }
        var index = -1
        for p in paragraphs {
            if !p.hasContent, !p.objectsBefore.isEmpty, p.list == .none {
                carried += p.objectsBefore
                continue
            }
            index += 1
            for var object in carried + p.objectsBefore { object.offset = length; objects.append(object) }
            carried = []
            var format = ParagraphFormat()
            let size = p.runs.first?.style.fontSize ?? p.markStyle.fontSize ?? 11
            let props = p.props
            var left = props.left ?? 0, first = props.firstLine ?? 0
            // The note's lists draw their marker in a room of their own: Word's usual list indent
            // (36 pt, marker hanging 18 pt) is that room, not an indent of the text.
            if p.list != .none, left >= 36 { left -= 36; first += 18 }
            format.headIndent = max(0, left)
            format.firstLineIndent = max(0, left + first)
            if let right = props.right, right > 0 { format.tailIndent = right }
            // Word's line spacing ("multiple" in 240ths, or exact points) as the space added between lines.
            if let line = props.line {
                let natural = size * 1.2
                switch props.lineRule {
                case "exact", "atLeast": format.lineSpacing = max(0, line / 20 - natural)
                default: format.lineSpacing = max(0, (line / 240 - 1) * natural)
                }
                format.lineSpacing = (format.lineSpacing * 10).rounded() / 10
            }
            // Space after this paragraph plus the space before the next one (Word adds both).
            var after = props.after ?? 0
            if index + 1 < all.count {
                let next = all[index + 1]
                var before = next.props.before ?? 0
                if props.contextual == true, next.props.contextual == true, next.styleID == p.styleID { after = 0; before = 0 }
                if next.props.contextual == true, next.styleID == p.styleID { before = 0 }
                if props.contextual == true, next.styleID == p.styleID { after = 0 }
                after += before
            }
            format.paragraphSpacing = max(0, min(200, after))
            let stops = props.tabs.filter { $0.value }.map(\.key).filter { $0 > 0 }.sorted()
            if !stops.isEmpty { format.tabStops = stops }
            if props.keepNext == true { format.keepWithNext = true }
            if props.pageBreakBefore == true, length > 0 { format.pageBreakBefore = true }
            format.list = p.list
            if p.list == .task { format.checked = p.checked }
            if p.list != .none, p.list != .task, let key = p.listKey {
                let continues = previous?.listKey == key
                let sameKind = previous?.list == p.list
                if !continues && (p.listNumber > 1 || sameKind) { format.listStart = p.listNumber }
            }
            var pieces = p.runs.filter { !$0.text.isEmpty }
            if pieces.isEmpty { pieces = [TextRun("", style: p.markStyle)] }
            pieces[pieces.count - 1].text += "\n"
            for var run in pieces {
                run.style.alignment = props.align ?? .leading
                run.style.paragraph = format
                run.style.namedStyle = p.namedStyle
                length += (run.text as NSString).length
                if let last = runs.last, last.style == run.style { runs[runs.count - 1].text += run.text } else { runs.append(run) }
            }
            previous = p
        }
        for var object in carried { object.offset = length; objects.append(object) }
        return DocxContent(runs: runs, objects: objects, page: page, title: title, losses: losses)
    }
}
