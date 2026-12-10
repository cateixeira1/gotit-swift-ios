#if canImport(UIKit)
import UIKit
import GotItDomain
import GotItCanvas

/// Writing features brought from Got It! for Windows: lists typed at the start of a line, to-do
/// lists, the ruler's indents and tab stops, titles kept with the next paragraph, signature line,
/// ABNT citations, click and type, superscript/subscript, clear formatting and highlighting by
/// dragging with the right button (mouse or trackpad on iPad).
extension CanvasViewController {

    // MARK: Toolbar actions

    func performWriting(_ action: TextEditingAction, in text: UITextView) {
        switch action {
        case .namedStyle(let id):
            guard var named = configuration.document.namedStyle(id) else { return }
            // A style does not undo the paragraph's indents unless it has its own (Citação).
            if let current = paragraphStyle(of: text), var format = named.style.paragraph,
               format.headIndent == 0, format.firstLineIndent == 0 {
                format.headIndent = Double(current.headIndent); format.firstLineIndent = Double(current.firstLineHeadIndent)
                named.style.paragraph = format
            }
            applyNamedStyle(text, named)
        case .superscript: setBaseline(text, superscript: true)
        case .subscript: setBaseline(text, superscript: false)
        case .clearFormatting: clearFormatting(text)
        case .taskList:
            paragraph(text) { style in
                let isTask = style.textLists.first.map { TextBridge.isTaskMarker($0.markerFormat) } ?? false
                style.textLists = isTask ? [] : [NSTextList(markerFormat: TextBridge.taskMarker, options: 0)]
            }
        case .growFont(let delta):
            let range = text.selectedRange
            guard range.length > 0 else { resizeFont(text, delta: delta); return }
            text.textStorage.enumerateAttribute(.font, in: range) { value, part, _ in
                let font = (value as? UIFont) ?? TextBridge.font(named: nil, size: 18)
                text.textStorage.addAttribute(.font, value: font.withSize(max(6, min(144, font.pointSize + delta))), range: part)
            }
            textViewDidChange(text)
        case .paragraphSpacing(let value): paragraph(text) { $0.paragraphSpacing = value }
        case .keepWithNext:
            let range = (text.text as NSString).paragraphRange(for: text.selectedRange)
            let on = !((paragraphAttribute(text, .gotItKeepWithNext) as? NSNumber)?.boolValue ?? false)
            if on { text.typingAttributes[.gotItKeepWithNext] = NSNumber(value: true) } else { text.typingAttributes[.gotItKeepWithNext] = nil }
            if range.length > 0 {
                if on { text.textStorage.addAttribute(.gotItKeepWithNext, value: NSNumber(value: true), range: range) }
                else { text.textStorage.removeAttribute(.gotItKeepWithNext, range: range) }
                textViewDidChange(text)
            }
        case .linkNote: linkNote(text)
        case .paragraphFormat(let state):
            paragraph(text) { style in
                style.headIndent = state.head; style.firstLineHeadIndent = state.firstLine
                style.tailIndent = state.tail > 0.5 ? -state.tail : 0
                style.defaultTabInterval = ParagraphFormat.defaultTabInterval
                style.tabStops = state.tabs.map { NSTextTab(textAlignment: .left, location: $0) }
            }
        default: break
        }
    }

    func paragraphStyle(of text: UITextView) -> NSParagraphStyle? {
        paragraphAttribute(text, .paragraphStyle) as? NSParagraphStyle
    }

    /// An attribute of the paragraph where the caret is (or the typing attributes in an empty one).
    func paragraphAttribute(_ text: UITextView, _ key: NSAttributedString.Key) -> Any? {
        let storage = text.textStorage
        let range = (storage.string as NSString).paragraphRange(for: NSRange(location: min(text.selectedRange.location, storage.length), length: 0))
        if range.length > 0, range.location < storage.length, !(range.length == 1 && (storage.string as NSString).character(at: range.location) == 10) {
            return storage.attribute(key, at: range.location, effectiveRange: nil)
        }
        return text.typingAttributes[key]
    }

