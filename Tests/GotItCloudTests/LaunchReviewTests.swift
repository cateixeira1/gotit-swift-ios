import Foundation
import Testing
import GotItVault
@testable import GotItCloud

/// Launch review (Dec 2026): the cloud between Windows and the iPhone/iPad when iCloud has not brought
/// everything yet, and media sent by a device without the vault.
@Suite("Cloud sync: launch review") @MainActor
struct LaunchReviewTests {
    let a = "aaaaaaaa-0000-4000-8000-000000000001"

    func temp() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nuvem-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    final class Recorder: LocalDisk, @unchecked Sendable {
        var asked: [String] = []
        override func requestDownload(_ url: URL) { asked.append(url.lastPathComponent) }
    }

    @Test func manifestStillInICloudIsNotANewFolder() async throws {
        let base = temp(), cloud = base.appendingPathComponent("Got It")
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: cloud.appendingPathComponent(".gotit-nuvem.json.icloud"))
        try Data("x".utf8).write(to: cloud.appendingPathComponent(".cofre.gotit.icloud"))
        let lib = FakeLibrary(media: base.appendingPathComponent("m1"))
        lib.notes[a] = FakeLibrary.data(a, title: "Do iPhone", text: "oi", updated: "2026-12-10T10:00:00.000Z")
        let disk = Recorder()
        await #expect(throws: CloudSync.Failure.message(CloudSync.stillArriving)) {
            try await CloudSync(root: cloud, library: lib, disk: disk).run()
        }
        #expect(!FileManager.default.fileExists(atPath: cloud.appendingPathComponent("gotit-nuvem.json").path))
        #expect(!FileManager.default.fileExists(atPath: cloud.appendingPathComponent("notas/\(a).json").path))
        #expect(disk.asked.contains("gotit-nuvem.json"))
    }

    @Test func folderWithDocumentsButNoManifestIsNotStartedOver() async throws {
        let base = temp(), cloud = base.appendingPathComponent("Got It")
        try FileManager.default.createDirectory(at: cloud.appendingPathComponent("notas"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: cloud.appendingPathComponent("notas/.\(a).json.icloud"))
        let lib = FakeLibrary(media: base.appendingPathComponent("m1"))
        await #expect(throws: CloudSync.Failure.message(CloudSync.stillArriving)) {
            try await CloudSync(root: cloud, library: lib).run()
        }
        #expect(!FileManager.default.fileExists(atPath: cloud.appendingPathComponent("gotit-nuvem.json").path))
    }

    @Test func editHereWaitsForTheOtherDevicesVersionStillDownloading() async throws {
        let base = temp(), cloud = base.appendingPathComponent("Got It")
        let one = FakeLibrary(media: base.appendingPathComponent("m1")), two = FakeLibrary(media: base.appendingPathComponent("m2"))
        one.notes[a] = FakeLibrary.data(a, title: "Plano", text: "v1", updated: "2026-12-10T10:00:00.000Z")
        let s1 = CloudSync(root: cloud, library: one), s2 = CloudSync(root: cloud, library: two)
        try await s1.run(); try await s2.run()
        two.edit(a, text: "do Windows", at: "2026-12-12T10:00:00.000Z")
        try await Task.sleep(nanoseconds: 10_000_000)
        try await s2.run()
        // On this device the other edit is still an iCloud placeholder, and the note was edited here too.
        let file = cloud.appendingPathComponent("notas/\(a).json")
        let stub = cloud.appendingPathComponent("notas/.\(a).json.icloud")
        let theirs = try Data(contentsOf: file)
        try FileManager.default.moveItem(at: file, to: stub)
        one.edit(a, text: "do iPhone", at: "2026-12-11T10:00:00.000Z")
        let waiting = try await s1.run()
        #expect(waiting.waiting == 1 && waiting.sent == 0)
        #expect(!FileManager.default.fileExists(atPath: file.path))     // nothing written over it
        // iCloud brings it: the usual rule (newest wins, the other version becomes a copy).
        try FileManager.default.removeItem(at: stub)
        try theirs.write(to: file)
        let r = try await s1.run()
        #expect(r.conflicts == 1 && one.text(a) == "do Windows")
        #expect(one.notes.values.contains { (($0["doc"] as? [String: Any])?["story"] as? [String: Any])?["text"] as? String == "do iPhone" })
    }

    @Test func deletionWaitsForAVersionStillDownloading() async throws {
        let base = temp(), cloud = base.appendingPathComponent("Got It")
        let one = FakeLibrary(media: base.appendingPathComponent("m1"))
        one.notes[a] = FakeLibrary.data(a, title: "Plano", text: "v1", updated: "2026-12-10T10:00:00.000Z")
        let s1 = CloudSync(root: cloud, library: one)
        try await s1.run()
        let file = cloud.appendingPathComponent("notas/\(a).json")
        try FileManager.default.moveItem(at: file, to: cloud.appendingPathComponent("notas/.\(a).json.icloud"))
        one.notes.removeValue(forKey: a)
        let r = try await s1.run()
        #expect(r.sent == 0 && r.waiting >= 1)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func emptyFileIsNotOverwritten() async throws {
        let base = temp(), cloud = base.appendingPathComponent("Got It")
        let one = FakeLibrary(media: base.appendingPathComponent("m1"))
        one.notes[a] = FakeLibrary.data(a, title: "Plano", text: "v1", updated: "2026-12-10T10:00:00.000Z")
        let s1 = CloudSync(root: cloud, library: one)
        try await s1.run()
        let file = cloud.appendingPathComponent("notas/\(a).json")
        try Data().write(to: file)                                       // still being written by the cloud app
        one.edit(a, text: "v2", at: "2026-12-11T10:00:00.000Z")
        let r = try await s1.run()
        #expect(r.sent == 0 && r.waiting == 1 && r.rejected.isEmpty)
        #expect((try Data(contentsOf: file)).isEmpty)
    }

    @Test func sealingKeepsMediaSentByADeviceWithoutTheVault() async throws {
        let base = temp(), cloud = base.appendingPathComponent("Got It")
        let plain = FakeLibrary(media: base.appendingPathComponent("m1"))
        let picture = plain.store(Data("foto do PC".utf8))
        plain.notes[a] = FakeLibrary.data(a, title: "Foto", text: "", updated: "2026-12-10T10:00:00.000Z", media: [picture])
        try await CloudSync(root: cloud, library: plain).run()
        let vault = try GotItVault.create(in: base.appendingPathComponent("k"), password: "senha muito boa 123",
                                          memoryKiB: 8192, iterations: 1, lanes: 1).0
        let sealed = FakeLibrary(media: base.appendingPathComponent("m2"), vault: vault)
        let r = try await CloudSync(root: cloud, library: sealed).run()
        #expect(r.sealedNow && r.mediaWaiting == 0 && sealed.hasMedia(picture))
        #expect(!FileManager.default.fileExists(atPath: cloud.appendingPathComponent("midias/\(picture.prefix(2))/\(picture).png").path))
    }

    @Test func windowsMediaUnderItsOwnExtensionIsNotSentAgain() async throws {
        let base = temp(), cloud = base.appendingPathComponent("Got It")
        let phone = FakeLibrary(media: base.appendingPathComponent("m1"))
        let picture = phone.store(Data("foto jpg".utf8))
        phone.notes[a] = FakeLibrary.data(a, title: "Foto", text: "", updated: "2026-12-10T10:00:00.000Z", media: [picture])
        let dir = cloud.appendingPathComponent("midias/\(picture.prefix(2))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("foto jpg".utf8).write(to: dir.appendingPathComponent(picture + ".jpg"))   // as Windows names it
        let r = try await CloudSync(root: cloud, library: phone).run()
        #expect(r.mediaSent == 0)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(picture + ".png").path))
    }
}
