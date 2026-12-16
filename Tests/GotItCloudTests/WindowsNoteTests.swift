import Foundation
import Testing
import GotItDomain
@testable import GotItCloud

private func fixture(_ name: String) throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

private func windowsNote() throws -> WindowsNote.JSON {
    try #require(try JSONSerialization.jsonObject(with: fixture("windows-note.json")) as? WindowsNote.JSON)
}

@Suite("Qt HTML")
struct QtHTMLTests {
    @Test func readsTheFormattingWindowsWrites() throws {
        let html = String(decoding: try fixture("qt-story.html"), as: UTF8.self)
        let content = QtHTML.read(html)
        #expect(content.base.fontName == "Sans Serif")
        #expect(content.base.fontSize == 9)
        let runs = content.runs
        func run(_ text: String) -> TextRun? { runs.first { $0.text.contains(text) } }
        #expect(run("Negrito")?.style.bold == true)
        #expect(run("itálico")?.style.italic == true)
        #expect(run("itálico")?.style.underline == true)
        let struck = try #require(run("riscado"))
        #expect(struck.text == "riscado <&> ")
        #expect(struck.style.strikethrough == true)
        #expect(struck.style.foreground == "#DC2626")
        #expect(struck.style.background == "#FFF07A")
        #expect(run("Georgia 18")?.style.fontName == "Georgia")
        #expect(run("Georgia 18")?.style.fontSize == 18)
        #expect(runs.first { $0.text == "2" }?.style.baseline == .superscript)
        #expect(run("link")?.style.link == "https://exemplo.com/?a=1&b=2")
        let title = try #require(run("Centro título"))
        #expect(title.style.alignment == .center)
        #expect(title.style.namedStyle == "heading1")
        #expect(title.style.paragraph?.paragraphSpacing == 10)
        #expect(title.style.paragraph?.keepWithNext == true)
        #expect((title.style.paragraph?.lineSpacing ?? 0) > 0)
        let quote = try #require(run("Citação"))
        #expect(quote.style.alignment == .justified)
        #expect(quote.style.paragraph?.headIndent == 24)
        #expect(quote.style.paragraph?.firstLineIndent == 48)
        #expect(quote.style.paragraph?.tailIndent == 12)
        #expect(quote.style.paragraph?.keepWithNext == true)
        #expect(run("Nova página")?.style.paragraph?.pageBreakBefore == true)
        #expect(run("item 1")?.style.paragraph?.list == .bullet)
        #expect(run("três")?.style.paragraph?.list == .numbered)
        #expect(run("três")?.style.paragraph?.listStart == 3)
        #expect(run("letra")?.style.paragraph?.list == .lettered)
        #expect(run("feito")?.style.paragraph?.list == .task)
        #expect(run("feito")?.style.paragraph?.checked == true)
        #expect(run("Fim")?.text.contains("\t") == true)
        // Paragraphs end with "\n"; the empty ones are just "\n".
        let plain = content.plainText
        #expect(plain.hasPrefix("Negrito itálico sublinhado riscado <&> Georgia 182 link\nCentro título\n"))
        #expect(plain.contains("Nova página\n\nitem 1\nitem 2\n"))
        // A picture and a table in the text, each where the next paragraph starts.
        #expect(content.objects.count == 2)
        let image = try #require(content.objects.first)
        guard case .image(let hash, let w, let h) = image.kind else { Issue.record("not an image"); return }
        #expect(hash == String(repeating: "a", count: 64))
        #expect(w == 120 && h == 80)
        let afterImage = (plain as NSString).substring(from: image.offset)
        #expect(afterImage.hasPrefix("\n"))       // the empty paragraph after the picture's one
        guard case .table(let table) = content.objects[1].kind else { Issue.record("not a table"); return }
        #expect(table.cells.map { $0.map(\.text.plainText) } == [["A", "B"], ["C", "D"]])
        #expect(table.columnFractions == [0.5, 0.5])
        #expect(table.borderColor == "#94A3B8")
        #expect((plain as NSString).substring(from: content.objects[1].offset).hasPrefix("Fim"))
    }

