/// Words the screen uses for the open item: "documento" (A4 page) or "nota" (the yellow ruled
/// page, once called "nota simples"), with Portuguese gender agreement.
public struct ItemWords: Equatable, Sendable {
    public let isNote: Bool

    public init(isNote: Bool) { self.isNote = isNote }
    public init(_ document: CanvasDocument?) { isNote = document?.canvas.isSimpleNote ?? false }

    public var noun: String { isNote ? "nota" : "documento" }
    public var Noun: String { isNote ? "Nota" : "Documento" }
    /// "o documento" / "a nota".
    public var the: String { isNote ? "a nota" : "o documento" }
    public var The: String { isNote ? "A nota" : "O documento" }
    /// "este documento" / "esta nota".
    public var this: String { isNote ? "esta nota" : "este documento" }
    public var This: String { isNote ? "Esta nota" : "Este documento" }
    /// "deste documento" / "desta nota".
    public var ofThis: String { isNote ? "desta nota" : "deste documento" }
    /// "neste documento" / "nesta nota".
    public var inThis: String { isNote ? "nesta nota" : "neste documento" }
    /// "no documento" / "na nota".
    public var inThe: String { isNote ? "na nota" : "no documento" }
    /// "do documento" / "da nota".
    public var ofThe: String { isNote ? "da nota" : "do documento" }

    /// Agreement: the feminine form when the item is a note.
    public func g(_ masculine: String, _ feminine: String) -> String { isNote ? feminine : masculine }
}
