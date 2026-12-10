#if canImport(UIKit)
import UIKit
import GotItDomain
import GotItCanvas
import GotItDocx

/// A Word document as a note, and a note as a Word document. In Word, tables and pictures sit in
/// the text; in a note they are objects on the pages that the text flows around. So opening a
/// document lays the text out with TextKit, as the editor does, and puts each table and picture on
/// the page and at the height where its place in the text falls (the text below it moves down);
/// saving does the opposite: each table and picture goes in the text where it sits on its page.
@MainActor public enum WordDocuments {
    /// Space kept between a table or picture and the text above and below it.
    static let padding = 4.0

    // MARK: Opening

    /// Commands that fill `note` (just created and still empty, with the document's page set up)
    /// with the document. `pictures[i]` is the stored copy of `content.objects[i]` when that is a
    /// picture; pictures without one are left out.
    public static func commands(for content: DocxContent, into note: CanvasDocument, pictures: [Int: Asset]) throws -> [DocumentCommand] {
        var working = note
        var commands: [DocumentCommand] = []
        func apply(_ list: [DocumentCommand]) throws {
            guard !list.isEmpty else { return }
            working = try CommandEngine.applying(list, to: working); commands += list
        }
        var registered: Set<String> = Set(note.assets.map(\.hash))
        for asset in pictures.sorted(by: { $0.key < $1.key }).map(\.value) where registered.insert(asset.hash).inserted {
            try apply([.registerAsset(asset)])
        }
        let area = note.canvas.textArea
        var story = CanvasBlock(order: 0, layout: .init(mode: .absolute, frame: .init(x: area.x, y: area.y, width: area.width, height: 44)),
                                content: .text(RichText(runs: content.runs.isEmpty ? [TextRun("\n")] : content.runs)))
        story.textFlowID = story.id
        try apply([.insertBlock(story)])
        try apply(TextPagination.reflow(story, in: working, selection: NSRange(location: 0, length: 0), incremental: false).commands)
        var order = 1
        let textLength = (RichText(runs: content.runs).plainText as NSString).length
        // Objects after the end of the text follow one another (the text gives them no place).
        var tail: Spot?
        for (index, object) in content.objects.enumerated() {
            let atEnd = object.offset >= textLength
            switch object.kind {
            case .table(let table):
                guard case .inline(let alignment) = object.placement else { continue }
                let end = try placeTable(table, alignment: alignment, offset: object.offset, story: story.id, start: atEnd ? tail : nil,
                                         in: &working, commands: &commands, order: &order)
                if atEnd { tail = end }
            case .image(let image):
                guard let asset = pictures[index] else { continue }
                let reference = AssetReference(hash: asset.hash, caption: image.caption)
                switch object.placement {
                case .inline(let alignment):
                    let end = try placeInline(.image(reference), width: image.width, height: image.height, alignment: alignment, offset: object.offset,
                                              story: story.id, start: atEnd ? tail : nil, in: &working, commands: &commands, order: &order)
                    if atEnd { tail = end }
                case .floating(let x, let xFrom, let y, let yFrom, let wrap):
                    let spot = try self.spot(of: object.offset, story: story.id, in: working)
                    let size = working.canvas.size
                    let w = min(image.width, size.width), h = min(image.height, size.height)
                    var left = xFrom == .page ? x : area.x + x
                    var top = yFrom == .page ? y : yFrom == .margin ? area.y + y : spot.y + y
                    left = min(max(0, left), size.width - w); top = min(max(0, top), size.height - h)
                    let block = CanvasBlock(order: order, layout: .init(mode: .absolute, frame: .init(x: left, y: top, width: w, height: h)),
                                            content: .image(reference), presentation: .init(wrap: wrap), pageID: spot.page)
                    order += 1
                    try insert(block, story: story.id, in: &working, commands: &commands)
                }
            }
        }
        return commands
    }

    /// Where a place in the text is on the pages: the page and the top of its line.
    @MainActor struct Spot { var page: UUID; var y: Double }

