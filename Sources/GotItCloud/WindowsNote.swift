import Foundation
import GotItDomain
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// A note in Got It! for Windows' format ("gotit-windows/1", app/model.py there), the format of the
/// cloud folder, and the note of this app (`CanvasDocument`), each turned into the other.
///
/// The two editors are not the same: Windows keeps the note's main text as one HTML text over the
/// pages, the iPhone as text boxes linked page to page; Windows keeps handwriting as point lists,
/// the iPhone as PencilKit drawings. So:
///
/// - Windows → iPhone gives the note without its main text and handwriting (`Imported.document`),
///   plus the text (`Imported.story`) and the strokes of each page, which the app lays out
///   (TextKit) and draws (PencilKit). `Imported.flattened()` puts the whole text in one box, for
///   tests and as a fallback.
/// - iPhone → Windows writes everything Windows shows, and keeps a copy of the iPhone's own note
///   under "ios" with a check of the rest: back on an iPhone or iPad, if Windows did not change
///   the note, the copy is used as it is (nothing lost between Apple devices); if it did, the
///   note is converted from what Windows wrote.
public enum WindowsNote {
    public typealias JSON = [String: Any]
    public static let format = "gotit-windows/1"
    static let nativeKey = "ios"
    /// Changes Windows makes without changing the content (renaming, saving again) that must not
    /// throw away the iPhone's copy: they are applied to it instead.
    static let checkIgnores: Set<String> = [nativeKey, "title", "updatedAt", "revision", "createdAt", "source"]

    /// The kind of media an asset is, as the note uses it (to know its type before the file arrives).
    public enum MediaKind: String, Sendable { case image, pdf, audio, video, sticker, background, band }

    /// One stroke of handwriting, as Windows keeps it: page coordinates in points and the pen's pressure.
    public struct Stroke: Equatable, Sendable {
        public var id: String
        public var tool: String
        public var color: String
        public var width: Double
        public var points: [CanvasPoint]
        public var pressures: [Double]
        public init(id: String = UUID().uuidString.lowercased(), tool: String = "pen", color: String = "#1F2933", width: Double = 2,
                    points: [CanvasPoint], pressures: [Double] = []) {
            self.id = id; self.tool = tool; self.color = color; self.width = width; self.points = points; self.pressures = pressures
        }
    }

    public struct Imported: Sendable {
        /// The note without the main text and the handwriting (or the whole note, when `native`).
        public var document: CanvasDocument
        /// The main text, its pictures and tables; nil when `native` or when there is none.
        public var story: QtHTML.Content?
        /// The font of the main text (Windows' body font).
        public var storyStyle: BlockStyle
        /// Handwriting of each page.
        public var strokes: [UUID: [Stroke]]
        /// The iPhone's own copy was used: nothing to lay out or draw.
        public var native: Bool
        /// Media the note uses and what each one is.
        public var media: [String: MediaKind]
        /// What Windows had that this app does not show (told to the person once).
        public var losses: Set<Loss>
        /// Emoji stickers, by block: the block holds the character until the app draws it as a picture.
        public var emojis: [UUID: String] = [:]
        /// Pages with a PDF page under them (Windows' "PDF para anotar"): the app draws it as the page's background.
        public var backgrounds: [UUID: PDFPage] = [:]
        /// Header or footer whose picture is a PDF (first page): the app draws it as the band's picture.
        public var bandPDFs: [BandPlace: String] = [:]

        /// The note with the whole main text in one box on the first page (no layout).
        public func flattened() -> CanvasDocument {
            guard let story, !story.runs.isEmpty else { return document }
            var doc = document
            let area = doc.canvas.textArea
            var block = CanvasBlock(order: (doc.blocks.map(\.order).max() ?? -1) + 1,
                                    layout: .init(mode: .absolute, frame: .init(x: area.x, y: area.y, width: area.width, height: area.height)),
                                    style: storyStyle, content: .text(RichText(runs: story.runs)), pageID: doc.pages.first?.id)
            block.textFlowID = block.id
            doc.blocks.append(block)
            return doc
        }
    }

    public enum Loss: String, Sendable, CaseIterable {
        case pageBackgrounds, groups, mathCells, headerPDF, unknownObjects
        public var text: String {
            switch self {
            case .pageBackgrounds: "Páginas de PDF usadas como fundo no Windows não aparecem no iPhone."
            case .groups: "Objetos agrupados no Windows vêm separados."
            case .mathCells: "Contas no quadriculado vêm como caixas de texto."
            case .headerPDF: "PDF no cabeçalho ou rodapé não aparece no iPhone."
            case .unknownObjects: "Alguns objetos do Windows não têm equivalente no iPhone."
            }
        }
    }

    public enum Failure: Error, Equatable { case notANote, badID }

    public enum BandPlace: String, Codable, Sendable { case header, footer }

    /// A page of a PDF of the library.
    public struct PDFPage: Codable, Equatable, Hashable, Sendable {
        public var hash: String
        public var page: Int
        public init(hash: String, page: Int) { self.hash = hash; self.page = page }
    }

    // What a picture drawn on the iPhone stands for in Windows, kept as a derivative of its asset
    // (so it survives in the database and goes back to Windows as it came):
    //   "pdf-page:<n>"  the picture is page n of the PDF `hash` (page backgrounds, header and footer)
    //   "emoji:<text>"  the picture is the emoji <text> (stickers); its hash is the text's SHA-256
    public static let pdfPageRole = "pdf-page:", emojiRole = "emoji:"

    public static func pdfDerivative(_ pdf: PDFPage, byteCount: Int64) -> AssetDerivative {
        AssetDerivative(role: pdfPageRole + String(pdf.page), hash: pdf.hash, mediaType: "application/pdf", byteCount: byteCount)
    }

    public static func emojiDerivative(_ emoji: String) -> AssetDerivative {
        let bytes = Data(emoji.utf8)
        return AssetDerivative(role: emojiRole + emoji, hash: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
                               mediaType: "text/plain", byteCount: Int64(bytes.count))
    }

