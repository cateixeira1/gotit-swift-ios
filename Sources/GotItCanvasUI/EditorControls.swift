#if canImport(UIKit)
import SwiftUI
import UIKit
import PencilKit
import GotItDomain

public enum CanvasTool: String, CaseIterable, Identifiable {
    case select, pen, monoline, fountainPen, marker, pencil, eraser
    public var id: Self { self }
    public var isDrawing: Bool { self != .select }
    public var title: String {
        switch self {
        case .select: "Selecionar"
        case .pen: "Caneta"
        case .monoline: "Monoline"
        case .fountainPen: "Tinteiro"
        case .marker: "Marcador"
        case .pencil: "Lápis"
        case .eraser: "Borracha"
        }
    }
    public var symbol: String {
        switch self {
        case .select: "cursorarrow"
        case .pen: "pencil.tip"
        case .monoline: "pencil.line"
        case .fountainPen: "pencil.tip.crop.circle"
        case .marker: "highlighter"
        case .pencil: "pencil"
        case .eraser: "eraser"
        }
    }
    func nativeTool(color: UIColor, width: CGFloat, vectorEraser: Bool) -> any PKTool {
        if self == .eraser { return PKEraserTool(vectorEraser ? .vector : .bitmap) }
        let kind: PKInkingTool.InkType
        switch self {
        case .monoline: kind = .monoline
        case .fountainPen: kind = .fountainPen
        case .marker: kind = .marker
        case .pencil: kind = .pencil
        default: kind = .pen
        }
        let range = kind.validWidthRange
        return PKInkingTool(kind, color: color, width: min(range.upperBound, max(range.lowerBound, width)))
    }
}

public enum TextEditingAction {
    case bold, italic, underline, strike, font(String), fontSize(CGFloat)
    case alignment(NSTextAlignment), highlight(UIColor?), foreground(UIColor)
    case bulletList, numberedList, removeList, indent(CGFloat), lineSpacing(CGFloat), link, find
    case insertText, insertTable, fitPage, zoom(CGFloat), finish
    /// A named style (Título, Corpo…) on the paragraphs under the selection.
    case namedStyle(String)
    case superscript, `subscript`, clearFormatting
    /// To-do list with boxes (a second tap on a to-do paragraph ends the list).
    case taskList
    /// A+ / A−: the size of the selection (or of what is typed next) up or down by this much.
    case growFont(CGFloat)
    /// Space after each paragraph, in points.
    case paragraphSpacing(CGFloat)
    /// "Manter com o parágrafo seguinte" on or off.
    case keepWithNext
    /// Links the selection (or the note's title at the caret) to another note.
    case linkNote
    /// A signature line where the caret was: name, an optional second line and place and date.
    case signature(name: String, second: String, placeDate: String, at: CapturedSelection)
    /// Replaces the captured selection with an ABNT citation and lists the source in REFERÊNCIAS.
    case citation(ABNT.Source, ABNT.Quotation, page: String, at: CapturedSelection)
    /// Indents and tab stops set on the ruler, for the paragraphs under the selection.
    case paragraphFormat(RulerState)
}

/// The selection (or caret) of the text being edited, kept while a sheet asks for more (the text
/// view loses the keyboard meanwhile): its story, where it is in the story, the text, and the
/// font and line width there (to tell a long quotation).
public struct CapturedSelection {
    public var story: UUID
    public var range: NSRange
    public var passage: String
    public var font: UIFont
    public var column: CGFloat
    public init(story: UUID, range: NSRange, passage: String, font: UIFont, column: CGFloat) {
        self.story = story; self.range = range; self.passage = passage; self.font = font; self.column = column
    }
}

/// The paragraph at the caret as the ruler shows it, in page points: where the text box's lines
/// start and how wide they are, the first line's indent and the other lines' (both from the left
/// edge of the text), the right indent (from the right edge) and the tab stops.
public struct RulerState: Equatable, Sendable {
    public var textLeft: CGFloat
    public var textWidth: CGFloat
    public var firstLine: CGFloat
    public var head: CGFloat
    public var tail: CGFloat
    public var tabs: [CGFloat]
    public init(textLeft: CGFloat, textWidth: CGFloat, firstLine: CGFloat, head: CGFloat, tail: CGFloat, tabs: [CGFloat]) {
        self.textLeft = textLeft; self.textWidth = textWidth; self.firstLine = firstLine; self.head = head; self.tail = tail; self.tabs = tabs
    }
    /// Steps of 0.25 cm, as on Word's ruler.
    public static let step: CGFloat = 0.25 / 2.54 * 72
    public static func snapped(_ value: CGFloat) -> CGFloat { (value / step).rounded() * step }
}

