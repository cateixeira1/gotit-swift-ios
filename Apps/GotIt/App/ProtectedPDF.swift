import SwiftUI
import UIKit
import GotItDomain
import GotItCanvasUI
import GotItPDF

// "Exportar como PDF com senha" (as in Got It! for Windows 0.6.3 and "Proteger com senha" in Prumo PDF):
// the PDF opens only with a password the person chooses and shares with whoever receives it. AES-256, the
// standard PDF encryption (revision 6), done by GotItPDF because PDFKit only writes 40/128-bit encryption.
// The PDF is drawn and encrypted in memory: the copy without the password never reaches the disk.
//
// On purpose there is no "Gerar senha" and no way to copy the password (Caio, 14/12/2026): the fields do not
// copy, cut or share their text, by menu, keyboard or drag, also with "Mostrar a senha" on. Pasting into
// them still works (a password from a password manager).

extension AppModel {
    func exportProtectedPDF(of document: CanvasDocument, password: String) throws -> URL {
        let ids = document.pages.map(\.id)
        let pages = try ids.map { try document.pageDocument($0) }
        let plain = PagePreview.pdf(pages: pages, asset: image, drawingData: assetData,
                                    pageIndex: { ids.firstIndex(of: $0) }, pageCount: max(1, ids.count))
        let sealed = try PDFProtection.encrypt(plain, password: password)
        let name = document.title.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: "-")
        // Same temporary folder kind as the plain export ("PDF-<UUID>"), removed at the next start.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PDF-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent((name.isEmpty ? "Documento" : name) + " (com senha).pdf")
        try sealed.write(to: url, options: .atomic)
        return url
    }
}

/// A password field whose text cannot leave it: no Copy, Cut, Share or Look Up in its menu, no keyboard
/// shortcut for them and no drag, whether the text is hidden or shown.
final class NoCopyTextField: UITextField {
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        let blocked: [Selector] = [#selector(copy(_:)), #selector(cut(_:)), Selector(("_share:")), Selector(("_lookup:")),
                                   Selector(("_define:")), Selector(("_translate:")), Selector(("_findSelected:"))]
        if blocked.contains(action) { return false }
        return super.canPerformAction(action, withSender: sender)
    }

    override func copy(_ sender: Any?) {}
    override func cut(_ sender: Any?) {}

    override init(frame: CGRect) {
        super.init(frame: frame)
        textDragInteraction?.isEnabled = false
    }

    required init?(coder: NSCoder) { super.init(coder: coder); textDragInteraction?.isEnabled = false }
}

struct NoCopyPasswordField: UIViewRepresentable {
    let placeholder: String
    @Binding var text: String
    var revealed: Bool
    var identifier: String
    var onSubmit: () -> Void = {}