    public static func pdfPage(of asset: Asset?) -> PDFPage? {
        guard let d = asset?.derivatives.first(where: { $0.role.hasPrefix(pdfPageRole) }), let n = Int(d.role.dropFirst(pdfPageRole.count)), n >= 0 else { return nil }
        return PDFPage(hash: d.hash, page: n)
    }

    public static func emoji(of asset: Asset?) -> String? {
        guard let d = asset?.derivatives.first(where: { $0.role.hasPrefix(emojiRole) }) else { return nil }
        let text = String(d.role.dropFirst(emojiRole.count))
        return text.isEmpty ? nil : text
    }

    /// Files a note needs besides its assets: the PDFs its pictures stand for (not the emoji, which are text).
    public static func derivedMedia(_ document: CanvasDocument) -> Set<String> {
        Set(document.assets.compactMap { pdfPage(of: $0)?.hash })
    }

    // MARK: - Windows → iPhone

    /// `asset` gives the stored description of a media file (type and size); missing ones get a
    /// description from what the note uses them for.
    public static func importing(_ doc: JSON, asset: (String, MediaKind) -> Asset? = { _, _ in nil }) throws -> Imported {
        guard let idText = doc["id"] as? String, let noteID = UUID(uuidString: idText) else { throw Failure.badID }
        if let native = nativeCopy(doc, noteID: noteID) {
            var media: [String: MediaKind] = [:]
            for a in native.assets { media[a.hash] = .image }
            return Imported(document: native, story: nil, storyStyle: .init(), strokes: [:], native: true, media: media, losses: [])
        }
        var converter = ImportConverter(doc: doc, noteID: noteID)
        return try converter.run(asset: asset)
    }

    /// The iPhone's copy, when Windows has not changed the note since it was written.
    static func nativeCopy(_ doc: JSON, noteID: UUID) -> CanvasDocument? {
        guard let box = doc[nativeKey] as? JSON, (box["v"] as? NSNumber)?.intValue == 1,
              let check = box["check"] as? String, let payload = box["doc"] as? String,
              check == contentCheck(doc), let data = Data(base64Encoded: payload),
              var native = try? JSONDecoder().decode(CanvasDocument.self, from: data), native.id == noteID else { return nil }
        if let title = doc["title"] as? String { native.title = title }
        if let updated = (doc["updatedAt"] as? String).flatMap(ISODates.parse) { native.updatedAt = updated }
        if let created = (doc["createdAt"] as? String).flatMap(ISODates.parse) { native.createdAt = created }
        return native
    }

    /// SHA-256 of the note without the iPhone's copy and the fields in `checkIgnores`.
    static func contentCheck(_ doc: JSON) -> String {
        var rest = doc
        for key in checkIgnores { rest.removeValue(forKey: key) }
        var out = ""
        CanonicalJSON.write(rest, into: &out)
        return SHA256.hash(data: Data(out.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - iPhone → Windows

    /// The note as Windows keeps it. `strokes`: handwriting of each page (from the page drawings);
    /// `duration` gives an audio's length in seconds, when known.
    public static func exporting(_ document: CanvasDocument, strokes: [UUID: [Stroke]] = [:]) -> JSON {
        var doc = ExportConverter(document: document, strokes: strokes).run()
        if let data = try? JSONEncoder().encode(document) {
            doc[nativeKey] = ["v": 1, "check": contentCheck(doc), "doc": data.base64EncodedString()] as JSON
        }
        return doc
    }

    /// Ids as Windows writes them (lower case), so the same note keeps one file in the cloud.
    public static func id(_ uuid: UUID) -> String { uuid.uuidString.lowercased() }
}

// MARK: - Dates

public enum ISODates {
    /// "2026-12-15T18:44:00.123Z", as Windows writes them (`model.now_iso`).
    public static func string(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: date)
    }
    public static func parse(_ text: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: text) { return d }
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: text) { return d }
        // Python's isoformat without a zone or with "+00:00" and microseconds.
        let trimmed = text.replacingOccurrences(of: "+00:00", with: "Z")
        f.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")
        if let d = f.date(from: trimmed.hasSuffix("Z") ? String(trimmed.dropLast()) : trimmed) { return d }
        f.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate]
        return f.date(from: trimmed.hasSuffix("Z") ? String(trimmed.dropLast()) : trimmed)
    }
}

// MARK: - Canonical JSON (for the check)

enum CanonicalJSON {
    /// Sorted keys; numbers rounded to thousandths (Windows and the iPhone print floats differently);
    /// booleans as 1 and 0 (a change from one to the other is still a change of the text).
    static func write(_ value: Any?, into out: inout String) {
        switch value {
        case nil, is NSNull: out += "null"
        case let s as String: string(s, into: &out)
        case let n as NSNumber: number(n.doubleValue, into: &out)
        case let b as Bool: out += b ? "1" : "0"
        case let i as Int: number(Double(i), into: &out)
        case let d as Double: number(d, into: &out)
        case let a as [Any]:
            out += "["
            for (i, v) in a.enumerated() { if i > 0 { out += "," }; write(v, into: &out) }
            out += "]"
        case let o as [String: Any]:
            out += "{"
            for (i, key) in o.keys.sorted().enumerated() {
                if i > 0 { out += "," }
                string(key, into: &out); out += ":"; write(o[key], into: &out)
            }
            out += "}"
        default: out += "?"
        }
    }

    static func number(_ d: Double, into out: inout String) {
        guard d.isFinite else { out += "0"; return }
        let r = (d * 1000).rounded() / 1000
        if r == r.rounded(), abs(r) < 1e15 { out += String(Int64(r)) } else { out += String(format: "%.3f", r) }
    }

    static func string(_ s: String, into out: inout String) {
        out += "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case _ where u.value < 0x20: out += String(format: "\\u%04x", u.value)
            default: out.unicodeScalars.append(u)
            }
        }
        out += "\""
    }
}

// MARK: - JSON reading helpers

