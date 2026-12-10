import Foundation
import GotItDomain

/// Writes `DocxContent` as a Word document (Office Open XML, as Word 2013 and later write it).
/// The text keeps its formatting by hand on every run; Got It!'s named styles become Word styles
/// of the same name (Título, Título 1...), so Word's navigation and summary see the titles.
public enum DocxWriter {
    public struct Options: Sendable {
        /// Font of text that has none of its own (the app's default font).
        public var defaultFont: String
        public var defaultSize: Double
        public var namedStyles: [NamedStyle]
        /// Formatting of table cells that has none of its own (as the note draws them).
        public var cellBase: BlockStyle
        public init(defaultFont: String = "Calibri", defaultSize: Double = 18, namedStyles: [NamedStyle] = NamedStyle.builtIn,
                    cellBase: BlockStyle = BlockStyle(fontSize: 16, foreground: "#111827", alignment: .justified)) {
            self.defaultFont = defaultFont; self.defaultSize = defaultSize; self.namedStyles = namedStyles; self.cellBase = cellBase
        }
    }

    public static func write(_ content: DocxContent, options: Options = .init()) -> Data {
        var writer = Writer(options: options)
        return writer.document(content)
    }
}

private struct WordParagraph {
    var runs: [TextRun]
    var start: Int
    var end: Int
}

private struct Writer {
    let options: Options
    typealias Options = DocxWriter.Options
    var media: [(name: String, data: Data)] = []
    var rels: [(id: String, type: String, target: String, external: Bool)] = []
    var nextDrawing = 1
    var abstracts: [String] = []
    var nums: [String] = []
    var nextNum = 1

    init(options: Options) { self.options = options }

    static let relBase = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"

    mutating func relationship(_ type: String, _ target: String, external: Bool = false) -> String {
        if let existing = rels.first(where: { $0.type == type && $0.target == target && $0.external == external }) { return existing.id }
        let id = "rId\(rels.count + 10)"
        rels.append((id, type, target, external))
        return id
    }

    // MARK: Package

    mutating func document(_ content: DocxContent) -> Data {
        let body = self.body(content)
        var headerID: String?, footerID: String?, firstHeaderID: String?, firstFooterID: String?
        var extraParts: [(String, Data)] = []
        let numbers = content.page.pageNumbers
        func band(_ name: String, _ root: String, _ band: DocxBand?, numbered: Bool) -> String? {
            guard band != nil || numbered else { return nil }
            let xml = bandXML(root, band, numbers: numbered ? numbers : nil)
            extraParts.append(("word/" + name, Data(xml.utf8)))
            return name
        }
        let numbersIn = numbers?.place
        if let name = band("header1.xml", "hdr", content.page.header, numbered: numbersIn == .header) { headerID = relationship("header", name) }
        if let name = band("footer1.xml", "ftr", content.page.footer, numbered: numbersIn == .footer) { footerID = relationship("footer", name) }
        if numbers?.skipFirstPage == true {
            // The first page has the same bands without the number.
            if band("header2.xml", "hdr", content.page.header, numbered: false) == nil { emptyBand("header2.xml", "hdr", &extraParts) }
            firstHeaderID = relationship("header", "header2.xml")
            if band("footer2.xml", "ftr", content.page.footer, numbered: false) == nil { emptyBand("footer2.xml", "ftr", &extraParts) }
            firstFooterID = relationship("footer", "footer2.xml")
        }
        let section = sectPr(content.page, header: headerID, footer: footerID, firstHeader: firstHeaderID, firstFooter: firstFooterID)
        let documentXML = Writer.declaration + "<w:document \(Writer.namespaces)><w:body>" + body + section + "</w:body></w:document>"
        _ = relationship("styles", "styles.xml")
        _ = relationship("settings", "settings.xml")
        let hasNumbering = !nums.isEmpty
        if hasNumbering { _ = relationship("numbering", "numbering.xml") }

        var zip = ZipWriter()
        zip.add("[Content_Types].xml", Data(contentTypes(extraParts.map(\.0), numbering: hasNumbering).utf8))
        zip.add("_rels/.rels", Data((Writer.declaration + """
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>\
        <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>\
        <Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" Target="docProps/app.xml"/>\
        </Relationships>
        """).utf8))
        zip.add("docProps/core.xml", Data(coreXML(content.title).utf8))
        zip.add("docProps/app.xml", Data((Writer.declaration + "<Properties xmlns=\"http://schemas.openxmlformats.org/officeDocument/2006/extended-properties\"><Application>Got It!</Application></Properties>").utf8))
        zip.add("word/document.xml", Data(documentXML.utf8))
        zip.add("word/styles.xml", Data(stylesXML().utf8))
        zip.add("word/settings.xml", Data(settingsXML(firstPage: firstHeaderID != nil || firstFooterID != nil).utf8))
        if hasNumbering { zip.add("word/numbering.xml", Data(numberingXML().utf8)) }
        for (name, data) in extraParts { zip.add(name, data) }
        for item in media { zip.add("word/media/" + item.name, item.data) }
        var relsXML = Writer.declaration + "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
        for r in rels {
            relsXML += "<Relationship Id=\"\(r.id)\" Type=\"\(Writer.relBase)\(r.type)\" Target=\"\(xmlEscape(r.target))\"" + (r.external ? " TargetMode=\"External\"" : "") + "/>"
        }
        relsXML += "</Relationships>"
        zip.add("word/_rels/document.xml.rels", Data(relsXML.utf8))
        return zip.finish()
    }