    private func setBaseline(_ text: UITextView, superscript: Bool) {
        let range = text.selectedRange
        func updated(_ attributes: [NSAttributedString.Key: Any]) -> NSNumber? {
            let own = TextBridge.ownBaselineOffset(attributes)
            let font = attributes[.font] as? UIFont ?? TextBridge.font(named: nil, size: 18)
            let wanted: Double = (superscript ? own > 0 : own < 0) ? 0 : Double(font.pointSize) * (superscript ? 0.35 : -0.2)
            let shift = (attributes[.gotItRuledShift] as? NSNumber)?.doubleValue ?? 0
            let value = wanted - shift
            return value == 0 ? nil : NSNumber(value: value)
        }
        guard range.length > 0 else {
            text.typingAttributes[.baselineOffset] = updated(text.typingAttributes)
            return
        }
        // The whole selection follows its start (on → all on, off → all off).
        let first = text.textStorage.attributes(at: range.location, effectiveRange: nil)
        let own = TextBridge.ownBaselineOffset(first)
        let turnOff = superscript ? own > 0 : own < 0
        text.textStorage.enumerateAttributes(in: range) { attributes, part, _ in
            let font = attributes[.font] as? UIFont ?? TextBridge.font(named: nil, size: 18)
            let wanted: Double = turnOff ? 0 : Double(font.pointSize) * (superscript ? 0.35 : -0.2)
            let value = wanted - ((attributes[.gotItRuledShift] as? NSNumber)?.doubleValue ?? 0)
            if value == 0 { text.textStorage.removeAttribute(.baselineOffset, range: part) }
            else { text.textStorage.addAttribute(.baselineOffset, value: NSNumber(value: value), range: part) }
        }
        textViewDidChange(text)
    }

    /// Word's "Limpar formatação": the selection (or the paragraph at the caret) goes back to the
    /// note's body text: default font and size, no bold, colours, highlight, offsets or lists.
    /// Links stay.
    private func clearFormatting(_ text: UITextView) {
        guard let id = textIDs[ObjectIdentifier(text)] else { return }
        let base = (try? configuration.document.resolvedStyle(for: id)) ?? .init()
        let body = configuration.document.namedStyle("body")?.style ?? BlockStyle(fontSize: 18, bold: false, italic: false, foreground: "#111827")
        var range = text.selectedRange
        if range.length == 0 { range = (text.text as NSString).paragraphRange(for: range) }
        guard range.length > 0 else {
            text.typingAttributes = TextBridge.attributed(RichText(runs: [TextRun(" ", style: body)]), base: base).attributes(at: 0, effectiveRange: nil)
            return
        }
        let source = TextBridge.richText(text.textStorage.attributedSubstring(from: range))
        let plain = RichText(runs: source.runs.map { run in
            var style = body
            style.link = run.style.link
            style.namedStyle = nil
            return TextRun(run.text, style: style)
        })
        let selection = text.selectedRange
        text.textStorage.replaceCharacters(in: range, with: TextBridge.attributed(plain, base: base))
        text.selectedRange = selection
        textViewDidChange(text)
    }

    // MARK: Typing rules

