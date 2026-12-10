import Foundation
import GotItDomain

/// What a Word document becomes in Got It!, and what a note becomes in Word, in the terms of the
/// note (runs of `TextRun`, `CanvasTable`, page settings). Where an object goes on a page needs
/// the text laid out, which only the app can do (TextKit), so objects carry the place in the text
/// they belong to and the app puts them on the pages.
public struct DocxContent: Sendable {
    /// The document's text as one story; paragraphs end with "\n" (the last one too).
    public var runs: [TextRun]
    public var objects: [DocxObject]
    public var page: DocxPage
    public var title: String?
    /// What the document had that the note does not keep.
    public var losses: Set<DocxLoss>
    public init(runs: [TextRun] = [], objects: [DocxObject] = [], page: DocxPage = .init(), title: String? = nil, losses: Set<DocxLoss> = []) {
        self.runs = runs; self.objects = objects; self.page = page; self.title = title; self.losses = losses
    }
    public var plainText: String { runs.map(\.text).joined() }
}

public enum DocxLoss: String, CaseIterable, Sendable, Comparable {
    case comments, revisions, mergedCells, textBoxes, shapes, charts, equations, embedded, oldImages, columns, sections, fields, tooManyImages, nestedTables, cellImages
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    /// How the loss is told to the user.
    public var text: String {
        switch self {
        case .comments: "Comentários não foram trazidos."
        case .revisions: "Alterações controladas foram aceitas."
        case .mergedCells: "Células mescladas foram separadas (o texto fica na primeira)."
        case .textBoxes: "Caixas de texto do Word vieram como texto comum, no fim."
        case .shapes: "Formas e desenhos do Word não foram trazidos."
        case .charts: "Gráficos e SmartArt não foram trazidos."
        case .equations: "Equações vieram como texto simples."
        case .embedded: "Objetos incorporados (planilhas, arquivos) não foram trazidos."
        case .oldImages: "Imagens em formatos antigos (EMF/WMF) não foram trazidas."
        case .columns: "O texto em colunas virou uma coluna só."
        case .sections: "Seções com tamanhos ou margens diferentes usam as da última seção."
        case .fields: "Campos automáticos (sumário, índice) ficaram como texto."
        case .tooManyImages: "Imagens além do limite não foram trazidas."
        case .nestedTables: "Tabelas dentro de tabelas vieram como texto da célula."
        case .cellImages: "Imagens dentro de tabelas não foram trazidas."
        }
    }
}

public struct DocxPage: Equatable, Sendable {
    public var size: CanvasSize
    public var margins: PageMargins
    public var header: DocxBand?
    public var footer: DocxBand?
    public var pageNumbers: PageNumbering?
    public init(size: CanvasSize = .a4, margins: PageMargins = .word, header: DocxBand? = nil, footer: DocxBand? = nil, pageNumbers: PageNumbering? = nil) {
        self.size = size; self.margins = margins; self.header = header; self.footer = footer; self.pageNumbers = pageNumbers
    }
}

/// A header or footer: its text, a picture (the first one in it) and where it sits.
public struct DocxBand: Equatable, Sendable {
    public var text: String
    public var alignment: BandAlignment
    public var image: DocxImage?
    /// Distance from the paper's edge to the band's text, and the band's height.
    public var height: Double
    public init(text: String, alignment: BandAlignment = .center, image: DocxImage? = nil, height: Double = PageMargins.centimeters(2)) {
        self.text = text; self.alignment = alignment; self.image = image; self.height = height
    }
}

public struct DocxImage: Equatable, Sendable {
    /// The bytes as they were in the document (PNG, JPEG, GIF, BMP, TIFF): the app decodes and
    /// encodes them again before keeping them.
    public var data: Data
    public var mediaType: String
    /// Size on the page, in points.
    public var width: Double
    public var height: Double
    public var caption: String?
    public init(data: Data, mediaType: String, width: Double, height: Double, caption: String? = nil) {
        self.data = data; self.mediaType = mediaType; self.width = width; self.height = height; self.caption = caption
    }
}

public struct DocxObject: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case table(CanvasTable)
        case image(DocxImage)
    }
    public enum Origin: String, Equatable, Sendable {
        /// The paper's edge.
        case page
        /// The text area (inside the margins).
        case margin
        /// The paragraph the object belongs to (vertical only).
        case paragraph
    }
    public enum Placement: Equatable, Sendable {
        /// In the text, on its own line(s), aligned like its paragraph.
        case inline(TextAlignment)
        /// Free on the page; the text wraps around it as `wrap` says.
        case floating(x: Double, xFrom: Origin, y: Double, yFrom: Origin, wrap: TextWrapMode)
    }
    public var kind: Kind
    public var placement: Placement
    /// UTF-16 offset in the story where the object belongs: the start of the paragraph that
    /// follows it (inline) or of the paragraph it is anchored to (floating).
    public var offset: Int
    /// Export only: the page the object is on (index from 0), for floating objects.
    public var page: Int?
    public init(kind: Kind, placement: Placement, offset: Int, page: Int? = nil) {
        self.kind = kind; self.placement = placement; self.offset = offset; self.page = page
    }
}

public enum DocxNamedStyle {
    /// Got It!'s named styles and the Word style each one is.
    public static let wordStyles: [(id: String, wordID: String, wordName: String)] = [
        ("title", "Title", "Title"), ("subtitle", "Subtitle", "Subtitle"),
        ("heading1", "Heading1", "heading 1"), ("heading2", "Heading2", "heading 2"), ("quote", "Quote", "Quote"),
    ]
    static func gotIt(wordName: String) -> String? {
        let name = wordName.lowercased()
        if name == "intense quote" { return "quote" }
        return wordStyles.first { $0.wordName.lowercased() == name }?.id
    }
}