    func emptyBand(_ name: String, _ root: String, _ parts: inout [(String, Data)]) {
        parts.append(("word/" + name, Data((Writer.declaration + "<w:\(root) \(Writer.namespaces)><w:p/></w:\(root)>").utf8)))
    }

    static let declaration = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
    static let namespaces = [
        "xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"",
        "xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"",
        "xmlns:wp=\"http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing\"",
        "xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\"",
        "xmlns:pic=\"http://schemas.openxmlformats.org/drawingml/2006/picture\"",
    ].joined(separator: " ")

    func contentTypes(_ parts: [String], numbering: Bool) -> String {
        var xml = Writer.declaration + "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">"
        xml += "<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
        xml += "<Default Extension=\"xml\" ContentType=\"application/xml\"/>"
        var extensions: Set<String> = []
        for item in media { extensions.insert(String(item.name.split(separator: ".").last ?? "png")) }
        for ext in extensions.sorted() {
            let type = ext == "jpeg" || ext == "jpg" ? "image/jpeg" : ext == "gif" ? "image/gif" : "image/png"
            xml += "<Default Extension=\"\(ext)\" ContentType=\"\(type)\"/>"
        }
        let wml = "application/vnd.openxmlformats-officedocument.wordprocessingml."
        xml += "<Override PartName=\"/word/document.xml\" ContentType=\"\(wml)document.main+xml\"/>"
        xml += "<Override PartName=\"/word/styles.xml\" ContentType=\"\(wml)styles+xml\"/>"
        xml += "<Override PartName=\"/word/settings.xml\" ContentType=\"\(wml)settings+xml\"/>"
        if numbering { xml += "<Override PartName=\"/word/numbering.xml\" ContentType=\"\(wml)numbering+xml\"/>" }
        for part in parts {
            let kind = part.contains("header") ? "header" : "footer"
            xml += "<Override PartName=\"/\(part)\" ContentType=\"\(wml)\(kind)+xml\"/>"
        }
        xml += "<Override PartName=\"/docProps/core.xml\" ContentType=\"application/vnd.openxmlformats-package.core-properties+xml\"/>"
        xml += "<Override PartName=\"/docProps/app.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.extended-properties+xml\"/>"
        return xml + "</Types>"
    }

    func coreXML(_ title: String?) -> String {
        Writer.declaration + "<cp:coreProperties xmlns:cp=\"http://schemas.openxmlformats.org/package/2006/metadata/core-properties\" "
            + "xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:dcterms=\"http://purl.org/dc/terms/\" "
            + "xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\">"
            + (title.map { "<dc:title>\(xmlEscape($0))</dc:title>" } ?? "")
            + "<dc:creator>Got It!</dc:creator></cp:coreProperties>"
    }

    func settingsXML(firstPage: Bool) -> String {
        Writer.declaration + "<w:settings \(Writer.namespaces)>"
            + "<w:defaultTabStop w:val=\"\(Writer.twips(ParagraphFormat.defaultTabInterval))\"/>"
            + "<w:characterSpacingControl w:val=\"doNotCompress\"/>"
            + "<w:compat><w:compatSetting w:name=\"compatibilityMode\" w:uri=\"http://schemas.microsoft.com/office/word\" w:val=\"15\"/></w:compat>"
            + "</w:settings>"
    }

    // MARK: Units

