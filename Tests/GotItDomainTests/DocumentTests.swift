import Foundation
import Testing
@testable import GotItDomain

@Test func stylesCascadeAndExplicitFalseOverrides() throws {
    var document = CanvasDocument(title: "Styles", defaultStyle: .init(fontSize: 18, bold: true, foreground: "#112233"))
    let group = CanvasBlock(style: .init(fontSize: 24), content: .container)
    let child = CanvasBlock(parentID: group.id, style: .init(bold: false), content: .text(RichText("Hello")))
    document.blocks = [child, group]
    try DocumentValidator.validate(document)
    let style = try document.resolvedStyle(for: child.id)
    #expect(style.fontSize == 24)
    #expect(style.bold == false)
    #expect(style.foreground == "#112233")
    #expect(document.children().map(\.id) == [group.id])
}

@Test func unicodeAndRunsRoundTrip() throws {
    let text = RichText(runs: [TextRun("Olá 👨‍👩‍👧‍👦 e\u{301}\n\0", style: .init(bold: true)), TextRun("漢字", style: .init(italic: true))])
    let data = try JSONEncoder().encode(text)
    #expect(try JSONDecoder().decode(RichText.self, from: data) == text)
    #expect(text.plainText == "Olá 👨‍👩‍👧‍👦 e\u{301}\n\0漢字")
}

@Test func batchReordersSiblingsAtomically() throws {
    var document = CanvasDocument(title: "Order")
    var first = CanvasBlock(order: 0, content: .text(RichText("A")))
    var second = CanvasBlock(order: 1, content: .text(RichText("B")))
    document.blocks = [first, second]
    first.order = 1; second.order = 0
    let reordered = try CommandEngine.applying([.replaceBlock(first), .replaceBlock(second)], to: document)
    #expect(reordered.children().map(\.id) == [second.id, first.id])
    #expect(document.blocks[0].order == 0)
}

@Test func deletesSubtreeAndConnectedRelations() throws {
    var document = CanvasDocument(title: "Tree")
    let root = CanvasBlock(content: .container)
    let child = CanvasBlock(parentID: root.id, content: .text(RichText("Child")))
    let other = CanvasBlock(order: 1, content: .text(RichText("Keep")))
    document.blocks = [root, child, other]
    document.relations = [.init(sourceID: child.id, targetID: other.id, kind: .connector)]
    let result = try CommandEngine.applying([.removeSubtree(root.id)], to: document)
    #expect(result.blocks == [other])
    #expect(result.relations.isEmpty)
}

@Test func rejectsParentAndAnchorCycles() {
    var document = CanvasDocument(title: "Cycles")
    var root = CanvasBlock(content: .container)
    let child = CanvasBlock(parentID: root.id, content: .container)
    root.layout = .init(mode: .anchored, anchorID: child.id)
    document.blocks = [root, child]
    #expect(throws: DocumentError.self) { try DocumentValidator.validate(document) }
    root.layout = .init()
    root.parentID = child.id
    document.blocks = [root, child]
    #expect(throws: DocumentError.self) { try DocumentValidator.validate(document) }
}

@Test func rejectsDuplicateIDsOrdersAndMissingParents() {
    var document = CanvasDocument(title: "Invalid")
    let block = CanvasBlock(content: .container)
    document.blocks = [block, block]
    #expect(throws: DocumentError.self) { try DocumentValidator.validate(document) }
    document.blocks = [block, CanvasBlock(content: .container)]
    #expect(throws: DocumentError.self) { try DocumentValidator.validate(document) }
    document.blocks = [CanvasBlock(parentID: UUID(), content: .container)]
    #expect(throws: DocumentError.self) { try DocumentValidator.validate(document) }
}

