import XCTest
import PDFKit
import UIKit
import GotItDomain
import GotItPDF
@testable import GotItApp

/// "Exportar como PDF com senha": the real export of a note, opened by PDFKit only with the password, and
/// the password field that does not let its text out.
@MainActor
final class ProtectedPDFTests: XCTestCase {
    private let password = "Contrato-Ana-2026!"

    func testProtectedPDFOpensOnlyWithThePassword() async throws {
        let model = AppModel()
        await model.start()
        await model.createNote()
        model.addPage()
        try await Task.sleep(for: .milliseconds(300))
        let document = try XCTUnwrap(model.document)
        let started = Date()
        let url = try model.exportProtectedPDF(of: document, password: password)
        print("PDF com senha (\(document.pages.count) páginas) em \(String(format: "%.2f", Date().timeIntervalSince(started))) s")
        XCTAssertTrue(url.lastPathComponent.hasSuffix(" (com senha).pdf"))
        XCTAssertTrue(url.deletingLastPathComponent().lastPathComponent.hasPrefix("PDF-"), "pasta temporária apagada na abertura seguinte")
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        XCTAssertTrue(text.contains("/R 6") && text.contains("/AESV3"))
        let pdf = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertTrue(pdf.isEncrypted)
        XCTAssertTrue(pdf.isLocked)
        XCTAssertFalse(pdf.unlock(withPassword: "contrato-ana-2026!"))
        XCTAssertTrue(pdf.unlock(withPassword: password))
        XCTAssertEqual(pdf.pageCount, document.pages.count)
        XCTAssertEqual(pdf.page(at: 0)?.bounds(for: .mediaBox).width ?? 0, CanvasSize.a4.width, accuracy: 1)
        XCTAssertThrowsError(try model.exportProtectedPDF(of: document, password: "curta"))
    }

    func testPasswordFieldDoesNotCopy() {
        let field = NoCopyTextField()
        field.text = password
        field.isSecureTextEntry = false               // "Mostrar a senha"
        XCTAssertFalse(field.canPerformAction(#selector(UIResponderStandardEditActions.copy(_:)), withSender: nil))
        XCTAssertFalse(field.canPerformAction(#selector(UIResponderStandardEditActions.cut(_:)), withSender: nil))
        UIPasteboard.general.string = "antes"
        field.copy(nil)
        field.cut(nil)
        XCTAssertEqual(UIPasteboard.general.string, "antes")
        XCTAssertEqual(field.text, password)
        XCTAssertEqual(field.textDragInteraction?.isEnabled ?? false, false)
        let menu: [UIMenuElement] = [UIMenu(title: "", options: .displayInline, children: [
            UICommand(title: "Copiar", action: #selector(UIResponderStandardEditActions.copy(_:))),
            UICommand(title: "Recortar", action: #selector(UIResponderStandardEditActions.cut(_:))),
            UICommand(title: "Colar", action: #selector(UIResponderStandardEditActions.paste(_:)))])]
        let kept = NoCopyPasswordField.Coordinator.withoutCopy(menu)
        let titles = kept.compactMap { $0 as? UIMenu }.flatMap(\.children).map(\.title)
        XCTAssertEqual(titles, ["Colar"])
    }
}
