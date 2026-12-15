import Foundation
import Testing
import GotItVault
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import GotItCloud

/// A library in memory: notes as their cloud data, folders, media files in a folder.
@MainActor
final class FakeLibrary: CloudLibrary {
    var vault: GotItVault?
    var keyfileModified: Date?
    var notes: [String: [String: Any]] = [:]
    var folders: [String: CloudFolder] = [:]
    var mediaFolder: URL
    var syncState: Data?
    var conflictTitles: [String] = []

    init(media: URL, vault: GotItVault? = nil) {
        mediaFolder = media; self.vault = vault
        try? FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    }

    static func data(_ id: String, title: String, text: String, updated: String, revision: Int = 1, media: [String] = []) -> [String: Any] {
        let blocks: [[String: Any]] = media.map { ["id": UUID().uuidString.lowercased(), "kind": "image", "asset": $0,
                                                   "frame": ["x": 10, "y": 10, "width": 50, "height": 50]] }
        let doc: [String: Any] = ["format": "gotit-windows/1", "id": id, "title": title, "kind": "note", "revision": revision,
                                  "createdAt": "2026-12-01T10:00:00.000Z", "updatedAt": updated,
                                  "story": ["html": "", "text": text], "blocks": blocks, "pages": [["id": id]], "canvas": [:], "strokes": [], "relations": []]
        return ["kind": "note", "title": title, "created": "2026-12-01T10:00:00.000Z", "updated": updated, "revision": revision,
                "folder_id": NSNull(), "trashed_at": NSNull(), "doc": doc]
    }

    func edit(_ id: String, text: String, at updated: String) {
        var d = notes[id]!
        var doc = d["doc"] as! [String: Any]
        doc["story"] = ["html": "", "text": text]; doc["updatedAt"] = updated
        d["doc"] = doc; d["updated"] = updated; d["revision"] = ((d["revision"] as? Int) ?? 0) + 1
        notes[id] = d
    }
    func text(_ id: String) -> String? { ((notes[id]?["doc"] as? [String: Any])?["story"] as? [String: Any])?["text"] as? String }

    func cloudNotes() async throws -> [CloudNote] {
        notes.map { id, d in CloudNote(id: id, kind: d["kind"] as! String, updated: d["updated"] as! String, revision: Int64(d["revision"] as? Int ?? 0),
                                       folderID: d["folder_id"] as? String, trashedAt: d["trashed_at"] as? String) }
    }
    func cloudNoteExists(_ id: String) async -> Bool { notes[id] != nil }
    func cloudNoteData(_ id: String) async throws -> [String: Any] { notes[id]! }
    func applyCloudNote(_ id: String, data: [String: Any]) async throws -> [String] {
        guard let doc = data["doc"] as? [String: Any], doc["id"] as? String == id else { throw CocoaError(.fileReadCorruptFile) }
        var d = data
        if let f = d["folder_id"] as? String, folders[f] == nil { d["folder_id"] = NSNull() }
        notes[id] = d
        return ((doc["blocks"] as? [[String: Any]]) ?? []).compactMap { $0["asset"] as? String }
    }
    func addCloudConflictCopy(_ data: [String: Any], title: String) async throws {
        let id = UUID().uuidString.lowercased()
        var d = data; var doc = d["doc"] as! [String: Any]
        doc["id"] = id; doc["title"] = title; d["doc"] = doc; d["title"] = title
        notes[id] = d; conflictTitles.append(title)
    }
    func trashCloudNote(_ id: String) async throws -> Bool {
        guard var d = notes[id], d["trashed_at"] is NSNull else { return false }
        d["trashed_at"] = CloudSync.now(); notes[id] = d; return true
    }
    func cloudFolders() async throws -> [CloudFolder] { Array(folders.values) }
    func applyCloudFolder(_ folder: CloudFolder) async throws {
        if var f = folders[folder.id] { f.name = folder.name; folders[folder.id] = f } else { folders[folder.id] = folder }
    }
    func setCloudFolderParent(_ id: String, parent: String?) async throws {
        folders[id]?.parentID = parent.flatMap { folders[$0] != nil && $0 != id ? $0 : nil }
    }
    func removeCloudFolder(_ id: String) async throws -> Bool { folders.removeValue(forKey: id) != nil }
    func cloudMedia(of id: String) async throws -> [String] {
        (((notes[id]?["doc"] as? [String: Any])?["blocks"] as? [[String: Any]]) ?? []).compactMap { $0["asset"] as? String }
    }
    func cloudMediaUsed() async throws -> Set<String> { Set(notes.keys.flatMap { id in (((notes[id]?["doc"] as? [String: Any])?["blocks"] as? [[String: Any]]) ?? []).compactMap { $0["asset"] as? String } }) }
    func plainURL(_ d: String) -> URL { mediaFolder.appendingPathComponent(d) }
    func sealedURL(_ d: String) -> URL { mediaFolder.appendingPathComponent(try! vault!.assetName(d) + "." + GotItVault.mediaExtension) }
    func mediaFile(_ digest: String) -> CloudMediaFile? {
        if vault != nil, FileManager.default.fileExists(atPath: sealedURL(digest).path) { return .init(url: sealedURL(digest), sealed: true, ext: ".png") }
        return FileManager.default.fileExists(atPath: plainURL(digest).path) ? .init(url: plainURL(digest), sealed: false, ext: ".png") : nil
    }
    func hasMedia(_ digest: String) -> Bool { mediaFile(digest) != nil }
    func store(_ data: Data) -> String {
        let d = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if let vault { try! vault.seal(media: data, meta: ["ext": ".png"]).write(to: sealedURL(d)) } else { try! data.write(to: plainURL(d)) }
        return d
    }
    func receiveMedia(_ digest: String, from url: URL, sealed: Bool, ext: String) async throws {
        let data = sealed ? try vault!.openMedia(at: url).readAll() : try Data(contentsOf: url)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else { throw CocoaError(.fileReadCorruptFile) }
        _ = store(data)
    }
    func loadSyncState() -> Data? { syncState }
    func saveSyncState(_ data: Data) throws { syncState = data }
}

