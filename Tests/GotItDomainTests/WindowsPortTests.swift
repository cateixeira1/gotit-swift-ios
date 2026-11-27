import Foundation
import Testing
@testable import GotItDomain

// Expected values were produced by the Windows version's Python code (proofread.py, abnt.py,
// assistant.py) on the same inputs, so both apps format and compare the same way.

private func pairs(_ findings: [Proofreading.Finding]) -> [[String]] {
    findings.map { [String($0.range.location), $0.passage, $0.correction, $0.label] }
}

@Test func proofreadingDiffMatchesWindows() {
    #expect(pairs(Proofreading.differences("Os cliente chegou na audiencia.", "O cliente chegou na audiência."))
            == [["0", "Os", "O", "Ortografia"], ["21", "audiencia", "audiência", "Acentuação"]])
    #expect(pairs(Proofreading.differences("Houveram problemas.", "Houve problemas.")) == [["0", "Houveram", "Houve", "Concordância"]])
    #expect(pairs(Proofreading.differences("Fui a praia ontem e voltei cedo.", "Fui à praia ontem e voltei cedo.")) == [["4", "a", "à", "Crase"]])
    #expect(pairs(Proofreading.differences("O medico, que é bom chegou.", "O médico, que é bom, chegou."))
            == [["2", "medico", "médico", "Acentuação"], ["16", "bom", "bom,", "Pontuação"]])
    #expect(Proofreading.differences("O médico, que é bom, chegou.", "Totalmente diferente agora e outra coisa.").isEmpty)
    #expect(pairs(Proofreading.differences("Eles foi embora cedo", "Eles foram embora cedo.")) == [["5", "foi", "foram", "Ortografia"]])
    #expect(pairs(Proofreading.differences("A reunião será as 10h.", "A reunião será às 10h.")) == [["15", "as", "às", "Crase"]])
    #expect(Proofreading.differences("“Teste” feito.", "\"Teste\" feito.").isEmpty)
    #expect(pairs(Proofreading.differences("Os documento estavam errado na mesa.", "Os documentos estavam errados na mesa."))
            == [["3", "documento", "documentos", "Concordância"], ["21", "errado", "errados", "Concordância"]])
}

@Test func proofreadingSentencesAndLines() {
    #expect(Proofreading.sentences(in: "O Dr. Lima citou o art. 186 do CC. Depois saiu.") == [NSRange(location: 0, length: 34), NSRange(location: 35, length: 12)])
    let money = Proofreading.sentences(in: "Pagou R$ 1.800,00 ao Sr. João. Ele aceitou! E foi embora? Sim… Fim")
    #expect(money.map { [$0.location, NSMaxRange($0)] } == [[0, 30], [31, 43], [44, 57], [58, 62], [63, 66]])
    #expect(Proofreading.parseLines("1. O cliente chegou.\n**3.** Frase três.\n9. fora\nnenhum", count: 3) == [0: "O cliente chegou.", 2: "Frase três."])
    let text = "Os cliente chegou na audiencia. Houveram problemas.\n\nOutro parágrafo aqui."
    let parts = Proofreading.parts(of: text)
    #expect(parts.count == 1 && parts[0].map(\.text) == ["Os cliente chegou na audiencia.", "Houveram problemas.", "Outro parágrafo aqui."])
    #expect(parts[0][2].location == 53)
    // The model answers sentence 1 corrected and repeats sentence 2 unchanged.
    let found = Proofreading.findings(answer: "1. O cliente chegou na audiência.\n2. Houveram problemas.", part: parts[0], final: true).findings
    #expect(found.map(\.passage) == ["Os", "audiencia"])
    #expect(Proofreading.applying(found, to: text).hasPrefix("O cliente chegou na audiência. Houveram"))
    // Lines still being written wait for their end.
    #expect(Proofreading.findings(answer: "1. O cliente chegou na audi", part: parts[0], final: false).findings.isEmpty)
    #expect(Proofreading.prompt(["A.", "B."]).hasSuffix("1. A.\n2. B."))
}