extension Dictionary where Key == String, Value == Any {
    func str(_ key: String) -> String? { self[key] as? String }
    func num(_ key: String) -> Double? {
        if let n = self[key] as? NSNumber { let d = n.doubleValue; return d.isFinite ? d : nil }
        if let d = self[key] as? Double { return d.isFinite ? d : nil }
        if let i = self[key] as? Int { return Double(i) }
        return nil
    }
    func bool(_ key: String) -> Bool? {
        if let b = self[key] as? Bool { return b }
        if let n = self[key] as? NSNumber { return n.boolValue }
        return nil
    }
    func obj(_ key: String) -> [String: Any]? { self[key] as? [String: Any] }
    func list(_ key: String) -> [Any]? { self[key] as? [Any] }
}

/// A digest of the library (`<sha256>` in lower-case hex).
func isDigest(_ value: String?) -> Bool {
    guard let value, value.count == 64 else { return false }
    return value.allSatisfy { $0.isHexDigit && !$0.isUppercase }
}

// MARK: - Import

private struct ImportConverter {
    let doc: WindowsNote.JSON
    let noteID: UUID
    var media: [String: WindowsNote.MediaKind] = [:]
    var losses: Set<WindowsNote.Loss> = []
    var emojis: [UUID: String] = [:]
    var backgrounds: [UUID: WindowsNote.PDFPage] = [:]
    var bandPDFs: [WindowsNote.BandPlace: String] = [:]
    var order = 0
    /// Windows ids → iPhone ids (blocks whose id is not a UUID get a new one).
    var ids: [String: UUID] = [:]

    init(doc: WindowsNote.JSON, noteID: UUID) { self.doc = doc; self.noteID = noteID }

    mutating func uuid(_ text: String?) -> UUID {
        guard let text else { return UUID() }
        if let known = ids[text.lowercased()] { return known }
        let id = UUID(uuidString: text) ?? UUID()
        ids[text.lowercased()] = id
        return id
    }

    mutating func run(asset: (String, WindowsNote.MediaKind) -> Asset?) throws -> WindowsNote.Imported {
        let kind: DocumentKind = doc.str("kind") == "web" ? .web : .note
        let created = doc.str("createdAt").flatMap(ISODates.parse) ?? Date(timeIntervalSince1970: 0)
        var note = CanvasDocument(id: noteID, title: doc.str("title") ?? "", now: created, kind: kind, canvas: canvas())
        note.updatedAt = doc.str("updatedAt").flatMap(ISODates.parse) ?? created
        note.revision = Int64(doc.num("revision") ?? 0)
        // Pages.
        let pageList = (doc.list("pages") ?? []).compactMap { $0 as? WindowsNote.JSON }
        var pages: [CanvasPage] = []
        for (index, page) in pageList.enumerated() {
            let id = index == 0 && page.str("id")?.lowercased() == WindowsNote.id(noteID) ? noteID : uuid(page.str("id"))
            if pages.contains(where: { $0.id == id }) { continue }
            if let bg = page.obj("background"), isDigest(bg.str("asset")), let hash = bg.str("asset") {
                backgrounds[id] = WindowsNote.PDFPage(hash: hash, page: max(0, Int(bg.num("page") ?? 0)))
                media[hash] = .pdf
            }
            pages.append(CanvasPage(id: id, title: "Página \(pages.count + 1)"))
        }
        if pages.isEmpty { pages = [CanvasPage(id: noteID, title: "Página 1")] }
        note.pages = pages
        let firstPage = pages[0].id
        // Bands' pictures.
        for band in [note.canvas.header, note.canvas.footer].compactMap({ $0 }) { if let image = band.image { media[image] = .band } }
        // Objects.
        let blocks = (doc.list("blocks") ?? []).compactMap { $0 as? WindowsNote.JSON }
        for b in blocks.sorted(by: { ($0.num("z") ?? 0) < ($1.num("z") ?? 0) }) {
            note.blocks += block(b, page: b.str("pageID").map { uuid($0) }.flatMap { id in pages.contains { $0.id == id } ? id : nil } ?? firstPage)
        }
        // Connectors.
        let known = Set(note.blocks.map(\.id))
        for r in (doc.list("relations") ?? []).compactMap({ $0 as? WindowsNote.JSON }) {
            guard let s = r.str("sourceID"), let t = r.str("targetID") else { continue }
            let source = uuid(s), target = uuid(t)
            guard known.contains(source), known.contains(target) else { continue }
            let st = r.obj("style") ?? [:]
            let style = ConnectorStyle(color: color(st.str("color")) ?? "#334155", width: st.num("width") ?? 2,
                                       arrowAtEnd: st.bool("arrowAtEnd") ?? true,
                                       routing: st.str("routing") == "orthogonal" ? .orthogonal : .straight,
                                       dash: dash(st.str("lineDash")))
            note.relations.append(BlockRelation(id: uuid(r.str("id")), sourceID: source, targetID: target, kind: .connector, style: style))
        }
        // Strokes.
        var strokes: [UUID: [WindowsNote.Stroke]] = [:]
        for s in (doc.list("strokes") ?? []).compactMap({ $0 as? WindowsNote.JSON }) {
            let page = s.str("pageID").map { uuid($0) }.flatMap { id in pages.contains { $0.id == id } ? id : nil } ?? firstPage
            var points: [CanvasPoint] = [], pressures: [Double] = []
            for p in (s.list("points") ?? []) {
                guard let xyz = p as? [Any], xyz.count >= 2, let x = number(xyz[0]), let y = number(xyz[1]) else { continue }
                points.append(.init(x: x, y: y))
                pressures.append(xyz.count > 2 ? number(xyz[2]) ?? 0.5 : 0.5)
            }
            guard !points.isEmpty else { continue }
            strokes[page, default: []].append(.init(id: s.str("id") ?? UUID().uuidString.lowercased(), tool: s.str("tool") ?? "pen",
                                                    color: color(s.str("color")) ?? "#1F2933", width: s.num("width") ?? 2,
                                                    points: points, pressures: pressures))
        }
        // The main text.
        let story = doc.obj("story") ?? [:]
        var content: QtHTML.Content?
        if let html = story.str("html"), !html.isEmpty { content = QtHTML.read(html) }
        else if let text = story.str("text"), !text.isEmpty { content = QtHTML.plain(text) }
        var storyStyle = BlockStyle()
        if let content {
            storyStyle = content.base
            for object in content.objects { if case .image(let hash, _, _) = object.kind { media[hash] = .image } }
        }
        // Media descriptions.
        var registered = Set<String>()
        for (hash, kind) in media.sorted(by: { $0.key < $1.key }) where registered.insert(hash).inserted {
            note.assets.append(asset(hash, kind) ?? Asset(hash: hash, mediaType: Self.mediaType(kind), byteCount: 0))
        }
        return .init(document: note, story: content.flatMap { $0.runs.isEmpty && $0.objects.isEmpty ? nil : $0 }, storyStyle: storyStyle,
                     strokes: strokes, native: false, media: media, losses: losses,
                     emojis: emojis, backgrounds: backgrounds, bandPDFs: bandPDFs)
    }