private func temp() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("nuvem-" + UUID().uuidString)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func fastVault(_ folder: URL) throws -> GotItVault {
    try GotItVault.create(in: folder, password: "senha muito boa 123", memoryKiB: 8192, iterations: 1, lanes: 1).0
}

@Suite("Cloud sync") @MainActor
struct CloudSyncTests {
    let a = "aaaaaaaa-0000-4000-8000-000000000001"

    @Test func twoDevicesShareNotesMediaAndFolders() async throws {
        let base = temp(), cloud = base.appendingPathComponent("Got It")
        let phone = FakeLibrary(media: base.appendingPathComponent("m1")), pad = FakeLibrary(media: base.appendingPathComponent("m2"))
        let picture = phone.store(Data("foto".utf8))
        phone.notes[a] = FakeLibrary.data(a, title: "Mercado", text: "pão", updated: "2026-12-10T10:00:00.000Z", media: [picture])
        phone.folders["f1"] = CloudFolder(id: "f1", name: "Casa", parentID: nil, created: "2026-12-01T00:00:00.000Z")
        let r1 = try await CloudSync(root: cloud, library: phone).run()
        #expect(r1.sent == 2 && r1.mediaSent == 1)
        #expect(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("notas/\(a).json").path))
        #expect(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("midias/\(picture.prefix(2))/\(picture).png").path))
        let r2 = try await CloudSync(root: cloud, library: pad).run()
        #expect(r2.received == 2 && r2.mediaReceived == 1)
        #expect(pad.text(a) == "pão" && pad.folders["f1"]?.name == "Casa" && pad.hasMedia(picture))
        // Nothing changed: nothing goes.
        let quiet = try await CloudSync(root: cloud, library: pad).run()
        #expect(quiet.sent == 0 && quiet.received == 0)
        // Edited on the iPad, then deleted on the iPhone after taking the edit.
        try await Task.sleep(nanoseconds: 10_000_000)
        pad.edit(a, text: "pão e leite", at: "2026-12-11T10:00:00.000Z")
        try await CloudSync(root: cloud, library: pad).run()
        let phoneSync = CloudSync(root: cloud, library: phone)
        try await phoneSync.run()
        #expect(phone.text(a) == "pão e leite")
        phone.notes.removeValue(forKey: a)
        try await phoneSync.run()
        let gone = try await CloudSync(root: cloud, library: pad).run()
        #expect(gone.removed == 1)
        #expect(pad.notes[a]?["trashed_at"] is String)        // to the Lixeira, not gone
    }

    @Test func editedOnBothSidesKeepsBoth() async throws {
        let base = temp(), cloud = base.appendingPathComponent("Got It")
        let one = FakeLibrary(media: base.appendingPathComponent("m1")), two = FakeLibrary(media: base.appendingPathComponent("m2"))
        one.notes[a] = FakeLibrary.data(a, title: "Plano", text: "v1", updated: "2026-12-10T10:00:00.000Z")
        let s1 = CloudSync(root: cloud, library: one), s2 = CloudSync(root: cloud, library: two)
        try await s1.run(); try await s2.run()
        one.edit(a, text: "do um", at: "2026-12-11T10:00:00.000Z")
        two.edit(a, text: "do dois", at: "2026-12-12T10:00:00.000Z")
        try await Task.sleep(nanoseconds: 10_000_000)
        try await s1.run()
        let r = try await s2.run()                    // two is newer: it wins, one's version becomes a copy
        #expect(r.conflicts == 1)
        #expect(two.text(a) == "do dois")
        #expect(two.notes.values.contains { (($0["doc"] as? [String: Any])?["story"] as? [String: Any])?["text"] as? String == "do um" })
        #expect(two.conflictTitles.first?.hasPrefix("Plano (conflito ") == true)
        try await s1.run()
        #expect(one.text(a) == "do dois")
        #expect(one.notes.count == 2)
    }

