#if canImport(UIKit)
import UIKit
import GotItDomain
import GotItCanvas

public struct TextFlowFocus {
    public var blockID: UUID
    public var pageID: UUID
    public var range: NSRange
    public var text: RichText = .init("")
    /// The box's new frame, so the view can grow before the host re-renders (no clipped line).
    public var frame: LogicalRect?
    public init(blockID: UUID, pageID: UUID, range: NSRange, text: RichText = .init(""), frame: LogicalRect? = nil) {
        self.blockID = blockID; self.pageID = pageID; self.range = range; self.text = text; self.frame = frame
    }
}

/// One logical story, stored as linked rich-text fragments. TextKit measures actual
/// glyphs (including fonts, paragraphs and exclusions); it never estimates by characters.
@MainActor public enum TextPagination {
    static let minimumBoxHeight = 44.0
    public struct Result {
        public var commands: [DocumentCommand]
        public var focus: TextFlowFocus
    }
    /// Lays the story out again after `replacement` changed. Pages before the edited one cannot
    /// change, except the one just before it (a word shortened at the top of a page may move back
    /// up), so layout starts there; it stops as soon as a page ends where it ended before (shifted by
    /// the edit), because everything after it is then laid out exactly as before. Typing on page 30
    /// therefore lays out two pages, not thirty. `incremental: false` lays out the whole story.
    public static func reflow(_ replacement: CanvasBlock, in document: CanvasDocument, selection: NSRange,
                              incremental: Bool = true) throws -> Result {
        let story = replacement.textFlowID ?? replacement.id
        let pageIndices = Dictionary(uniqueKeysWithValues: document.pages.enumerated().map { ($0.element.id, $0.offset) })
        let fragments = document.blocks.filter { $0.id == replacement.id || $0.textFlowID == story }.sorted {
            (pageIndices[document.pageID(for: $0.id) ?? document.id] ?? 0) < (pageIndices[document.pageID(for: $1.id) ?? document.id] ?? 0)
        }
        guard let first = fragments.first, first.parentID == nil, let firstPage = document.pageID(for: first.id) else { throw DocumentError.invalid("Missing text story") }
        func length(_ block: CanvasBlock) -> Int {
            if case .text(let rich) = block.content { return (rich.plainText as NSString).length }; return 0
        }
        let edited = fragments.firstIndex { $0.id == replacement.id } ?? 0
        let startIndex = incremental ? max(0, edited - 1) : 0
        let delta = length(replacement) - length(fragments[edited])
        // Where each unchanged fragment after the edit ended before, in this layout's coordinates.
        var oldEnds: [Int: Int] = [:]
        var running = 0
        for (index, fragment) in fragments.enumerated() where index >= startIndex {
            running += length(fragment)
            if index >= edited { oldEnds[index] = running }
        }
        let text = NSMutableAttributedString(string: "")
        var globalCaret = selection.location
        for fragment in fragments[startIndex...] {
            let item = fragment.id == replacement.id ? replacement : fragment
            guard case .text(let rich) = item.content else { throw DocumentError.invalid("Invalid text story") }
            if fragment.id == replacement.id { globalCaret += text.length }
            text.append(TextBridge.attributed(rich, base: try document.resolvedStyle(for: fragment.id)))
        }
        // Notebook paper: the story is laid out on the paper's lines, each box starting on a band.
        let ruling = document.followsRuledLines(first.id) ? document.canvas.ruledLines : nil
        if let ruling { TextBridge.rule(text, lines: ruling) }
        let total = text.length
        // A page cut before a title (kept with the next paragraph) lays the rest out afresh from
        // the cut: `base` is where the current layout starts in the story.
        var storage = NSTextStorage(attributedString: text)
        var manager = NSLayoutManager(); storage.addLayoutManager(manager)
        var base = 0
        var commands: [DocumentCommand] = [], used: [CanvasBlock] = []
        var focus = TextFlowFocus(blockID: first.id, pageID: firstPage, range: .init(location: 0, length: 0))
        var focusFound = false
        var offset = 0, index = startIndex, previousPage = document.pageID(for: fragments[startIndex].id) ?? firstPage
        var stoppedEarly = false
        let nextOrder = (document.blocks.map(\.order).max() ?? 0) + 1
        // Every page has the same text area: inside the margins, clear of header and footer.
        let area = document.canvas.textArea
        repeat {
            var fragment: CanvasBlock
            if index < fragments.count { fragment = fragments[index] }
            else {
                let page = CanvasPage(title: "Continuação", textFlowID: story)
                commands.append(.insertPage(page, after: previousPage))
                fragment = CanvasBlock(order: nextOrder + index, layout: .init(mode: .absolute,
                    frame: .init(x: first.layout.frame.x, y: area.y, width: first.layout.frame.width, height: area.height)),
                    style: first.style, content: .text(.init("")), pageID: page.id, textFlowID: story)
            }
            fragment.textFlowID = story
            let page = fragment.pageID ?? firstPage
            // Continuation pages start at the top of the text area (it moves with the header).
            if index > 0, fragment.layout.frame.y != area.y { fragment.layout.frame.y = area.y }
            let frame = fragment.layout.frame
            // Same as the editor's text view: the first line starts on the band below the box's top.
            let lead = ruling?.offset(below: frame.y + 4) ?? 0
            // A story box may grow down to the page's bottom margin before text continues on the
            // next page; afterwards the last box shrinks to its text (see below), so a box never
            // covers empty paper where the user wants to tap and start another text.
            var available = max(minimumBoxHeight, area.y + area.height - frame.y)
            // A box started on the last lines of ruled paper still holds a line of large type.
            if let ruling { available = max(available, 8 + lead + 2 * ruling.spacing + 0.5) }
            let container = NSTextContainer(size: CGSize(width: max(1, frame.width - 8), height: max(1, available - 8 - lead)))
            container.lineFragmentPadding = 5
            // Existing media on this page keeps the same wrapping contract as the canvas,
            // measured against the full area the box may grow into.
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
            manager.addTextContainer(container); manager.ensureLayout(for: container)
            let glyphs = manager.glyphRange(for: container)
            let local = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            var range = NSRange(location: local.location + base, length: local.length)
            // A page that objects cover from top to bottom (a table continued from the page before,
            // as documents from Word have) holds none of the text: it goes on to the next page.
            let covered = range.length == 0 && total > 0 && offset < total && !container.exclusionPaths.isEmpty
            if covered { range = NSRange(location: offset, length: 0) }
            guard range.length > 0 || total == 0 || covered else {
                throw DocumentError.invalid("A área de texto não comporta uma linha. Aumente o bloco ou reduza a fonte.")
            }
            var end = NSMaxRange(range)
            guard end > offset || total == 0 || covered else { throw DocumentError.invalid("Text layout made no progress") }
            // A title (or a paragraph marked "manter com o seguinte") never ends a page: it goes to
            // the next one with the paragraph it belongs to, unless it is all the page holds.
            let cut = min(keepWithNextCut(text, pageStart: range.location, pageEnd: end), pageBreakCut(text, pageStart: range.location, pageEnd: end))
            if cut < end {
                range.length = cut - range.location; end = cut
                storage = NSTextStorage(attributedString: text.attributedSubstring(from: NSRange(location: cut, length: total - cut)))
                manager = NSLayoutManager(); storage.addLayoutManager(manager)
                base = cut
            }
            fragment.content = .text(TextBridge.richText(text.attributedSubstring(from: range)))
            if end == total {
                // Last box: as tall as its text plus one line of room for the next keystroke.
                let used = manager.usedRect(for: container)
                fragment.layout.frame.height = min(available, max(minimumBoxHeight, Double(ceil(used.maxY)) + 8 + lead + 24))
            } else {
                fragment.layout.frame.height = available
            }
            if index >= fragments.count { commands.append(.insertBlock(fragment)) }
            else if fragment != fragments[index] { commands.append(.replaceBlock(fragment)) }   // unchanged pages are not rewritten
            used.append(fragment)
            if globalCaret >= range.location && (globalCaret < end || end == total) {
                focus = .init(blockID: fragment.id, pageID: page,
                    range: .init(location: min(range.length, max(0, globalCaret - range.location)), length: min(selection.length, max(0, end - globalCaret))))
                focusFound = true
            }
            offset = end; previousPage = page
            // This page ends where it ended before: the rest of the story is laid out as it was.
            if incremental, index >= edited, index + 1 < fragments.count, let before = oldEnds[index], end == before + delta, end < total {
                if !focusFound, globalCaret >= end, let next = fragments.dropFirst(index + 1).first {
                    focus = .init(blockID: next.id, pageID: document.pageID(for: next.id) ?? page,
                                  range: .init(location: min(length(next), globalCaret - end), length: 0))
                    if case .text(let rich) = next.content { focus.text = rich }
                    focus.frame = next.layout.frame
                    focusFound = true
                }
                stoppedEarly = true
                break
            }
            index += 1
        } while offset < total
        if stoppedEarly { return .init(commands: commands, focus: focusWithText(focus, used: used)) }
        let unused = fragments.dropFirst(startIndex + used.count)
        for fragment in unused { commands.append(.removeSubtree(fragment.id)) }
        for fragment in unused {
            guard let page = document.pageID(for: fragment.id), document.pages.first(where: { $0.id == page })?.textFlowID == story else { continue }
            // Remove only pages owned by this story and containing no other objects.
            let removedIDs = Set(unused.map(\.id))
            if !document.blocks.contains(where: { document.pageID(for: $0.id) == page && !removedIDs.contains($0.id) }) { commands.append(.removePage(page)) }
        }
        return .init(commands: commands, focus: focusWithText(focus, used: used))
    }

