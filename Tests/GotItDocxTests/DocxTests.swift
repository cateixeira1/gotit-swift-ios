import Foundation
import Testing
@testable import GotItDocx
import GotItDomain

private func sample() throws -> Data {
    let url = try #require(Bundle.module.url(forResource: "sample", withExtension: "docx", subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

private func run(_ content: DocxContent, _ text: String) -> TextRun? { content.runs.first { $0.text.contains(text) } }

/// UTF-16 offset where `text` starts in the story.
private func offset(_ content: DocxContent, _ text: String) -> Int { (content.plainText as NSString).range(of: text).location }

private func close(_ a: Double?, _ b: Double, _ tolerance: Double = 0.6) -> Bool { a.map { abs($0 - b) <= tolerance } ?? false }

@Test func readsTextAndItsFormatting() throws {
    let content = try DocxReader.read(sample())
    #expect(content.title == "Contrato de teste")
    let text = content.plainText
    #expect(text.hasPrefix("Contrato de locação\nCláusulas\nTexto negrito e itálico"))
    #expect(text.hasSuffix("\n"))
    #expect(run(content, "negrito")?.style.bold == true)
    #expect(run(content, "itálico")?.style.italic == true)
    #expect(run(content, "sublinhado")?.style.underline == true)
    #expect(run(content, "vermelho")?.style.foreground == "#FF0000")
    #expect(run(content, "marcado")?.style.background == "#FFFF00")
    #expect(run(content, "grande")?.style.fontSize == 14)
    #expect(run(content, "grande")?.style.fontName == "Arial")
    #expect(run(content, "site")?.style.link == "https://example.com/contrato")
    #expect(run(content, "Contrato de locação")?.style.namedStyle == "title")
    let heading = try #require(run(content, "Cláusulas"))
    #expect(heading.style.namedStyle == "heading1")
    #expect(heading.style.paragraph?.keepWithNext == true)
    let justified = try #require(run(content, "Parágrafo justificado"))
    #expect(justified.style.alignment == .justified)
    #expect(close(justified.style.paragraph?.firstLineIndent, 1.25 / 2.54 * 72))
    #expect((justified.style.paragraph?.lineSpacing ?? 0) > 0)
    #expect((justified.style.paragraph?.paragraphSpacing ?? 0) >= 6)
    let tab = try #require(run(content, "Valor:"))
    #expect(tab.text.contains("\t"))
    #expect(tab.style.paragraph?.tabStops?.count == 1)
    #expect(close(tab.style.paragraph?.tabStops?.first, 8 / 2.54 * 72))
}

@Test func readsListsAndToDoItems() throws {
    let content = try DocxReader.read(sample())
    #expect(run(content, "Primeiro item")?.style.paragraph?.list == .bullet)
    #expect(run(content, "Segundo item")?.style.paragraph?.list == .bullet)
    #expect(run(content, "Um\n")?.style.paragraph?.list == .numbered)
    #expect(run(content, "Três")?.style.paragraph?.list == .numbered)
    let pending = try #require(run(content, "Pendente"))
    #expect(pending.style.paragraph?.list == .task)
    #expect(pending.style.paragraph?.checked == nil)
    let done = try #require(run(content, "Feito"))
    #expect(done.style.paragraph?.list == .task)
    #expect(done.style.paragraph?.checked == true)
    #expect(!content.plainText.contains("☐"))
    #expect(!content.plainText.contains("☑"))
}

@Test func readsTablesPicturesAndWhereTheyGo() throws {
    let content = try DocxReader.read(sample())
    #expect(content.objects.count == 3)
    guard case .table(let table) = content.objects[0].kind else { Issue.record("first object is not the table"); return }
    #expect(table.rowCount == 3 && table.columnCount == 3)
    #expect(table.headerRow)
    #expect(table.cells[0][0].text.plainText == "L0C0")
    #expect(table.cells[1][0].text.plainText == "L1C0\nL1C1")
    #expect(table.cells[1][1].text.plainText == "")
    #expect(table.cells[2][2].background == "#FFFF00")
    #expect(table.borderWidth > 0)
    #expect(content.losses.contains(.mergedCells))
    #expect(content.objects[0].offset == offset(content, "Valor:"))

    guard case .image(let picture) = content.objects[1].kind else { Issue.record("second object is not a picture"); return }
    #expect(picture.mediaType == "image/png")
    #expect(close(picture.width, 4 / 2.54 * 72))
    #expect(close(picture.height, 2 / 2.54 * 72))
    #expect(content.objects[1].placement == .inline(.center))
    #expect(content.objects[1].offset == offset(content, "Antes da quebra"))

    guard case .image = content.objects[2].kind else { Issue.record("third object is not a picture"); return }
    guard case .floating(let x, let xFrom, let y, let yFrom, let wrap) = content.objects[2].placement else { Issue.record("not floating"); return }
    #expect(close(x, 1_080_000 / 12_700))
    #expect(xFrom == .page)
    #expect(close(y, 10))
    #expect(yFrom == .paragraph)
    #expect(wrap == .bounds)
    #expect(content.objects[2].offset == offset(content, "Texto ao lado"))
}

@Test func readsPageBreaksNotesAndRevisions() throws {
    let content = try DocxReader.read(sample())
    let text = content.plainText
    #expect(text.contains("Antes da quebra\ndepois da quebra\n"))
    #expect(run(content, "depois da quebra")?.style.paragraph?.pageBreakBefore == true)
    #expect(run(content, "Antes da quebra")?.style.paragraph?.pageBreakBefore != true)
    // The footnote's mark stays in the text; its text goes to "Notas" at the end.
    let mark = try #require(content.runs.first { $0.text.hasPrefix("1") && $0.style.baseline == .superscript })
    #expect(mark.text == "1\n")
    #expect(text.contains("Notas\n"))
    #expect(text.contains("Nota de rodapé."))
    // A tracked deletion is gone, an insertion stays.
    #expect(text.contains("Apagado e inserido. ficou"))
    #expect(!text.contains("sumiu"))
    #expect(content.losses.contains(.revisions))
}

@Test func readsThePage() throws {
    let content = try DocxReader.read(sample())
    let page = content.page
    #expect(close(page.size.width, 21 / 2.54 * 72))
    #expect(close(page.size.height, 29.7 / 2.54 * 72))
    #expect(close(page.margins.top, 2.5 / 2.54 * 72))
    #expect(close(page.margins.left, 3 / 2.54 * 72))
    #expect(close(page.margins.right, 2 / 2.54 * 72))
    #expect(page.header?.text == "Escritório Teste")
    #expect(page.header?.alignment == .center)
    #expect(page.footer == nil)
    #expect(page.pageNumbers?.place == .footer)
    #expect(page.pageNumbers?.alignment == .trailing)
    #expect(page.pageNumbers?.format == .number)
}

@Test func whatWordWritesComesBackTheSame() throws {
    let first = try DocxReader.read(sample())
    let data = DocxWriter.write(first)
    let second = try DocxReader.read(data)
    #expect(second.plainText == first.plainText)
    #expect(second.title == first.title)
    #expect(second.objects.count == first.objects.count)
    for (a, b) in zip(first.objects, second.objects) { #expect(a.offset == b.offset) }
    if case .table(let a) = first.objects[0].kind, case .table(let b) = second.objects[0].kind {
        #expect(a.cells.map { $0.map(\.text.plainText) } == b.cells.map { $0.map(\.text.plainText) })
        #expect(a.headerRow == b.headerRow)
        #expect(zip(a.columnWidths, b.columnWidths).allSatisfy { abs($0 - $1) < 0.1 })
    } else { Issue.record("table lost") }
    #expect(second.page.header?.text == first.page.header?.text)
    #expect(second.page.pageNumbers == first.page.pageNumbers)
    #expect(abs(second.page.margins.left - first.page.margins.left) < 0.1)
    // Formatting of each piece of text.
    for text in ["negrito", "itálico", "vermelho", "marcado", "grande", "site", "Cláusulas", "Primeiro item", "Três", "Pendente", "Feito", "depois da quebra"] {
        let a = try #require(run(first, text)), b = try #require(run(second, text))
        #expect(a.style.bold == b.style.bold, "\(text)")
        #expect(a.style.italic == b.style.italic, "\(text)")
        #expect(a.style.foreground == b.style.foreground, "\(text)")
        #expect(a.style.background == b.style.background, "\(text)")
        #expect(a.style.fontSize == b.style.fontSize, "\(text)")
        #expect(a.style.link == b.style.link, "\(text)")
        #expect(a.style.namedStyle == b.style.namedStyle, "\(text)")
        #expect(a.style.paragraph?.list == b.style.paragraph?.list, "\(text)")
        #expect(a.style.paragraph?.checked == b.style.paragraph?.checked, "\(text)")
        #expect(a.style.paragraph?.pageBreakBefore == b.style.paragraph?.pageBreakBefore, "\(text)")
        #expect(abs((a.style.paragraph?.headIndent ?? 0) - (b.style.paragraph?.headIndent ?? 0)) < 0.1, "\(text)")
        #expect(abs((a.style.paragraph?.firstLineIndent ?? 0) - (b.style.paragraph?.firstLineIndent ?? 0)) < 0.1, "\(text)")
    }
}

@Test func aNoteBecomesWordAndComesBack() throws {
    var heading = BlockStyle(fontSize: 24, bold: true); heading.namedStyle = "heading1"
    heading.paragraph = ParagraphFormat(paragraphSpacing: 8, keepWithNext: true)
    let body = BlockStyle(fontSize: 18)
    var numbered = body; numbered.paragraph = ParagraphFormat(list: .numbered, listStart: 3)
    var task = body; task.paragraph = ParagraphFormat(list: .task, checked: true)
    var broken = body; broken.paragraph = ParagraphFormat(pageBreakBefore: true)
    var linked = body; linked.link = "https://example.org"; linked.underline = true
    var lined = body; lined.paragraph = ParagraphFormat(lineSpacing: 6, headIndent: 20, firstLineIndent: 40, tailIndent: 10, tabStops: [100])
    let runs = [TextRun("Título\n", style: heading), TextRun("Item três\nItem quatro\n", style: numbered), TextRun("Feito\n", style: task),
                TextRun("Nova página com ", style: broken), TextRun("link", style: { var s = linked; s.paragraph = broken.paragraph; return s }()),
                TextRun("\n", style: broken), TextRun("Recuos\tR$ 1\u{2028}linha 2\n", style: lined)]
    var table = CanvasTable(rows: 2, columns: 2, width: 200)
    table.cells[0][0].text = RichText("A"); table.cells[1][1].text = RichText("D\nE"); table.cells[1][0].background = "#FF0000"
    let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + [UInt8](repeating: 0, count: 16))
    let image = DocxImage(data: png, mediaType: "image/png", width: 50, height: 30)
    var page = DocxPage(size: .a4, margins: .word)
    page.header = DocxBand(text: "Cabeçalho", alignment: .trailing)
    page.pageNumbers = PageNumbering(place: .footer, alignment: .center, format: .pageOfTotal, startAt: 1, skipFirstPage: true)
    let content = DocxContent(runs: runs, objects: [
        DocxObject(kind: .table(table), placement: .inline(.center), offset: ("Título\n" as NSString).length),
        DocxObject(kind: .image(image), placement: .floating(x: 300, xFrom: .page, y: 400, yFrom: .page, wrap: .topAndBottom), offset: 0, page: 0),
    ], page: page, title: "Nota")
    let back = try DocxReader.read(DocxWriter.write(content))
    #expect(back.plainText == "Título\nItem três\nItem quatro\nFeito\nNova página com link\nRecuos\tR$ 1\u{2028}linha 2\n")
    #expect(run(back, "Título")?.style.namedStyle == "heading1")
    #expect(run(back, "Título")?.style.paragraph?.keepWithNext == true)
    #expect(run(back, "Item três")?.style.paragraph?.list == .numbered)
    #expect(run(back, "Item três")?.style.paragraph?.listStart == 3)
    #expect(run(back, "Item quatro")?.style.paragraph?.listStart == nil)
    #expect(run(back, "Feito")?.style.paragraph?.list == .task)
    #expect(run(back, "Feito")?.style.paragraph?.checked == true)
    #expect(run(back, "Nova página")?.style.paragraph?.pageBreakBefore == true)
    #expect(run(back, "link")?.style.link == "https://example.org")
    let recuos = try #require(run(back, "Recuos")).style.paragraph
    #expect(close(recuos?.headIndent, 20, 0.1))
    #expect(close(recuos?.firstLineIndent, 40, 0.1))
    #expect(close(recuos?.tailIndent, 10, 0.1))
    #expect(recuos?.tabStops == [100])
    #expect(close(recuos?.lineSpacing, 6, 0.2))
    #expect(close(run(back, "Título")?.style.paragraph?.paragraphSpacing, 8, 0.1))
    #expect(back.objects.count == 2)
    let tableObject = back.objects.first { if case .table = $0.kind { return true }; return false }
    if case .table(let t) = tableObject?.kind {
        #expect(t.cells[0][0].text.plainText == "A")
        #expect(t.cells[1][1].text.plainText == "D\nE")
        #expect(t.cells[1][0].background == "#FF0000")
        #expect(tableObject?.offset == ("Título\n" as NSString).length)
        #expect(tableObject?.placement == .inline(.center))
    } else { Issue.record("table lost") }
    let pictureObject = back.objects.first { if case .image = $0.kind { return true }; return false }
    if case .floating(let x, .page, let y, .page, .topAndBottom) = pictureObject?.placement {
        #expect(close(x, 300, 0.1)); #expect(close(y, 400, 0.1))
        #expect(pictureObject?.offset == 0)
    } else { Issue.record("floating picture lost: \(String(describing: pictureObject?.placement))") }
    #expect(back.page.header?.text == "Cabeçalho")
    #expect(back.page.header?.alignment == .trailing)
    #expect(back.page.pageNumbers == PageNumbering(place: .footer, alignment: .center, format: .pageOfTotal, startAt: 1, skipFirstPage: true))
    #expect(back.title == "Nota")
}

// MARK: Refusals

@Test func refusesWhatIsNotAWordDocument() {
    #expect(throws: DocxError.self) { try DocxReader.read(Data("não é zip".utf8)) }
    var zip = ZipWriter()
    zip.add("hello.txt", Data("oi".utf8))
    #expect(throws: DocxError.notDocx("Não é um documento do Word (.docx).")) { try DocxReader.read(zip.finish()) }
}

@Test func refusesDeclarationsInTheXML() {
    var zip = ZipWriter()
    zip.add("word/document.xml", Data("<?xml version=\"1.0\"?><!DOCTYPE lol [<!ENTITY a \"aaaa\">]><w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"><w:body/></w:document>".utf8))
    #expect(throws: DocxError.refused("O documento contém declarações não permitidas.")) { try DocxReader.read(zip.finish()) }
}

@Test func refusesZipBombsAndDamage() throws {
    var zip = ZipWriter()
    zip.add("word/document.xml", Data(repeating: 0x41, count: 100))
    var bytes = [UInt8](zip.finish())
    // The central directory entry starts after the local entry (30 + name + data).
    let central = 30 + "word/document.xml".utf8.count + 100
    #expect(bytes[central] == 0x50 && bytes[central + 1] == 0x4B)
    // Claimed as deflated to 50 MB from 100 bytes: refused before anything is unpacked.
    var bomb = bytes
    bomb[central + 10] = 8
    let big = 50 << 20
    for i in 0..<4 { bomb[central + 24 + i] = UInt8(big >> (8 * i) & 0xFF) }
    var reader = try ZipReader(Data(bomb))
    #expect(throws: DocxError.refused("Uma parte do documento se expande demais.")) { _ = try reader.read("word/document.xml") }
    // A changed byte fails the checksum.
    bytes[30 + "word/document.xml".utf8.count] ^= 0xFF
    var damaged = try ZipReader(Data(bytes))
    #expect(throws: DocxError.self) { _ = try damaged.read("word/document.xml") }
    // Password-protected entries are refused.
    var locked = [UInt8](zip.finish())
    locked[central + 8] |= 1
    #expect(throws: DocxError.refused("O documento está protegido por senha.")) { _ = try ZipReader(Data(locked)) }
}

@Test func zipRoundTrip() throws {
    var zip = ZipWriter()
    zip.add("a.txt", Data("primeiro".utf8))
    zip.add("pasta/b.bin", Data((0..<1000).map { UInt8($0 % 251) }))
    var reader = try ZipReader(zip.finish())
    #expect(try reader.read("a.txt") == Data("primeiro".utf8))
    #expect(try reader.read("/PASTA/b.bin") == Data((0..<1000).map { UInt8($0 % 251) }))
}