    static func spot(of offset: Int, story: UUID, in document: CanvasDocument) throws -> Spot {
        let fragments = document.textFlowFragments(story: story)
        var start = 0
        for (index, fragment) in fragments.enumerated() {
            guard case .text(let rich) = fragment.content else { continue }
            let length = (rich.plainText as NSString).length
            if offset < start + length || index == fragments.count - 1 {
                let layout = try Layout(fragment, in: document)
                return Spot(page: document.pageID(for: fragment.id) ?? document.pages[0].id, y: layout.top(ofCharacter: max(0, offset - start)))
            }
            start += length
        }
        throw DocumentError.invalid("Missing text story")
    }

    /// One story box laid out exactly as `TextPagination` lays it out.
    @MainActor struct Layout {
        let manager: NSLayoutManager
        let container: NSTextContainer
        let storage: NSTextStorage
        let origin: Double

        init(_ fragment: CanvasBlock, in document: CanvasDocument) throws {
            guard case .text(let rich) = fragment.content else { throw DocumentError.invalid("Invalid text story") }
            let text = NSMutableAttributedString(attributedString: TextBridge.attributed(rich, base: try document.resolvedStyle(for: fragment.id)))
            let ruling = document.followsRuledLines(fragment.id) ? document.canvas.ruledLines : nil
            if let ruling { TextBridge.rule(text, lines: ruling) }
            let frame = fragment.layout.frame
            let lead = ruling?.offset(below: frame.y + 4) ?? 0
            let area = document.canvas.textArea
            let available = max(TextPagination.minimumBoxHeight, area.y + area.height - frame.y)
            storage = NSTextStorage(attributedString: text)
            manager = NSLayoutManager()
            storage.addLayoutManager(manager)
            container = NSTextContainer(size: CGSize(width: max(1, frame.width - 8), height: max(1, available - 8 - lead)))
            container.lineFragmentPadding = 5
            if let stored = document.blocks.firstIndex(where: { $0.id == fragment.id }) {
                var probe = document
                probe.blocks[stored].layout.frame.height = available
                container.exclusionPaths = (try TextFlowEngine.exclusions(for: fragment.id, in: probe)).map { exclusion in
                    let path = UIBezierPath()
                    for (i, p) in exclusion.polygon.enumerated() {
                        let point = CGPoint(x: p.x - 4, y: p.y - 4 - lead)
                        if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                    }
                    path.close(); return path
                }
            }
            manager.addTextContainer(container)
            manager.ensureLayout(for: container)
            origin = frame.y + 4 + lead
        }

        /// Top of the line holding the character (past the end: below the last line).
        func top(ofCharacter index: Int) -> Double {
            if index >= storage.length {
                let extra = manager.extraLineFragmentRect
                return origin + Double(extra.height > 0 ? extra.minY : manager.usedRect(for: container).maxY)
            }
            let glyph = manager.glyphIndexForCharacter(at: index)
            return origin + Double(manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY)
        }
    }

    /// Inserts an object and lays the text out again around it.
    static func insert(_ block: CanvasBlock, story: UUID, in working: inout CanvasDocument, commands: inout [DocumentCommand]) throws {
        // Reflow adds story boxes with their own orders, so the next free order is read now.
        var block = block
        block.order = (working.blocks.filter { $0.parentID == block.parentID }.map(\.order).max() ?? -1) + 1
        var list: [DocumentCommand] = [.insertBlock(block)]
        working = try CommandEngine.applying(list, to: working)
        if let page = block.pageID, let fragment = working.textFlowFragments(story: story).first(where: { working.pageID(for: $0.id) == page }) {
            let result = try TextPagination.reflow(fragment, in: working, selection: NSRange(location: 0, length: 0))
            if !result.commands.isEmpty { working = try CommandEngine.applying(result.commands, to: working); list += result.commands }
        }
        commands += list
    }

    /// Moves the text from `offset` to the next page (a page break before its paragraph), or adds
    /// a page when the text ends there. Returns where the text now continues.
    static func newPage(at offset: Int, story: UUID, after spot: Spot, in working: inout CanvasDocument, commands: inout [DocumentCommand]) throws -> Spot {
        if offset < storyLength(story, in: working) {
            let result = try StoryEditing.apply(.custom({ text, _ in
                let paragraph = (text.string as NSString).paragraphRange(for: NSRange(location: offset, length: 0))
                text.addAttribute(.gotItPageBreak, value: NSNumber(value: true), range: paragraph)
                return NSRange(location: 0, length: 0)
            }, extra: []), to: NSRange(location: 0, length: 0), story: story, in: working)
            working = try CommandEngine.applying(result.commands, to: working)
            commands += result.commands
            let moved = try self.spot(of: offset, story: story, in: working)
            if moved.page != spot.page { return moved }
        }
        let page = CanvasPage(title: "Página \(working.pages.count + 1)")
        let list: [DocumentCommand] = [.insertPage(page, after: spot.page)]
        working = try CommandEngine.applying(list, to: working)
        commands += list
        return Spot(page: page.id, y: working.canvas.textArea.y)
    }