    static func mediaType(_ kind: WindowsNote.MediaKind) -> String {
        switch kind {
        case .pdf: "application/pdf"
        case .audio: "audio/mp4"
        case .video: "video/mp4"
        default: "image/png"
        }
    }

    func number(_ any: Any) -> Double? {
        if let n = any as? NSNumber { let d = n.doubleValue; return d.isFinite ? d : nil }
        if let d = any as? Double { return d.isFinite ? d : nil }
        if let i = any as? Int { return Double(i) }
        return nil
    }

    func color(_ value: String?) -> String? {
        guard let value, value.hasPrefix("#") else { return nil }
        let hex = value.dropFirst()
        guard hex.allSatisfy(\.isHexDigit), hex.count == 6 || hex.count == 8 else { return nil }
        return "#" + hex.uppercased()
    }

    func dash(_ value: String?) -> LineDash? {
        switch value { case "dashed": .dashed; case "dotted": .dotted; default: nil }
    }

    mutating func canvas() -> CanvasSettings {
        let c = doc.obj("canvas") ?? [:]
        var settings = CanvasSettings()
        if let size = c.obj("size"), let w = size.num("width"), let h = size.num("height"), w > 0, h > 0 {
            settings.size = CanvasSize(width: w, height: h)
        }
        switch c.str("displayUnit") {
        case "inches": settings.displayUnit = .inches
        case "pixels": settings.displayUnit = .pixels
        default: settings.displayUnit = .centimeters
        }
        if let m = c.obj("margins") {
            settings.margins = PageMargins(top: m.num("top") ?? 72, bottom: m.num("bottom") ?? 72, left: m.num("left") ?? 85, right: m.num("right") ?? 85)
        } else {
            settings.margins = .word
        }
        settings.header = band(c.obj("header"), .header)
        settings.footer = band(c.obj("footer"), .footer)
        if let n = c.obj("pageNumbers") {
            let format: PageNumbering.Format
            switch n.str("format") {
            case "page_of", "slash": format = .pageOfTotal
            case "dash": format = .dashes
            default: format = .number
            }
            settings.pageNumbers = PageNumbering(place: n.str("position") == "header" ? .header : .footer,
                                                 alignment: BandAlignment(rawValue: n.str("alignment") ?? "") ?? .center,
                                                 format: format, startAt: Int(n.num("start") ?? 1), skipFirstPage: n.bool("skipFirst") ?? false,
                                                 size: n.num("size"))
        }
        if let p = c.obj("paper") {
            let spacing = p.num("spacing") ?? PaperStyle.notebookLine
            switch p.str("kind") {
            case "ruled": settings.paper = PaperStyle(kind: .notebook, size: spacing)
            case "grid": settings.paper = PaperStyle(kind: .grid, size: spacing)
            case "checker": settings.paper = PaperStyle(kind: .checker, size: spacing)
            default: settings.paper = nil
            }
        }
        if c.bool("simpleNote") == true { settings.simpleNote = true }
        settings.recognizeDiagrams = c.bool("recognizeDiagrams") ?? true
        settings.solveEquations = c.bool("solveEquations") ?? true
        return settings
    }

