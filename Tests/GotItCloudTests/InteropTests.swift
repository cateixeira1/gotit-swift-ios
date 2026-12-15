import Foundation
import Testing
import GotItVault
@testable import GotItCloud

/// A round with Got It! for Windows itself (tools in the Windows repository run the other side):
/// GOTIT_INTEROP=<folder> GOTIT_INTEROP_STEP=write|read [GOTIT_INTEROP_VAULT=1].
@MainActor @Test func interopWithWindows() async throws {
    let env = ProcessInfo.processInfo.environment
    guard let dir = env["GOTIT_INTEROP"], let step = env["GOTIT_INTEROP_STEP"] else { return }
    let base = URL(fileURLWithPath: dir)
    let cloud = base.appendingPathComponent("nuvem/Got It")
    let lib = FakeLibrary(media: base.appendingPathComponent("iphone-midias"))
    let stateURL = base.appendingPathComponent("iphone-estado.json"), notesURL = base.appendingPathComponent("iphone-notas.json")
    lib.syncState = try? Data(contentsOf: stateURL)
    if let saved = try? Data(contentsOf: notesURL), let notes = try JSONSerialization.jsonObject(with: saved) as? [String: [String: Any]] { lib.notes = notes }
    if env["GOTIT_INTEROP_VAULT"] == "1" {
        let keyDir = base.appendingPathComponent("iphone-cofre")
        let vault = FileManager.default.fileExists(atPath: GotItVault.keyfileURL(in: keyDir).path)
            ? try GotItVault.load(GotItVault.keyfileURL(in: keyDir))
            : try GotItVault.create(in: keyDir, password: "senha muito boa 123", memoryKiB: 8192, iterations: 1, lanes: 1).0
        _ = try vault.unlock(password: "senha muito boa 123")
        lib.vault = vault
    }
    if step == "write" {
        let url = try #require(Bundle.module.url(forResource: "windows-note", withExtension: "json", subdirectory: "Fixtures"))
        let fixture = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var note = try WindowsNote.importing(fixture).flattened()
        note.id = UUID(uuidString: "22222222-0000-4000-8000-000000000001")!
        note.pages[0].id = note.id
        note.title = "Feita no iPhone"
        let picture = lib.store(Data("imagem do iphone".utf8))
        if let i = note.blocks.firstIndex(where: { if case .image = $0.content { true } else { false } }) {
            note.blocks[i].content = .image(.init(hash: picture, caption: "foto"))
        }
        let doc = WindowsNote.exporting(note)
        lib.notes["22222222-0000-4000-8000-000000000001"] = ["kind": "note", "title": note.title, "created": doc["createdAt"]!, "updated": "2026-12-15T12:00:00.000Z",
                                                             "revision": 1, "folder_id": NSNull(), "trashed_at": NSNull(), "doc": doc]
    }
    let result = try await CloudSync(root: cloud, library: lib).run()
    print("INTEROP", step, result)
    try lib.syncState?.write(to: stateURL)
    try JSONSerialization.data(withJSONObject: lib.notes).write(to: notesURL)
    for (id, data) in lib.notes {
        let doc = data["doc"] as? [String: Any]
        let imported = try WindowsNote.importing(doc ?? [:])
        print("NOTE", id, data["title"] ?? "", "native:", imported.native, "story:", (imported.story?.plainText ?? "").prefix(60).debugDescription,
              "blocks:", imported.document.blocks.count, "trashed:", data["trashed_at"] ?? "")
    }
}