    static func storyLength(_ story: UUID, in document: CanvasDocument) -> Int {
        document.textFlowFragments(story: story).reduce(0) { total, fragment in
            if case .text(let rich) = fragment.content { return total + (rich.plainText as NSString).length }; return total
        }
    }

    static func left(_ width: Double, _ alignment: TextAlignment, in area: LogicalRect) -> Double {
        switch alignment {
        case .center: area.x + max(0, (area.width - width) / 2)
        case .trailing: area.x + max(0, area.width - width)
        default: area.x
        }
    }

    /// A picture in the text: on its own lines where its paragraph is; on the next page when the
    /// rest of this one is too short for it.
    /// Returns the place just below the picture.
    @discardableResult
    static func placeInline(_ content: BlockContent, width: Double, height: Double, alignment: TextAlignment, offset: Int, story: UUID, start: Spot? = nil,
                            in working: inout CanvasDocument, commands: inout [DocumentCommand], order: inout Int) throws -> Spot {
        let area = working.canvas.textArea
        let bottom = area.y + area.height
        let scale = min(1, area.width / max(1, width), (area.height - 2 * padding - 2) / max(1, height))
        let w = max(1, width * scale), h = max(1, height * scale)
        var spot = try start ?? self.spot(of: offset, story: story, in: working)
        if spot.y + h + 2 * padding + 1 > bottom, spot.y > area.y + 6 {
            spot = try newPage(at: offset, story: story, after: spot, in: &working, commands: &commands)
        }
        let top = spot.y + padding + 0.5
        let block = CanvasBlock(order: order, layout: .init(mode: .absolute, frame: .init(x: left(w, alignment, in: area), y: top, width: w, height: h)),
                                content: content, presentation: .init(wrap: .topAndBottom, textPadding: padding), pageID: spot.page)
        order += 1
        try insert(block, story: story, in: &working, commands: &commands)
        return Spot(page: spot.page, y: top + h + padding + 0.5)
    }