    /// Where a page ending at `pageEnd` must end instead so that no paragraph kept with the next
    /// one (titles, signature lines, "manter com o seguinte") is the last on it: before the chain
    /// of such paragraphs at its end, if the page holds anything else.
    static func keepWithNextCut(_ text: NSAttributedString, pageStart: Int, pageEnd: Int) -> Int {
        guard pageEnd < text.length, pageEnd > pageStart else { return pageEnd }
        let ns = text.string as NSString
        var cut = pageEnd
        while cut > pageStart {
            let paragraph = ns.paragraphRange(for: NSRange(location: cut - 1, length: 0))
            guard NSMaxRange(paragraph) == cut, paragraph.location > pageStart, keepsWithNext(text, paragraph) else { break }
            cut = paragraph.location
        }
        return cut
    }

    /// Where a page ending at `pageEnd` must end instead because a paragraph on it starts a new
    /// page ("quebra de página antes"): at the first such paragraph after the page's first one.
    static func pageBreakCut(_ text: NSAttributedString, pageStart: Int, pageEnd: Int) -> Int {
        guard pageEnd > pageStart, pageStart < text.length else { return pageEnd }
        let ns = text.string as NSString
        var location = NSMaxRange(ns.paragraphRange(for: NSRange(location: pageStart, length: 0)))
        while location < pageEnd, location < text.length {
            if (text.attribute(.gotItPageBreak, at: location, effectiveRange: nil) as? NSNumber)?.boolValue == true { return location }
            location = NSMaxRange(ns.paragraphRange(for: NSRange(location: location, length: 0)))
        }
        return pageEnd
    }