/// Formatting where the caret is (or at the selection's start), so the toolbars can show what is
/// on: a checkmark on the font size and font in use, a pressed look on bold, italic and the rest.
public struct TextFormatState: Equatable, Sendable {
    public var fontSize: CGFloat = 18
    /// PostScript name of the font in use (system fonts start with ".").
    public var fontName: String = ""
    public var fontFamily: String = ""
    /// The text follows the default font (Ajustes › Fonte padrão).
    public var usesDefaultFont = true
    public var bold = false, italic = false, underline = false, strike = false
    public var bulletList = false, numberedList = false, taskList = false
    public var superscript = false, `subscript` = false
    public var keepWithNext = false
    /// Named style where the caret is ("title", "body"…), nil without one.
    public var namedStyle: String?
    public init() {}

    @MainActor public init(_ attributes: [NSAttributedString.Key: Any]) {
        let font = attributes[.font] as? UIFont
        fontSize = font?.pointSize ?? 18
        fontName = font?.fontName ?? ""
        fontFamily = font?.familyName ?? ""
        usesDefaultFont = font.map { AppFonts.isDefault($0) } ?? true
        let traits = font?.fontDescriptor.symbolicTraits ?? []
        bold = traits.contains(.traitBold); italic = traits.contains(.traitItalic)
        underline = ((attributes[.underlineStyle] as? NSNumber)?.intValue ?? 0) != 0
        strike = ((attributes[.strikethroughStyle] as? NSNumber)?.intValue ?? 0) != 0
        let list = (attributes[.paragraphStyle] as? NSParagraphStyle)?.textLists.first?.markerFormat
        taskList = list.map(TextBridge.isTaskMarker) ?? false
        bulletList = list != nil && list != .decimal && list != .lowercaseAlpha && !taskList
        numberedList = list == .decimal || list == .lowercaseAlpha
        let offset = TextBridge.ownBaselineOffset(attributes)
        superscript = offset > 0; `subscript` = offset < 0
        keepWithNext = (attributes[.gotItKeepWithNext] as? NSNumber)?.boolValue ?? false
        namedStyle = attributes[.gotItNamedStyle] as? String
    }

    /// Whether the font chosen in a menu as `name` (PostScript; nil: the system font) is in use.
    @MainActor public func uses(font name: String?) -> Bool {
        guard !usesDefaultFont else { return false }
        guard let name else { return fontName.hasPrefix(".") }
        return UIFont(name: name, size: 12)?.familyName == fontFamily
    }
}

/// A key typed while the caret was moving to another page, replayed once it arrives.
enum QueuedKey: Equatable { case insert(String), deleteBackward }

/// A selection in a story that runs over several pages, in characters of the whole story.
public struct StorySelection: Equatable {
    public var story: UUID
    public var range: NSRange
    public init(story: UUID, range: NSRange) { self.story = story; self.range = range }
}