    static func twips(_ points: Double) -> Int { Int((points * 20).rounded()) }
    static func emu(_ points: Double) -> Int { Int((points * 12_700).rounded()) }
    static func hex(_ color: String?) -> String? {
        guard var c = color, c.hasPrefix("#") else { return nil }
        c.removeFirst()
        guard c.count == 6 || c.count == 8, UInt64(c, radix: 16) != nil else { return nil }
        return String(c.prefix(6)).uppercased()
    }

    // MARK: Styles

    func runProperties(_ style: BlockStyle, base: BlockStyle? = nil) -> String {
        var x = ""
        let font = style.fontName ?? base?.fontName
        if let font, !font.isEmpty {
            let f = xmlEscape(font)
            x += "<w:rFonts w:ascii=\"\(f)\" w:hAnsi=\"\(f)\" w:eastAsia=\"\(f)\" w:cs=\"\(f)\"/>"
        }
        // "Off" is written too, so a Word style (a bold title) does not turn it back on.
        switch style.bold ?? base?.bold { case true?: x += "<w:b/><w:bCs/>"; case false?: x += "<w:b w:val=\"0\"/><w:bCs w:val=\"0\"/>"; case nil: break }
        switch style.italic ?? base?.italic { case true?: x += "<w:i/><w:iCs/>"; case false?: x += "<w:i w:val=\"0\"/><w:iCs w:val=\"0\"/>"; case nil: break }
        switch style.strikethrough ?? base?.strikethrough { case true?: x += "<w:strike/>"; case false?: x += "<w:strike w:val=\"0\"/>"; case nil: break }
        x += "<w:color w:val=\"\(Writer.hex(style.foreground ?? base?.foreground) ?? "auto")\"/>"
        if let size = style.fontSize ?? base?.fontSize, size.isFinite, size > 0 {
            let half = max(2, min(3276, Int((size * 2).rounded())))
            x += "<w:sz w:val=\"\(half)\"/><w:szCs w:val=\"\(half)\"/>"
        }
        switch style.underline ?? base?.underline { case true?: x += "<w:u w:val=\"single\"/>"; case false?: x += "<w:u w:val=\"none\"/>"; case nil: break }
        if let fill = Writer.hex(style.background ?? base?.background) { x += "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"\(fill)\"/>" }
        switch style.baseline ?? base?.baseline {
        case .superscript: x += "<w:vertAlign w:val=\"superscript\"/>"
        case .subscript: x += "<w:vertAlign w:val=\"subscript\"/>"
        default: break
        }
        return x
    }

    func stylesXML() -> String {
        let font = xmlEscape(options.defaultFont)
        let half = max(2, Int((options.defaultSize * 2).rounded()))
        var xml = Writer.declaration + "<w:styles \(Writer.namespaces)><w:docDefaults><w:rPrDefault><w:rPr>"
            + "<w:rFonts w:ascii=\"\(font)\" w:hAnsi=\"\(font)\" w:eastAsia=\"\(font)\" w:cs=\"\(font)\"/>"
            + "<w:sz w:val=\"\(half)\"/><w:szCs w:val=\"\(half)\"/><w:lang w:val=\"pt-BR\"/></w:rPr></w:rPrDefault>"
            + "<w:pPrDefault><w:pPr><w:spacing w:after=\"0\" w:line=\"240\" w:lineRule=\"auto\"/></w:pPr></w:pPrDefault></w:docDefaults>"
        xml += "<w:style w:type=\"paragraph\" w:default=\"1\" w:styleId=\"Normal\"><w:name w:val=\"Normal\"/><w:qFormat/></w:style>"
        for item in DocxNamedStyle.wordStyles {
            guard let named = options.namedStyles.first(where: { $0.id == item.id }) else { continue }
            let s = named.style
            var pPr = ""
            if item.id != "quote" { pPr += "<w:keepNext/>" }
            if let after = s.paragraph?.paragraphSpacing { pPr += "<w:spacing w:after=\"\(Writer.twips(after))\"/>" }
            if let head = s.paragraph?.headIndent, head > 0 { pPr += "<w:ind w:left=\"\(Writer.twips(head))\"/>" }
            if item.id.hasPrefix("heading") { pPr += "<w:outlineLvl w:val=\"\(item.id == "heading1" ? 0 : 1)\"/>" }
            xml += "<w:style w:type=\"paragraph\" w:styleId=\"\(item.wordID)\"><w:name w:val=\"\(item.wordName)\"/>"
                + "<w:basedOn w:val=\"Normal\"/><w:next w:val=\"Normal\"/><w:qFormat/><w:pPr>\(pPr)</w:pPr><w:rPr>\(runProperties(s))</w:rPr></w:style>"
        }
        xml += "<w:style w:type=\"paragraph\" w:styleId=\"Caption\"><w:name w:val=\"caption\"/><w:basedOn w:val=\"Normal\"/><w:next w:val=\"Normal\"/><w:qFormat/>"
            + "<w:pPr><w:spacing w:after=\"120\"/></w:pPr><w:rPr><w:i/><w:color w:val=\"4B5563\"/></w:rPr></w:style>"
        xml += "<w:style w:type=\"character\" w:styleId=\"Hyperlink\"><w:name w:val=\"Hyperlink\"/><w:rPr><w:color w:val=\"0563C1\"/><w:u w:val=\"single\"/></w:rPr></w:style>"
        xml += "<w:style w:type=\"table\" w:default=\"1\" w:styleId=\"TableNormal\"><w:name w:val=\"Normal Table\"/><w:tblPr><w:tblInd w:w=\"0\" w:type=\"dxa\"/>"
            + "<w:tblCellMar><w:top w:w=\"80\" w:type=\"dxa\"/><w:left w:w=\"120\" w:type=\"dxa\"/><w:bottom w:w=\"80\" w:type=\"dxa\"/><w:right w:w=\"120\" w:type=\"dxa\"/></w:tblCellMar></w:tblPr></w:style>"
        return xml + "</w:styles>"
    }

