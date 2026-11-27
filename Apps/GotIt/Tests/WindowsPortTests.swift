import XCTest
import PDFKit
import GotItDomain
import GotItCanvas
@testable import GotItCanvasUI
@testable import GotItApp

/// What came from Got It! for Windows 0.1.1–0.1.4: to-do lists, ruler, titles kept with the next
/// paragraph, ABNT citations, signature line, review of the text, export as PDF.
@MainActor
final class WindowsPortTests: XCTestCase {
    private func story(_ runs: [TextRun], width: Double = 520) -> (CanvasDocument, UUID) {
        var document = CanvasDocument(title: "Porta", defaultStyle: .init(fontSize: 18))
        var block = CanvasBlock(layout: .init(mode: .absolute, frame: .init(x: 70, y: 70, width: width, height: 44)), content: .text(RichText(runs: runs)))
        block.textFlowID = block.id
        document.blocks = [block]
        return (document, block.id)
    }

    func testParagraphFormatsSurviveTheTextView() throws {
        let task = ParagraphFormat(list: .task, checked: true)
        let tabs = ParagraphFormat(headIndent: 18, firstLineIndent: 36, tailIndent: 24, tabStops: [72, 144], keepWithNext: true)
        let lettered = ParagraphFormat(list: .lettered, listStart: 3)
        let rich = RichText(runs: [TextRun("Feito\n", style: .init(paragraph: task)), TextRun("Valor:\tR$ 10\n", style: .init(paragraph: tabs)),
                                   TextRun("Item c", style: .init(paragraph: lettered))])
        let attributed = TextBridge.attributed(rich, base: .init(fontSize: 18))
        let style = try XCTUnwrap(attributed.attribute(.paragraphStyle, at: 8, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(style.tabStops.map(\.location), [72, 144])
        XCTAssertEqual(style.tailIndent, -24)
        XCTAssertEqual(style.firstLineHeadIndent, 36)
        XCTAssertEqual((attributed.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.textLists.first?.markerFormat, TextBridge.doneMarker)
        let back = TextBridge.richText(attributed)
        let formats = back.runs.compactMap(\.style.paragraph)
        XCTAssertTrue(formats.contains { $0.list == .task && $0.checked == true })
        XCTAssertTrue(formats.contains { $0.tabStops == [72, 144] && $0.tailIndent == 24 && $0.keepWithNext == true })
        XCTAssertTrue(formats.contains { $0.list == .lettered && $0.listStart == 3 })
        // Text that never had tab stops of its own stores none.
        let plain = TextBridge.richText(NSAttributedString(string: "x", attributes: [.paragraphStyle: NSParagraphStyle.default]))
        XCTAssertNil(plain.runs.first?.style.paragraph?.tabStops)
    }

    /// A title at the foot of a page goes to the next one with its paragraph (Windows 0.1.4).
    func testTitleIsKeptWithTheNextParagraph() throws {
        let sentence = String(repeating: "Texto corrido para encher a página inteira. ", count: 2)
        let body = BlockStyle(fontSize: 18)
        let heading = BlockStyle(fontSize: 24, bold: true, namedStyle: "heading1")
        let title = "Título que não pode ficar sozinho\n"
        var cut = 0
        // The title at every place near the end of page 1: it never ends a page.
        for count in 14...34 {
            var runs = (0..<count).map { TextRun("\($0) " + sentence + "\n", style: body) }
            runs.append(TextRun(title, style: heading))
            runs.append(TextRun(String(repeating: sentence, count: 3), style: body))
            let (document, id) = story(runs)
            let laid = try CommandEngine.applying(TextPagination.reflow(document.blocks[0], in: document, selection: .init(location: 0, length: 0), incremental: false).commands, to: document)
            let fragments = laid.textFlowFragments(story: id)
            for fragment in fragments.dropLast() {
                guard case .text(let rich) = fragment.content else { continue }
                XCTAssertFalse(rich.plainText.hasSuffix(title), "a title ended page \(count)")
                if fragments.count > 1, fragment.id == fragments[0].id, !rich.plainText.contains("Título"),
                   case .text(let next) = fragments[1].content, next.plainText.hasPrefix("Título") { cut += 1 }
            }
            XCTAssertEqual(try StoryEditing.joined(story: id, in: laid).text.string, runs.map(\.text).joined())
        }
        XCTAssertGreaterThan(cut, 0, "no layout put the title at the top of page 2")
        // The cut itself: before the chain of kept paragraphs at the end of a page.
        let text = NSMutableAttributedString(string: "Corpo\nTítulo\nSubtítulo\nTexto")
        text.addAttribute(.gotItNamedStyle, value: "heading1", range: NSRange(location: 6, length: 7))
        text.addAttribute(.gotItKeepWithNext, value: NSNumber(value: true), range: NSRange(location: 13, length: 10))
        XCTAssertEqual(TextPagination.keepWithNextCut(text, pageStart: 0, pageEnd: 23), 6)
        XCTAssertEqual(TextPagination.keepWithNextCut(text, pageStart: 6, pageEnd: 23), 13, "a page of titles only keeps the first")
    }

    func testCitationWritesTheQuoteAndTheReferencesInOneEdit() throws {
        let text = "Como ensina a doutrina, o dano moral dispensa prova do prejuízo. Isso é pacífico."
        let (document, id) = story([TextRun(text, style: .init(fontSize: 18))])
        let start = (text as NSString).range(of: "o dano").location
        let end = (text as NSString).range(of: " Isso").location
        let livro = ABNT.Source(kind: .livro, authors: ["Carlos Roberto Gonçalves"], values: ["titulo": "Direito civil brasileiro",
            "subtitulo": "responsabilidade civil", "edicao": "15", "local": "São Paulo", "editora": "Saraiva Jur", "ano": "2020"])
        let target = CapturedSelection(story: id, range: NSRange(location: start, length: end - start),
                                       passage: (text as NSString).substring(with: NSRange(location: start, length: end - start)),
                                       font: .systemFont(ofSize: 18), column: 500)
        let edit = CitationEditing.storyEdit(source: livro, kind: .direct, page: "12", at: target, canvas: document.canvas)
        let result = try StoryEditing.apply(edit, to: target.range, story: id, in: document)
        let after = try CommandEngine.applying(result.commands, to: document)
        let joined = try StoryEditing.joined(story: id, in: after).text.string
        XCTAssertTrue(joined.contains("“o dano moral dispensa prova do prejuízo” (Gonçalves, 2020, p. 12)."), joined)
        XCTAssertTrue(joined.contains("\n\nREFERÊNCIAS\n\nGONÇALVES, Carlos Roberto. Direito civil brasileiro: responsabilidade civil. 15. ed. São Paulo: Saraiva Jur, 2020."), joined)
        XCTAssertEqual(after.canvas.abntSources, [livro])
        // A second source: alphabetical order, the first one not repeated.
        let lei = ABNT.Source(kind: .lei, values: ["jurisdicao": "BRASIL", "especie": "Lei", "numero": "10.406", "data": "10 de janeiro de 2002",
            "ementa": "Institui o Código Civil", "publicacao": "Diário Oficial da União", "data_pub": "11 jan. 2002"])
        let range = (joined as NSString).range(of: "Isso é pacífico.")
        let second = CapturedSelection(story: id, range: range, passage: "Isso é pacífico.", font: .systemFont(ofSize: 18), column: 500)
        let again = try StoryEditing.apply(CitationEditing.storyEdit(source: lei, kind: .indirect, page: "", at: second, canvas: after.canvas), to: range, story: id, in: after)
        let final = try StoryEditing.joined(story: id, in: CommandEngine.applying(again.commands, to: after)).text
        let references = final.string.components(separatedBy: "REFERÊNCIAS")[1]
        XCTAssertTrue(final.string.contains("Isso é pacífico (Brasil, 2002)."))
        XCTAssertLessThan((references as NSString).range(of: "BRASIL. Lei").location, (references as NSString).range(of: "GONÇALVES").location)
        XCTAssertEqual(final.string.components(separatedBy: "GONÇALVES, Carlos").count, 2)
        // Bold only on the work's title.
        let titleAt = (final.string as NSString).range(of: "Direito civil brasileiro", options: .backwards).location
        let bold = { (index: Int) in ((final.attribute(.font, at: index, effectiveRange: nil) as? UIFont)?.fontDescriptor.symbolicTraits.contains(.traitBold)) ?? false }
        XCTAssertTrue(bold(titleAt)); XCTAssertFalse(bold(titleAt - 3))
    }

    func testSignatureLineIsCentredAndKeptTogether() throws {
        let (document, id) = story([TextRun("Termos em que pede deferimento.", style: .init(fontSize: 18))])
        let end = ("Termos em que pede deferimento." as NSString).length
        let result = try StoryEditing.apply(CitationEditing.signatureEdit(name: "Caio Teixeira", second: "OAB/SP 000.000", placeDate: "São Paulo, 1 de janeiro de 2027."),
                                            to: NSRange(location: end, length: 0), story: id, in: document)
        let text = try StoryEditing.joined(story: id, in: CommandEngine.applying(result.commands, to: document)).text
        let lines = text.string.components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "Termos em que pede deferimento.")
        XCTAssertEqual(lines.last, "OAB/SP 000.000")
        XCTAssertTrue(lines.contains("Caio Teixeira") && lines.contains { $0.hasPrefix("_____") })
        let nameAt = (text.string as NSString).range(of: "Caio Teixeira").location
        XCTAssertEqual((text.attribute(.paragraphStyle, at: nameAt, effectiveRange: nil) as? NSParagraphStyle)?.alignment, .center)
        XCTAssertEqual((text.attribute(.gotItKeepWithNext, at: nameAt, effectiveRange: nil) as? NSNumber)?.boolValue, true)
    }

    /// The review with a stand-in for the model: the corrected sentence becomes the findings, and
    /// "Corrigir tudo" applies them as one step.
    func testReviewFindsAndAppliesCorrections() async throws {
        let model = AppModel()
        await model.start()
        await model.createNote()
        _ = model.caretOnOpen()      // the note's text box, as when it opens on screen
        while model.isSaving { await Task.yield() }
        let document = try XCTUnwrap(model.document)
        let story = try XCTUnwrap(model.mainStory(of: document))
        guard let block = document.blocks.first(where: { $0.id == story }) else { return XCTFail() }
        var typed = block; typed.content = .text(RichText("Os cliente chegou na audiencia. Houveram problemas."))
        _ = model.editText(typed, group: nil, selection: NSRange(location: 0, length: 0))
        while model.isSaving { await Task.yield() }
        let text = try XCTUnwrap(model.storyText(story))
        let part = Proofreading.parts(of: text)[0]
        let found = Proofreading.findings(answer: "1. O cliente chegou na audiência.\n2. Houveram problemas.", part: part, final: true).findings
        XCTAssertEqual(found.map(\.correction), ["O", "audiência"])
        XCTAssertEqual(model.applyCorrections(found, story: story), 2)
        while model.isSaving { await Task.yield() }
        XCTAssertEqual(model.storyText(story), "O cliente chegou na audiência. Houveram problemas.")
        await model.history(undo: true)
        XCTAssertEqual(model.storyText(story), text)
    }

    func testExportedPDFHasEveryPage() async throws {
        let model = AppModel()
        await model.start()
        await model.createNote()
        model.addPage()
        try await Task.sleep(for: .milliseconds(300))
        let document = try XCTUnwrap(model.document)
        let url = try model.exportPDF(of: document)
        let pdf = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(pdf.pageCount, document.pages.count)
        XCTAssertEqual(pdf.page(at: 0)?.bounds(for: .mediaBox).width ?? 0, CanvasSize.a4.width, accuracy: 1)
    }

    /// The real Gemma 4 E2B reviews a short text (when CI provides the model): finds the obvious
    /// mistakes; the time is printed (Windows: 38 s for 3 543 characters on 2 cores).
    func testRealGemmaReviewsAShortText() async throws {
        guard let path = ProcessInfo.processInfo.environment["GOTIT_ASSISTANT_MODEL"], FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("Modelo não fornecido (GOTIT_ASSISTANT_MODEL).")
        }
        guard let generator = Assistant.liteRT(path: path, allowGPU: { false }, retry: false) else { throw XCTSkip("LiteRT-LM não existe nesta plataforma.") }
        let text = "Os cliente chegou na audiencia ontem. O juiz marcou a pericia para março. Fui a praia depois."
        let part = Proofreading.parts(of: text)[0]
        let started = Date()
        var answer = ""
        for try await piece in generator.generate(system: Proofreading.system, prompt: Proofreading.prompt(part.map(\.text)),
                                                  maxTokens: Proofreading.maxTokens(for: part.map(\.text)), temperature: 0.1) { answer += piece }
        let findings = Proofreading.findings(answer: answer, part: part, final: true).findings
        print("REVISAO Gemma 4 E2B em \(String(format: "%.1f", Date().timeIntervalSince(started))) s: \(answer.replacingOccurrences(of: "\n", with: " | ")) → \(findings.map { "\($0.passage)→\($0.correction)" })")
        XCTAssertFalse(findings.isEmpty, answer)
        await generator.close()
    }
}