    @Test func writesWhatItReads() {
        var bold = BlockStyle(); bold.bold = true
        var heading = BlockStyle(fontSize: 24, bold: true, namedStyle: "heading1"); heading.paragraph = ParagraphFormat(paragraphSpacing: 8, keepWithNext: true)
        var task = BlockStyle(); task.paragraph = ParagraphFormat(list: .task, checked: true)
        var todo = BlockStyle(); todo.paragraph = ParagraphFormat(list: .task, checked: false)
        var link = BlockStyle(); link.link = "gotit://nota/11111111-2222-4333-8444-555555555555"
        var centered = BlockStyle(alignment: .center); centered.paragraph = ParagraphFormat(headIndent: 10, firstLineIndent: 30, pageBreakBefore: true)
        let runs = [
            TextRun("Título\n", style: heading),
            TextRun("um ", style: .init()), TextRun("forte", style: bold), TextRun(" & <fraco>\n", style: .init()),
            TextRun("feito\n", style: task), TextRun("por fazer\n", style: todo),
            TextRun("veja", style: link), TextRun("\n", style: .init()),
            TextRun("meio\u{2028}quebra\n", style: centered),
        ]
        let html = QtHTML.write(.init(base: .init(fontName: "Calibri", fontSize: 12), runs: runs))
        #expect(!html.contains("<meta"))         // Windows' safehtml would drop it
        let back = QtHTML.read(html)
        #expect(back.plainText == runs.map(\.text).joined())
        #expect(back.base.fontName == "Calibri" && back.base.fontSize == 12)
        func run(_ t: String) -> TextRun? { back.runs.first { $0.text.contains(t) } }
        #expect(run("Título")?.style.namedStyle == "heading1")
        #expect(run("Título")?.style.fontSize == 24)
        #expect(run("forte")?.style.bold == true)
        #expect(run("feito")?.style.paragraph?.checked == true)
        #expect(run("por fazer")?.style.paragraph?.list == .task)
        #expect(run("por fazer")?.style.paragraph?.checked == false)
        #expect(run("veja")?.style.link == "gotit://nota/11111111-2222-4333-8444-555555555555")
        #expect(run("meio")?.style.alignment == .center)
        #expect(run("meio")?.style.paragraph?.headIndent == 10)
        #expect(run("meio")?.style.paragraph?.firstLineIndent == 30)
        #expect(run("meio")?.style.paragraph?.pageBreakBefore == true)
    }

    @Test func dropsLinksAndPicturesFromOutside() {
        let html = #"<p><a href="file://servidor/x">a</a><img src="C:/x.png"/><a href="javascript:alert(1)">b</a></p>"#
        let content = QtHTML.read(html)
        #expect(content.runs.allSatisfy { $0.style.link == nil })
        #expect(content.objects.isEmpty)
        #expect(content.plainText == "ab\n")
    }

    @Test func plainTextIsOneParagraphPerLine() {
        #expect(QtHTML.plain("um\ndois").plainText == "um\ndois\n")
    }
}