    mutating func band(_ b: WindowsNote.JSON?, _ place: WindowsNote.BandPlace) -> PageBand? {
        guard let b else { return nil }
        let text = (b.str("text") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let image = isDigest(b.str("image")) ? b.str("image") : nil
        if image == nil, isDigest(b.str("pdf")), let pdf = b.str("pdf") { bandPDFs[place] = pdf; media[pdf] = .pdf }
        guard !text.isEmpty || image != nil || bandPDFs[place] != nil else { return nil }
        return PageBand(height: b.num("height") ?? 36, text: String(text.prefix(500)), image: image,
                        alignment: BandAlignment(rawValue: b.str("alignment") ?? "") ?? .center)
    }

    mutating func nextOrder() -> Int { defer { order += 1 }; return order }

    /// One Windows object → the iPhone's block(s) (a shape and the text inside it are two blocks).
    mutating func block(_ b: WindowsNote.JSON, page: UUID) -> [CanvasBlock] {
        let f = b.obj("frame") ?? [:]
        let frame = LogicalRect(x: f.num("x") ?? 0, y: f.num("y") ?? 0, width: max(1, f.num("width") ?? 160), height: max(0, f.num("height") ?? 80))
        let rotation = (b.num("rotation") ?? 0) * .pi / 180
        let z = Int(b.num("z") ?? 0)
        var presentation = ObjectPresentation(rotationRadians: rotation)
        if let group = b.str("group"), !group.isEmpty { presentation.group = uuid(group) }
        if b.bool("wrap") == false { presentation.wrap = .none }
        let id = uuid(b.str("id"))
        func make(_ content: BlockContent, style: BlockStyle = .init(), frame: LogicalRect = frame) -> CanvasBlock {
            CanvasBlock(id: id, order: nextOrder(), layout: .init(mode: .absolute, frame: frame, zIndex: z), style: style,
                        content: content, presentation: presentation, pageID: page)
        }
        func reference(_ kind: WindowsNote.MediaKind) -> AssetReference? {
            guard isDigest(b.str("asset")), let hash = b.str("asset") else { return nil }
            media[hash] = kind
            let caption = b.str("caption").flatMap { $0.isEmpty ? nil : $0 }
            return AssetReference(hash: hash, caption: caption)
        }
        switch b.str("kind") {
        case "text":
            let (rich, style) = text(b)
            return [make(.text(rich), style: style)]
        case "table":
            return [make(.table(table(b, frame: frame)), style: textStyle(b))]
        case "shape":
            let kind = ShapeKind(rawValue: b.str("shape") ?? "rectangle").flatMap { ShapeKind.closedMasks.contains($0) ? $0 : nil } ?? .rectangle
            var vertices: [CanvasPoint]?
            if let v = b.list("vertices") as? [[Any]], v.count == 3 {
                let points = v.compactMap { p -> CanvasPoint? in
                    guard p.count >= 2, let x = number(p[0]), let y = number(p[1]) else { return nil }
                    return CanvasPoint(x: x, y: y)
                }
                if points.count == 3 { vertices = points }
            }
            let shape = Shape(kind: kind, stroke: color(b.str("stroke")) ?? "#1F2933", fill: color(b.str("fill")),
                              lineWidth: b.num("lineWidth") ?? 2, vertices: vertices, dash: dash(b.str("lineDash")))
            let parent = make(.shape(shape))
            return [parent] + child(of: parent, b, inset: LogicalRect(x: 8, y: 8, width: frame.width - 16, height: frame.height - 16))
        case "sticky":
            let shape = Shape(kind: .stickyNote, stroke: "#00000000", fill: color(b.str("fill")) ?? "#FFF27A", lineWidth: 0)
            presentation.wrap = b.bool("wrap") == true ? .bounds : .none
            let parent = make(.shape(shape))
            return [parent] + child(of: parent, b, inset: LogicalRect(x: 14, y: 30, width: frame.width - 28, height: frame.height - 44))
        case "transcript":
            var shape = Shape(kind: .transcript, stroke: "#C7CFDB", fill: "#F5F7FB", lineWidth: 1)
            var open = frame
            if let fold = b.obj("folded"), let e = fold.obj("expanded"), let s = fold.obj("folded") {
                let expanded = LogicalRect(x: e.num("x") ?? frame.x, y: e.num("y") ?? frame.y, width: e.num("width") ?? 240, height: e.num("height") ?? 120)
                shape.folded = FoldedCard(expanded: expanded,
                                          folded: LogicalRect(x: s.num("x") ?? frame.x, y: s.num("y") ?? frame.y, width: s.num("width") ?? 68, height: s.num("height") ?? 68))
                open = expanded
            }
            presentation.wrap = .none
            let parent = make(.shape(shape))
            return [parent] + child(of: parent, b, inset: LogicalRect(x: 12, y: 34, width: open.width - 24, height: open.height - 46))
        case "line":
            let pts = (b.list("points") as? [[Any]] ?? []).compactMap { p -> CanvasPoint? in
                guard p.count >= 2, let x = number(p[0]), let y = number(p[1]) else { return nil }
                return CanvasPoint(x: x, y: y)
            }
            let a = pts.first ?? CanvasPoint(x: 0, y: 0), z2 = pts.count > 1 ? pts[1] : CanvasPoint(x: frame.width, y: frame.height)
            // The iPhone draws a line from its first to its last point, inside the frame's box.
            let minX = min(a.x, z2.x), minY = min(a.y, z2.y)
            let box = LogicalRect(x: frame.x + minX, y: frame.y + minY, width: max(1, abs(z2.x - a.x)), height: max(1, abs(z2.y - a.y)))
            let points = [CanvasPoint(x: a.x - minX, y: a.y - minY), CanvasPoint(x: z2.x - minX, y: z2.y - minY)]
            let strokeColor = color(b.str("stroke")) ?? "#1F2933"
            let width = b.num("lineWidth") ?? 2
            let shape = Shape(kind: b.str("shape") == "arrow" ? .arrow : .line, stroke: strokeColor, lineWidth: width,
                              originalStroke: InkStroke(points: points, color: strokeColor, width: width), dash: dash(b.str("lineDash")))
            presentation.wrap = .none
            presentation.rotationRadians = 0
            return [make(.shape(shape), frame: box)]
        case "calendar":
            presentation.wrap = .none
            return [make(.shape(Shape(kind: .calendar, stroke: "#00000000", fill: "#FFFFFF", lineWidth: 0, date: b.str("date"))))]
        case "sticker":
            if let ref = reference(.sticker) { return [make(.sticker(ref))] }
            if let emoji = b.str("emoji"), !emoji.isEmpty {
                // An emoji sticker: the app draws it as a picture; until then it is its character.
                var style = BlockStyle(fontSize: max(12, min(frame.width, frame.height) * 0.75), alignment: .center)
                style.paragraph = nil
                presentation.wrap = .none
                let block = make(.text(RichText(emoji)), style: style)
                emojis[block.id] = emoji
                return [block]
            }
            return []
        case "image":
            guard let ref = reference(.image) else { return [] }
            if let crop = b.obj("crop"), let x = crop.num("x"), let y = crop.num("y"), let w = crop.num("width"), let h = crop.num("height"), w > 0, h > 0 {
                presentation.imageCrop = LogicalRect(x: x, y: y, width: w, height: h)
            }
            if let mask = b.str("mask"), let kind = ShapeKind(rawValue: mask), ShapeKind.closedMasks.contains(kind) { presentation.imageMask = kind }
            var r = ref
            if b.bool("showCaption") != true { r.caption = ref.caption }
            return [make(.image(r))]
        case "pdf":
            return reference(.pdf).map { [make(.pdf($0))] } ?? []
        case "audio":
            presentation.wrap = .none
            return reference(.audio).map { [make(.audio($0))] } ?? []
        case "video":
            if isDigest(b.str("poster")), let poster = b.str("poster") { media[poster] = .image }
            return reference(.video).map { [make(.video($0))] } ?? []
        case "noteRef":
            // Note cards live on Teias only (the iPhone refuses them elsewhere).
            guard doc.str("kind") == "web" else { losses.insert(.unknownObjects); return [] }
            guard let target = b.str("documentID").flatMap(UUID.init(uuidString:)) else { return [] }
            return [make(.noteReference(NoteReference(documentID: target)))]
        case "cells":
            losses.insert(.mathCells)
            let text = (b.str("text") ?? "") + (b.str("answer") ?? "")
            presentation.wrap = .none
            return [make(.text(RichText(text)), style: BlockStyle(fontName: "Menlo", fontSize: max(10, (b.num("cell") ?? 20) * 0.7)))]
        default:
            losses.insert(.unknownObjects)
            return []
        }
    }

    /// Font, size, colour and alignment given on the object itself.
    func textStyle(_ b: WindowsNote.JSON) -> BlockStyle {
        var style = BlockStyle()
        if let name = b.str("fontName"), !name.isEmpty { style.fontName = name }
        style.fontSize = b.num("fontSize")
        if let fg = color(b.str("foreground")) { style.foreground = fg }
        switch b.str("alignment") {
        case "center": style.alignment = .center
        case "trailing": style.alignment = .trailing
        case "justified": style.alignment = .justified
        default: break
        }
        return style
    }

    /// The object's text (from its HTML, or its plain text) and the style of its box.
    func text(_ b: WindowsNote.JSON) -> (RichText, BlockStyle) {
        var style = textStyle(b)
        var runs: [TextRun]
        if let html = b.str("html"), !html.isEmpty {
            let content = QtHTML.read(html)
            runs = content.runs
            if style.fontName == nil { style.fontName = content.base.fontName }
            if style.fontSize == nil { style.fontSize = content.base.fontSize }
        } else {
            runs = QtHTML.plain(b.str("text") ?? "").runs
        }
        // A box's text does not end with a paragraph mark.
        if var last = runs.popLast() {
            if last.text.hasSuffix("\n") { last.text.removeLast() }
            if !last.text.isEmpty { runs.append(last) }
        }
        return (runs.isEmpty ? RichText("") : RichText(runs: runs), style)
    }

    /// The text inside a shape, post-it or card: a child block.
    mutating func child(of parent: CanvasBlock, _ b: WindowsNote.JSON, inset: LogicalRect) -> [CanvasBlock] {
        let (rich, style) = text(b)
        guard !rich.plainText.isEmpty || b.str("kind") != "shape" else { return [] }
        var frame = inset
        frame.width = max(10, frame.width); frame.height = max(10, frame.height)
        return [CanvasBlock(parentID: parent.id, order: 0, layout: .init(mode: .absolute, frame: frame), style: style, content: .text(rich))]
    }

    func table(_ b: WindowsNote.JSON, frame: LogicalRect) -> CanvasTable {
        var cells: [[TableCell]] = []
        var fractions: [Double]?
        var border = color(b.str("stroke")) ?? "#94A3B8"
        var borderWidth = b.num("lineWidth") ?? 1
        if let html = b.str("html"), !html.isEmpty,
           let found = QtHTML.read(html).objects.first(where: { if case .table = $0.kind { true } else { false } }),
           case .table(let t) = found.kind {
            cells = t.cells; fractions = t.columnFractions; border = t.borderColor; borderWidth = t.borderWidth
        } else if let rows = b.list("cells") as? [[Any]] {
            cells = rows.map { $0.map { TableCell(text: RichText(($0 as? String) ?? "")) } }
        }
        if cells.isEmpty {
            let rows = max(1, Int(b.num("rows") ?? 3)), columns = max(1, Int(b.num("columns") ?? 3))
            cells = Array(repeating: Array(repeating: TableCell(), count: columns), count: rows)
        }
        let columns = cells.map(\.count).max() ?? 1
        cells = cells.map { $0 + Array(repeating: TableCell(), count: columns - $0.count) }
        let width = max(Double(columns) * CanvasTable.minimumColumnWidth, frame.width)
        var table = CanvasTable(rows: cells.count, columns: columns, width: width,
                                rowHeight: max(CanvasTable.minimumRowHeight, frame.height / Double(max(1, cells.count))),
                                headerRow: b.bool("header") ?? (cells.first?.allSatisfy { $0.background?.uppercased() == QtHTML.headerBackground } ?? false),
                                borderColor: border, borderWidth: borderWidth)
        if let fractions, fractions.count == columns {
            table.columnWidths = fractions.map { max(CanvasTable.minimumColumnWidth, $0 * width) }
        }
        table.cells = cells
        return table
    }
}

// MARK: - Export

private struct ExportConverter {
    let document: CanvasDocument
    let strokes: [UUID: [WindowsNote.Stroke]]

