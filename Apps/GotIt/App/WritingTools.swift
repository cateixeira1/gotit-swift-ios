import SwiftUI
import UIKit
import GotItDomain
import GotItCanvasUI

// Tools brought from Got It! for Windows: review of the text by the assistant, ABNT citations,
// signature line, export as PDF (and to Prumo PDF) and printing.

extension AppModel {
    /// The note's own text: the story that starts highest on the first page.
    func mainStory(of document: CanvasDocument) -> UUID? {
        guard document.kind == .note, let firstPage = document.pages.first?.id else { return nil }
        let membership = document.pageAssignments()
        return document.blocks.filter { $0.parentID == nil && $0.textFlowID == $0.id && membership[$0.id] == firstPage }
            .min { $0.layout.frame.y == $1.layout.frame.y ? $0.order < $1.order : $0.layout.frame.y < $1.layout.frame.y }?.id
    }

    /// The whole text of a story, as the review reads it (the same offsets as its edits).
    func storyText(_ story: UUID) -> String? {
        guard let document else { return nil }
        return try? StoryEditing.joined(story: story, in: document).text.string
    }

    /// Applies the review's corrections whose passages are still where they were found, in one
    /// step of undo. Returns how many were applied.
    @discardableResult
    func applyCorrections(_ findings: [Proofreading.Finding], story: UUID) -> Int {
        var applied = 0
        _ = editStory(story, range: NSRange(location: 0, length: 0), edit: .custom({ text, _ in
            var caret = NSRange(location: 0, length: 0)
            for finding in findings.sorted(by: { $0.range.location > $1.range.location }) {
                guard NSMaxRange(finding.range) <= text.length, (text.string as NSString).substring(with: finding.range) == finding.passage else { continue }
                let attributes = text.attributes(at: finding.range.location, effectiveRange: nil)
                text.replaceCharacters(in: finding.range, with: NSAttributedString(string: finding.correction, attributes: attributes))
                applied += 1
                if caret.location == 0 { caret = NSRange(location: finding.range.location + (finding.correction as NSString).length, length: 0) }
            }
            return caret
        }, extra: []))
        return applied
    }

    /// The note as a PDF, in memory, every page at its real size.
    func pdfData(of document: CanvasDocument) throws -> Data {
        let ids = document.pages.map(\.id)
        let pages = try ids.map { try document.pageDocument($0) }
        return PagePreview.pdf(pages: pages, asset: image, drawingData: assetData,
                               pageIndex: { ids.firstIndex(of: $0) }, pageCount: max(1, ids.count),
                               note: { [noteMetadata] in noteMetadata[$0] })
    }

    /// The note as a PDF in the temporary folder, every page at its real size.
    func exportPDF(of document: CanvasDocument) throws -> URL {
        let data = try pdfData(of: document)
        let name = document.title.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: "-")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PDF-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent((name.isEmpty ? "Documento" : name) + ".pdf")
        try data.write(to: url, options: .atomic)
        return url
    }
}

/// "Exportar para o Prumo PDF": the PDF goes to Prumo through the system's "Abrir em…" list,
/// where Prumo PDF appears when it is installed (it opens PDFs). Without any app for PDFs, the
/// App Store opens on a search for Prumo PDF.
@MainActor enum PrumoPDF {
    /// The App Store page, once Prumo PDF is published there (nil: a search instead).
    static let appStoreID: String? = nil
    private static var controller: UIDocumentInteractionController?

    static var storeURL: URL {
        if let id = appStoreID, let url = URL(string: "itms-apps://apps.apple.com/app/id\(id)") { return url }
        return URL(string: "itms-apps://search.itunes.apple.com/WebObjects/MZSearch.woa/wa/search?media=software&term=Prumo%20PDF")!
    }

    static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var top = scene?.keyWindow?.rootViewController ?? scene?.windows.first?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }

    static func open(_ url: URL) {
        guard let top = topController() else { UIApplication.shared.open(storeURL); return }
        let interaction = UIDocumentInteractionController(url: url)
        interaction.uti = "com.adobe.pdf"
        interaction.name = url.deletingPathExtension().lastPathComponent
        controller = interaction
        let anchor = CGRect(x: top.view.bounds.maxX - 64, y: top.view.safeAreaInsets.top + 8, width: 1, height: 1)
        if !interaction.presentOpenInMenu(from: anchor, in: top.view, animated: true) {
            controller = nil
            UIApplication.shared.open(storeURL)
        }
    }

    static func print(_ url: URL, title: String) {
        let info = UIPrintInfo(dictionary: nil)
        info.outputType = .general; info.jobName = title
        let printer = UIPrintInteractionController.shared
        printer.printInfo = info
        printer.printingItem = url
        printer.present(animated: true)
    }
}