@Suite("Windows notes")
struct WindowsNoteTests {
    @Test func importsEveryObject() throws {
        let imported = try WindowsNote.importing(try windowsNote())
        let note = imported.document
        #expect(!imported.native)
        #expect(note.id == UUID(uuidString: "0b7d6a3e-5b1c-4f0e-9a51-1c2d3e4f5a6b"))
        #expect(note.title == "Plano Windows")
        #expect(note.pages.count == 2)
        #expect(note.pages[0].id == note.id)
        #expect(note.canvas.header?.text == "Color Software · Got It!")
        #expect(note.canvas.header?.alignment == .trailing)
        #expect(note.canvas.pageNumbers?.format == .pageOfTotal)
        #expect(note.canvas.paper?.kind == .grid)
        #expect(abs((note.canvas.margins?.left ?? 0) - 85.039) < 0.01)
        func block(_ suffix: String) -> CanvasBlock? { note.blocks.first { $0.id.uuidString.lowercased().hasSuffix(suffix) } }
        let box = try #require(block("000000000001"))
        guard case .text(let rich) = box.content else { Issue.record("text box"); return }
        #expect(rich.plainText == "Caixa de texto\nsegunda linha")
        #expect(rich.runs.first?.style.bold == true)
        #expect(box.style.fontName == "Georgia" && box.style.fontSize == 14)
        #expect(abs(box.effectivePresentation.rotationRadians - 15 * .pi / 180) < 1e-9)
        #expect(box.effectivePresentation.wrap == .none)
        let sticky = try #require(block("000000000002"))
        guard case .shape(let paper) = sticky.content else { Issue.record("sticky"); return }
        #expect(paper.kind == .stickyNote && paper.fill == "#FFB8D2")
        let stickyText = try #require(note.blocks.first { $0.parentID == sticky.id })
        guard case .text(let stickyRich) = stickyText.content else { Issue.record("sticky text"); return }
        #expect(stickyRich.plainText == "Ligar às 15h")
        guard case .shape(let cal) = try #require(block("000000000003")).content else { Issue.record("calendar"); return }
        #expect(cal.kind == .calendar && cal.date == "2026-12-15")
        guard case .text(let star) = try #require(block("000000000004")).content else { Issue.record("emoji"); return }
        #expect(star.plainText == "⭐")
        guard case .shape(let rect) = try #require(block("000000000005")).content else { Issue.record("rect"); return }
        #expect(rect.kind == .rectangle && rect.dash == .dashed && rect.fill == "#E8F0FB")
        guard case .shape(let tri) = try #require(block("000000000006")).content else { Issue.record("triangle"); return }
        #expect(tri.vertices?.first == CanvasPoint(x: 0.2, y: 0))
        let arrow = try #require(block("000000000007"))
        guard case .shape(let line) = arrow.content else { Issue.record("arrow"); return }
        #expect(line.kind == .arrow)
        #expect(arrow.layout.frame == LogicalRect(x: 100, y: 300, width: 120, height: 40))
        #expect(line.originalStroke?.points == [CanvasPoint(x: 120, y: 0), CanvasPoint(x: 0, y: 40)])
        let image = try #require(block("000000000008"))
        guard case .image(let picture) = image.content else { Issue.record("image"); return }
        #expect(picture.hash == String(repeating: "c", count: 64))
        #expect(image.pageID == note.pages[1].id)
        #expect(image.effectivePresentation.imageMask == .ellipse)
        #expect(image.effectivePresentation.imageCrop?.width == 0.8)
        guard case .audio = try #require(block("000000000009")).content else { Issue.record("audio"); return }
        guard case .table(let table) = try #require(block("00000000000a")).content else { Issue.record("table"); return }
        #expect(table.cells.map { $0.map(\.text.plainText) } == [["Nome", "Valor"], ["Café", "R$ 5"]])
        #expect(table.headerRow)
        guard case .shape(let card) = try #require(block("00000000000b")).content else { Issue.record("transcript"); return }
        #expect(card.kind == .transcript && card.folded?.expanded.width == 240)
        #expect(block("00000000000c") == nil)        // a note card outside a Teia
        var web = try windowsNote(); web["kind"] = "web"
        let teia = try WindowsNote.importing(web).document
        guard case .noteReference(let ref) = try #require(teia.blocks.first { $0.id.uuidString.lowercased().hasSuffix("00000000000c") }).content
        else { Issue.record("noteRef"); return }
        #expect(ref.documentID == UUID(uuidString: "11111111-2222-4333-8444-555555555555"))
        #expect(imported.losses.contains(.mathCells))
        #expect(note.relations.count == 1 && note.relations[0].style?.routing == .orthogonal)
        #expect(imported.strokes[note.pages[0].id]?.first?.pressures == [0.4, 0.6, 0.5])
        #expect(imported.strokes[note.pages[1].id]?.first?.tool == "marker")
        #expect(Set(note.assets.map(\.hash)) == [String(repeating: "c", count: 64), String(repeating: "d", count: 64), String(repeating: "a", count: 64)])
        #expect(note.assets.first { $0.hash.hasPrefix("d") }?.mediaType.hasPrefix("audio/") == true)
        let story = try #require(imported.story)
        #expect(story.plainText.hasPrefix("Negrito"))
        // The flattened note validates as a note.
        let flat = imported.flattened()
        #expect(flat.blocks.contains { $0.textFlowID != nil })
        try DocumentValidator.validate(flat)
    }