    /// Rows grown to fit their text, as the editor draws cells.
    public static func fitted(_ table: CanvasTable, width: Double? = nil) -> CanvasTable {
        var result = table
        if let width, table.width > width, table.width > 0 {
            let factor = width / table.width
            result.columnWidths = table.columnWidths.map { max(CanvasTable.minimumColumnWidth, $0 * factor) }
        }
        for row in 0..<result.rowCount {
            let base = TableRendering.base(header: result.headerRow && row == 0)
            var needed = 0.0
            for column in 0..<result.columnCount {
                let text = TextBridge.attributed(result.cells[row][column].text, base: base)
                let size = text.boundingRect(with: CGSize(width: max(1, result.columnWidths[column] - 12), height: .greatestFiniteMagnitude),
                                             options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                needed = max(needed, Double(ceil(size.height)) + 8)
            }
            result.rowHeights[row] = min(CanvasTable.maximumLineSize, max(result.rowHeights[row], needed, CanvasTable.minimumRowHeight))
        }
        return result
    }

    static func rows(_ table: CanvasTable, _ range: Range<Int>, header: Bool) -> CanvasTable {
        var part = table
        var indices = Array(range)
        if header, table.headerRow, range.lowerBound > 0 { indices.insert(0, at: 0) }
        part.rowHeights = indices.map { table.rowHeights[$0] }
        part.cells = indices.map { table.cells[$0] }
        part.headerRow = table.headerRow && indices.first == 0
        return part
    }

    /// A table in the text. A table longer than the rest of the page continues on the next page,
    /// with its header row again, as Word does.
    @discardableResult
    static func placeTable(_ table: CanvasTable, alignment: TextAlignment, offset: Int, story: UUID, start: Spot? = nil,
                           in working: inout CanvasDocument, commands: inout [DocumentCommand], order: inout Int) throws -> Spot {
        let area = working.canvas.textArea
        let bottom = area.y + area.height
        var full = fitted(table, width: area.width)
        // A row taller than a page is cut to the page.
        let tallest = area.height - 2 * padding - 2 - (full.headerRow ? full.rowHeights[0] : 0)
        full.rowHeights = full.rowHeights.enumerated().map { $0.offset == 0 ? min($0.element, area.height - 2 * padding - 2) : min($0.element, max(CanvasTable.minimumRowHeight, tallest)) }
        var next = 0
        var guardCount = 0
        // Where the next part goes, when known (a new page); else where the text puts it.
        var known = start
        var end = start ?? Spot(page: working.pages[0].id, y: area.y)
        while next < full.rowCount {
            guardCount += 1
            guard guardCount < 2 * full.rowCount + 8 else { throw DocumentError.invalid("Table layout made no progress") }
            let spot = try known ?? self.spot(of: offset, story: story, in: working)
            known = nil
            let repeatHeader = next > 0 && full.headerRow
            let headerHeight = repeatHeader ? full.rowHeights[0] : 0
            let available = bottom - spot.y - 2 * padding - 1 - headerHeight
            var last = next, used = 0.0
            while last < full.rowCount, used + full.rowHeights[last] <= available { used += full.rowHeights[last]; last += 1 }
            if last == next {
                guard spot.y > area.y + 6 else { throw DocumentError.invalid("Table row does not fit a page") }
                known = try newPage(at: offset, story: story, after: spot, in: &working, commands: &commands)
                continue
            }
            var part = rows(full, next..<last, header: true)
            if last < full.rowCount {
                // A part that continues on the next page fills this one to the bottom (its last
                // row grows), so the text after the table cannot come up beside it.
                part.rowHeights[part.rowCount - 1] += max(0, available - used)
            }
            let block = CanvasBlock(order: order, layout: .init(mode: .absolute, frame: .init(x: left(part.width, alignment, in: area), y: spot.y + padding + 0.5,
                                                                                               width: part.width, height: part.height)),
                                    content: .table(part), presentation: .init(wrap: .topAndBottom, textPadding: padding), pageID: spot.page)
            order += 1
            try insert(block, story: story, in: &working, commands: &commands)
            next = last
            end = Spot(page: spot.page, y: block.layout.frame.y + part.height + padding + 0.5)
            if next < full.rowCount, offset >= storyLength(story, in: working) {
                // The table ends the text: the rest goes on a page of its own.
                known = try newPage(at: offset, story: story, after: end, in: &working, commands: &commands)
            }
        }
        return end
    }

    // MARK: Saving

    /// The note as a Word document: its own text (`story`) as the document's text, each table and
    /// each picture that the text moves around in the text where it sits, and everything else
    /// (drawings, shapes, stickers, free text) as pictures at their place on their page.
    /// `image` decodes a stored picture, `data` gives its bytes, `drawingData` a drawing's.
    public static func content(of document: CanvasDocument, story: UUID?, image: (String) -> UIImage?, data: (String) -> Data?,
                               drawingData: (String) -> Data?) throws -> DocxContent {
        var runs: [TextRun] = []
        var fragmentStarts: [UUID: Int] = [:]
        let fragments = story.map { document.textFlowFragments(story: $0) } ?? []
        var length = 0
        for fragment in fragments {
            guard case .text(let rich) = fragment.content else { continue }
            fragmentStarts[fragment.id] = length
            let base = try document.resolvedStyle(for: fragment.id)
            for run in rich.runs where !run.text.isEmpty {
                var style = base.merging(run.style)
                style.fontName = wordFontName(style.fontName)
                runs.append(TextRun(run.text, style: style))
                length += (run.text as NSString).length
            }
        }
        if let last = runs.last, !last.text.hasSuffix("\n") { runs[runs.count - 1].text += "\n"; length += 1 }

        let canvas = document.canvas
        var page = DocxPage(size: canvas.size, margins: canvas.pageMargins)
        func band(_ band: PageBand?) -> DocxBand? {
            guard let band else { return nil }
            let picture = band.image.flatMap { hash in image(hash) }.flatMap { picture -> DocxImage? in
                guard let png = picture.pngData() else { return nil }
                return DocxImage(data: png, mediaType: "image/png", width: Double(picture.size.width), height: Double(picture.size.height))
            }
            guard !band.text.isEmpty || picture != nil else { return nil }
            return DocxBand(text: band.text, alignment: band.alignment, image: picture, height: band.height)
        }
        page.header = band(canvas.header)
        page.footer = band(canvas.footer)
        page.pageNumbers = canvas.pageNumbers

        let area = canvas.textArea
        let membership = document.pageAssignments()
        let pageIndex = Dictionary(uniqueKeysWithValues: document.pages.enumerated().map { ($0.element.id, $0.offset) })
        let storyIDs = Set(fragments.map(\.id))
        var objects: [DocxObject] = []
        // Where each page's text begins, and the page's text laid out (to find heights).
        var layouts: [UUID: (fragment: CanvasBlock, layout: Layout)] = [:]
        for fragment in fragments { if let page = membership[fragment.id] { layouts[page] = (fragment, try Layout(fragment, in: document)) } }
        func startOfPage(_ page: UUID) -> Int {
            if let entry = layouts[page], let start = fragmentStarts[entry.fragment.id] { return start }
            // A page without the text: where the text stands on the pages before it.
            let index = pageIndex[page] ?? 0
            var offset = 0
            for fragment in fragments {
                guard let p = membership[fragment.id], (pageIndex[p] ?? 0) < index, case .text(let rich) = fragment.content else { continue }
                offset = (fragmentStarts[fragment.id] ?? 0) + (rich.plainText as NSString).length
            }
            return offset
        }
        let storyText = runs.map(\.text).joined() as NSString
        /// The start of the first paragraph whose line begins at or below `y` on the page.
        func offset(atY y: Double, page: UUID) -> Int {
            guard let entry = layouts[page], let start = fragmentStarts[entry.fragment.id] else { return startOfPage(page) }
            let ns = entry.layout.storage.string as NSString
            var location = 0
            // The page may begin with the end of a paragraph started on the page before.
            if start > 0, start <= storyText.length, storyText.character(at: start - 1) != 10 {
                location = NSMaxRange(ns.paragraphRange(for: NSRange(location: 0, length: 0)))
            }
            while location < ns.length {
                if entry.layout.top(ofCharacter: location) >= y - 2 { return start + location }
                location = NSMaxRange(ns.paragraphRange(for: NSRange(location: location, length: 0)))
            }
            return start + ns.length
        }

        let roots = document.blocks.filter { $0.parentID == nil && !storyIDs.contains($0.id) }.sorted { $0.order < $1.order }
        var overlays: [UUID: [CanvasBlock]] = [:]
        for block in roots {
            guard let pageID = membership[block.id] else { continue }
            let frame = block.layout.frame
            let presentation = block.effectivePresentation
            switch block.content {
            case .table(let table):
                let alignment: TextAlignment = abs(frame.x + frame.width / 2 - (area.x + area.width / 2)) < 12 ? .center
                    : abs(frame.x + frame.width - (area.x + area.width)) < 12 ? .trailing : .leading
                objects.append(DocxObject(kind: .table(table.scaled(toWidth: frame.width, height: frame.height)), placement: .inline(alignment),
                                          offset: offset(atY: frame.y, page: pageID)))
            case .image(let reference) where presentation.rotationRadians == 0 && presentation.imageCrop == nil && presentation.imageMask == nil:
                guard let picture = Self.picture(reference.hash, document: document, image: image, data: data) else { continue }
                var docx = picture
                docx.width = frame.width; docx.height = frame.height; docx.caption = reference.caption
                let wrap = presentation.wrap == .inherit ? (canvas.textAvoidsObjects ? TextWrapMode.bounds : .none) : presentation.wrap
                if wrap == .topAndBottom {
                    let alignment: TextAlignment = abs(frame.x + frame.width / 2 - (area.x + area.width / 2)) < 12 ? .center
                        : abs(frame.x + frame.width - (area.x + area.width)) < 12 ? .trailing : .leading
                    objects.append(DocxObject(kind: .image(docx), placement: .inline(alignment), offset: offset(atY: frame.y, page: pageID)))
                } else {
                    objects.append(DocxObject(kind: .image(docx), placement: .floating(x: frame.x, xFrom: .page, y: frame.y, yFrom: .page, wrap: wrap),
                                              offset: startOfPage(pageID), page: pageIndex[pageID]))
                }
            default:
                overlays[pageID, default: []].append(block)
            }
        }
        // Everything else on a page becomes one picture over the page (connectors included).
        for page in document.pages {
            guard let blocks = overlays[page.id], !blocks.isEmpty, let rendered = render(blocks, page: page.id, in: document, image: image, drawingData: drawingData) else { continue }
            objects.append(DocxObject(kind: .image(rendered.image), placement: .floating(x: rendered.frame.x, xFrom: .page, y: rendered.frame.y, yFrom: .page, wrap: .none),
                                      offset: startOfPage(page.id), page: pageIndex[page.id]))
        }
        objects.sort { $0.offset < $1.offset }
        return DocxContent(runs: runs, objects: objects, page: page, title: document.title, losses: [])
    }

    /// The font's family, as Word names fonts; nil (the default) for the system font.
    public static func wordFontName(_ name: String?) -> String? {
        guard let name, name != AppFonts.systemName, !name.hasPrefix(".") else { return nil }
        return UIFont(name: name, size: 12)?.familyName ?? name
    }

    static func picture(_ hash: String, document: CanvasDocument, image: (String) -> UIImage?, data: (String) -> Data?) -> DocxImage? {
        let type = document.assets.first { $0.hash == hash }?.mediaType ?? ""
        if type == "image/png" || type == "image/jpeg", let bytes = data(hash) {
            return DocxImage(data: bytes, mediaType: type, width: 100, height: 100)
        }
        guard let png = image(hash)?.pngData() else { return nil }
        return DocxImage(data: png, mediaType: "image/png", width: 100, height: 100)
    }

    /// Blocks of one page drawn as the editor draws them, on a transparent picture of their size.
    static func render(_ blocks: [CanvasBlock], page: UUID, in document: CanvasDocument, image: (String) -> UIImage?,
                       drawingData: (String) -> Data?) -> (image: DocxImage, frame: LogicalRect)? {
        guard var projection = try? document.pageDocument(page) else { return nil }
        // Only these blocks (and what is inside them), no bands, paper or page number.
        var keep = Set(blocks.map(\.id))
        var grew = true
        while grew {
            grew = false
            for block in projection.blocks where !keep.contains(block.id) {
                if let parent = block.parentID, keep.contains(parent) { keep.insert(block.id); grew = true }
            }
        }
        projection.blocks = projection.blocks.filter { keep.contains($0.id) }
        projection.relations = projection.relations.filter { keep.contains($0.sourceID) && keep.contains($0.targetID) }
        projection.kind = .web
        let frames = (try? CanvasLayoutEngine.frames(in: projection)) ?? [:]
        var union: CGRect?
        for block in blocks {
            guard let f = frames[block.id] else { continue }
            let bounds = CanvasLayoutEngine.rotatedBounds(f, radians: block.effectivePresentation.rotationRadians)
            let rect = CGRect(x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height).insetBy(dx: -4, dy: -4)
            union = union.map { $0.union(rect) } ?? rect
        }
        let size = projection.canvas.size
        guard var rect = union?.intersection(CGRect(x: 0, y: 0, width: size.width, height: size.height)), rect.width >= 1, rect.height >= 1 else { return nil }
        rect = rect.integral
        let scale = min(2, 4000 / max(rect.width, rect.height))
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false; format.scale = scale
        let picture = UIGraphicsImageRenderer(size: rect.size, format: format).image { context in
            context.cgContext.translateBy(x: -rect.minX, y: -rect.minY)
            PagePreview.draw(document: projection, in: context.cgContext, scale: scale, asset: image, drawingData: drawingData,
                             pageIndex: { _ in nil }, pageCount: nil)
        }
        guard let png = picture.pngData() else { return nil }
        return (DocxImage(data: png, mediaType: "image/png", width: Double(rect.width), height: Double(rect.height)),
                LogicalRect(x: Double(rect.minX), y: Double(rect.minY), width: Double(rect.width), height: Double(rect.height)))
    }
}
#endif