/// Keeps the selected UITextView and its text range alive while native toolbar buttons act on it.
/// Shared by every page of a note, so it also carries what crosses page boundaries: the caret
/// moving to another page's text box, and whether an Apple Pencil is in use.
@Observable @MainActor
public final class EditorSession {
    public var hasTextSelection = false
    /// Alignment of the paragraph at the caret (or the selection's start), for the toolbar icon.
    public var textAlignment: NSTextAlignment = .left
    /// Font, size and styles where the caret is, for the toolbar.
    public var textFormat = TextFormatState()
    /// The caret belongs in another text box (usually on the next page) that may not exist yet.
    @ObservationIgnored public var pendingFocus: TextFlowFocus? {
        didSet { pendingFocusSince = Date(); if pendingFocus == nil { queuedInput.removeAll() } }
    }
    @ObservationIgnored var pendingFocusSince = Date.distantPast
    /// Keys typed while `pendingFocus` waits; they belong after the caret's new position.
    @ObservationIgnored var queuedInput: [QueuedKey] = []
    /// Moves the caret to a text box on any page right away; false if that box is not on screen yet.
    @ObservationIgnored var focusRouter: ((TextFlowFocus) -> Bool)?
    /// Keeps the caret visible above the keyboard after typing or moving it.
    @ObservationIgnored var revealCaret: (() -> Void)?
    /// Called when drawing input or ink interaction changes, so scrolling can adapt.
    @ObservationIgnored var interactionChanged: (() -> Void)?
    /// An Apple Pencil draws and fingers navigate, tap and select (set on the first Pencil touch,
    /// or by the system setting "Only Draw with Apple Pencil").
    @ObservationIgnored public private(set) var prefersPencil = false
    /// Pen writing becomes typed text in `handwritingFont` a moment after the pen stops.
    @ObservationIgnored public var handwritingToText = false
    @ObservationIgnored public var handwritingFont = HandwritingFonts.defaultFont
    @ObservationIgnored var handler: ((TextEditingAction) -> Void)?
    /// The paragraph at the caret for the ruler (nil when no text is being edited).
    @ObservationIgnored public var ruler: RulerState? {
        didSet { if oldValue != ruler { rulerChanged?() } }
    }
    @ObservationIgnored var rulerChanged: (() -> Void)?
    /// The last colour picked for the highlighter: dragging with the right button (mouse or
    /// trackpad on iPad) highlights with it, as in Prumo.
    @ObservationIgnored public var lastHighlight: UIColor = UIColor.systemYellow.withAlphaComponent(0.35)
    /// The selection in the text being edited (for a citation or a signature), or nil.
    @ObservationIgnored var selectedText: (() -> CapturedSelection?)?
    public func captureSelection() -> CapturedSelection? { selectedText?() }
    /// Text selected across pages (shown with its own highlight and handles); nil otherwise.
    @ObservationIgnored public var storySelection: StorySelection? {
        didSet { if oldValue != storySelection { storySelectionChanged?() } }
    }
    @ObservationIgnored var storySelectionChanged: (() -> Void)?
    /// Where each story fragment sits in its whole story (set by the paged editor).
    @ObservationIgnored var fragmentRanges: [UUID: (story: UUID, range: NSRange)] = [:]
    /// Applies an edit to the story selection (typing over it, deleting, formatting).
    @ObservationIgnored var storyEdit: ((StorySelection, StoryEdit) -> Void)?
    /// Copy, cut, paste and select all from a text box, for a selection across pages.
    @ObservationIgnored var storyCommand: ((Selector, UUID) -> Bool)?
    /// The edit menu for a selection across pages.
    @ObservationIgnored var storyMenu: (() -> UIMenu)?
    /// "Perguntar ao assistente sobre o trecho" in the edit menu of selected text, when the host
    /// has an assistant (as on Windows).
    @ObservationIgnored public var askAssistant: ((String) -> Void)?
    func askAction(_ passage: String) -> UIAction? {
        let text = passage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let ask = askAssistant, !text.isEmpty else { return nil }
        return UIAction(title: "Perguntar ao assistente sobre o trecho", image: UIImage(systemName: "sparkles")) { _ in ask(text) }
    }
    /// An object drag started on a page (that page is brought above its neighbours).
    @ObservationIgnored var objectDragBegan: ((CanvasViewController) -> Void)?
    /// For an object dropped at `frame` (in that page's view): the other page under it and the
    /// object's origin there, or nil to keep it on its own page.
    @ObservationIgnored var pageForDrop: ((CanvasViewController, CGRect) -> (page: UUID, origin: CGPoint)?)?
    /// Stories with more than one box: only those use the selection across pages.
    func spansPages(_ story: UUID) -> Bool { fragmentRanges.values.filter { $0.story == story }.count > 1 }
    public init() {
        #if !targetEnvironment(macCatalyst)
        prefersPencil = UIPencilInteraction.prefersPencilOnlyDrawing
        #endif
    }
    public func perform(_ action: TextEditingAction) { handler?(action) }
    func pencilDetected() {
        guard !prefersPencil else { return }
        prefersPencil = true
        interactionChanged?()
    }
    /// Puts the caret (and the keyboard) in a text box, now if its page is on screen, otherwise
    /// as soon as it is.
    public func focusText(_ focus: TextFlowFocus) {
        if focusRouter?(focus) != true { pendingFocus = focus }
    }
    /// A pending caret move that never completed must not swallow typing forever.
    var waitingForFocus: Bool { pendingFocus != nil && Date().timeIntervalSince(pendingFocusSince) < 1 }
}