    @Test func iPhoneNoteGoesToWindowsAndBack() throws {
        let original = try WindowsNote.importing(try windowsNote()).flattened()
        let stroke = WindowsNote.Stroke(color: "#2563EB", width: 2, points: [.init(x: 1, y: 2), .init(x: 3, y: 4)], pressures: [0.5, 0.7])
        let windows = WindowsNote.exporting(original, strokes: [original.pages[0].id: [stroke]])
        #expect(windows["format"] as? String == "gotit-windows/1")
        #expect(windows["id"] as? String == "0b7d6a3e-5b1c-4f0e-9a51-1c2d3e4f5a6b")
        let blocks = try #require(windows["blocks"] as? [WindowsNote.JSON])
        let kinds = Set(blocks.compactMap { $0["kind"] as? String })
        #expect(kinds.isSuperset(of: ["text", "sticky", "calendar", "shape", "line", "image", "audio", "table", "transcript"]))
        let story = try #require(windows["story"] as? WindowsNote.JSON)
        #expect((story["text"] as? String)?.hasPrefix("Negrito") == true)
        #expect((story["html"] as? String)?.contains("font-weight:700") == true)
        #expect((windows["strokes"] as? [Any])?.count == 1)
        // JSON as written to the cloud and read back.
        let data = try JSONSerialization.data(withJSONObject: windows)
        let read = try #require(try JSONSerialization.jsonObject(with: data) as? WindowsNote.JSON)
        let back = try WindowsNote.importing(read)
        #expect(back.native)
        #expect(back.document == original)
        // Renamed on Windows: still the iPhone's copy, with the new name.
        var renamed = read
        renamed["title"] = "Novo nome"; renamed["updatedAt"] = "2026-12-16T10:00:00.000Z"; renamed["revision"] = 7
        let afterRename = try WindowsNote.importing(renamed)
        #expect(afterRename.native && afterRename.document.title == "Novo nome")
        // Edited on Windows: converted from what Windows wrote.
        var edited = read
        var editedStory = try #require(edited["story"] as? WindowsNote.JSON)
        editedStory["text"] = "outro texto"; editedStory["html"] = ""
        edited["story"] = editedStory
        let afterEdit = try WindowsNote.importing(edited)
        #expect(!afterEdit.native)
        #expect(afterEdit.story?.plainText == "outro texto\n")
        // Another note that copied the "ios" key (a duplicate on Windows) never takes it.
        var duplicate = read
        duplicate["id"] = "99999999-2222-4333-8444-555555555555"
        #expect(try !WindowsNote.importing(duplicate).native)
    }

    @Test func pdfBackgroundsPdfBandsAndEmojiComeAndGoBack() throws {
        let pdf = String(repeating: "1a", count: 32), bandPDF = String(repeating: "2b", count: 32)
        var doc = try windowsNote()
        var pages = try #require(doc["pages"] as? [WindowsNote.JSON])
        pages[1]["background"] = ["asset": pdf, "page": 2, "name": "contrato.pdf"]
        doc["pages"] = pages
        var canvas = try #require(doc["canvas"] as? WindowsNote.JSON)
        canvas["footer"] = ["text": "", "alignment": "center", "height": 30, "image": NSNull(), "pdf": bandPDF]
        doc["canvas"] = canvas
        let imported = try WindowsNote.importing(doc)
        #expect(imported.losses.isDisjoint(with: [.pageBackgrounds, .headerPDF]))
        let second = imported.document.pages[1].id
        #expect(imported.backgrounds[second] == WindowsNote.PDFPage(hash: pdf, page: 2))
        #expect(imported.bandPDFs[.footer] == bandPDF)
        #expect(imported.document.canvas.footer != nil)
        #expect(imported.emojis.values.contains("⭐"))

        // What the app does: pictures drawn from them, marked with what they stand for.
        var note = imported.document
        let jpeg = String(repeating: "3c", count: 32), footerPNG = String(repeating: "4d", count: 32), star = String(repeating: "5e", count: 32)
        note.assets.append(Asset(hash: jpeg, mediaType: "image/jpeg", byteCount: 10, derivatives: [WindowsNote.pdfDerivative(.init(hash: pdf, page: 2), byteCount: 99)]))
        note.assets.append(Asset(hash: footerPNG, mediaType: "image/png", byteCount: 10, derivatives: [WindowsNote.pdfDerivative(.init(hash: bandPDF, page: 0), byteCount: 9)]))
        note.assets.append(Asset(hash: star, mediaType: "image/png", byteCount: 10, derivatives: [WindowsNote.emojiDerivative("⭐")]))
        note.pages[1].background = jpeg
        note.canvas.footer?.image = footerPNG
        let starID = try #require(imported.emojis.first { $0.value == "⭐" }?.key)
        let index = try #require(note.blocks.firstIndex { $0.id == starID })
        note.blocks[index].content = .sticker(AssetReference(hash: star))
        #expect(WindowsNote.derivedMedia(note) == [pdf, bandPDF])

        let back = WindowsNote.exporting(note)
        let backPages = try #require(back["pages"] as? [WindowsNote.JSON])
        let bg = try #require(backPages[1]["background"] as? WindowsNote.JSON)
        #expect(bg["asset"] as? String == pdf && bg["page"] as? Int == 2)
        let footer = try #require((back["canvas"] as? WindowsNote.JSON)?["footer"] as? WindowsNote.JSON)
        #expect(footer["pdf"] as? String == bandPDF && footer["image"] is NSNull)
        let blocks = try #require(back["blocks"] as? [WindowsNote.JSON])
        let sticker = try #require(blocks.first { $0["id"] as? String == WindowsNote.id(starID) })
        #expect(sticker["emoji"] as? String == "⭐" && sticker["asset"] == nil)

        // A picture under a page with no PDF behind it (made on the iPhone before this) goes as a picture under everything.
        var plain = note
        plain.assets.append(Asset(hash: String(repeating: "6f", count: 32), mediaType: "image/jpeg", byteCount: 5))
        plain.pages[0].background = String(repeating: "6f", count: 32)
        let under = (WindowsNote.exporting(plain)["blocks"] as? [WindowsNote.JSON] ?? []).first { $0["z"] as? Int == -1000 }
        #expect(under?["asset"] as? String == String(repeating: "6f", count: 32))
    }