    // MARK: Lists

    /// One Word list per run of items of a kind, so numbering restarts where the note's does.
    mutating func list(_ kind: TextListKind, start: Int?) -> Int {
        let id = nextNum
        nextNum += 1
        let format: String, text: String
        switch kind {
        case .bullet: format = "bullet"; text = "•"
        case .lettered: format = "lowerLetter"; text = "%1)"
        default: format = "decimal"; text = "%1."
        }
        var levels = ""
        for level in 0..<9 {
            let left = 36 * (level + 1)
            let fmt = level == 0 ? format : (kind == .bullet ? "bullet" : format)
            let lvlText = kind == .bullet ? (level % 2 == 0 ? "•" : "◦") : text.replacingOccurrences(of: "%1", with: "%\(level + 1)")
            levels += "<w:lvl w:ilvl=\"\(level)\"><w:start w:val=\"\(level == 0 ? max(1, start ?? 1) : 1)\"/><w:numFmt w:val=\"\(fmt)\"/>"
                + "<w:lvlText w:val=\"\(xmlEscape(lvlText))\"/><w:lvlJc w:val=\"left\"/><w:pPr><w:ind w:left=\"\(left * 20)\" w:hanging=\"360\"/></w:pPr></w:lvl>"
        }
        abstracts.append("<w:abstractNum w:abstractNumId=\"\(id)\"><w:multiLevelType w:val=\"hybridMultilevel\"/>\(levels)</w:abstractNum>")
        nums.append("<w:num w:numId=\"\(id)\"><w:abstractNumId w:val=\"\(id)\"/></w:num>")
        return id
    }

    func numberingXML() -> String {
        Writer.declaration + "<w:numbering \(Writer.namespaces)>" + abstracts.joined() + nums.joined() + "</w:numbering>"
    }

    // MARK: Body

    static func paragraphs(_ runs: [TextRun]) -> [WordParagraph] {
        var result: [WordParagraph] = []
        var current: [TextRun] = []
        var start = 0, position = 0
        for run in runs {
            let pieces = run.text.components(separatedBy: "\n")
            for (i, piece) in pieces.enumerated() {
                if i > 0 {
                    position += 1
                    if current.isEmpty { current = [TextRun("", style: run.style)] }
                    result.append(WordParagraph(runs: current, start: start, end: position))
                    current = []; start = position
                }
                if !piece.isEmpty || current.isEmpty { current.append(TextRun(piece, style: run.style)) }
                position += (piece as NSString).length
            }
        }
        if current.contains(where: { !$0.text.isEmpty }) { result.append(WordParagraph(runs: current, start: start, end: position)) }
        return result
    }