// MARK: Review of the text

/// Reads the note's text part by part with the assistant and lists what it finds as it goes.
@Observable @MainActor
final class Proofreader {
    enum Phase: Equatable { case idle, running, finished(seconds: Int), failed(String) }
    let story: UUID
    let text: String
    private(set) var findings: [Proofreading.Finding] = []
    /// Findings applied or skipped (by id).
    private(set) var settled: Set<String> = []
    private(set) var progress: Double = 0
    private(set) var phase = Phase.idle
    private var task: Task<Void, Never>?

    init(story: UUID, text: String) { self.story = story; self.text = text }

    var open: [Proofreading.Finding] { findings.filter { !settled.contains($0.id) } }

    func start(with assistant: Assistant) {
        let parts = Proofreading.parts(of: text)
        guard !parts.isEmpty else { phase = .finished(seconds: 0); progress = 1; return }
        phase = .running
        let total = max(1, parts.joined().reduce(0) { $0 + $1.text.count })
        let started = Date()
        task = Task { [weak self] in
            var done = 0
            for part in parts {
                guard let self, !Task.isCancelled else { return }
                let sentences = part.map(\.text)
                guard let stream = assistant.generate(Proofreading.prompt(sentences), system: Proofreading.system,
                                                      maxTokens: Proofreading.maxTokens(for: sentences), temperature: 0.1) else {
                    self.phase = .failed("O modelo do assistente não está no aparelho. Baixe-o em Ajustes › Assistente."); return
                }
                var answer = "", read: Set<Int> = []
                do {
                    for try await piece in stream {
                        guard !Task.isCancelled else { return }
                        answer += piece
                        if piece.contains("\n") { read.formUnion(self.take(answer, part: part, final: false, skip: read, before: done, total: total)) }
                    }
                    read.formUnion(self.take(answer, part: part, final: true, skip: read, before: done, total: total))
                } catch {
                    self.phase = .failed("A revisão parou: \(error.localizedDescription)"); return
                }
                done += part.reduce(0) { $0 + $1.text.count }
                self.progress = Double(done) / Double(total)
            }
            self?.progress = 1
            self?.phase = .finished(seconds: Int(Date().timeIntervalSince(started).rounded()))
        }
    }

    private func take(_ answer: String, part: [Proofreading.Sentence], final: Bool, skip: Set<Int>, before: Int, total: Int) -> Set<Int> {
        let result = Proofreading.findings(answer: answer, part: part, final: final, taken: findings, skip: skip)
        findings += result.findings
        if let last = result.read.max() {
            let read = part.prefix(last + 1).reduce(0) { $0 + $1.text.count }
            progress = max(progress, min(1, Double(before + read) / Double(total)))
        }
        return result.read
    }

    func cancel() { task?.cancel(); task = nil; if phase == .running { phase = .idle } }

    /// One correction applied (the places of the later ones move by the change in length).
    func applied(_ finding: Proofreading.Finding) {
        settled.insert(finding.id)
        let delta = (finding.correction as NSString).length - finding.range.length
        guard delta != 0 else { return }
        findings = findings.map { other in
            guard other.range.location > finding.range.location else { return other }
            var moved = other; moved.range.location += delta; return moved
        }
    }
    func skipped(_ finding: Proofreading.Finding) { settled.insert(finding.id) }
    func appliedAll() { settled.formUnion(findings.map(\.id)) }
}