    static func keepsWithNext(_ text: NSAttributedString, _ paragraph: NSRange) -> Bool {
        guard paragraph.length > 0, paragraph.location < text.length else { return false }
        let ns = text.string as NSString
        // An empty line is not a title.
        guard ns.substring(with: paragraph).contains(where: { !$0.isWhitespace }) else { return false }
        if (text.attribute(.gotItKeepWithNext, at: paragraph.location, effectiveRange: nil) as? NSNumber)?.boolValue == true { return true }
        if let named = text.attribute(.gotItNamedStyle, at: paragraph.location, effectiveRange: nil) as? String { return TextBridge.headingStyles.contains(named) }
        return false
    }

    private static func focusWithText(_ focus: TextFlowFocus, used: [CanvasBlock]) -> TextFlowFocus {
        var focus = focus
        if let block = used.first(where: { $0.id == focus.blockID }), case .text(let rich) = block.content {
            focus.text = rich; focus.frame = block.layout.frame
        }
        return focus
    }
}
#endif

#if canImport(UIKit)
/// An edit of a selection that may run across pages.
public enum StoryEdit {
    /// Typing or pasting over the selection.
    case replace(String)
    case delete
    /// Bold, italic, underline, strike-through, colour, highlight, font or size on the selection.
    case format(TextEditingAction)
    /// Any change of the whole story text (a citation and its references, corrections of the
    /// review): gets the story and the selection, returns where the caret goes. `extra` commands
    /// go in the same step of undo.
    case custom(@MainActor (NSMutableAttributedString, NSRange) -> NSRange, extra: [DocumentCommand])
}

/// Edits a story as one text: its fragments are joined, the edit is applied to the joined text,
/// and the whole is laid out again from the first page (one undo step for the host).
@MainActor public enum StoryEditing {
    /// The whole story as one attributed text, and where each fragment begins in it.
    public static func joined(story: UUID, in document: CanvasDocument) throws -> (text: NSMutableAttributedString, fragments: [CanvasBlock]) {
        let pageIndices = Dictionary(uniqueKeysWithValues: document.pages.enumerated().map { ($0.element.id, $0.offset) })
        let fragments = document.blocks.filter { $0.id == story || $0.textFlowID == story }.sorted {
            (pageIndices[document.pageID(for: $0.id) ?? document.id] ?? 0, $0.order) < (pageIndices[document.pageID(for: $1.id) ?? document.id] ?? 0, $1.order)
        }
        let text = NSMutableAttributedString()
        for fragment in fragments {
            guard case .text(let rich) = fragment.content else { throw DocumentError.invalid("Invalid text story") }
            text.append(TextBridge.attributed(rich, base: try document.resolvedStyle(for: fragment.id)))
        }
        return (text, fragments)
    }

