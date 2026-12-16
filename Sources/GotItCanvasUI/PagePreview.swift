#if canImport(UIKit)
import UIKit
import PencilKit
import GotItDomain
import GotItCanvas

@MainActor
public enum PagePreview {
    /// Uses the same block renderer as the editor. Thumbnails represent actual page contents.
    /// `pageIndex`/`pageCount` place the page number of a page projection (nil: not numbered as a page).
    public static func image(document: CanvasDocument, width: CGFloat = 120,
                             asset: (String) -> UIImage?, drawingData: (String) -> Data?,
                             pageIndex: (UUID) -> Int? = { _ in nil }, pageCount: Int? = nil) -> UIImage {
        let size = document.canvas.size
        let scale = width / max(1, size.width)
        let output = CGSize(width: width, height: max(1, size.height * scale))
        return UIGraphicsImageRenderer(size: output).image { context in
            UIColor.white.setFill(); context.fill(CGRect(origin: .zero, size: output))
            context.cgContext.scaleBy(x: scale, y: scale)
            draw(document: document, in: context.cgContext, scale: scale, asset: asset, drawingData: drawingData, pageIndex: pageIndex, pageCount: pageCount)
        }
    }

    /// The note's pages as a PDF at their real size (A4: 595 × 842 points): text stays text where
    /// UIKit draws it as such, drawings and pictures as they are on the page.
    public static func pdf(pages: [CanvasDocument], asset: (String) -> UIImage?, drawingData: (String) -> Data?,
                           pageIndex: (UUID) -> Int? = { _ in nil }, pageCount: Int? = nil,
                           note: (UUID) -> NoteCardPresentation? = { _ in nil }) -> Data {
        let first = pages.first?.canvas.size ?? .a4
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: first.width, height: first.height))
        return renderer.pdfData { context in
            for page in pages {
                let size = page.canvas.size
                context.beginPage(withBounds: CGRect(x: 0, y: 0, width: size.width, height: size.height), pageInfo: [:])
                draw(document: page, in: context.cgContext, scale: 1, asset: asset, drawingData: drawingData, pageIndex: pageIndex, pageCount: pageCount, note: note)
            }
        }
    }

    /// Draws one page (a page projection) in page points.
    static func draw(document: CanvasDocument, in cgContext: CGContext, scale: CGFloat, asset: (String) -> UIImage?, drawingData: (String) -> Data?,
                     pageIndex: (UUID) -> Int?, pageCount: Int?, note: (UUID) -> NoteCardPresentation? = { _ in nil }) {
        let size = document.canvas.size
        let frames = (try? CanvasLayoutEngine.frames(in: document)) ?? [:]
        let context = (cgContext: cgContext, unused: 0)
        do {
            if document.kind == .note {
                let index = document.pages.first.flatMap { page in pageIndex(page.id) } ?? 0
                PageBandsView.draw(document.canvas, pageIndex: index, pageCount: max(1, pageCount ?? 1), image: asset,
                                   fills: document.pages.first.map { document.paperFills(on: $0.id) } ?? [],
                                   background: document.pages.first?.background)
            }
            let folded = Stickers.foldedContent(in: document)
            for block in document.paintOrder() {
                guard !folded.contains(block.id), let frame = frames[block.id] else { continue }
                let rect = CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
                context.cgContext.saveGState()
                context.cgContext.translateBy(x: rect.midX, y: rect.midY)
                context.cgContext.rotate(by: block.effectivePresentation.rotationRadians)
                context.cgContext.translateBy(x: -rect.width / 2, y: -rect.height / 2)
                if case .text(let text) = block.content {
                    let view = UITextView(usingTextLayoutManager: true)
                    view.frame = CGRect(origin: .zero, size: rect.size); view.backgroundColor = .clear
                    let lead: Double = document.followsRuledLines(block.id) ? (document.canvas.ruledLines?.offset(below: frame.y + 4) ?? 0) : 0
                    view.textContainerInset = UIEdgeInsets(top: 4 + CGFloat(lead), left: 4, bottom: 4, right: 4)
                    view.attributedText = TextBridge.shown(text, block: block.id, in: document)
                    view.textContainer.exclusionPaths = ((try? TextFlowEngine.exclusions(for: block.id, in: document)) ?? []).map { exclusion in
                        let path = UIBezierPath()
                        for (index, point) in exclusion.polygon.enumerated() {
                            let p = CGPoint(x: point.x - 4, y: point.y - 4 - lead)
                            if index == 0 { path.move(to: p) } else { path.addLine(to: p) }
                        }
                        path.close(); return path
                    }
                    view.layoutIfNeeded()
                    view.layer.render(in: context.cgContext)
                } else if case .drawing(let ref) = block.content {
                    if let drawing = try? DrawingStorage.drawing(ref, data: drawingData) {
                        drawing.image(from: CGRect(origin: .zero, size: rect.size), scale: scale * 2).draw(in: CGRect(origin: .zero, size: rect.size))
                    }
                } else {
                    let view = CanvasObjectView(frame: CGRect(origin: .zero, size: rect.size))
                    view.block = block; view.asset = block.content.assetHash.flatMap(asset)
                    // A Teia's card shows the note's name, date and first page (exported Teias too).
                    if case .noteReference(let reference) = block.content { view.note = note(reference.documentID) }
                    switch block.content {
                    case .sticker: context.cgContext.setShadow(offset: CGSize(width: 0, height: 4), blur: 5, color: UIColor.black.withAlphaComponent(0.24).cgColor)
                    case .shape(let shape) where shape.kind == .stickyNote || shape.kind == .calendar:
                        context.cgContext.setShadow(offset: CGSize(width: 0, height: 3), blur: 4, color: UIColor.black.withAlphaComponent(0.22).cgColor)
                    default: break
                    }
                    // One shadow for the whole object, not one per stroke of its drawing.
                    context.cgContext.beginTransparencyLayer(auxiliaryInfo: nil)
                    view.draw(view.bounds)
                    context.cgContext.endTransparencyLayer()
                    if let caption = CanvasObjectView.caption(of: block), case .image = block.content {
                        context.cgContext.setShadow(offset: .zero, blur: 0, color: nil)
                        CanvasObjectView.drawCaption(caption, below: view.bounds)
                    }
                }
                context.cgContext.restoreGState()
            }
            for relation in document.relations where relation.kind == .connector {
                guard let first = frames[relation.sourceID], let second = frames[relation.targetID] else { continue }
                let view = ConnectionView(frame: CGRect(x: 0, y: 0, width: size.width, height: size.height))
                view.relation = relation; view.points = ConnectorGeometry.path(from: first, to: second, routing: relation.style?.routing ?? .straight)
                view.draw(view.bounds)
            }
        }
    }
}
#endif
