import XCTest
import UIKit
import GotItDomain
import GotItPersistence
import GotItVault
@testable import GotItApp

/// Cópia de segurança, as on Windows: a folder with the database, the media and the keyfile; restoring it in
/// the same library or in another one (another vault, with its password), without duplicating anything.
@MainActor
final class BackupTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("copia-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        LocalSeal.vault = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func library(_ name: String, password: String) throws -> AppModel {
        let root = folder.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let vault = try GotItVault.create(in: root, password: password, memoryKiB: 8192, iterations: 1).0
        let model = AppModel()
        model.directory = root
        model.vault = vault
        LocalSeal.vault = vault
        model.files = LibraryFiles(folder: root.appendingPathComponent("assets"), vault: vault)
        // A new library goes into the vault the way the app does it: converted, then opened sealed.
        let database = root.appendingPathComponent("notes.sqlite")
        try SQLiteStore.convert(url: database, from: nil, to: VaultSealer(vault: vault))
        model.store = try SQLiteStore(url: database, sealer: VaultSealer(vault: vault))
        return model
    }

    func testBackupComesBackInTheSameLibraryAndInAnotherVault() async throws {
        let a = try library("a", password: "senha do cofre A 2026")
        let storeA = try XCTUnwrap(a.store)
        let png = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { ctx in UIColor.red.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8)) }
        let asset = try a.storeAsset(png, mediaType: "image/png")
        var note = CanvasDocument(title: "Contrato sigiloso", defaultStyle: .init(fontSize: 18))
        note.assets = [asset]
        note.blocks = [CanvasBlock(layout: .init(mode: .absolute), content: .image(AssetReference(hash: asset.hash)))]
        let folderA = try await storeA.createFolder(named: "Clientes")
        try await storeA.create(note)
        try await storeA.moveDocument(note.id, to: folderA.id)

        let destination = folder.appendingPathComponent("iCloud Drive", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let backup = try await a.backup(to: destination)
        XCTAssertTrue(backup.lastPathComponent.hasPrefix("Got It - cópia "))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.appendingPathComponent(GotItVault.keyfileName).path))
        // Sealed: neither the title nor the picture are readable in the backup.
        let database = try Data(contentsOf: backup.appendingPathComponent("notes.sqlite"))
        XCTAssertNil(database.range(of: Data("Contrato sigiloso".utf8)))

        // The same library: a deleted note comes back, an existing one is not duplicated.
        let listedA = try await storeA.listDocuments()
        let summary = try XCTUnwrap(listedA.first { $0.id == note.id })
        try await storeA.deleteDocument(note.id, expectedRevision: summary.revision)
        var result = try await a.restore(from: backup)
        XCTAssertEqual(result.restored, 1)
        XCTAssertTrue(result.rejected.isEmpty, "\(result.rejected)")
        result = try await a.restore(from: backup)
        XCTAssertEqual(result.restored, 0)
        let againA = try await storeA.listDocuments()
        XCTAssertEqual(againA.filter { $0.id == note.id }.count, 1)

        // Another library in another vault: the backup's password, then everything comes, the picture included.
        let b = try library("b", password: "senha do cofre B 2026")
        do { _ = try await b.restore(from: backup); XCTFail("abriu sem senha") }
        catch AppModel.BackupProblem.needsPassword {}
        do { _ = try await b.restore(from: backup, password: "senha errada 123456"); XCTFail("abriu com a senha errada") }
        catch AppModel.BackupProblem.wrongPassword {}
        result = try await b.restore(from: backup, password: "senha do cofre A 2026")
        XCTAssertEqual(result.restored, 1)
        XCTAssertTrue(result.rejected.isEmpty, "\(result.rejected)")
        let storeB = try XCTUnwrap(b.store)
        let restored = try await storeB.load(note.id)
        XCTAssertEqual(restored.title, "Contrato sigiloso")
        let listedB = try await storeB.listDocuments()
        XCTAssertEqual(listedB.first { $0.id == note.id }?.folderID, folderA.id)
        XCTAssertEqual(try b.files?.data(asset.hash), png)

        // A changed picture in the backup is refused.
        let c = try library("c", password: "senha do cofre C 2026")
        let plainCopy = folder.appendingPathComponent("adulterada", isDirectory: true)
        try FileManager.default.copyItem(at: backup, to: plainCopy)
        let sealedAsset = try XCTUnwrap(LibraryFiles(folder: plainCopy.appendingPathComponent("assets"), vault: a.vault).file(asset.hash))
        var bytes = try Data(contentsOf: sealedAsset); bytes[bytes.count - 1] ^= 1
        try bytes.write(to: sealedAsset)
        result = try await c.restore(from: plainCopy, password: "senha do cofre A 2026")
        XCTAssertEqual(result.rejected.count, 1)
        XCTAssertFalse(try XCTUnwrap(c.files).exists(asset.hash))
        for model in [a, b, c] { try await model.store?.close() }
    }
}