@Test(arguments: [Double.nan, Double.infinity, -1.0])
func rejectsInvalidDimensions(_ width: Double) {
    var document = CanvasDocument(title: "Frame")
    document.blocks = [CanvasBlock(layout: .init(frame: .init(width: width)), content: .container)]
    #expect(throws: DocumentError.self) { try DocumentValidator.validate(document) }
}

@Test func requiresAssetsAndValidStyles() {
    var document = CanvasDocument(title: "Assets")
    document.blocks = [CanvasBlock(content: .image(.init(hash: String(repeating: "a", count: 64))))]
    #expect(throws: DocumentError.self) { try DocumentValidator.validate(document) }
    document.blocks = []
    document.defaultStyle.fontSize = 0
    #expect(throws: DocumentError.self) { try DocumentValidator.validate(document) }
    document.defaultStyle = .init(background: "red")
    #expect(throws: DocumentError.self) { try DocumentValidator.validate(document) }
}

@Test func invalidBatchDoesNotMutateOriginal() {
    let document = CanvasDocument(title: "Original")
    #expect(throws: DocumentError.self) {
        try CommandEngine.applying([.rename("Changed"), .removeSubtree(UUID())], to: document)
    }
    #expect(document.title == "Original")
}

@Test func removingAnAnchorRequiresExplicitRepair() throws {
    var document = CanvasDocument(title: "Anchor")
    let anchor = CanvasBlock(content: .container)
    var anchored = CanvasBlock(order: 1, layout: .init(mode: .anchored, anchorID: anchor.id), content: .text(RichText("Note")))
    document.blocks = [anchor, anchored]
    #expect(throws: DocumentError.self) { try CommandEngine.applying([.removeSubtree(anchor.id)], to: document) }
    anchored.layout = .init(mode: .absolute)
    let result = try CommandEngine.applying([.removeSubtree(anchor.id), .replaceBlock(anchored)], to: document)
    #expect(result.blocks == [anchored])
}

@Test func deepTreeValidationDoesNotUseRecursion() throws {
    var document = CanvasDocument(title: "Deep")
    var parent: UUID?
    for _ in 0..<5_000 {
        let block = CanvasBlock(parentID: parent, content: .container)
        document.blocks.append(block)
        parent = block.id
    }
    try DocumentValidator.validate(document)
    #expect(try document.resolvedStyle(for: #require(parent)) == .init())
}