    func id(_ uuid: UUID) -> String { WindowsNote.id(uuid) }

    func run() -> WindowsNote.JSON {
        let d = document
        var doc: WindowsNote.JSON = [
            "format": WindowsNote.format, "id": id(d.id), "title": d.title, "kind": d.kind == .web ? "web" : "note",
            "revision": Int(d.revision), "createdAt": ISODates.string(d.createdAt), "updatedAt": ISODates.string(d.updatedAt),
            "canvas": canvas(), "namedStyles": [Any](),
        ]
        var pictureBackgrounds: [WindowsNote.JSON] = []
        doc["pages"] = d.pages.map { page -> WindowsNote.JSON in
            var out: WindowsNote.JSON = ["id": id(page.id)]
            guard let hash = page.background else { return out }
            if let pdf = WindowsNote.pdfPage(of: asset(hash)) {
                out["background"] = ["asset": pdf.hash, "page": pdf.page, "name": "PDF"] as WindowsNote.JSON
            } else {
                // A picture under the page (no PDF behind it): Windows gets it as a picture under everything.
                pictureBackgrounds.append(["id": WindowsNote.id(UUID()), "kind": "image", "asset": hash, "pageID": id(page.id),
                                           "frame": ["x": 0, "y": 0, "width": round2(d.canvas.size.width), "height": round2(d.canvas.size.height)],
                                           "rotation": 0, "z": -1000, "wrap": false])
            }
            return out
        }
        let pageOf = d.pageAssignments()
        let firstPage = d.pages.first?.id ?? d.id
        // The main text: the story with the most text (others become text boxes).
        let stories = Dictionary(grouping: d.blocks.filter { $0.parentID == nil && $0.textFlowID != nil && $0.isText }, by: { $0.textFlowID! })
        let main = stories.max { a, b in
            let la = a.value.reduce(0) { $0 + $1.textLength }, lb = b.value.reduce(0) { $0 + $1.textLength }
            return la != lb ? la < lb : a.key.uuidString > b.key.uuidString
        }?.key
        if let main {
            let fragments = d.textFlowFragments(story: main)
            var runs: [TextRun] = []
            for fragment in fragments { if case .text(let rich) = fragment.content { runs += rich.runs } }
            var base = (try? d.resolvedStyle(for: fragments[0].id)) ?? d.defaultStyle
            base.fontSize = base.fontSize ?? 18
            let plain = runs.map(\.text).joined()
            let content = QtHTML.Content(base: base, runs: runs)
            doc["story"] = ["html": plain.isEmpty ? "" : QtHTML.write(content), "text": plain.hasSuffix("\n") ? String(plain.dropLast()) : plain] as WindowsNote.JSON
        } else {
            doc["story"] = ["html": "", "text": ""] as WindowsNote.JSON
        }
        // Objects.
        var blocks: [WindowsNote.JSON] = []
        let children = Dictionary(grouping: d.blocks.filter { $0.parentID != nil }, by: { $0.parentID! })
        var strokesOut: [WindowsNote.JSON] = []
        for block in d.blocks where block.parentID == nil {
            if let flow = block.textFlowID, flow == main, block.isText { continue }
            let page = pageOf[block.id] ?? firstPage
            if case .ink(let ink) = block.content {
                let f = block.layout.frame
                let sx = f.width / max(1, ink.points.map(\.x).max() ?? f.width), sy = f.height / max(1, ink.points.map(\.y).max() ?? f.height)
                strokesOut.append(stroke(.init(id: id(block.id), color: ink.color, width: ink.width,
                                               points: ink.points.map { CanvasPoint(x: f.x + $0.x * sx, y: f.y + $0.y * sy) }), page: page))
                continue
            }
            if let b = self.block(block, page: page, children: children[block.id] ?? []) { blocks.append(b) }
        }
        doc["blocks"] = pictureBackgrounds + blocks
        for page in d.pages { for s in strokes[page.id] ?? [] { strokesOut.append(stroke(s, page: page.id)) } }
        doc["strokes"] = strokesOut
        let kept = Set(blocks.compactMap { $0["id"] as? String })
        doc["relations"] = d.relations.filter { $0.kind == .connector && kept.contains(id($0.sourceID)) && kept.contains(id($0.targetID)) }.map { r in
            let s = r.style ?? ConnectorStyle()
            var style: WindowsNote.JSON = ["color": s.color, "width": s.width, "arrowAtEnd": s.arrowAtEnd, "routing": s.routing.rawValue]
            if let dash = s.dash, dash != .solid { style["lineDash"] = dash.rawValue }
            return ["id": id(r.id), "sourceID": id(r.sourceID), "targetID": id(r.targetID), "kind": "connector", "style": style] as WindowsNote.JSON
        }
        return doc
    }

