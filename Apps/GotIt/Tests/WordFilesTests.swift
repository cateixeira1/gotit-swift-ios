import XCTest
import GotItDomain
import GotItCanvas
import GotItDocx
@testable import GotItCanvasUI
@testable import GotItApp

/// Word documents become notes whose tables and pictures sit where their place in the text falls,
/// and notes become Word documents with the tables back in the text at the same place.
@MainActor
final class WordFilesTests: XCTestCase {
    private func note() -> CanvasDocument {
        var note = CanvasDocument(title: "Word", defaultStyle: .init(fontSize: 18))
        note.canvas.margins = .word
        return note
    }

    private func paragraphs(_ count: Int, prefix: String) -> [TextRun] {
        (0..<count).map { TextRun("\(prefix) \($0): texto de um parágrafo comum, longo o bastante para ocupar uma linha inteira.\n", style: BlockStyle(fontSize: 12)) }
    }

    func testTablesAndPicturesGoWhereTheTextPutsThem() throws {
        var runs = paragraphs(6, prefix: "Antes")
        let tableOffset = (RichText(runs: runs).plainText as NSString).length
        runs += paragraphs(4, prefix: "Depois")
        let pictureOffset = (RichText(runs: runs).plainText as NSString).length
        runs += paragraphs(3, prefix: "Fim")
        var table = CanvasTable(rows: 3, columns: 2, width: 300)
        table.cells[0][0].text = RichText("Nome"); table.cells[2][1].text = RichText("Valor")
        let picture = DocxImage(data: Data(), mediaType: "image/png", width: 200, height: 100)
        let content = DocxContent(runs: runs, objects: [
            DocxObject(kind: .table(table), placement: .inline(.center), offset: tableOffset),
            DocxObject(kind: .image(picture), placement: .inline(.leading), offset: pictureOffset),
        ])
        let asset = Asset(hash: String(repeating: "a", count: 64), mediaType: "image/png", byteCount: 10)
        let empty = note()
        let document = try CommandEngine.applying(try WordDocuments.commands(for: content, into: empty, pictures: [1: asset]), to: empty)
        try DocumentValidator.validate(document)
        let story = try XCTUnwrap(document.blocks.first { $0.textFlowID == $0.id })
        XCTAssertEqual(try StoryEditing.joined(story: story.id, in: document).text.string, RichText(runs: runs).plainText)
        let tableBlock = try XCTUnwrap(document.blocks.first { if case .table = $0.content { return true }; return false })
        let image = try XCTUnwrap(document.blocks.first { if case .image = $0.content { return true }; return false })
        XCTAssertEqual(tableBlock.effectivePresentation.wrap, .topAndBottom)
        // Centred in the text area; the text before ends above it, the text after starts below it.
        let area = document.canvas.textArea
        XCTAssertEqual(tableBlock.layout.frame.x + tableBlock.layout.frame.width / 2, area.x + area.width / 2, accuracy: 1)
        let before = try WordDocuments.spot(of: tableOffset - 2, story: story.id, in: document)
        let after = try WordDocuments.spot(of: tableOffset, story: story.id, in: document)
        XCTAssertLessThan(before.y, tableBlock.layout.frame.y)
        XCTAssertGreaterThanOrEqual(after.y, tableBlock.layout.frame.y + tableBlock.layout.frame.height)
        let afterPicture = try WordDocuments.spot(of: pictureOffset, story: story.id, in: document)
        XCTAssertGreaterThanOrEqual(afterPicture.y, image.layout.frame.y + image.layout.frame.height)
        XCTAssertEqual(image.layout.frame.x, area.x, accuracy: 0.5)
        // Back to Word: each object in the text where it was.
        let back = try WordDocuments.content(of: document, story: story.id, image: { _ in nil }, data: { _ in Data([0x89, 0x50, 0x4E, 0x47]) }, drawingData: { _ in nil })
        XCTAssertEqual(back.plainText, RichText(runs: runs).plainText)
        let offsets = back.objects.map(\.offset)
        XCTAssertEqual(offsets, [tableOffset, pictureOffset])
        XCTAssertEqual(back.objects.first?.placement, .inline(.center))
    }