    @Test func groupsComeAndGoBack() throws {
        var doc = try windowsNote()
        var blocks = try #require(doc["blocks"] as? [WindowsNote.JSON])
        let group = "9a1b2c3d-0000-4000-8000-00000000abcd"
        blocks[0]["group"] = group; blocks[1]["group"] = group
        let ids = [blocks[0]["id"] as? String, blocks[1]["id"] as? String].compactMap { $0 }
        doc["blocks"] = blocks
        let imported = try WindowsNote.importing(doc)
        #expect(!imported.losses.contains(.groups))
        let members = imported.document.blocks.filter { ids.contains(WindowsNote.id($0.id)) }
        #expect(members.count == 2 && Set(members.map { $0.presentation?.group }).count == 1 && members[0].presentation?.group != nil)
        let back = (WindowsNote.exporting(imported.document)["blocks"] as? [WindowsNote.JSON] ?? []).filter { ids.contains($0["id"] as? String ?? "") }
        #expect(back.count == 2 && back.allSatisfy { $0["group"] as? String == group })
    }

    @Test func canonicalCheckIgnoresNumberFormatting() {
        let a: WindowsNote.JSON = ["x": 72.0, "b": true, "s": "á\"", "l": [1, 2.5]]
        let b: WindowsNote.JSON = ["l": [1.0, 2.5000001], "s": "á\"", "b": true, "x": 72]
        #expect(WindowsNote.contentCheck(a) == WindowsNote.contentCheck(b))
    }

    @Test func datesLikeWindows() throws {
        let date = try #require(ISODates.parse("2026-12-15T18:57:16.403Z"))
        #expect(ISODates.string(date) == "2026-12-15T18:57:16.403Z")
        #expect(ISODates.parse("2026-12-15T18:57:16+00:00") != nil)
        #expect(ISODates.parse("2026-12-15T18:57:16.123456+00:00") != nil)
    }
}

/// Writes an exported note for a check with Got It! for Windows itself (GOTIT_EXPORT=path).
@Test func dumpExportForWindows() throws {
    guard let path = ProcessInfo.processInfo.environment["GOTIT_EXPORT"] else { return }
    let note = try WindowsNote.importing(try windowsNote()).flattened()
    let data = try JSONSerialization.data(withJSONObject: WindowsNote.exporting(note), options: [.prettyPrinted, .sortedKeys])
    try data.write(to: URL(fileURLWithPath: path))
}