@Test func abntReferencesMatchWindows() {
    func runs(_ s: ABNT.Source) -> [String] { ABNT.referenceRuns(s).map { $0.text + ($0.bold ? "|b" : "") + ($0.italic ? "|i" : "") } }
    let livro = ABNT.Source(kind: .livro, authors: ["Carlos Roberto Gonçalves"], values: ["titulo": "Direito civil brasileiro",
        "subtitulo": "responsabilidade civil", "edicao": "15", "local": "São Paulo", "editora": "Saraiva Jur", "ano": "2020"])
    #expect(runs(livro) == ["GONÇALVES, Carlos Roberto. ", "Direito civil brasileiro|b", ": responsabilidade civil", ". ", "15. ed. São Paulo: Saraiva Jur, 2020."])
    #expect(ABNT.call(livro, page: "12") == "(Gonçalves, 2020, p. 12)")
    let lei = ABNT.Source(kind: .lei, values: ["jurisdicao": "BRASIL", "especie": "Lei", "numero": "10.406", "data": "10 de janeiro de 2002",
        "ementa": "Institui o Código Civil", "publicacao": "Diário Oficial da União", "data_pub": "11 jan. 2002"])
    #expect(runs(lei) == ["BRASIL. Lei nº 10.406, de 10 de janeiro de 2002. Institui o Código Civil. ", "Diário Oficial da União|b", ": seção 1, Brasília, DF, 11 jan. 2002."])
    #expect(ABNT.call(lei) == "(Brasil, 2002)")
    let cap = ABNT.Source(kind: .capitulo, authors: ["Ana Maria Lima", "João Pedro Costa Filho"], values: ["capitulo": "O dano moral",
        "organizadores": "Rui Barbosa", "titulo": "Estudos: Ensaios de direito", "local": "Rio de Janeiro", "editora": "Forense", "ano": "2019", "paginas": "91-95", "edicao": "2ª"])
    #expect(runs(cap) == ["LIMA, Ana Maria; COSTA FILHO, João Pedro. ", "O dano moral. ", "In|i", ": ", "BARBOSA, Rui (org.). ", "Estudos|b", ": ensaios de direito", ". ", "2. ed. Rio de Janeiro: Forense, 2019. p. 91-95."])
    #expect(ABNT.call(cap, page: "12") == "(Lima; Costa Filho, 2019, p. 12)")
    let art = ABNT.Source(kind: .artigo, authors: ["A B", "C D", "E F", "G H"], values: ["titulo": "Responsabilidade médica", "periodico": "Revista dos Tribunais",
        "local": "São Paulo", "volume": "110", "numero": "3", "paginas": "71-81", "mes": "mar.", "ano": "2021", "doi": "10.1000/xyz"])
    #expect(runs(art) == ["A B; C D; E F; G H. ", "Responsabilidade médica. ", "Revista dos Tribunais|b", ", São Paulo, v. 110, n. 3, p. 71-81, mar. 2021. DOI: https://doi.org/10.1000/xyz."])
    #expect(ABNT.call(art, page: "12") == "(A B et al., 2021, p. 12)")
    let site = ABNT.Source(kind: .site, values: ["titulo": "Guia do consumidor", "ano": "2024", "url": "https://x.gov.br", "acesso": "1 jan. 2025"])
    #expect(runs(site) == ["GUIA do consumidor. ", "2024. Disponível em: https://x.gov.br. Acesso em: 1 jan. 2025."])
    #expect(ABNT.call(site, page: "12") == "(GUIA ..., 2024, p. 12)")
    let jur = ABNT.Source(kind: .jurisprudencia, values: ["jurisdicao": "BRASIL", "tribunal": "Superior Tribunal de Justiça", "turma": "3. Turma",
        "processo": "Recurso Especial 1.858.576/SP", "relator": "Min. Fulano de Tal", "julgamento": "9 de março de 2021",
        "publicacao": "Diário da Justiça Eletrônico", "data_pub": "12 mar. 2021", "ano": "2021"])
    #expect(runs(jur) == ["BRASIL. Superior Tribunal de Justiça (3. Turma). Recurso Especial 1.858.576/SP. Relator: Min. Fulano de Tal, 9 de março de 2021. ", "Diário da Justiça Eletrônico|b", ", 12 mar. 2021."])
    let entity = ABNT.Source(kind: .livro, authors: ["Brasil. Ministério da Saúde", "USP"], values: ["titulo": "Manual", "local": "Brasília", "editora": "MS", "ano": "2010"])
    #expect(runs(entity) == ["BRASIL. Ministério da Saúde; USP. ", "Manual|b", ". ", "Brasília: MS, 2010."])
    #expect(ABNT.call(entity, page: "12") == "(Brasil; USP, 2010, p. 12)")
    #expect(ABNT.splitAuthors("Ana Lima e Rui Costa; Pedro e paulo Silva") == ["Ana Lima", "Rui Costa", "Pedro e paulo Silva"])
    #expect(ABNT.missing(ABNT.Source(kind: .livro, values: ["titulo": "x"])) == ["Autor(es)", "Cidade", "Editora", "Ano"])
    #expect(ABNT.referenceName("Carlos Gonçalves Júnior") == "GONÇALVES JÚNIOR, Carlos")
    #expect(ABNT.callName("SILVA") == "SILVA")
    // Alphabetical order, no repeats.
    #expect(ABNT.ordered([livro, lei, livro]).map(\.kind) == [.lei, .livro])
    // Stored like the Windows version's abntRefs.
    let data = try! JSONEncoder().encode(livro)
    let object = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    #expect(object["tipo"] as? String == "livro" && (object["autores"] as? [String]) == ["Carlos Roberto Gonçalves"])
    #expect(try! JSONDecoder().decode(ABNT.Source.self, from: data) == livro)
}