/// The ruler above the pages. While text is edited it shows Word's markers for the paragraph at
/// the caret: first-line indent (triangle at the top), hanging indent (triangle at the bottom),
/// left indent (the small box under it, moves both), right indent and tab stops. Dragging a marker
/// moves it in steps of 0.25 cm; a tap on the ruler adds a tab stop; dragging a tab stop off the
/// ruler (or a double tap on it) removes it. The change is applied when the finger lifts (one step
/// of undo), to every paragraph under the selection.
@MainActor
final class PageRuler: UIView, UIGestureRecognizerDelegate {
    var zoom: CGFloat = 1
    var offset: CGFloat = 0
    var pointsPerUnit: CGFloat = 72 / 2.54
    var unitName = "cm"
    /// The paragraph shown (nil: no markers).
    var state: RulerState? { didSet { if dragging == nil, oldValue != state { setNeedsDisplay() } } }
    var onChange: ((RulerState) -> Void)?
    private enum Marker: Equatable { case firstLine, head, left, tail, tab(Int) }
    private var dragging: (marker: Marker, start: RulerState, removing: Bool)?
    private var live: RulerState?

    override init(frame: CGRect) {
        super.init(frame: frame); backgroundColor = .secondarySystemBackground; isAccessibilityElement = true; accessibilityLabel = "Régua da página"
        let pan = UIPanGestureRecognizer(target: self, action: #selector(pan(_:)))
        pan.delegate = self
        addGestureRecognizer(pan)
        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
        double.numberOfTapsRequired = 2
        addGestureRecognizer(double)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tap(_:)))
        tap.require(toFail: double)
        addGestureRecognizer(tap)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func x(_ pagePoint: CGFloat) -> CGFloat { pagePoint * zoom - offset }
    private func page(_ x: CGFloat) -> CGFloat { (x + offset) / max(zoom, 0.01) }
    private var shown: RulerState? { live ?? state }

    /// Where each marker is, on screen.
    private func positions(_ s: RulerState) -> [(Marker, CGFloat)] {
        var out: [(Marker, CGFloat)] = [(.firstLine, x(s.textLeft + s.firstLine)), (.head, x(s.textLeft + s.head)),
                                         (.left, x(s.textLeft + s.head)), (.tail, x(s.textLeft + s.textWidth - s.tail))]
        out += s.tabs.enumerated().map { (.tab($0.offset), x(s.textLeft + $0.element)) }
        return out
    }

    private func marker(at point: CGPoint) -> Marker? {
        guard let s = shown else { return nil }
        let top = point.y < bounds.height * 0.45
        let candidates = positions(s).filter { marker, position in
            guard abs(position - point.x) <= 14 else { return false }
            switch marker {
            case .firstLine: return top
            case .head: return !top && point.y < bounds.height - 6
            case .left: return point.y >= bounds.height - 8
            case .tail: return !top
            case .tab: return true
            }
        }
        return candidates.min { abs($0.1 - point.x) < abs($1.1 - point.x) }?.0
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer is UIPanGestureRecognizer else { return state != nil }
        return state != nil && marker(at: gestureRecognizer.location(in: self)) != nil
    }

    @objc private func pan(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.location(in: self)
        switch gesture.state {
        case .began:
            guard let s = state, let found = marker(at: point) else { return }
            dragging = (found, s, false); live = s
        case .changed:
            guard var drag = dragging else { return }
            var s = drag.start
            let free = gesture.modifierFlags.contains(.alternate)
            let raw = page(point.x) - s.textLeft
            let value = free ? raw : RulerState.snapped(raw)
            let limit = max(0, s.textWidth - 24)
            switch drag.marker {
            case .firstLine: s.firstLine = min(max(0, value), limit - s.tail)
            case .head: s.head = min(max(0, value), limit - s.tail)
            case .left:
                // The box moves both indents, keeping the first line where it is relative to the rest.
                let moved = min(max(0, value), limit - s.tail) - drag.start.head
                s.head = drag.start.head + moved; s.firstLine = min(max(0, drag.start.firstLine + moved), limit - s.tail)
            case .tail: s.tail = min(max(0, s.textWidth - value), max(0, s.textWidth - s.head - 24))
            case .tab(let index):
                drag.removing = point.y > bounds.height + 22 || point.y < -22
                if drag.removing { s.tabs.remove(at: index) } else { s.tabs[index] = min(max(0, value), s.textWidth) }
            }
            dragging = drag; live = s; setNeedsDisplay()
        case .ended:
            if let s = live, s != state { state = s; onChange?(s) }
            dragging = nil; live = nil; setNeedsDisplay()
        default:
            dragging = nil; live = nil; setNeedsDisplay()
        }
    }