    func makeUIView(context: Context) -> NoCopyTextField {
        let field = NoCopyTextField()
        field.placeholder = placeholder
        field.accessibilityLabel = placeholder
        field.accessibilityIdentifier = identifier
        field.borderStyle = .roundedRect
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.keyboardType = .asciiCapable
        // .password (not .newPassword): iOS may fill in a saved password, but does not offer to create one.
        field.textContentType = .password
        field.returnKeyType = .done
        field.isSecureTextEntry = !revealed
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateUIView(_ field: NoCopyTextField, context: Context) {
        context.coordinator.parent = self
        if field.text != text { field.text = text }
        if field.isSecureTextEntry == revealed {
            field.isSecureTextEntry = !revealed
            // Switching keeps the text (UIKit would clear a secure field on the next key otherwise).
            let current = field.text
            field.text = nil
            field.text = current
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: NoCopyPasswordField
        init(_ parent: NoCopyPasswordField) { self.parent = parent }
        @objc func changed(_ field: UITextField) { parent.text = field.text ?? "" }
        func textFieldShouldReturn(_ field: UITextField) -> Bool { parent.onSubmit(); return true }

        /// The edit menu keeps what puts text in or selects (Paste, Select All); Copy, Cut, Share, Look Up
        /// and Translate go.
        func textField(_ textField: UITextField, editMenuForCharactersIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            UIMenu(children: Self.withoutCopy(suggestedActions))
        }

        static func withoutCopy(_ elements: [UIMenuElement]) -> [UIMenuElement] {
            let droppedMenus: Set<String> = ["com.apple.menu.lookup", "com.apple.menu.share", "com.apple.menu.learn"]
            let droppedActions: [Selector] = [#selector(UIResponderStandardEditActions.copy(_:)), #selector(UIResponderStandardEditActions.cut(_:))]
            return elements.compactMap { element in
                if let menu = element as? UIMenu {
                    if droppedMenus.contains(menu.identifier.rawValue) { return nil }
                    let children = withoutCopy(menu.children)
                    return children.isEmpty ? nil : menu.replacingChildren(children)
                }
                if let command = element as? UICommand, droppedActions.contains(command.action) { return nil }
                if let action = element as? UIAction, ["share", "lookup", "translate", "copy", "cut"].contains(where: { action.identifier.rawValue.lowercased().contains($0) }) {
                    return nil
                }
                return element
            }
        }
    }
}

struct ProtectedPDFSheet: View {
    let words: ItemWords
    /// Called with the chosen password; returns an error text, or nil when the PDF was made.
    let export: (String) -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var pw1 = ""
    @State private var pw2 = ""
    @State private var reveal = false
    @State private var failure: String?
    @State private var working = false

    private var problem: String? {
        if pw1.isEmpty { return nil }
        if let reason = PDFPassword.problem(pw1) { return reason }
        if !pw2.isEmpty && pw1 != pw2 { return "As senhas não são iguais." }
        return nil
    }

    private var ready: Bool { !pw1.isEmpty && pw1 == pw2 && PDFPassword.problem(pw1) == nil && !working }

    private var strengthColor: Color {
        switch PDFPassword.strength(pw1).level {
        case .hint: .secondary
        case .weak: .red
        case .medium: .orange
        case .strong: .green
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("O PDF \(words.ofThe) só vai abrir com esta senha, em qualquer leitor de PDF (Arquivos, Adobe, Edge, Chrome). Usa a criptografia padrão de PDF (AES-256). Maiúsculas e minúsculas fazem diferença.")
                        .font(.footnote).foregroundStyle(.secondary)
                    NoCopyPasswordField(placeholder: "Senha (12 ou mais caracteres)", text: $pw1, revealed: reveal, identifier: "pdfPassword1")
                    NoCopyPasswordField(placeholder: "Repita a senha", text: $pw2, revealed: reveal, identifier: "pdfPassword2") { if ready { run() } }
                    Toggle("Mostrar a senha", isOn: $reveal)
                    Text(PDFPassword.strength(pw1).text).font(.footnote.weight(.semibold)).foregroundStyle(strengthColor)
                    if let problem { Text(problem).font(.footnote).foregroundStyle(.red) }
                    if let failure { Text(failure).font(.footnote).foregroundStyle(.red) }
                }
                Section {
                    Text("Importante: o Got It! não guarda esta senha. Se ela for esquecida, não há como abrir o PDF. Mande a senha por um canal diferente do PDF (se o PDF vai por e-mail, a senha vai por mensagem ou de viva voz). Evite acentos e “ç”: alguns leitores de PDF não os entendem.")
                        .font(.footnote).foregroundStyle(.orange)
                }
            }
            .navigationTitle("PDF com senha")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { clear(); dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Exportar") { run() }.disabled(!ready).accessibilityIdentifier("exportProtectedPDFConfirm")
                }
            }
        }
    }

    private func run() {
        guard ready else { return }
        working = true
        failure = export(pw1)
        working = false
        if failure == nil { clear(); dismiss() }
    }

    /// The password does not stay in the sheet's state once it closes.
    private func clear() { pw1 = ""; pw2 = "" }
}