    mutating func body(_ content: DocxContent) -> String {
        let paragraphs = Writer.paragraphs(content.runs)
        var xml = ""
        // Objects in the text go before the paragraph they belong to; floating ones go in it.
        var inline: [Int: [DocxObject]] = [:], anchored: [Int: [DocxObject]] = [:], tail: [DocxObject] = []
        for object in content.objects {
            guard let index = paragraphs.firstIndex(where: { object.offset < $0.end || ($0.start == object.offset) }) else { tail.append(object); continue }
            if case .inline = object.placement { inline[index, default: []].append(object) } else { anchored[index, default: []].append(object) }
        }
        var previousList: (kind: TextListKind, start: Int?, id: Int)?
        var lastWasTable = false
        for (index, paragraph) in paragraphs.enumerated() {
            for object in inline[index] ?? [] {
                xml += self.object(object)
                lastWasTable = { if case .table = object.kind { return true }; return false }()
            }
            let first = paragraph.runs.first?.style ?? BlockStyle()
            let format = first.paragraph ?? ParagraphFormat()
            var numID: Int?
            if format.list == .bullet || format.list == .numbered || format.list == .lettered {
                if let previous = previousList, previous.kind == format.list, format.listStart == nil || format.listStart == previous.start {
                    numID = previous.id
                } else {
                    let id = list(format.list, start: format.listStart)
                    previousList = (format.list, format.listStart, id)
                    numID = id
                }
            } else {
                previousList = nil
            }
            xml += self.paragraph(paragraph.runs, numID: numID, anchors: anchored[index] ?? [])
            lastWasTable = false
        }
        // Objects after the end of the text: pages of their own.
        var pages: [Int: [DocxObject]] = [:]
        var inlineTail: [DocxObject] = []
        for object in tail {
            if case .floating = object.placement { pages[object.page ?? 0, default: []].append(object) } else { inlineTail.append(object) }
        }
        for object in inlineTail {
            xml += self.object(object)
            lastWasTable = { if case .table = object.kind { return true }; return false }()
        }
        for page in pages.keys.sorted() {
            var p = "<w:p><w:r><w:br w:type=\"page\"/></w:r>"
            for object in pages[page] ?? [] { p += "<w:r>" + drawing(object) + "</w:r>" }
            xml += p + "</w:p>"
            lastWasTable = false
        }
        // Word needs a paragraph after a table that ends the document.
        if lastWasTable || paragraphs.isEmpty { xml += "<w:p/>" }
        return xml
    }

    mutating func object(_ object: DocxObject) -> String {
        switch object.kind {
        case .table(let table):
            let align: TextAlignment
            if case .inline(let a) = object.placement { align = a } else { align = .leading }
            return self.table(table, alignment: align)
        case .image(let image):
            var align = TextAlignment.leading
            if case .inline(let a) = object.placement { align = a }
            var xml = "<w:p><w:pPr><w:spacing w:before=\"60\" w:after=\"60\"/>\(jc(align))</w:pPr><w:r>" + drawing(object) + "</w:r></w:p>"
            if let caption = image.caption, !caption.isEmpty {
                xml += "<w:p><w:pPr><w:pStyle w:val=\"Caption\"/>\(jc(align))</w:pPr><w:r><w:t xml:space=\"preserve\">\(xmlEscape(caption))</w:t></w:r></w:p>"
            }
            return xml
        }
    }

    func jc(_ alignment: TextAlignment?) -> String {
        switch alignment {
        case .center: "<w:jc w:val=\"center\"/>"
        case .trailing: "<w:jc w:val=\"right\"/>"
        case .justified: "<w:jc w:val=\"both\"/>"
        default: ""
        }
    }