    @objc private func tap(_ gesture: UITapGestureRecognizer) {
        guard var s = state else { return }
        let point = gesture.location(in: self)
        guard marker(at: point) == nil else { return }
        let value = RulerState.snapped(page(point.x) - s.textLeft)
        guard value > 0, value < s.textWidth else { return }
        s.tabs = (s.tabs + [value]).sorted()
        state = s; onChange?(s)
    }

    @objc private func doubleTap(_ gesture: UITapGestureRecognizer) {
        guard var s = state, case .tab(let index)? = marker(at: gesture.location(in: self)) else { return }
        s.tabs.remove(at: index)
        state = s; onChange?(s)
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(), zoom > 0 else { return }
        if let s = shown {
            // The text box's width in white, like the writing area of Word's ruler.
            UIColor.systemBackground.setFill()
            context.fill(CGRect(x: x(s.textLeft), y: 2, width: s.textWidth * zoom, height: bounds.height - 4))
        }
        let unitPixels = pointsPerUnit * zoom
        let majorStep = max(1, ceil(36 / unitPixels))
        let step = unitPixels * majorStep / 5
        guard step.isFinite, step > 0 else { return }
        let first = max(0, Int(floor(offset / step)))
        let last = max(first, Int(ceil((offset + bounds.width) / step)))
        context.setStrokeColor(UIColor.tertiaryLabel.cgColor)
        for index in first...last {
            let x = CGFloat(index) * step - offset
            let major = index % 5 == 0
            context.move(to: CGPoint(x: x, y: bounds.height))
            context.addLine(to: CGPoint(x: x, y: bounds.height - (major ? 9 : 4)))
            if major {
                let value = CGFloat(index) * majorStep / 5
                (String(format: "%.0f", value) as NSString).draw(at: CGPoint(x: x + 3, y: 1), withAttributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular), .foregroundColor: UIColor.secondaryLabel])
            }
        }
        context.strokePath()
        accessibilityValue = unitName
        guard let s = shown else { return }
        let ink = UIColor.label.withAlphaComponent(0.75), fill = UIColor.systemBackground
        func triangle(at px: CGFloat, pointingDown: Bool) {
            let h: CGFloat = 7, w: CGFloat = 6
            let path = UIBezierPath()
            if pointingDown {
                path.move(to: CGPoint(x: px - w, y: 1)); path.addLine(to: CGPoint(x: px + w, y: 1)); path.addLine(to: CGPoint(x: px, y: 1 + h))
            } else {
                let base = bounds.height - 9
                path.move(to: CGPoint(x: px - w, y: base)); path.addLine(to: CGPoint(x: px + w, y: base)); path.addLine(to: CGPoint(x: px, y: base - h))
            }
            path.close(); fill.setFill(); path.fill(); ink.setStroke(); path.lineWidth = 1; path.stroke()
        }
        triangle(at: x(s.textLeft + s.firstLine), pointingDown: true)
        triangle(at: x(s.textLeft + s.head), pointingDown: false)
        let box = UIBezierPath(rect: CGRect(x: x(s.textLeft + s.head) - 6, y: bounds.height - 8, width: 12, height: 6))
        fill.setFill(); box.fill(); ink.setStroke(); box.lineWidth = 1; box.stroke()
        triangle(at: x(s.textLeft + s.textWidth - s.tail), pointingDown: false)
        // Tab stops as Word's "L".
        let tab = UIBezierPath()
        for stop in s.tabs {
            let px = x(s.textLeft + stop)
            tab.move(to: CGPoint(x: px, y: bounds.height - 14)); tab.addLine(to: CGPoint(x: px, y: bounds.height - 6))
            tab.addLine(to: CGPoint(x: px + 6, y: bounds.height - 6))
        }
        ink.setStroke(); tab.lineWidth = 2; tab.stroke()
        if let drag = dragging, case .tab = drag.marker, drag.removing {
            ("Solte para tirar" as NSString).draw(at: CGPoint(x: 8, y: bounds.height - 13), withAttributes: [.font: UIFont.systemFont(ofSize: 9), .foregroundColor: UIColor.secondaryLabel])
        }
    }
}
#endif