@Test func drawingPartsMustBeRegisteredAndKeepTheirAssetsInUse() throws {
    var document = CanvasDocument(title: "Partes")
    let base = Asset(hash: String(repeating: "a", count: 64), mediaType: "application/x-pencilkit", byteCount: 10)
    let part = Asset(hash: String(repeating: "b", count: 64), mediaType: "application/x-pencilkit", byteCount: 4)
    let block = CanvasBlock(layout: .init(mode: .absolute, frame: .init(x: 0, y: 0, width: 100, height: 100)),
                            content: .drawing(.init(hash: base.hash, parts: [part.hash])))
    #expect(throws: DocumentError.self) { try CommandEngine.applying([.registerAsset(base), .insertBlock(block)], to: document) }
    document = try CommandEngine.applying([.registerAsset(base), .registerAsset(part), .insertBlock(block)], to: document)
    #expect(block.content.assetHashes == [base.hash, part.hash])
    #expect(throws: DocumentError.self) { try CommandEngine.applying([.unregisterAsset(part.hash)], to: document) }
    // Older documents decode with no parts.
    let old = try JSONDecoder().decode(AssetReference.self, from: Data(#"{"hash":"x"}"#.utf8))
    #expect(old.parts == nil); #expect(old.allHashes == ["x"])
}

@Test func searchTextCoversTitleTextTablesAndCaptionsAndOnlyWhatChanged() throws {
    var note = CanvasDocument(title: "Nota")
    let text = CanvasBlock(order: 0, content: .text(RichText("olá")))
    let image = CanvasBlock(order: 1, layout: .init(mode: .absolute), content: .image(AssetReference(hash: String(repeating: "a", count: 64), caption: "Raio-X")))
    let empty = CanvasBlock(order: 2, content: .text(RichText("  ")))
    note.assets = [Asset(hash: String(repeating: "a", count: 64), mediaType: "image/png", byteCount: 1)]
    note.blocks = [text, image, empty]
    let entries = SearchText.entries(note)
    #expect(entries.map(\.kind) == [.title, .text, .caption])
    var changed = note
    changed.blocks[0].content = .text(RichText("olá mundo"))
    let change = SearchText.changes(from: note, to: changed)
    #expect(change.removed == [text.id] && change.written.map(\.blockID) == [text.id])
    #expect(SearchText.changes(from: note, to: note).written.isEmpty)
    #expect(SearchText.query("Ação, 2026!") == "\"Ação\"* \"2026\"*")
    #expect(SearchText.query(" \"; ") == nil)
    #expect(SearchText.firstMatch(of: "acao", in: "Uma Ação aqui") == NSRange(location: 4, length: 4))
}

@Test func noteLinksNameNotesByIdentifier() throws {
    let other = UUID()
    #expect(NoteLinks.target(of: NoteLinks.url(for: other)) == other)
    #expect(NoteLinks.target(of: "GOTIT://nota/" + other.uuidString) == other)
    #expect(NoteLinks.target(of: "https://exemplo.com") == nil && NoteLinks.target(of: nil) == nil)
    var note = CanvasDocument(title: "N")
    var table = CanvasTable(rows: 1, columns: 1, width: 100)
    let third = UUID()
    table.cells[0][0].text = RichText(runs: [TextRun("x", style: .init(link: NoteLinks.url(for: third)))])
    note.blocks = [CanvasBlock(order: 0, content: .text(RichText(runs: [TextRun("a", style: .init(link: NoteLinks.url(for: other))),
                                                                       TextRun("eu", style: .init(link: NoteLinks.url(for: note.id)))]))),
                   CanvasBlock(order: 1, layout: .init(mode: .absolute), content: .table(table))]
    #expect(NoteLinks.targets(in: note) == [other, third], "a link to itself is not a reference")
}

@Test func semanticPassagesStayWithinTheLimitAndCutAtSentences() {
    let sentence = "O réu foi citado em março. "
    let long = String(repeating: sentence, count: 60)
    let pieces = SemanticChunks.split("Primeiro parágrafo.\nSegundo parágrafo.\n\n" + long, limit: 300)
    #expect(pieces.allSatisfy { $0.count <= 300 && !$0.isEmpty })
    #expect(pieces.first?.hasPrefix("Primeiro parágrafo.\nSegundo parágrafo.") == true)
    #expect(pieces.dropFirst().allSatisfy { $0.hasSuffix(".") })
    #expect(pieces.joined().filter { $0 == "." }.count == 62)
    let word = String(repeating: "a", count: 700)
    #expect(SemanticChunks.split(word, limit: 300).map(\.count) == [300, 300, 100])
    #expect(SemanticChunks.split("  \n ").isEmpty)
    #expect(SemanticChunks.hash("abc") == SemanticChunks.hash("abc") && SemanticChunks.hash("abc") != SemanticChunks.hash("abd"))
    #expect(SemanticChunks.documentPrompt(title: "", text: "x") == "title: none | text: x")
    #expect(SemanticChunks.documentPrompt(title: "Ação", text: "x") == "title: Ação | text: x")
    #expect(SemanticChunks.queryPrompt("contrato") == "task: search result | query: contrato")
    let unit = SemanticChunks.normalized([3, 4])
    #expect(abs(unit[0] - 0.6) < 1e-6 && abs(SemanticChunks.similarity(unit, unit) - 1) < 1e-6)
    #expect(SemanticChunks.normalized([0, 0]) == [0, 0])
}

@Test func summaryIsAboutAFifthOfTheNote() {
    #expect(AssistantPrompts.wordCount("Comprar pão, leite e 2 ovos.") == 6)
    let short = AssistantPrompts.SummaryPlan(noteWords: 30)
    #expect(!short.worthSummarizing)
    let medium = AssistantPrompts.SummaryPlan(noteWords: 200)
    #expect(medium.worthSummarizing && medium.maxWords == 40 && medium.topics == 2)
    let long = AssistantPrompts.SummaryPlan(noteWords: 3_000)
    #expect(long.maxWords == 120 && long.topics == 6 && long.maxTokens <= 700)
    #expect(AssistantPrompts.SummaryPlan(noteWords: 60).topics == 1)
    let prompt = AssistantPrompts.summary(title: "Reunião", text: String(repeating: "palavra ", count: 200), truncated: false)
    #expect(prompt.contains("no máximo 2 tópicos") && prompt.contains("no máximo 40") && prompt.contains("a nota tem 200"))

    // Topics past the plan are cut; the to-do list stays whole; an introduction goes.
    let answer = "Aqui está o resumo:\n* Um\n* Dois\n  continua\n* Três\n\nPendências:\n- Pagar até 10/12\n- Ligar"
    #expect(AssistantPrompts.trimmedSummary(answer, plan: medium) == "* Um\n* Dois\n  continua\n\nPendências:\n- Pagar até 10/12\n- Ligar")
    #expect(AssistantPrompts.trimmedSummary("Uma frase só.", plan: medium) == "Uma frase só.")
}

@Test func assistantPromptsCutLongNotesAndNumberTheSources() {
    var note = CanvasDocument(title: "Reunião")
    note.blocks = [CanvasBlock(order: 0, content: .text(RichText("Primeiro ponto."))),
                   CanvasBlock(order: 1, content: .text(RichText("  "))),
                   CanvasBlock(order: 2, content: .text(RichText(String(repeating: "Frase longa aqui. ", count: 40))))]
    let whole = AssistantPrompts.noteText(note)
    #expect(!whole.truncated && whole.text.hasPrefix("Primeiro ponto.\n\nFrase longa") && !whole.text.contains("Reunião"))
    let cut = AssistantPrompts.noteText(note, limit: 300)
    #expect(cut.truncated && cut.text.count <= 300 && cut.text.hasSuffix("aqui."))
    #expect(AssistantPrompts.summary(title: "", text: "x", truncated: true).contains("Nota sem título"))
    #expect(AssistantPrompts.summary(title: "Reunião", text: "x", truncated: false).contains("Nota: Reunião\n---\nx\n---"))

    let doc = UUID(), block = UUID(), other = UUID()
    let sources = AssistantPrompts.pick([
        .init(documentID: doc, blockID: block, title: "A", text: String(repeating: "a", count: 50)),
        .init(documentID: doc, blockID: block, title: "A", text: "repetido"),
        .init(documentID: doc, blockID: other, title: "B", text: String(repeating: "b", count: 80)),
        .init(documentID: doc, blockID: UUID(), title: "C", text: "fora"),
    ], limit: 100)
    #expect(sources.map(\.title) == ["A", "B"])
    #expect(sources[1].text == String(repeating: "b", count: 50) + "…")
    let prompt = AssistantPrompts.question(" Quando vence? ", sources: sources)
    #expect(prompt.contains("[1] Nota: A\n") && prompt.contains("[2] Nota: B\n") && prompt.hasSuffix("Pergunta: Quando vence?"))
    #expect(AssistantPrompts.citations(in: "Vence em março [2]. Valor de R$ 10 [1, 2][7] e [x].", count: 2) == [2, 1])
    #expect(AssistantPrompts.citations(in: "Nada aqui", count: 3).isEmpty)
    #expect(AssistantPrompts.citations(in: "[1]", count: 0).isEmpty)
}

@Test func assistantMarkdownBecomesPlainNoteText() {
    let markdown = "## Resumo\n* **Prazo:** 10/12\n  - item\n- outro\n\nTexto __final__."
    #expect(AssistantPrompts.plainText(markdown) == "Resumo\n• Prazo: 10/12\n  • item\n• outro\n\nTexto final.")
}

@Test func noteProposalsKeepOnlyWhatTheNoteAndTheFoldersSupport() {
    let note = """
        Reunião com o síndico sobre a infiltração. Ligar para a seguradora até sexta.
        Enviar as fotos do teto ao advogado. Orçamento do pintor: R$ 1.800.
        """
    let answer = """
        **TÍTULO:** "Infiltração no apartamento"
        PASTA: imóveis
        TAREFAS:
        - Ligar para a seguradora até sexta
        - Enviar fotos do teto ao advogado
        * Ligar para a seguradora até sexta
        - Comprar passagens para Roma
        - Pagar 1.800 ao pintor
        """
    let proposal = NoteProposals.parse(answer, note: note, currentTitle: "Nota 3", currentFolder: nil, folders: ["Imóveis", "Trabalho"])
    #expect(proposal.title == "Infiltração no apartamento")
    #expect(proposal.folder == "Imóveis", "the folder's own spelling")
    #expect(proposal.tasks == ["Ligar para a seguradora até sexta", "Enviar fotos do teto ao advogado", "Pagar 1.800 ao pintor"])
    #expect(proposal.dropped.contains { $0.contains("Roma") }, "made up: nothing in the note says it")

    let none = NoteProposals.parse("TÍTULO: Nota 3\nPASTA: Viagens\nTAREFAS: NENHUMA", note: note, currentTitle: "Nota 3",
                                   currentFolder: nil, folders: ["Imóveis"])
    #expect(none.isEmpty && none.dropped.count == 2, "same title; a folder that does not exist")
    let already = NoteProposals.parse("PASTA: Imóveis", note: note, currentTitle: "", currentFolder: "imoveis", folders: ["Imóveis"])
    #expect(already.folder == nil)
    let long = NoteProposals.parse("TÍTULO: " + String(repeating: "palavra ", count: 12), note: note, currentTitle: "", currentFolder: nil, folders: [])
    #expect(long.title == nil)

    let many = (1...12).map { "- Ligar para a seguradora \($0)" }.joined(separator: "\n")
    #expect(NoteProposals.parse("TAREFAS:\n" + many, note: note, currentTitle: "", currentFolder: nil, folders: []).tasks.count == NoteProposals.maxTasks)
    #expect(NoteProposals.taskText(["a", "b"]) == "Pendências:\n• a\n• b")
    let prompt = NoteProposals.prompt(title: "", text: note, truncated: false, folders: ["Imóveis"])
    #expect(prompt.contains("- Imóveis") && prompt.contains("(sem título)") && prompt.contains("TAREFAS:"))
}

@Test func searchChangesFollowTitlesRemovalsAndRowNumbers() throws {
    var note = CanvasDocument(title: "Nota")
    let first = CanvasBlock(order: 0, content: .text(RichText("um")))
    let second = CanvasBlock(order: 1, content: .text(RichText("dois")))
    let shape = CanvasBlock(order: 2, layout: .init(mode: .absolute), content: .container)
    note.blocks = [first, second, shape]
    // A new note: everything it has. The same note: nothing.
    #expect(SearchText.changes(from: nil, to: note).written == SearchText.entries(note))
    let none = SearchText.changes(from: note, to: note)
    #expect(none.removed.isEmpty && none.written.isEmpty)
    // Moving a block (same text) changes nothing; removing one removes its entry only.
    var moved = note
    moved.blocks[0].layout.frame.x += 40
    moved.blocks.remove(at: 1)
    let change = SearchText.changes(from: note, to: moved)
    #expect(change.removed == [second.id] && change.written.isEmpty)
    // Title: renamed is rewritten, blanked is removed, spaces around it do not count.
    var renamed = note; renamed.title = "Outra"
    let title = SearchText.changes(from: note, to: renamed)
    #expect(title.removed == [nil] && title.written == [SearchText.Entry(blockID: nil, kind: .title, text: "Outra")])
    var blank = note; blank.title = "  "
    #expect(SearchText.changes(from: note, to: blank).removed == [nil] && SearchText.changes(from: note, to: blank).written.isEmpty)
    var padded = note; padded.title = " Nota "
    #expect(SearchText.changes(from: note, to: padded).removed.isEmpty)
    // A text emptied loses its entry; one filled gains it.
    var emptied = note; emptied.blocks[0].content = .text(RichText(" "))
    #expect(SearchText.changes(from: note, to: emptied).removed == [first.id] && SearchText.changes(from: note, to: emptied).written.isEmpty)
    #expect(SearchText.changes(from: emptied, to: note).removed.isEmpty && SearchText.changes(from: emptied, to: note).written.map(\.blockID) == [first.id])

    // Row numbers: the same for the same note and block, positive, different for each entry.
    let rows = [SearchText.rowID(document: note.id, block: nil), SearchText.rowID(document: note.id, block: first.id),
                SearchText.rowID(document: note.id, block: second.id), SearchText.rowID(document: first.id, block: note.id),
                SearchText.rowID(document: first.id, block: nil)]
    #expect(Set(rows).count == rows.count && rows.allSatisfy { $0 > 0 })
    #expect(SearchText.rowID(document: note.id, block: first.id) == rows[1])
    let fixed = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    #expect(SearchText.rowID(document: fixed, block: nil) == SearchText.rowID(document: fixed, block: nil))
}

@Test func onlyWebMailAndNoteLinksAreKeptAsLinks() {
    #expect(NoteLinks.isAllowed("https://exemplo.com.br/a?b=1"))
    #expect(NoteLinks.isAllowed("HTTP://exemplo.com"))
    #expect(NoteLinks.isAllowed("mailto:alguem@exemplo.com"))
    #expect(NoteLinks.isAllowed(NoteLinks.url(for: UUID())))
    for other in [nil, "", "  ", "https://", "mailto:", "file:///etc/passwd", "tel:+5511999999999", "javascript:alert(1)", "gotit://nota/nao-e-um-id",
                  "prefs:root=General", "outro-app://abrir", "exemplo.com"] as [String?] {
        #expect(!NoteLinks.isAllowed(other), "\(other ?? "nil")")
    }
}

@Test func storedVectorsAreComparedWhereTheyAre() {
    let a: [Float] = [0.6, 0.8, 0], b: [Float] = [0.8, 0.6, 0]
    let data = b.withUnsafeBufferPointer { Data(buffer: $0) }
    #expect(data.withUnsafeBytes { SemanticChunks.similarity(a, stored: $0) } == SemanticChunks.similarity(a, b))
    // Read from any offset (SQLite does not promise where a value starts), and only whole numbers.
    let shifted = Data([7]) + data + Data([1, 2])
    #expect(shifted.withUnsafeBytes { SemanticChunks.similarity(a, stored: UnsafeRawBufferPointer(rebasing: $0[1...])) } == SemanticChunks.similarity(a, b))
    #expect(Data().withUnsafeBytes { SemanticChunks.similarity(a, stored: $0) } == 0)
}

@Test func itemWordsFollowTheKindOfPage() {
    var note = CanvasDocument(title: "Nota 1")
    #expect(ItemWords(note).this == "este documento" && ItemWords(note).g("salvo", "salva") == "salvo")
    note.canvas = .simpleNote()
    #expect(ItemWords(note).this == "esta nota" && ItemWords(note).ofThis == "desta nota" && ItemWords(note).g("salvo", "salva") == "salva")
    #expect(ItemWords(nil).Noun == "Documento")
}