    mutating func paragraph(_ runs: [TextRun], numID: Int?, anchors: [DocxObject], base: BlockStyle? = nil, inCell: Bool = false) -> String {
        let first = runs.first?.style ?? BlockStyle()
        let format = first.paragraph ?? ParagraphFormat()
        var pPr = ""
        if let named = first.namedStyle, let word = DocxNamedStyle.wordStyles.first(where: { $0.id == named }) {
            pPr += "<w:pStyle w:val=\"\(word.wordID)\"/>"
        }
        if format.keepWithNext == true { pPr += "<w:keepNext/>" }
        if format.pageBreakBefore == true { pPr += "<w:pageBreakBefore/>" }
        if let numID { pPr += "<w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"\(numID)\"/></w:numPr>" }
        if let stops = format.tabStops, !stops.isEmpty {
            pPr += "<w:tabs>" + stops.map { "<w:tab w:val=\"left\" w:pos=\"\(Writer.twips($0))\"/>" }.joined() + "</w:tabs>"
        }
        var spacing = "<w:spacing w:before=\"0\" w:after=\"\(Writer.twips(inCell ? 0 : format.paragraphSpacing))\""
        let size = first.fontSize ?? base?.fontSize ?? options.defaultSize
        if format.lineSpacing > 0 {
            let line = Int((240 * (1 + format.lineSpacing / max(1, size * 1.2))).rounded())
            spacing += " w:line=\"\(line)\" w:lineRule=\"auto\""
        }
        pPr += spacing + "/>"
        // Lists keep room for their marker; the note's indents are counted from there.
        let list = numID != nil || format.list == .task
        let head = format.headIndent + (list ? 36 : 0)
        let firstLine = (format.firstLineIndent - format.headIndent) - (list ? 18 : 0)
        var ind = ""
        if head != 0 { ind += " w:left=\"\(Writer.twips(head))\"" }
        if let tail = format.tailIndent, tail > 0 { ind += " w:right=\"\(Writer.twips(tail))\"" }
        if firstLine > 0 { ind += " w:firstLine=\"\(Writer.twips(firstLine))\"" } else if firstLine < 0 { ind += " w:hanging=\"\(Writer.twips(-firstLine))\"" }
        if !ind.isEmpty { pPr += "<w:ind\(ind)/>" }
        pPr += jc(first.alignment ?? base?.alignment)
        pPr += "<w:rPr>" + runProperties(first, base: base) + "</w:rPr>"
        var xml = "<w:p><w:pPr>\(pPr)</w:pPr>"
        // To-do items: the box is text, as Word users type it (☐ to do, ☑ done).
        if format.list == .task {
            xml += "<w:r><w:rPr>\(runProperties(first, base: base))</w:rPr><w:t xml:space=\"preserve\">\(format.checked == true ? "☑" : "☐")\t</w:t></w:r>"
        }
        for object in anchors { xml += "<w:r>" + drawing(object) + "</w:r>" }
        for run in runs where !run.text.isEmpty {
            let r = "<w:r><w:rPr>\(runProperties(run.style, base: base))</w:rPr>\(Writer.textXML(run.text))</w:r>"
            let lower = run.style.link?.lowercased() ?? ""
            if let link = run.style.link, lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:") {
                let id = relationship("hyperlink", link, external: true)
                xml += "<w:hyperlink r:id=\"\(id)\">\(r)</w:hyperlink>"
            } else {
                xml += r
            }
        }
        return xml + "</w:p>"
    }

    static func textXML(_ text: String) -> String {
        var xml = "", buffer = ""
        func flush() { if !buffer.isEmpty { xml += "<w:t xml:space=\"preserve\">\(xmlEscape(buffer))</w:t>"; buffer = "" } }
        for c in text {
            switch c {
            case "\t": flush(); xml += "<w:tab/>"
            case "\u{2028}", "\u{2029}", "\r": flush(); xml += "<w:br/>"
            case "\u{0C}": flush(); xml += "<w:br w:type=\"page\"/>"
            case "\u{00AD}": flush(); xml += "<w:softHyphen/>"
            case "\u{2011}": flush(); xml += "<w:noBreakHyphen/>"
            default: buffer.append(c)
            }
        }
        flush()
        return xml
    }

    // MARK: Tables

    mutating func table(_ table: CanvasTable, alignment: TextAlignment) -> String {
        var xml = "<w:tbl><w:tblPr><w:tblW w:w=\"\(Writer.twips(table.width))\" w:type=\"dxa\"/>"
        if alignment == .center { xml += "<w:jc w:val=\"center\"/>" } else if alignment == .trailing { xml += "<w:jc w:val=\"right\"/>" }
        if table.borderWidth > 0 {
            let sz = max(2, min(96, Int((table.borderWidth * 8).rounded())))
            let color = Writer.hex(table.borderColor) ?? "9CA3AF"
            xml += "<w:tblBorders>" + ["top", "left", "bottom", "right", "insideH", "insideV"].map {
                "<w:\($0) w:val=\"single\" w:sz=\"\(sz)\" w:space=\"0\" w:color=\"\(color)\"/>"
            }.joined() + "</w:tblBorders>"
        }
        xml += "<w:tblLayout w:type=\"fixed\"/><w:tblLook w:val=\"04A0\" w:firstRow=\"1\" w:lastRow=\"0\" w:firstColumn=\"1\" w:lastColumn=\"0\" w:noHBand=\"0\" w:noVBand=\"1\"/></w:tblPr>"
        xml += "<w:tblGrid>" + table.columnWidths.map { "<w:gridCol w:w=\"\(Writer.twips($0))\"/>" }.joined() + "</w:tblGrid>"
        for row in 0..<table.rowCount {
            let header = table.headerRow && row == 0
            xml += "<w:tr><w:trPr><w:trHeight w:val=\"\(Writer.twips(table.rowHeights[row]))\" w:hRule=\"atLeast\"/>" + (header ? "<w:tblHeader/>" : "") + "</w:trPr>"
            for column in 0..<table.columnCount {
                let cell = table.cells[row][column]
                xml += "<w:tc><w:tcPr><w:tcW w:w=\"\(Writer.twips(table.columnWidths[column]))\" w:type=\"dxa\"/>"
                if let fill = Writer.hex(cell.background) ?? (header ? "F3F4F6" : nil) { xml += "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"\(fill)\"/>" }
                xml += "</w:tcPr>"
                var base = options.cellBase
                if header { base.bold = true }
                let paragraphs = Writer.paragraphs(cell.text.runs + [TextRun("\n", style: cell.text.runs.last?.style ?? .init())])
                if paragraphs.isEmpty { xml += "<w:p/>" }
                for p in paragraphs { xml += paragraph(p.runs, numID: nil, anchors: [], base: base, inCell: true) }
                xml += "</w:tc>"
            }
            xml += "</w:tr>"
        }
        return xml + "</w:tbl>"
    }

    // MARK: Pictures

    mutating func drawing(_ object: DocxObject) -> String {
        guard case .image(let image) = object.kind else { return "" }
        let ext = image.mediaType == "image/jpeg" ? "jpeg" : image.mediaType == "image/gif" ? "gif" : "png"
        let name = "image\(media.count + 1).\(ext)"
        media.append((name, image.data))
        let rid = relationship("image", "media/" + name)
        let id = nextDrawing
        nextDrawing += 1
        let cx = Writer.emu(max(1, image.width)), cy = Writer.emu(max(1, image.height))
        let graphic = "<wp:docPr id=\"\(id)\" name=\"Imagem \(id)\"/><wp:cNvGraphicFramePr><a:graphicFrameLocks noChangeAspect=\"1\"/></wp:cNvGraphicFramePr>"
            + "<a:graphic><a:graphicData uri=\"http://schemas.openxmlformats.org/drawingml/2006/picture\"><pic:pic>"
            + "<pic:nvPicPr><pic:cNvPr id=\"\(id)\" name=\"\(name)\"/><pic:cNvPicPr/></pic:nvPicPr>"
            + "<pic:blipFill><a:blip r:embed=\"\(rid)\"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>"
            + "<pic:spPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"\(cx)\" cy=\"\(cy)\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom></pic:spPr>"
            + "</pic:pic></a:graphicData></a:graphic>"
        switch object.placement {
        case .inline:
            return "<w:drawing><wp:inline distT=\"0\" distB=\"0\" distL=\"0\" distR=\"0\"><wp:extent cx=\"\(cx)\" cy=\"\(cy)\"/>"
                + "<wp:effectExtent l=\"0\" t=\"0\" r=\"0\" b=\"0\"/>" + graphic + "</wp:inline></w:drawing>"
        case .floating(let x, let xFrom, let y, let yFrom, let wrap):
            let h = xFrom == .page ? "page" : "margin"
            let v = yFrom == .page ? "page" : yFrom == .margin ? "margin" : "paragraph"
            let wrapXML: String
            switch wrap {
            case .none: wrapXML = "<wp:wrapNone/>"
            case .topAndBottom: wrapXML = "<wp:wrapTopAndBottom/>"
            default: wrapXML = "<wp:wrapSquare wrapText=\"bothSides\"/>"
            }
            let pad = Writer.emu(6)
            return "<w:drawing><wp:anchor distT=\"\(pad)\" distB=\"\(pad)\" distL=\"\(pad)\" distR=\"\(pad)\" simplePos=\"0\" relativeHeight=\"\(id + 1000)\" "
                + "behindDoc=\"0\" locked=\"0\" layoutInCell=\"1\" allowOverlap=\"1\"><wp:simplePos x=\"0\" y=\"0\"/>"
                + "<wp:positionH relativeFrom=\"\(h)\"><wp:posOffset>\(Writer.emu(x))</wp:posOffset></wp:positionH>"
                + "<wp:positionV relativeFrom=\"\(v)\"><wp:posOffset>\(Writer.emu(y))</wp:posOffset></wp:positionV>"
                + "<wp:extent cx=\"\(cx)\" cy=\"\(cy)\"/><wp:effectExtent l=\"0\" t=\"0\" r=\"0\" b=\"0\"/>" + wrapXML + graphic + "</wp:anchor></w:drawing>"
        }
    }

    // MARK: Page

    mutating func bandXML(_ root: String, _ band: DocxBand?, numbers: PageNumbering?) -> String {
        var xml = Writer.declaration + "<w:\(root) \(Writer.namespaces)>"
        if let band {
            let lines = band.text.isEmpty ? [] : band.text.components(separatedBy: "\n")
            let align = jc(band.alignment == .center ? .center : band.alignment == .trailing ? .trailing : .leading)
            if let image = band.image {
                var picture = image
                // A letterhead picture fits the band's height.
                let scale = min(1, max(12, band.height - 6) / max(1, picture.height))
                picture.width *= scale; picture.height *= scale
                xml += "<w:p><w:pPr>\(align)</w:pPr><w:r>" + drawing(DocxObject(kind: .image(picture), placement: .inline(.leading), offset: 0)) + "</w:r></w:p>"
            }
            for line in lines {
                xml += "<w:p><w:pPr>\(align)</w:pPr><w:r><w:rPr><w:sz w:val=\"20\"/></w:rPr>\(Writer.textXML(line))</w:r></w:p>"
            }
        }
        if let numbers {
            let align = jc(numbers.alignment == .center ? .center : numbers.alignment == .trailing ? .trailing : .leading)
            let half = max(2, Int((numbers.fontSize * 2).rounded()))
            func text(_ t: String) -> String { "<w:r><w:rPr><w:sz w:val=\"\(half)\"/></w:rPr><w:t xml:space=\"preserve\">\(xmlEscape(t))</w:t></w:r>" }
            func field(_ name: String) -> String {
                "<w:r><w:rPr><w:sz w:val=\"\(half)\"/></w:rPr><w:fldChar w:fldCharType=\"begin\"/></w:r><w:r><w:rPr><w:sz w:val=\"\(half)\"/></w:rPr><w:instrText xml:space=\"preserve\"> \(name) </w:instrText></w:r>"
                    + "<w:r><w:rPr><w:sz w:val=\"\(half)\"/></w:rPr><w:fldChar w:fldCharType=\"separate\"/></w:r>\(text("1"))<w:r><w:rPr><w:sz w:val=\"\(half)\"/></w:rPr><w:fldChar w:fldCharType=\"end\"/></w:r>"
            }
            var p = "<w:p><w:pPr>\(align)</w:pPr>"
            switch numbers.format {
            case .number: p += field("PAGE")
            case .pageOfTotal: p += text("Página ") + field("PAGE") + text(" de ") + field("NUMPAGES")
            case .dashes: p += text("– ") + field("PAGE") + text(" –")
            }
            xml += p + "</w:p>"
        }
        if band == nil && numbers == nil { xml += "<w:p/>" }
        return xml + "</w:\(root)>"
    }

    func sectPr(_ page: DocxPage, header: String?, footer: String?, firstHeader: String?, firstFooter: String?) -> String {
        var xml = "<w:sectPr>"
        if let header { xml += "<w:headerReference w:type=\"default\" r:id=\"\(header)\"/>" }
        if let firstHeader { xml += "<w:headerReference w:type=\"first\" r:id=\"\(firstHeader)\"/>" }
        if let footer { xml += "<w:footerReference w:type=\"default\" r:id=\"\(footer)\"/>" }
        if let firstFooter { xml += "<w:footerReference w:type=\"first\" r:id=\"\(firstFooter)\"/>" }
        let w = Writer.twips(page.size.width), h = Writer.twips(page.size.height)
        xml += "<w:pgSz w:w=\"\(w)\" w:h=\"\(h)\"" + (w > h ? " w:orient=\"landscape\"" : "") + "/>"
        let m = page.margins
        // The bands' text sits halfway between the paper's edge and the text area.
        let headerDistance = Writer.twips(max(12, min(36, m.top / 2))), footerDistance = Writer.twips(max(12, min(36, m.bottom / 2)))
        xml += "<w:pgMar w:top=\"\(Writer.twips(m.top))\" w:right=\"\(Writer.twips(m.right))\" w:bottom=\"\(Writer.twips(m.bottom))\" w:left=\"\(Writer.twips(m.left))\" "
            + "w:header=\"\(headerDistance)\" w:footer=\"\(footerDistance)\" w:gutter=\"0\"/>"
        if let numbers = page.pageNumbers, numbers.startAt != 1 { xml += "<w:pgNumType w:start=\"\(numbers.startAt)\"/>" }
        if firstHeader != nil || firstFooter != nil { xml += "<w:titlePg/>" }
        return xml + "</w:sectPr>"
    }
}