struct ProofreadSheet: View {
    @Bindable var model: AppModel
    @State var reader: Proofreader
    @Environment(\.dismiss) private var dismiss
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    switch reader.phase {
                    case .running:
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(value: reader.progress).accessibilityIdentifier("proofreadProgress")
                            Text("Revisando… \(Int(reader.progress * 100))% (\(countText(reader.findings.count)) até agora)")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    case .finished(let seconds):
                        Text(reader.findings.isEmpty ? "Revisão concluída em \(seconds) s: o assistente não achou erros."
                             : "Revisão concluída em \(seconds) s: \(countText(reader.findings.count)).")
                            .font(.footnote)
                    case .failed(let text): Text(text).font(.footnote).foregroundStyle(.red)
                    case .idle: Text("Pronto para revisar.").font(.footnote)
                    }
                    if let message { Text(message).font(.footnote.weight(.semibold)) }
                } footer: {
                    Text("O assistente roda no aparelho e pode deixar passar erros ou sugerir algo que não é erro: nada muda sem você mandar.")
                }
                if !reader.findings.isEmpty {
                    Section("Possíveis erros") {
                        ForEach(reader.findings) { finding in
                            let done = !reader.open.contains(finding)
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    (Text(finding.passage).strikethrough(true, color: .red) + Text("  →  ") + Text(finding.correction).bold())
                                        .font(.body)
                                    Text(finding.label).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if !done {
                                    Button("Corrigir") {
                                        model.applyCorrections([finding], story: reader.story)
                                        reader.applied(finding)
                                    }.buttonStyle(.borderedProminent).controlSize(.small)
                                    Button("Pular") { reader.skipped(finding) }.buttonStyle(.bordered).controlSize(.small)
                                }
                            }
                            .opacity(done ? 0.45 : 1)
                            .accessibilityIdentifier("proofreadFinding")
                        }
                    }
                }
            }
            .navigationTitle("Revisar o texto")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Fechar") { reader.cancel(); dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Corrigir tudo") {
                        let open = reader.open
                        let applied = model.applyCorrections(open, story: reader.story)
                        reader.appliedAll()
                        message = "Pronto: \(applied) \(applied == 1 ? "correção feita" : "correções feitas") (desfazer volta todas de uma vez)."
                    }
                    .disabled(reader.open.isEmpty || reader.phase == .running)
                    .accessibilityIdentifier("proofreadFixAll")
                }
            }
            .task { if reader.phase == .idle { reader.start(with: model.assistant) } }
        }
    }

    private func countText(_ n: Int) -> String {
        n == 0 ? "nenhum erro" : (n == 1 ? "1 possível erro" : "\(n) possíveis erros")
    }
}

// MARK: ABNT citation