    func stroke(_ s: WindowsNote.Stroke, page: UUID) -> WindowsNote.JSON {
        let points: [[Double]] = s.points.enumerated().map { i, p in
            [round2(p.x), round2(p.y), ((i < s.pressures.count ? s.pressures[i] : 0.5) * 1000).rounded() / 1000]
        }
        return ["id": s.id, "pageID": id(page), "tool": s.tool, "color": s.color, "width": s.width, "points": points]
    }

    func round2(_ v: Double) -> Double { (v * 100).rounded() / 100 }

    func canvas() -> WindowsNote.JSON {
        let c = document.canvas
        let m = c.pageMargins
        var out: WindowsNote.JSON = [
            "size": ["width": c.size.width, "height": c.size.height],
            "displayUnit": c.displayUnit.rawValue,
            "margins": ["top": m.top, "bottom": m.bottom, "left": m.left, "right": m.right],
            "simpleNote": c.isSimpleNote, "recognizeDiagrams": c.recognizeDiagrams, "solveEquations": c.solveEquations,
            "handwritingToText": false, "handwritingFont": "Caveat",
        ]
        out["header"] = band(c.header) ?? NSNull()
        out["footer"] = band(c.footer) ?? NSNull()
        if let n = c.pageNumbers {
            let format: String
            switch n.format { case .number: format = "n"; case .pageOfTotal: format = "page_of"; case .dashes: format = "dash" }
            out["pageNumbers"] = ["position": n.place.rawValue, "alignment": n.alignment.rawValue, "format": format,
                                  "start": n.startAt, "skipFirst": n.skipFirstPage, "size": n.fontSize] as WindowsNote.JSON
        } else {
            out["pageNumbers"] = NSNull()
        }
        if let p = c.paper, p.kind != .plain {
            let kind: String
            switch p.kind { case .notebook: kind = "ruled"; case .grid: kind = "grid"; case .checker: kind = "checker"; case .plain: kind = "plain" }
            out["paper"] = ["kind": kind, "spacing": p.size] as WindowsNote.JSON
        } else {
            out["paper"] = NSNull()
        }
        return out
    }

    func asset(_ hash: String) -> Asset? { document.assets.first { $0.hash == hash } }

    func band(_ b: PageBand?) -> WindowsNote.JSON? {
        guard let b, !b.text.isEmpty || b.image != nil else { return nil }
        // A picture drawn from a PDF goes back as the PDF.
        let pdf = b.image.flatMap { WindowsNote.pdfPage(of: asset($0)) }
        return ["text": b.text, "alignment": b.alignment.rawValue, "height": min(170, max(11.34, b.height)), "fontSize": 10,
                "image": pdf == nil ? b.image.map { $0 as Any } ?? NSNull() : NSNull(), "pdf": pdf.map { $0.hash as Any } ?? NSNull()]
    }

    func dash(_ d: LineDash?) -> Any { d.flatMap { $0 == .solid ? nil : $0.rawValue } ?? NSNull() }

