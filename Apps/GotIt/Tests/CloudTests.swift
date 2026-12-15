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
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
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

        // Sent back unchanged, it goes as Windows keeps it, handwriting included.
        let back = try await AppCloudLibrary(app: model, cloud: model.cloud).cloudNoteData(id)
        let strokes = (back["doc"] as? [String: Any])?["strokes"] as? [[String: Any]] ?? []
        XCTAssertEqual(strokes.count, (doc["strokes"] as? [Any])?.count)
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