@Test func abntQuotesAndExtraction() {
    let livro = ABNT.Source(kind: .livro, authors: ["Carlos Roberto Gonçalves"], values: ["titulo": "Direito civil", "ano": "2020"])
    #expect(ABNT.quote("o dano moral dispensa prova do prejuízo.", source: livro, kind: .direct, page: "12", long: false).text
            == "“o dano moral dispensa prova do prejuízo” (Gonçalves, 2020, p. 12).")
    #expect(ABNT.quote("Isso é pacífico.", source: livro, kind: .indirect, page: "", long: false).text == "Isso é pacífico (Gonçalves, 2020).")
    let long = ABNT.quote("Palavra longa.", source: livro, kind: .direct, page: "30", long: true)
    #expect(long.ownParagraph && long.text == "Palavra longa (Gonçalves, 2020, p. 30).")
    #expect(ABNT.isCited(livro, in: "texto (Gonçalves, 2020, p. 12)."))
    #expect(!ABNT.isCited(livro, in: "texto sem citação."))
    let filled = ABNT.parseExtraction("Aqui: {\"tipo\": \"artigo\", \"autores\": [\"Ana Lima\"], \"titulo\": \"Tema\", \"ano\": 2021, \"local\": \"\"}", into: .init())
    #expect(filled.kind == .artigo && filled.authors == ["Ana Lima"] && filled["titulo"] == "Tema" && filled["ano"] == "2021" && filled.values["local"] == nil)
}

@Test func quizAnswersGoToTheEnd() {
    let raw = "1. Pergunta: Por que a alta foi um erro?\nResposta: Ela tinha febre e dor.\n\n2. Pergunta: Qual o prazo do pedido de prontuário?\nResposta: 30 de agosto."
    let lines = AssistantPrompts.quizLayout(raw).components(separatedBy: "\n")
    #expect(lines.first == "Perguntas")
    #expect(lines.firstIndex(of: "Respostas")! > lines.lastIndex { $0.contains("?") }!)
    #expect(lines.contains("2. 30 de agosto."))
    #expect(AssistantPrompts.quizLayout("1. Por que?\n2. Quando?\n\nRespostas:\n1. Porque sim.\n2. Ontem.").hasSuffix("2. Ontem."))
    let few = AssistantPrompts.questionCount(String(repeating: "palavra ", count: 100))
    let many = AssistantPrompts.questionCount(String(repeating: "palavra ", count: 900))
    #expect(3 <= few && few <= many && many <= 8)
    #expect(AssistantPrompts.keywords("Quando vence o contrato do apartamento?") == ["vence", "contrato", "apartamento"])
}

@Test func autoListsAndSignature() {
    #expect(AutoList.match("- ") == .bullet)
    #expect(AutoList.match("• ") == .bullet)
    #expect(AutoList.match("3. ") == .numbered(start: 3))
    #expect(AutoList.match("1) ") == .numbered(start: 1))
    #expect(AutoList.match("c) ") == .lettered(start: 3))
    #expect(AutoList.match("[] ") == .task(checked: false))
    #expect(AutoList.match("[x] ") == .task(checked: true))
    #expect(AutoList.match("Ana ") == nil)
    #expect(AutoList.match("art. ") == nil)
    #expect(AutoList.match("-") == nil)
    let lines = SignatureLine.lines(name: "Caio", second: "OAB/SP 0", placeDate: "São Paulo, 1 de janeiro de 2027.")
    #expect(lines.first == "São Paulo, 1 de janeiro de 2027." && lines.last == "OAB/SP 0" && lines.contains { $0.hasPrefix("____") })
}

@Test func newParagraphFieldsDecodeFromOldNotes() throws {
    let old = #"{"lineSpacing":0,"paragraphSpacing":4,"headIndent":0,"firstLineIndent":0,"list":"bullet"}"#
    let format = try JSONDecoder().decode(ParagraphFormat.self, from: Data(old.utf8))
    #expect(format.tabStops == nil && format.checked == nil && format.list == .bullet)
    var task = format; task.list = .task; task.checked = true; task.tabStops = [36, 72]
    let back = try JSONDecoder().decode(ParagraphFormat.self, from: JSONEncoder().encode(task))
    #expect(back == task)
    let shape = try JSONDecoder().decode(Shape.self, from: JSONEncoder().encode(Shape(kind: .line, dash: .dashed)))
    #expect(shape.dash == .dashed)
    #expect(LineDash.solid.pattern(width: 2) == nil && LineDash.dashed.pattern(width: 2) == [8, 5])
}