    /// Text, its font and its HTML, from a text block (a box or the label inside a shape).
    func textFields(_ block: CanvasBlock, into out: inout WindowsNote.JSON) {
        guard case .text(let rich) = block.content else { return }
        let base = (try? document.resolvedStyle(for: block.id)) ?? block.style
        if let name = block.style.fontName { out["fontName"] = name }
        out["fontSize"] = base.fontSize ?? 18
        if let fg = block.style.foreground { out["foreground"] = String(fg.prefix(7)) }
        switch block.style.alignment {
        case .center: out["alignment"] = "center"
        case .trailing: out["alignment"] = "trailing"
        case .justified: out["alignment"] = "justified"
        default: break
        }
        let plain = rich.plainText
        out["text"] = plain
        var runs = rich.runs
        if !plain.hasSuffix("\n"), let last = runs.last { runs.append(TextRun("\n", style: last.style)) }
        var styleBase = base
        styleBase.fontSize = base.fontSize ?? 18
        out["html"] = plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : QtHTML.write(.init(base: styleBase, runs: runs))
    }

    func block(_ block: CanvasBlock, page: UUID, children: [CanvasBlock]) -> WindowsNote.JSON? {
        let f = block.layout.frame
        let p = block.effectivePresentation
        var out: WindowsNote.JSON = [
            "id": id(block.id), "pageID": id(page),
            "frame": ["x": round2(f.x), "y": round2(f.y), "width": round2(f.width), "height": round2(f.height)],
            "rotation": round2(p.rotationRadians * 180 / .pi), "z": block.layout.zIndex,
        ]
        if p.wrap == .none { out["wrap"] = false }
        if let group = p.group { out["group"] = id(group) }
        let label = children.sorted { $0.order < $1.order }.first { $0.isText }
        func media(_ kind: String, _ ref: AssetReference) {
            out["kind"] = kind; out["asset"] = ref.hash
            if let caption = ref.caption { out["caption"] = caption }
        }
        switch block.content {
        case .text:
            out["kind"] = "text"
            textFields(block, into: &out)
        case .table(let t):
            out["kind"] = "table"
            out["rows"] = t.rowCount; out["columns"] = t.columnCount; out["header"] = t.headerRow
            out["stroke"] = String(t.borderColor.prefix(7)); out["lineWidth"] = t.borderWidth
            out["cells"] = t.cells.map { $0.map(\.text.plainText) }
            out["text"] = t.cells.map { $0.map(\.text.plainText).joined(separator: " | ") }.joined(separator: "\n")
            var base = (try? document.resolvedStyle(for: block.id)) ?? block.style
            base.fontSize = base.fontSize ?? 18
            out["fontSize"] = base.fontSize
            let total = max(1, t.width)
            let table = QtHTML.Table(cells: t.cells, columnFractions: t.columnWidths.map { $0 / total }, borderColor: t.borderColor, borderWidth: t.borderWidth)
            out["html"] = QtHTML.write(.init(base: base, runs: [], objects: [.init(kind: .table(table), offset: 0)]))
        case .shape(let s):
            switch s.kind {
            case .rectangle, .ellipse, .diamond, .triangle:
                out["kind"] = "shape"; out["shape"] = s.kind.rawValue
                out["stroke"] = s.stroke; out["fill"] = s.fill.map { $0 as Any } ?? NSNull(); out["lineWidth"] = s.lineWidth
                out["lineDash"] = dash(s.dash)
                if s.kind == .triangle, let v = s.vertices, v.count == 3 { out["vertices"] = v.map { [$0.x, $0.y] } }
                if let label { textFields(label, into: &out) } else { out["text"] = ""; out["html"] = "" }
                out.removeValue(forKey: "alignment")
            case .line, .arrow:
                out["kind"] = "line"; out["shape"] = s.kind.rawValue
                let first = s.originalStroke?.points.first ?? .init(x: 0, y: 0)
                let last = s.originalStroke?.points.last ?? .init(x: f.width, y: f.height)
                let sx = f.width / max(1, s.originalStroke?.points.map(\.x).max() ?? f.width)
                let sy = f.height / max(1, s.originalStroke?.points.map(\.y).max() ?? f.height)
                out["points"] = [[round2(first.x * sx), round2(first.y * sy)], [round2(last.x * sx), round2(last.y * sy)]]
                out["stroke"] = s.stroke; out["lineWidth"] = s.lineWidth; out["lineDash"] = dash(s.dash)
                out["rotation"] = 0
            case .stickyNote:
                out["kind"] = "sticky"; out["fill"] = s.fill ?? "#FFF27A"
                if let label { textFields(label, into: &out) } else { out["text"] = ""; out["html"] = "" }
                if out["foreground"] == nil { out["foreground"] = "#2B2B2B" }
            case .calendar:
                out["kind"] = "calendar"
                if let date = s.date { out["date"] = date }
            case .transcript:
                out["kind"] = "transcript"
                if let label { textFields(label, into: &out) } else { out["text"] = ""; out["html"] = "" }
                if let fold = s.folded {
                    func rect(_ r: LogicalRect) -> WindowsNote.JSON { ["x": round2(r.x), "y": round2(r.y), "width": round2(r.width), "height": round2(r.height)] }
                    out["folded"] = ["expanded": rect(fold.expanded), "folded": rect(fold.folded)] as WindowsNote.JSON
                }
            }
        case .image(let ref):
            media("image", ref)
            if let crop = p.imageCrop { out["crop"] = ["x": crop.x, "y": crop.y, "width": crop.width, "height": crop.height] }
            if let mask = p.imageMask { out["mask"] = mask.rawValue }
        case .sticker(let ref):
            out["kind"] = "sticker"
            if let emoji = WindowsNote.emoji(of: asset(ref.hash)) { out["emoji"] = emoji } else { out["asset"] = ref.hash }
        case .pdf(let ref): media("pdf", ref)
        case .audio(let ref): media("audio", ref)
        case .video(let ref): media("video", ref)
        case .noteReference(let ref): out["kind"] = "noteRef"; out["documentID"] = id(ref.documentID)
        case .drawing, .ink, .container: return nil
        }
        return out
    }
}

private extension CanvasBlock {
    var isText: Bool { if case .text = content { true } else { false } }
    var textLength: Int { if case .text(let r) = content { r.plainText.count } else { 0 } }
}