struct ABNTCitationSheet: View {
    let passage: String
    let known: [ABNT.Source]
    let assistant: Assistant
    let onCite: (ABNT.Source, ABNT.Quotation, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var source = ABNT.Source()
    @State private var authors = ""
    @State private var kind = ABNT.Quotation.direct
    @State private var page = ""
    @State private var pasted = ""
    @State private var filling = false
    @State private var fillMessage: String?

    private var current: ABNT.Source {
        var copy = source
        copy.authors = ABNT.splitAuthors(authors)
        return copy
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Trecho") {
                    Text(passage).italic().lineLimit(5).foregroundStyle(.secondary)
                    Picker("Citação", selection: $kind) {
                        Text("Direta").tag(ABNT.Quotation.direct)
                        Text("Indireta").tag(ABNT.Quotation.indirect)
                    }.pickerStyle(.segmented).accessibilityIdentifier("abntKind")
                    if kind == .direct {
                        TextField("Página (ex.: 12 ou 12-14)", text: $page).keyboardType(.numbersAndPunctuation).accessibilityIdentifier("abntPage")
                    }
                }
                if !known.isEmpty {
                    Section("Fontes já citadas neste documento") {
                        ForEach(Array(known.enumerated()), id: \.offset) { _, item in
                            Button {
                                source = item; authors = item.authors.joined(separator: "; ")
                            } label: {
                                Text(ABNT.referenceText(item)).font(.footnote).lineLimit(2).foregroundStyle(.primary)
                            }
                        }
                    }
                }
                Section("Fonte") {
                    Picker("Tipo", selection: $source.kind) {
                        ForEach(ABNT.Kind.allCases) { Text($0.title).tag($0) }
                    }.accessibilityIdentifier("abntSourceKind")
                    ForEach(ABNT.fields(source.kind)) { field in
                        if field.key == "autores" {
                            TextField(field.label + (field.required ? " *" : "") + " — separe com ;", text: $authors, axis: .vertical)
                                .accessibilityIdentifier("abnt-autores")
                        } else {
                            TextField(field.label + (field.required ? " *" : ""), text: Binding(get: { source.values[field.key] ?? "" },
                                                                                              set: { source.values[field.key] = $0 }), axis: .vertical)
                                .accessibilityIdentifier("abnt-\(field.key)")
                        }
                    }
                }
                Section {
                    Text(ABNT.quote(passage, source: current, kind: kind, page: page, long: false).text).font(.footnote)
                    reference.font(.footnote)
                    let missing = ABNT.missing(current)
                    if !missing.isEmpty {
                        Text("Falta: \(missing.joined(separator: ", ")).").font(.footnote).foregroundStyle(.orange)
                    }
                } header: { Text("Prévia") } footer: {
                    Text("NBR 10520:2023 (citações) e NBR 6023:2018 (referências). A referência entra em REFERÊNCIAS, no fim do texto, em ordem alfabética.")
                }
                if assistant.install == .installed {
                    Section {
                        TextField("Cole aqui os dados da fonte (ficha, rodapé, página do livro…)", text: $pasted, axis: .vertical).lineLimit(3...8)
                        Button {
                            fill()
                        } label: {
                            if filling { ProgressView() } else { Label("Preencher os campos com o assistente", systemImage: "sparkles") }
                        }.disabled(filling || pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || assistant.isWorking)
                        if let fillMessage { Text(fillMessage).font(.footnote).foregroundStyle(.secondary) }
                    } header: { Text("Assistente") } footer: { Text("Confira os campos antes de citar: o assistente pode errar.") }
                }
            }
            .navigationTitle("Citação ABNT")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Citar") { onCite(current, kind, page); dismiss() }
                        .disabled(!ABNT.missing(current).isEmpty).accessibilityIdentifier("abntCite")
                }
            }
        }
    }

    private var reference: Text {
        ABNT.referenceRuns(current).reduce(Text("")) { result, run in
            var piece = Text(run.text)
            if run.bold { piece = piece.bold() }
            if run.italic { piece = piece.italic() }
            return result + piece
        }
    }

    private func fill() {
        filling = true; fillMessage = nil
        let prompt = ABNT.extractionPrompt(pasted), base = current
        Task {
            defer { filling = false }
            do {
                guard let answer = try await assistant.complete(prompt, maxTokens: 400, temperature: 0.1) else {
                    fillMessage = "O modelo do assistente não está no aparelho."; return
                }
                let filled = ABNT.parseExtraction(answer, into: base)
                if filled == base { fillMessage = "O assistente não achou dados de fonte nesse texto."; return }
                source = filled; authors = filled.authors.joined(separator: "; ")
                fillMessage = "Campos preenchidos."
            } catch { fillMessage = "O assistente parou: \(error.localizedDescription)" }
        }
    }
}

// MARK: Signature line

struct SignatureSheet: View {
    let onInsert: (String, String, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage("signatureName") private var name = ""
    @AppStorage("signatureSecond") private var second = ""
    @AppStorage("signatureCity") private var city = ""
    @State private var withDate = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Nome de quem assina", text: $name).accessibilityIdentifier("signatureName")
                    TextField("Segunda linha (opcional): cargo, OAB, CPF…", text: $second)
                }
                Section {
                    Toggle("Pôr local e data (\(ABNT.longDate()))", isOn: $withDate)
                    if withDate { TextField("Cidade", text: $city) }
                } footer: {
                    Text("A linha, o nome e a segunda linha ficam juntos na mesma página.")
                }
            }
            .navigationTitle("Linha de assinatura")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Inserir") {
                        onInsert(name.trimmingCharacters(in: .whitespaces), second.trimmingCharacters(in: .whitespaces),
                                 withDate ? SignatureLine.placeDate(city: city) : "")
                        dismiss()
                    }.accessibilityIdentifier("signatureInsert")
                }
            }
        }
    }
}

extension Proofreader: Identifiable {
    nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
}

extension Color {
    /// "#RRGGBB" (the colours of the toolbar's palettes).
    init(hex: String) {
        var value: UInt64 = 0
        Scanner(string: hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))).scanHexInt64(&value)
        self.init(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}