    public static func apply(_ edit: StoryEdit, to range: NSRange, story: UUID, in document: CanvasDocument) throws -> TextPagination.Result {
        let (text, fragments) = try joined(story: story, in: document)
        guard var first = fragments.first else { throw DocumentError.invalid("Missing text story") }
        let start = min(max(0, range.location), text.length)
        let selection = NSRange(location: start, length: min(max(0, range.length), text.length - start))
        var caret = NSRange(location: selection.location, length: 0)
        switch edit {
        case .replace(let string):
            var attributes: [NSAttributedString.Key: Any] = [:]
            if text.length > 0 { attributes = text.attributes(at: min(selection.location, text.length - 1), effectiveRange: nil) }
            attributes[.attachment] = nil
            text.replaceCharacters(in: selection, with: NSAttributedString(string: string, attributes: attributes))
            caret.location = selection.location + (string as NSString).length
        case .delete:
            text.deleteCharacters(in: selection)
        case .format(let action):
            format(text, selection, action)
            caret = selection
        case .custom(let change, _):
            caret = change(text, selection)
            caret.location = min(max(0, caret.location), text.length)
            caret.length = min(max(0, caret.length), text.length - caret.location)
        }
        // Everything in the first fragment, the others emptied: laying the story out again from the
        // start puts each page's share back, reusing the same boxes and removing the ones left over.
        var working = document
        var commands: [DocumentCommand] = []
        if case .custom(_, let extra) = edit { commands += extra }
        for fragment in fragments.dropFirst() {
            var emptied = fragment; emptied.content = .text(RichText(""))
            commands.append(.replaceBlock(emptied))
        }
        if !commands.isEmpty { working = try CommandEngine.applying(commands, to: working) }
        first.content = .text(TextBridge.richText(text))
        let result = try TextPagination.reflow(first, in: working, selection: caret, incremental: false)
        return .init(commands: commands + result.commands, focus: result.focus)
    }

    static func format(_ text: NSMutableAttributedString, _ range: NSRange, _ action: TextEditingAction) {
        guard range.length > 0 else { return }
        func fonts(_ change: (UIFont) -> UIFont) {
            text.enumerateAttribute(.font, in: range) { value, part, _ in
                text.addAttribute(.font, value: change((value as? UIFont) ?? TextBridge.font(named: nil, size: 18)), range: part)
            }
        }
        func allFonts(_ test: (UIFont) -> Bool) -> Bool {
            var all = true
            text.enumerateAttribute(.font, in: range) { value, _, stop in
                if !test((value as? UIFont) ?? TextBridge.font(named: nil, size: 18)) { all = false; stop.pointee = true }
            }
            return all
        }
        func trait(_ trait: UIFontDescriptor.SymbolicTraits) {
            let remove = allFonts { $0.fontDescriptor.symbolicTraits.contains(trait) }
            fonts { font in
                var traits = font.fontDescriptor.symbolicTraits
                if remove { traits.remove(trait) } else { traits.insert(trait) }
                return font.fontDescriptor.withSymbolicTraits(traits).map { UIFont(descriptor: $0, size: font.pointSize) } ?? font
            }
        }
        func toggle(_ key: NSAttributedString.Key) {
            var all = true
            text.enumerateAttribute(key, in: range) { value, _, stop in if ((value as? Int) ?? 0) == 0 { all = false; stop.pointee = true } }
            if all { text.removeAttribute(key, range: range) } else { text.addAttribute(key, value: NSUnderlineStyle.single.rawValue, range: range) }
        }
        switch action {
        case .bold: trait(.traitBold)
        case .italic: trait(.traitItalic)
        case .underline: toggle(.underlineStyle)
        case .strike: toggle(.strikethroughStyle)
        case .foreground(let color): text.addAttribute(.foregroundColor, value: color, range: range)
        case .highlight(let color):
            if let color { text.addAttribute(.backgroundColor, value: color, range: range) } else { text.removeAttribute(.backgroundColor, range: range) }
        case .fontSize(let size): fonts { $0.withSize(max(6, min(144, size))) }
        case .font(let name): fonts { font in TextBridge.chosen(name, size: font.pointSize, replacing: font) }
        default: break
        }
    }
}
#endif
