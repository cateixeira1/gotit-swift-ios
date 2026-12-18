import XCTest
import UIKit
import PencilKit
import GotItDomain
import GotItCanvasUI
import GotItCloud
@testable import GotItApp

/// The app's side of the cloud: a note of this device goes to the folder with its own copy, and a note
/// written by Got It! for Windows comes in with its text laid out on the pages and its handwriting as drawings.
@MainActor
final class CloudAppTests: XCTestCase {
    private var cloudFolder: URL!

    override func setUp() async throws {
        cloudFolder = FileManager.default.temporaryDirectory.appendingPathComponent("nuvem-app-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: cloudFolder) }

    private func engine(_ model: AppModel) -> CloudSync {
        CloudSync(root: cloudFolder.appendingPathComponent(CloudSync.folderName), library: AppCloudLibrary(app: model, cloud: model.cloud), disk: CoordinatedDisk())
    }

    func testNotesGoToTheCloudFolderAndWindowsNotesComeIn() async throws {
        let model = AppModel()
        await model.start()
        await model.createNote()
        let mine = try XCTUnwrap(model.document)
        let root = cloudFolder.appendingPathComponent(CloudSync.folderName)

        // A note written by Windows, waiting in the folder.
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "windows-note", withExtension: "json"))
        var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        // Its second page is a page of a PDF ("PDF para anotar" on Windows), already in this library.
        let pdfData = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 400)).pdfData { context in
            for color in [UIColor.red, UIColor.blue] { context.beginPage(); color.setFill(); UIRectFill(CGRect(x: 20, y: 20, width: 100, height: 100)) }
        }
        let pdf = try model.storeAsset(pdfData, mediaType: "application/pdf")
        var pages = try XCTUnwrap(doc["pages"] as? [[String: Any]])
        pages[1]["background"] = ["asset": pdf.hash, "page": 1, "name": "contrato.pdf"]
        doc["pages"] = pages
        let id = try XCTUnwrap(doc["id"] as? String)
        // A run before this one may have taken it already.
        let store = try XCTUnwrap(model.store)
        let noteID = try XCTUnwrap(UUID(uuidString: id))
        if let earlier = try await store.listDocuments().first(where: { $0.id == noteID }) {
            try await store.deleteDocument(noteID, expectedRevision: earlier.revision)
        }
        let data: [String: Any] = ["kind": "note", "title": doc["title"]!, "created": doc["createdAt"]!, "updated": "2026-12-15T19:00:00.000Z",
                                   "revision": 3, "folder_id": NSNull(), "trashed_at": NSNull(), "doc": doc]
        let item: [String: Any] = ["format": "gotit-nuvem-item", "version": 1, "kind": "note", "id": id, "stamp": "2026-12-15T19:00:00.000Z", "data": data]
        try FileManager.default.createDirectory(at: root.appendingPathComponent("notas"), withIntermediateDirectories: true)
        // As Windows leaves it: the folder's gotit-nuvem.json first (a folder with notes and no manifest is one
        // still arriving from iCloud, and is not started over).
        try JSONSerialization.data(withJSONObject: ["format": "gotit-nuvem", "version": 1, "vault": NSNull()] as [String: Any])
            .write(to: root.appendingPathComponent(CloudSync.manifestName))
        try JSONSerialization.data(withJSONObject: item).write(to: root.appendingPathComponent("notas/\(id).json"))

        let library = AppCloudLibrary(app: model, cloud: model.cloud)
        let result = try await CloudSync(root: root, library: library, disk: CoordinatedDisk()).run()
        XCTAssertGreaterThanOrEqual(result.received, 1, "recusados: \(result.rejected) \(library.refusals)")
        XCTAssertTrue(library.refusals.isEmpty, "\(library.refusals)")
        XCTAssertGreaterThanOrEqual(result.sent, 1)

        // This device's note went with its own copy (read back whole on another iPhone or iPad).
        let sent = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("notas/\(WindowsNote.id(mine.id)).json"))) as? [String: Any]
        let sentDoc = (sent?["data"] as? [String: Any])?["doc"] as? [String: Any]
        XCTAssertEqual(sentDoc?["format"] as? String, "gotit-windows/1")
        XCTAssertNotNil(sentDoc?["ios"])

        // Windows' note: the main text flows over the pages, the handwriting is each page's drawing.
        let received = try await store.load(noteID)
        XCTAssertEqual(received.title, "Plano Windows")
        let story = received.blocks.filter { $0.textFlowID != nil }
        XCTAssertFalse(story.isEmpty)
        let text = story.compactMap { block -> String? in if case .text(let rich) = block.content { return rich.plainText }; return nil }.joined()
        XCTAssertTrue(text.contains("Citação justificada"), text)
        let drawings = received.blocks.filter { if case .drawing = $0.content { return true }; return false }
        XCTAssertEqual(drawings.count, 2)
        if case .drawing(let ref)? = drawings.first?.content {
            let drawing = try DrawingStorage.drawing(ref, data: model.assetData)
            XCTAssertFalse(drawing.strokes.isEmpty)
        }

        // The emoji sticker is a picture that keeps its emoji; the PDF page is the page's background.
        let star = try XCTUnwrap(received.blocks.first { $0.id.uuidString.lowercased().hasSuffix("000000000004") })
        guard case .sticker(let starRef) = star.content else { return XCTFail("emoji não virou figurinha: \(star.content)") }
        XCTAssertEqual(WindowsNote.emoji(of: received.assets.first { $0.hash == starRef.hash }), "⭐")
        // Found by its id: the text laid out on the iPhone may need a page of its own in between.
        let pdfPageID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(pages[1]["id"] as? String)))
        let pdfPage = try XCTUnwrap(received.pages.first { $0.id == pdfPageID }, "páginas: \(received.pages.map(\.id))")
        let background = try XCTUnwrap(pdfPage.background, "páginas: \(received.pages.map { ($0.id, $0.background) })")
        XCTAssertEqual(WindowsNote.pdfPage(of: received.assets.first { $0.hash == background }), WindowsNote.PDFPage(hash: pdf.hash, page: 1))
        XCTAssertNotNil(model.image(background))

        // Sent back unchanged, it goes as Windows keeps it, handwriting included.
        let back = try await AppCloudLibrary(app: model, cloud: model.cloud).cloudNoteData(id)
        let strokes = (back["doc"] as? [String: Any])?["strokes"] as? [[String: Any]] ?? []
        XCTAssertEqual(strokes.count, (doc["strokes"] as? [Any])?.count)
        let backDoc = try XCTUnwrap(back["doc"] as? [String: Any])
        let backBlocks = backDoc["blocks"] as? [[String: Any]] ?? []
        XCTAssertEqual(backBlocks.first { ($0["id"] as? String)?.hasSuffix("000000000004") == true }?["emoji"] as? String, "⭐")
        let backPages = backDoc["pages"] as? [[String: Any]] ?? []
        let backPDFPage = backPages.first { ($0["id"] as? String)?.lowercased() == pdfPageID.uuidString.lowercased() }
        XCTAssertEqual((backPDFPage?["background"] as? [String: Any])?["asset"] as? String, pdf.hash)
        let sentMedia = try await library.cloudMedia(of: id)
        XCTAssertTrue(sentMedia.contains(pdf.hash))
    }

    func testPDFPagesArrivingLaterAreDrawnThen() async throws {
        let model = AppModel()
        await model.start()
        let store = try XCTUnwrap(model.store)
        let pdfData = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 400)).pdfData { context in
            context.beginPage(); UIColor.green.setFill(); UIRectFill(CGRect(x: 0, y: 0, width: 300, height: 400))
        }
        let digest = SHA256Stream.hex(pdfData)
        let noteID = UUID()
        let id = WindowsNote.id(noteID)
        let doc: [String: Any] = ["format": "gotit-windows/1", "id": id, "title": "PDF depois", "kind": "note", "revision": 1,
                                  "createdAt": "2026-12-15T10:00:00.000Z", "updatedAt": "2026-12-15T10:00:00.000Z",
                                  "story": ["html": "", "text": "anotar"], "blocks": [], "strokes": [], "relations": [], "canvas": [:],
                                  "pages": [["id": id, "background": ["asset": digest, "page": 0, "name": "x.pdf"]]]]
        let library = AppCloudLibrary(app: model, cloud: model.cloud)
        let media = try await library.applyCloudNote(id, data: ["kind": "note", "title": "PDF depois", "created": "2026-12-15T10:00:00.000Z",
                                                                 "updated": "2026-12-15T10:00:00.000Z", "revision": 1, "folder_id": NSNull(),
                                                                 "trashed_at": NSNull(), "doc": doc])
        XCTAssertTrue(media.contains(digest))
        let before = try await store.load(noteID)
        XCTAssertNil(before.pages[0].background)
        // The PDF arrives (the next round of media): the page gets it, and the note keeps its date.
        _ = try model.storeAsset(pdfData, mediaType: "application/pdf")
        let drawn = await library.finishPendingPictures()
        XCTAssertTrue(drawn.contains(id))
        let after = try await store.load(noteID)
        XCTAssertNotNil(after.pages[0].background)
        XCTAssertEqual(after.revision, before.revision)
        XCTAssertEqual(after.updatedAt, before.updatedAt)
        XCTAssertTrue(AppCloudLibrary.loadPending()[id] == nil)
    }

    func testStrokesKeepToolColorAndPlace() throws {
        let stroke = WindowsNote.Stroke(tool: "marker", color: "#F1BE5D", width: 14,
                                        points: [CanvasPoint(x: 110, y: 162), CanvasPoint(x: 140, y: 162)], pressures: [0.5, 0.5])
        let pk = try XCTUnwrap(AppCloudLibrary.pkStroke(stroke))
        XCTAssertEqual(pk.ink.inkType, .marker)
        XCTAssertEqual(pk.path.first?.location.x ?? 0, 110, accuracy: 0.01)
        XCTAssertEqual(pk.path.first?.size.width ?? 0, 14, accuracy: 0.01)
    }
}
