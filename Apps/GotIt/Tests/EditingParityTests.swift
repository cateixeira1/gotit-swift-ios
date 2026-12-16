import XCTest
import UIKit
import GotItDomain
@testable import GotItApp

/// What Got It! for Windows already did: duplicating a document and exporting a Teia as PDF.
@MainActor
final class EditingParityTests: XCTestCase {
    func testDuplicateMakesAWholeCopyInTheSameFolder() async throws {
        let model = AppModel()
        await model.start()
        await model.createNote()
        model.addPage()
        try await Task.sleep(for: .milliseconds(300))
        await model.flushSaves()
        let original = try XCTUnwrap(model.document)
        await model.duplicate(original)
        let copy = try XCTUnwrap(model.document)
        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertEqual(copy.title, original.title + " (cópia)")
        XCTAssertEqual(copy.pages.count, original.pages.count)
        XCTAssertEqual(copy.pages.first?.id, copy.id)
        XCTAssertEqual(copy.blocks.count, original.blocks.count)
        let summaries = model.summaries
        XCTAssertEqual(summaries.first { $0.id == copy.id }?.folderID, summaries.first { $0.id == original.id }?.folderID)
        // The original is untouched.
        let store = try XCTUnwrap(model.store)
        let reloaded = try await store.load(original.id)
        XCTAssertEqual(reloaded.title, original.title)
    }

    func testTeiaExportsAsPDF() async throws {
        let model = AppModel()
        await model.start()
        await model.createNote()
        let note = try XCTUnwrap(model.document)
        await model.createWeb(including: note.id)
        let teia = try XCTUnwrap(model.document)
        XCTAssertEqual(teia.kind, .web)
        let url = try model.exportPDF(of: teia)
        let data = try Data(contentsOf: url)
        XCTAssertTrue(data.starts(with: Data("%PDF".utf8)))
    }
}