    @Test func vaultSealsTheFolderAndAnotherDeviceNeedsIt() async throws {
        let base = temp(), cloud = base.appendingPathComponent("Got It")
        let vault = try fastVault(base.appendingPathComponent("k"))
        let phone = FakeLibrary(media: base.appendingPathComponent("m1"), vault: vault)
        let picture = phone.store(Data("segredo".utf8))
        phone.notes[a] = FakeLibrary.data(a, title: "Diário", text: "texto secreto", updated: "2026-12-10T10:00:00.000Z", media: [picture])
        let sync = CloudSync(root: cloud, library: phone)
        try await sync.run()
        let raw = try String(contentsOf: cloud.appendingPathComponent("notas/\(a).json"), encoding: .utf8)
        #expect(!raw.contains("secreto") && !raw.contains("Diário") && raw.contains("\"sealed\""))
        #expect(FileManager.default.fileExists(atPath: cloud.appendingPathComponent(GotItVault.keyfileName).path))
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: cloud.appendingPathComponent("gotit-nuvem.json"))) as! [String: Any]
        #expect(manifest["vault"] as? String == vault.vaultID)
        // A device without the vault is asked to adopt it.
        let other = FakeLibrary(media: base.appendingPathComponent("m2"))
        await #expect(throws: CloudSync.Failure.needsVault(keyfile: cloud.appendingPathComponent(GotItVault.keyfileName))) { try await CloudSync(root: cloud, library: other).run() }
        // Adopted (same keyfile, same password): it reads everything.
        let adopted = try GotItVault.load(cloud.appendingPathComponent(GotItVault.keyfileName))
        #expect(try adopted.unlock(password: "senha muito boa 123"))
        other.vault = adopted
        let r = try await CloudSync(root: cloud, library: other).run()
        #expect(r.received == 1 && other.text(a) == "texto secreto" && other.hasMedia(picture))
        // Someone writes an unsealed note and a fake "deleted" notice: both refused.
        try #"{"format":"gotit-nuvem-item","version":1,"kind":"note","id":"\#(a)","stamp":"2027-01-01T00:00:00.000Z","gone":true}"#
            .write(to: cloud.appendingPathComponent("notas/\(a).json"), atomically: true, encoding: .utf8)
        let attacked = try await CloudSync(root: cloud, library: other).run()
        #expect(attacked.removed == 0 && !attacked.rejected.isEmpty)
        #expect(other.notes[a]?["trashed_at"] is NSNull)
        // The manifest turned back to "not sealed": refused.
        try #"{"format":"gotit-nuvem","version":1,"vault":null}"#.write(to: cloud.appendingPathComponent("gotit-nuvem.json"), atomically: true, encoding: .utf8)
        await #expect(throws: CloudSync.Failure.downgraded) { try await sync.run() }
    }

    @Test func plainFolderIsSealedWhenADeviceWithTheVaultArrives() async throws {
        let base = temp(), cloud = base.appendingPathComponent("Got It")
        let plain = FakeLibrary(media: base.appendingPathComponent("m1"))
        let picture = plain.store(Data("foto".utf8))
        plain.notes[a] = FakeLibrary.data(a, title: "Aberta", text: "às claras", updated: "2026-12-10T10:00:00.000Z", media: [picture])
        try await CloudSync(root: cloud, library: plain).run()
        let vault = try fastVault(base.appendingPathComponent("k"))
        let sealed = FakeLibrary(media: base.appendingPathComponent("m2"), vault: vault)
        let r = try await CloudSync(root: cloud, library: sealed).run()
        #expect(r.sealedNow && sealed.text(a) == "às claras")
        let raw = try String(contentsOf: cloud.appendingPathComponent("notas/\(a).json"), encoding: .utf8)
        #expect(!raw.contains("claras"))
        #expect(!FileManager.default.fileExists(atPath: cloud.appendingPathComponent("midias/\(picture.prefix(2))/\(picture).png").path))
        await #expect(throws: CloudSync.Failure.needsVault(keyfile: cloud.appendingPathComponent(GotItVault.keyfileName))) { try await CloudSync(root: cloud, library: plain).run() }
    }

    @Test func iCloudPlaceholdersAreAskedForLater() async throws {
        final class Recorder: LocalDisk, @unchecked Sendable { var asked: [String] = []; override func requestDownload(_ url: URL) { asked.append(url.lastPathComponent) } }
        let base = temp(), cloud = base.appendingPathComponent("Got It")
        let lib = FakeLibrary(media: base.appendingPathComponent("m1"))
        let disk = Recorder()
        try await CloudSync(root: cloud, library: lib, disk: disk).run()
        try Data("x".utf8).write(to: cloud.appendingPathComponent("notas/.\(a).json.icloud"))
        try await CloudSync(root: cloud, library: lib, disk: disk).run()
        #expect(disk.asked == ["\(a).json"])
        #expect(lib.notes.isEmpty)
    }

    @Test func mediaNames() {
        let d = String(repeating: "ab", count: 32)
        #expect(CloudMedia.plainName(d + ".PNG")?.ext == ".png")
        #expect(CloudMedia.plainName(d)?.ext == "")
        #expect(CloudMedia.plainName(d + ".toolong1") == nil)
        #expect(CloudDisks.placeholderTarget(".x.json.icloud") == "x.json")
    }
}