    func testALongTableContinuesOnTheNextPageWithItsHeader() throws {
        var runs = paragraphs(3, prefix: "Antes")
        let offset = (RichText(runs: runs).plainText as NSString).length
        runs += paragraphs(2, prefix: "Depois")
        var table = CanvasTable(rows: 60, columns: 2, width: 300)
        table.headerRow = true
        for row in 0..<60 { table.cells[row][0].text = RichText("Linha \(row)") }
        let content = DocxContent(runs: runs, objects: [DocxObject(kind: .table(table), placement: .inline(.leading), offset: offset)])
        let empty = note()
        let document = try CommandEngine.applying(try WordDocuments.commands(for: content, into: empty, pictures: [:]), to: empty)
        let parts = document.blocks.compactMap { block -> (CanvasTable, UUID?)? in
            if case .table(let t) = block.content { return (t, document.pageID(for: block.id)) }; return nil
        }
        XCTAssertGreaterThanOrEqual(parts.count, 2)
        XCTAssertEqual(Set(parts.map(\.1)).count, parts.count, "each part on its own page")
        // Every row once (the header again on each part), in order.
        let rows = parts.flatMap { part in part.0.cells.map(\.[0].text.plainText).filter { $0 != "Linha 0" } }
        XCTAssertEqual(rows, (1..<60).map { "Linha \($0)" })
        XCTAssertTrue(parts.allSatisfy { $0.0.headerRow && $0.0.cells[0][0].text.plainText == "Linha 0" })
        // The text after the table is after its last part.
        let story = try XCTUnwrap(document.blocks.first { $0.textFlowID == $0.id })
        let spot = try WordDocuments.spot(of: offset, story: story.id, in: document)
        let lastPart = try XCTUnwrap(document.blocks.last { if case .table = $0.content { return true }; return false })
        XCTAssertEqual(spot.page, document.pageID(for: lastPart.id))
        XCTAssertGreaterThanOrEqual(spot.y, lastPart.layout.frame.y + lastPart.layout.frame.height)
    }

    func testPageBreaksStartANewPage() throws {
        var broken = BlockStyle(fontSize: 12); broken.paragraph = ParagraphFormat(pageBreakBefore: true)
        let runs = [TextRun("Primeira página\n", style: BlockStyle(fontSize: 12)), TextRun("Segunda página\n", style: broken)]
        let empty = note()
        let document = try CommandEngine.applying(try WordDocuments.commands(for: DocxContent(runs: runs), into: empty, pictures: [:]), to: empty)
        XCTAssertEqual(document.pages.count, 2)
        let story = try XCTUnwrap(document.blocks.first { $0.textFlowID == $0.id })
        let fragments = document.textFlowFragments(story: story.id)
        XCTAssertEqual(fragments.count, 2)
        if case .text(let second) = fragments.last?.content { XCTAssertEqual(second.plainText, "Segunda página\n") }
    }

    /// Saving back: the link lives in the app (not in the note), and the first save keeps the
    /// original as "name (original).docx" without ever writing over an older copy.
    func testWordLinkAndOriginalCopy() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("WordLink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Contrato \(UUID().uuidString.prefix(6)).docx")
        try Data("original".utf8).write(to: url)
        let id = UUID()
        let saved = WordLinks.all()
        defer { WordLinks.store(saved) }
        WordLinks.link(id, to: url, losses: ["comentários"])
        let entry = try XCTUnwrap(WordLinks.entry(id))
        XCTAssertFalse(entry.savedOnce)
        XCTAssertEqual(entry.losses, ["comentários"])
        XCTAssertEqual(WordLinks.resolve(entry)?.standardizedFileURL.path, url.standardizedFileURL.path)
        XCTAssertEqual(WordLinks.stamp(of: url), entry.stamp)
        let first = try WordLinks.keepOriginal(of: url)
        let second = try WordLinks.keepOriginal(of: url)
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        XCTAssertEqual(first.lastPathComponent, url.deletingPathExtension().lastPathComponent + " (original).docx")
        XCTAssertEqual(second.lastPathComponent, url.deletingPathExtension().lastPathComponent + " (original 2).docx")
        XCTAssertEqual(try Data(contentsOf: first), Data("original".utf8))
        WordLinks.saved(id, stamp: nil)
        XCTAssertTrue(try XCTUnwrap(WordLinks.entry(id)).savedOnce)
        // A file that is not .docx is never linked.
        let other = folder.appendingPathComponent("x.txt")
        try Data().write(to: other)
        let otherID = UUID()
        WordLinks.link(otherID, to: other, losses: [])
        XCTAssertNil(WordLinks.entry(otherID))
    }

    /// Exported Word and PDF copies are left in the temporary folder by the share sheet: the next
    /// launch removes them (security review, 11/12/2026). Other names stay.
    func testExportedCopiesAreTemporaryLeftovers() {
        XCTAssertTrue(TemporaryFiles.isOurs("Word-\(UUID().uuidString)"))
        XCTAssertTrue(TemporaryFiles.isOurs("PDF-\(UUID().uuidString)"))
        XCTAssertFalse(TemporaryFiles.isOurs("Word-relatorio"))
        XCTAssertFalse(TemporaryFiles.isOurs("PDF-"))
    }
}