    /// Lists typed at the start of a line, Enter and Backspace in lists and after titles, and the
    /// first keys after a click below the text. True when the edit was done here.
    func handleTypingRule(_ textView: UITextView, range: NSRange, text: String) -> Bool {
        guard textView !== cellEditor, textView.markedTextRange == nil else { return false }
        if let pending = pendingClick, pending.textView === textView {
            guard !text.isEmpty else { cancelClickAndType(); return true }
            applyClickAndType(textView, typing: text)
            return true
        }
        let storage = textView.textStorage
        let ns = storage.string as NSString
        guard range.location <= ns.length else { return false }
        let paragraph = ns.paragraphRange(for: NSRange(location: range.location, length: 0))
        let style = paragraph.location < ns.length && !(ns.length > 0 && paragraph.length == 1 && ns.character(at: paragraph.location) == 10)
            ? storage.attribute(.paragraphStyle, at: paragraph.location, effectiveRange: nil) as? NSParagraphStyle
            : textView.typingAttributes[.paragraphStyle] as? NSParagraphStyle
        let list = style?.textLists.first
        var content = ns.substring(with: paragraph)
        if content.hasSuffix("\n") { content.removeLast() }

        if text == " ", range.length == 0, list == nil, range.location > paragraph.location {
            let head = ns.substring(with: NSRange(location: paragraph.location, length: range.location - paragraph.location)) + " "
            guard let match = AutoList.match(head) else { return false }
            storage.deleteCharacters(in: NSRange(location: paragraph.location, length: range.location - paragraph.location))
            textView.selectedRange = NSRange(location: paragraph.location, length: 0)
            self.paragraph(textView) { style in
                let list: NSTextList
                switch match {
                case .bullet: list = NSTextList(markerFormat: .disc, options: 0)
                case .numbered(let start): list = NSTextList(markerFormat: .decimal, options: 0); if start > 1 { list.startingItemNumber = start }
                case .lettered(let start): list = NSTextList(markerFormat: .lowercaseAlpha, options: 0); if start > 1 { list.startingItemNumber = start }
                case .task(let checked): list = NSTextList(markerFormat: checked ? TextBridge.doneMarker : TextBridge.taskMarker, options: 0)
                }
                style.textLists = [list]
            }
            textViewDidChange(textView)
            return true
        }
        if text == "\n", range.length == 0 {
            if list != nil, content.trimmingCharacters(in: .whitespaces).isEmpty {
                // Enter on an empty item ends the list.
                self.paragraph(textView) { $0.textLists = [] }
                return true
            }
            if let list, list.markerFormat == TextBridge.doneMarker {
                // A new to-do item starts unticked.
                insertNewParagraph(textView, at: range.location) { attributes in
                    let fresh = (attributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                    fresh.textLists = [NSTextList(markerFormat: TextBridge.taskMarker, options: 0)]
                    attributes[.paragraphStyle] = fresh
                }
                return true
            }
            if let named = (range.location > paragraph.location ? storage.attribute(.gotItNamedStyle, at: range.location - 1, effectiveRange: nil) : textView.typingAttributes[.gotItNamedStyle]) as? String,
               TextBridge.headingStyles.contains(named), range.location == paragraph.location + (content as NSString).length,
               let id = textIDs[ObjectIdentifier(textView)], let body = configuration.document.namedStyle("body") {
                // Enter at the end of a title: the next paragraph is body text again.
                let base = (try? configuration.document.resolvedStyle(for: id)) ?? .init()
                var current = textView.typingAttributes
                let indents = current[.paragraphStyle] as? NSParagraphStyle
                var bodyAttributes = TextBridge.attributed(RichText(runs: [TextRun(" ", style: base.merging(body.style).taggedNamed("body"))]), base: base)
                    .attributes(at: 0, effectiveRange: nil)
                if let indents, let bodyStyle = (bodyAttributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle {
                    bodyStyle.headIndent = indents.headIndent; bodyStyle.firstLineHeadIndent = indents.firstLineHeadIndent
                    bodyAttributes[.paragraphStyle] = bodyStyle
                }
                current[.gotItKeepWithNext] = nil
                insertNewParagraph(textView, at: range.location, newline: current) { $0 = bodyAttributes }
                return true
            }
            if paragraph.location < ns.length,
               (storage.attribute(.gotItPageBreak, at: paragraph.location, effectiveRange: nil) as? NSNumber)?.boolValue == true {
                // Enter in a paragraph that starts a new page: only that paragraph keeps the
                // break, not the one Enter makes (nor the blank line made before it).
                var attributes = textView.typingAttributes
                attributes[.gotItPageBreak] = nil
                storage.replaceCharacters(in: NSRange(location: range.location, length: 0), with: NSAttributedString(string: "\n", attributes: attributes))
                if range.location > paragraph.location {
                    let start = range.location + 1
                    let end = min(storage.length, NSMaxRange(paragraph) + 1)
                    if end > start { storage.removeAttribute(.gotItPageBreak, range: NSRange(location: start, length: end - start)) }
                }
                textView.selectedRange = NSRange(location: range.location + 1, length: 0)
                textView.typingAttributes = attributes
                textViewDidChange(textView)
                syncFormat(textView)
                return true
            }
            return false
        }
        if text.isEmpty, range.length == 1, range.location < ns.length, ns.character(at: range.location) == 10,
           textView.selectedRange == NSRange(location: range.location + 1, length: 0) {
            // Backspace at the start of a list item: the item leaves the list, its text stays.
            let next = range.location + 1
            let nextStyle = next < ns.length ? storage.attribute(.paragraphStyle, at: next, effectiveRange: nil) as? NSParagraphStyle
                                             : textView.typingAttributes[.paragraphStyle] as? NSParagraphStyle
            if nextStyle?.textLists.isEmpty == false {
                self.paragraph(textView) { $0.textLists = [] }
                return true
            }
        }
        return false
    }

    /// Backspace at the very start of a box that begins with a list item: the item leaves the list.
    func leaveListAtStart(_ textView: UITextView) -> Bool {
        guard textView.selectedRange == NSRange(location: 0, length: 0), let style = paragraphStyle(of: textView), !style.textLists.isEmpty else { return false }
        paragraph(textView) { $0.textLists = [] }
        return true
    }

    /// Inserts a paragraph break at `location`; the new paragraph's attributes are `adjust`ed.
    private func insertNewParagraph(_ textView: UITextView, at location: Int, newline: [NSAttributedString.Key: Any]? = nil,
                                    adjust: (inout [NSAttributedString.Key: Any]) -> Void) {
        let storage = textView.textStorage
        let attributes = newline ?? textView.typingAttributes
        storage.replaceCharacters(in: NSRange(location: location, length: 0), with: NSAttributedString(string: "\n", attributes: attributes))
        var next = attributes
        adjust(&next)
        let ns = storage.string as NSString
        let paragraph = ns.paragraphRange(for: NSRange(location: location + 1, length: 0))
        if paragraph.length > 0, paragraph.location < ns.length, let style = next[.paragraphStyle] {
            storage.addAttribute(.paragraphStyle, value: style, range: paragraph)
        }
        textView.selectedRange = NSRange(location: location + 1, length: 0)
        textView.typingAttributes = next
        textViewDidChange(textView)
        syncFormat(textView)
    }

    // MARK: To-do boxes

    /// The to-do paragraph whose box is under `point` (in the text view), if any.
    func taskParagraph(in textView: UITextView, at point: CGPoint) -> NSRange? {
        let ns = textView.textStorage.string as NSString
        guard ns.length > 0, let position = textView.closestPosition(to: CGPoint(x: point.x + 40, y: point.y)) else { return nil }
        let offset = min(textView.offset(from: textView.beginningOfDocument, to: position), ns.length - 1)
        let paragraph = ns.paragraphRange(for: NSRange(location: max(0, offset), length: 0))
        guard paragraph.location < ns.length,
              let style = textView.textStorage.attribute(.paragraphStyle, at: paragraph.location, effectiveRange: nil) as? NSParagraphStyle,
              let marker = style.textLists.first?.markerFormat, TextBridge.isTaskMarker(marker),
              let start = textView.position(from: textView.beginningOfDocument, offset: paragraph.location) else { return nil }
        let line = textView.caretRect(for: start)
        guard point.x < line.minX + 2, point.x > line.minX - 40, point.y >= line.minY - 6, point.y <= line.maxY + 6 else { return nil }
        return paragraph
    }

    /// A tap on a box ticks or unticks it (one step of undo).
    @objc func tapTaskBox(_ gesture: UITapGestureRecognizer) {
        guard let textView = gesture.view as? UITextView, let paragraph = taskParagraph(in: textView, at: gesture.location(in: textView)),
              let style = textView.textStorage.attribute(.paragraphStyle, at: paragraph.location, effectiveRange: nil) as? NSParagraphStyle,
              let marker = style.textLists.first?.markerFormat else { return }
        let toggled = (style.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        toggled.textLists = [NSTextList(markerFormat: marker == TextBridge.doneMarker ? TextBridge.taskMarker : TextBridge.doneMarker, options: 0)]
        textView.textStorage.addAttribute(.paragraphStyle, value: toggled, range: paragraph)
        textViewDidChange(textView)
        syncFormat(textView)
    }

    // MARK: Ruler

    /// The paragraph at the caret for the ruler, in page points.
    func rulerState(for text: UITextView) -> RulerState? {
        guard text !== cellEditor, text.superview != nil else { return nil }
        let padding = text.textContainer.lineFragmentPadding
        let width = max(24, text.textContainer.size.width - 2 * padding)
        let left = text.frame.minX + text.textContainerInset.left + padding
        let style = paragraphStyle(of: text) ?? .default
        let tail: CGFloat = style.tailIndent < 0 ? -style.tailIndent : (style.tailIndent > 0 ? max(0, width - style.tailIndent) : 0)
        var tabs = style.tabStops.map(\.location)
        if tabs == NSParagraphStyle.default.tabStops.map(\.location) { tabs = [] }
        return RulerState(textLeft: left, textWidth: width, firstLine: style.firstLineHeadIndent, head: style.headIndent, tail: tail, tabs: tabs)
    }

    // MARK: Highlighting with the right button

    /// Dragging over text with the right button (mouse or trackpad) highlights it in the last
    /// colour chosen, as in Prumo; a right click without dragging still opens the menu.
    @objc func highlightWithSecondaryButton(_ pan: UIPanGestureRecognizer) {
        guard let textView = pan.view as? UITextView else { return }
        let point = pan.location(in: textView)
        guard let position = textView.closestPosition(to: point) else { return }
        let offset = textView.offset(from: textView.beginningOfDocument, to: position)
        switch pan.state {
        case .began:
            secondaryHighlightStart = offset
            if !textView.isFirstResponder { textView.becomeFirstResponder() }
        case .changed:
            guard let start = secondaryHighlightStart else { return }
            textView.selectedRange = NSRange(location: min(start, offset), length: abs(offset - start))
        case .ended:
            guard let start = secondaryHighlightStart else { return }
            secondaryHighlightStart = nil
            let range = NSRange(location: min(start, offset), length: abs(offset - start))
            guard range.length > 0, NSMaxRange(range) <= textView.textStorage.length else { return }
            textView.textStorage.addAttribute(.backgroundColor, value: configuration.session?.lastHighlight ?? UIColor.systemYellow.withAlphaComponent(0.35), range: range)
            textView.selectedRange = NSRange(location: NSMaxRange(range), length: 0)
            textViewDidChange(textView)
        default:
            secondaryHighlightStart = nil
        }
    }

    // MARK: Click and type

    /// A tap on empty paper below the note's text (Selecionar): the text continues right there,
    /// as Word's "clicar e digitar". The blank lines and the indent are only written when the first
    /// key is typed; tapping elsewhere leaves the text as it was.
    func clickAndType(at point: CGPoint) -> Bool {
        let document = configuration.document
        guard document.kind == .note, !document.canvas.isSimpleNote, configuration.tool == .select,
              let session = configuration.session else { return false }
        let area = document.canvas.textArea
        guard point.y >= area.y, point.y <= area.y + area.height else { return false }
        var ends: [UUID: Int] = [:]
        for fragment in session.fragmentRanges.values { ends[fragment.story] = max(ends[fragment.story] ?? 0, NSMaxRange(fragment.range)) }
        let candidates = blockViews.compactMap { id, view -> UITextView? in
            guard let text = view as? UITextView, text !== cellEditor, let fragment = session.fragmentRanges[id],
                  NSMaxRange(fragment.range) == ends[fragment.story],
                  document.blocks.first(where: { $0.id == id })?.textFlowID != nil,
                  text.frame.minX <= point.x + 40, text.frame.maxX >= point.x - 40 else { return nil }
            return text
        }
        guard let text = candidates.filter({ $0.frame.minY < point.y }).max(by: { $0.frame.minY < $1.frame.minY }) else { return false }
        let end = text.caretRect(for: text.endOfDocument)
        let lastBottom = text.convert(end, to: surface).maxY
        guard point.y > lastBottom + 2 else { return false }
        let font = text.typingAttributes[.font] as? UIFont ?? TextBridge.font(named: nil, size: 18)
        let spacing = (text.typingAttributes[.paragraphStyle] as? NSParagraphStyle).map { $0.lineSpacing + $0.paragraphSpacing } ?? 0
        let line = max(10, font.lineHeight + spacing)
        let lines = min(200, Int(floor((point.y - lastBottom) / line)) + 1)
        let left = text.frame.minX + text.textContainerInset.left + text.textContainer.lineFragmentPadding
        var indent = max(0, point.x - left)
        indent = indent < 12 ? 0 : min(RulerState.snapped(indent), max(0, text.textContainer.size.width - 60))
        if !text.isFirstResponder { text.becomeFirstResponder() }
        text.selectedRange = NSRange(location: text.textStorage.length, length: 0)
        cancelClickAndType()
        let caret = UIView(frame: CGRect(x: left + indent, y: lastBottom + CGFloat(lines - 1) * line + (line - font.lineHeight) / 2,
                                         width: 2, height: font.lineHeight))
        caret.backgroundColor = .systemBlue
        caret.accessibilityIdentifier = "clickAndTypeCaret"
        caret.isUserInteractionEnabled = false
        surface.addSubview(caret)
        UIView.animate(withDuration: 0.55, delay: 0, options: [.repeat, .autoreverse, .allowUserInteraction]) { caret.alpha = 0.15 }
        text.tintColor = .clear
        pendingClick = PendingClick(textView: text, lines: lines, indent: indent, caret: caret)
        return true
    }

    func cancelClickAndType() {
        guard let pending = pendingClick else { return }
        pendingClick = nil
        pending.caret.removeFromSuperview()
        if pending.textView?.tintColor == .clear { pending.textView?.tintColor = nil }
    }

    private func applyClickAndType(_ textView: UITextView, typing: String) {
        guard let pending = pendingClick else { return }
        cancelClickAndType()
        let storage = textView.textStorage
        var attributes = textView.typingAttributes
        if let style = (attributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle {
            style.textLists = []
            attributes[.paragraphStyle] = style
        }
        attributes[.gotItNamedStyle] = nil; attributes[.gotItKeepWithNext] = nil
        let start = storage.length
        storage.append(NSAttributedString(string: String(repeating: "\n", count: pending.lines) + typing, attributes: attributes))
        let ns = storage.string as NSString
        let paragraph = ns.paragraphRange(for: NSRange(location: storage.length, length: 0))
        let style = ((attributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        style.firstLineHeadIndent = pending.indent; style.alignment = .natural
        if paragraph.location >= start, paragraph.length > 0 { storage.addAttribute(.paragraphStyle, value: style, range: paragraph) }
        attributes[.paragraphStyle] = style
        textView.selectedRange = NSRange(location: storage.length, length: 0)
        textView.typingAttributes = attributes
        textViewDidChange(textView)
    }
}

/// What a click below the text waits for: the box, the blank lines and indent to write.
struct PendingClick {
    weak var textView: UITextView?
    var lines: Int
    var indent: CGFloat
    var caret: UIView
}

extension BlockStyle {
    func taggedNamed(_ id: String) -> BlockStyle { var copy = self; copy.namedStyle = id; return copy }
}

/// ABNT citations inside an attributed story (the whole note's text, or a box of its own).
@MainActor public enum CitationEditing {
    /// The whole edit of a citation: the quotation where the selection was and the REFERÊNCIAS
    /// rebuilt, with the source kept in the note (`canvas`), as one step of undo.
    public static func storyEdit(source: ABNT.Source, kind: ABNT.Quotation, page: String, at target: CapturedSelection, canvas: CanvasSettings) -> StoryEdit {
        let font = target.font
        let long = kind == .direct && ABNT.isLong(target.passage, columnWidth: Double(target.column)) {
            Double(($0 as NSString).size(withAttributes: [.font: font]).width)
        }
        let known = canvas.abntSources ?? []
        let sources = ABNT.ordered(known + [source])
        var settings = canvas
        settings.abntSources = sources
        let passage = target.passage
        return .custom({ text, range in
            let caret = quote(in: text, range: range, passage: passage, source: source, kind: kind, page: page, long: long)
            rebuildReferences(in: text, sources: sources, known: known)
            return NSRange(location: caret, length: 0)
        }, extra: [.setCanvasSettings(settings)])
    }

    /// A signature line inserted where the caret was: (place and date), room to sign, the line,
    /// the name and a second line, centred and kept together on one page.
    public static func signatureEdit(name: String, second: String, placeDate: String) -> StoryEdit {
        .custom({ text, range in signature(in: text, at: range.location, name: name, second: second, placeDate: placeDate) }, extra: [])
    }

    static func signature(in text: NSMutableAttributedString, at location: Int, name: String, second: String, placeDate: String) -> NSRange {
        let ns = text.string as NSString
        let at = min(max(0, location), ns.length)
        let paragraph = ns.paragraphRange(for: NSRange(location: at, length: 0))
        var attributes: [NSAttributedString.Key: Any] = text.length > 0 ? text.attributes(at: min(max(0, at - 1), text.length - 1), effectiveRange: nil) : [:]
        let size = (attributes[.font] as? UIFont)?.pointSize ?? 18
        var font = (attributes[.font] as? UIFont) ?? TextBridge.font(named: nil, size: size)
        if let plain = font.fontDescriptor.withSymbolicTraits([]) { font = UIFont(descriptor: plain, size: size) }
        attributes[.font] = font
        for key: NSAttributedString.Key in [.backgroundColor, .underlineStyle, .strikethroughStyle, .link, .gotItNamedStyle, .baselineOffset, .gotItRuledShift] { attributes[key] = nil }
        let centered = NSMutableParagraphStyle()
        centered.alignment = .center; centered.defaultTabInterval = ParagraphFormat.defaultTabInterval; centered.tabStops = []
        attributes[.paragraphStyle] = centered
        let underscore = max(1, ("_" as NSString).size(withAttributes: [.font: font]).width)
        let rows = SignatureLine.lines(name: name, second: second, placeDate: placeDate, underscores: Int(220 / underscore))
        var content = ns.substring(with: paragraph)
        if content.hasSuffix("\n") { content.removeLast() }
        let empty = content.trimmingCharacters(in: .whitespaces).isEmpty
        // In a paragraph with text, the signature starts on the next line; an empty one becomes it.
        let start = empty ? paragraph.location : paragraph.location + (content as NSString).length
        let output = NSMutableAttributedString()
        if !empty { output.append(NSAttributedString(string: "\n", attributes: attributes)) }
        for (index, row) in rows.enumerated() {
            var line = attributes
            if index < rows.count - 1 { line[.gotItKeepWithNext] = NSNumber(value: true) }
            output.append(NSAttributedString(string: row + (index < rows.count - 1 ? "\n" : ""), attributes: line))
        }
        text.replaceCharacters(in: NSRange(location: start, length: empty ? (content as NSString).length : 0), with: output)
        return NSRange(location: start + output.length, length: 0)
    }

    /// Replaces `range` with the citation; returns where the caret goes (after it).
    @discardableResult
    public static func quote(in text: NSMutableAttributedString, range: NSRange, passage: String, source: ABNT.Source,
                             kind: ABNT.Quotation, page: String, long: Bool) -> Int {
        let selection = NSRange(location: min(range.location, text.length), length: min(range.length, max(0, text.length - range.location)))
        let attributes = text.length > 0 ? text.attributes(at: min(selection.location, text.length - 1), effectiveRange: nil) : [:]
        let quote = ABNT.quote(passage, source: source, kind: kind, page: page, long: long)
        guard quote.ownParagraph else {
            text.replaceCharacters(in: selection, with: NSAttributedString(string: quote.text, attributes: attributes))
            return selection.location + (quote.text as NSString).length
        }
        // A long direct quotation: its own paragraph, indented 4 cm, 10 pt, justified, single spacing.
        var small = attributes
        let font = attributes[.font] as? UIFont ?? TextBridge.font(named: nil, size: 18)
        small[.font] = font.withSize(CGFloat(ABNT.longSize))
        let style = ((attributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        style.headIndent = CGFloat(ABNT.longIndent); style.firstLineHeadIndent = CGFloat(ABNT.longIndent)
        style.alignment = .justified; style.lineSpacing = 0; style.textLists = []
        small[.paragraphStyle] = style
        small[.gotItNamedStyle] = nil
        let ns = text.string as NSString
        let before = selection.location > 0 && ns.character(at: selection.location - 1) != 10
        let after = NSMaxRange(selection) < ns.length && ns.character(at: NSMaxRange(selection)) != 10
        let piece = NSMutableAttributedString()
        if before { piece.append(NSAttributedString(string: "\n", attributes: attributes)) }
        piece.append(NSAttributedString(string: quote.text, attributes: small))
        if after { piece.append(NSAttributedString(string: "\n", attributes: small)) }
        text.replaceCharacters(in: selection, with: piece)
        return selection.location + (before ? 1 : 0) + (quote.text as NSString).length
    }

    /// Rewrites the REFERÊNCIAS section at the end of the text: the title centred in bold; each
    /// reference left-aligned, single-spaced, after a blank line, in alphabetical order. Below the
    /// title only blank lines and references the app wrote (recognized by their text) are taken
    /// away, so what the person wrote there stays (after the references).
    public static func rebuildReferences(in text: NSMutableAttributedString, sources: [ABNT.Source], known: [ABNT.Source]) {
        let ours = Set((known + sources).map(ABNT.referenceText))
        let ns = text.string as NSString
        var paragraphs: [NSRange] = []
        var location = 0
        while location < ns.length {
            let range = ns.paragraphRange(for: NSRange(location: location, length: 0))
            paragraphs.append(range); location = NSMaxRange(range)
        }
        func trimmed(_ range: NSRange) -> String { ns.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines) }
        let headingIndex = paragraphs.lastIndex { trimmed($0) == ABNT.heading }
        // Typing attributes for the section: the text's size, without bold, italic or lists.
        let sample = text.length > 0 ? text.attributes(at: max(0, (headingIndex.map { paragraphs[$0].location } ?? text.length) - 1), effectiveRange: nil) : [:]
        var plain: [NSAttributedString.Key: Any] = [:]
        let size = (sample[.font] as? UIFont)?.pointSize ?? 18
        plain[.font] = TextBridge.font(named: nil, size: size)
        if let font = sample[.font] as? UIFont, let regular = font.fontDescriptor.withSymbolicTraits([]) { plain[.font] = UIFont(descriptor: regular, size: size) }
        plain[.foregroundColor] = sample[.foregroundColor] ?? UIColor(hex: "#111827")
        let left = NSMutableParagraphStyle(); left.alignment = .left; left.defaultTabInterval = ParagraphFormat.defaultTabInterval; left.tabStops = []
        plain[.paragraphStyle] = left
        var bold = plain
        if let font = plain[.font] as? UIFont, let descriptor = font.fontDescriptor.withSymbolicTraits(.traitBold) { bold[.font] = UIFont(descriptor: descriptor, size: size) }
        let center = NSMutableParagraphStyle(); center.alignment = .center; center.defaultTabInterval = ParagraphFormat.defaultTabInterval; center.tabStops = []
        bold[.paragraphStyle] = center
        bold[.gotItKeepWithNext] = NSNumber(value: true)
        var kept: [NSAttributedString] = []
        if let headingIndex {
            for range in paragraphs[(headingIndex + 1)...] {
                let content = trimmed(range)
                if content.isEmpty || ours.contains(content) { continue }
                var piece = range
                if piece.length > 0, ns.character(at: NSMaxRange(piece) - 1) == 10 { piece.length -= 1 }
                kept.append(text.attributedSubstring(from: piece))
            }
            text.deleteCharacters(in: NSRange(location: paragraphs[headingIndex].location, length: text.length - paragraphs[headingIndex].location))
            if sources.isEmpty {
                // No source left: the title goes too, with the blank line before it.
                while text.length > 0, (text.string as NSString).character(at: text.length - 1) == 10 { text.deleteCharacters(in: NSRange(location: text.length - 1, length: 1)) }
                for piece in kept { text.append(NSAttributedString(string: "\n", attributes: plain)); text.append(piece) }
                return
            }
        } else {
            guard !sources.isEmpty else { return }
            if text.length > 0 {
                let endsWithBreak = (text.string as NSString).character(at: text.length - 1) == 10
                text.append(NSAttributedString(string: endsWithBreak ? "\n" : "\n\n", attributes: plain))
            }
        }
        text.append(NSAttributedString(string: ABNT.heading, attributes: bold))
        for source in sources {
            text.append(NSAttributedString(string: "\n\n", attributes: plain))
            for run in ABNT.referenceRuns(source) {
                var attributes = plain
                if run.bold || run.italic, let font = plain[.font] as? UIFont {
                    var traits = font.fontDescriptor.symbolicTraits
                    if run.bold { traits.insert(.traitBold) }
                    if run.italic { traits.insert(.traitItalic) }
                    if let descriptor = font.fontDescriptor.withSymbolicTraits(traits) { attributes[.font] = UIFont(descriptor: descriptor, size: size) }
                }
                text.append(NSAttributedString(string: run.text, attributes: attributes))
            }
        }
        for piece in kept { text.append(NSAttributedString(string: "\n", attributes: plain)); text.append(piece) }
    }
}
#endif
