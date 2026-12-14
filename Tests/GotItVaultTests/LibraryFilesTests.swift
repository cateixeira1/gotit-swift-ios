import Foundation
import Testing
@testable import GotItVault

private func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("gotit-files-\(UUID())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func old(_ url: URL) throws {
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3 * 86400)], ofItemAtPath: url.path)
}

@Test func mediaGoesIntoTheVaultAndComesBackOut() throws {
    let root = try temporaryFolder(); defer { try? FileManager.default.removeItem(at: root) }
    let assets = root.appendingPathComponent("assets")
    let plain = LibraryFiles(folder: assets, vault: nil)
    let picture = Data("foto da audiência".utf8)
    var video = Data(count: GotItVault.chunk * 2 + 777)
    for i in video.indices where i % 97 == 0 { video[i] = UInt8(i % 251) }
    let videoFile = root.appendingPathComponent("video.mov")
    try video.write(to: videoFile)
    let (pictureDigest, pictureSize) = try plain.store(picture)
    let (videoDigest, videoSize) = try plain.store(fileAt: videoFile, ext: ".mov")
    #expect(pictureSize == picture.count && videoSize == video.count)
    #expect(try plain.data(pictureDigest) == picture)
    #expect(FileManager.default.fileExists(atPath: assets.appendingPathComponent(pictureDigest).path))

    let (vault, _) = try GotItVault.create(in: root, password: "senha do cofre 2026 teste", memoryKiB: 8192, iterations: 1)
    let sealed = LibraryFiles(folder: assets, vault: vault)
    var steps: [Int] = []
    try sealed.sealAll { done, _ in steps.append(done) }
    #expect(steps == [1, 2])
    let names = try FileManager.default.contentsOfDirectory(atPath: assets.path)
    #expect(names.count == 2 && names.allSatisfy { $0.hasSuffix(".gotitc") })
    #expect(!names.contains { $0.hasPrefix(pictureDigest) || $0.hasPrefix(videoDigest) })
    for name in names { #expect(try Data(contentsOf: assets.appendingPathComponent(name)).range(of: Data("audiência".utf8)) == nil) }
    #expect(try sealed.data(pictureDigest) == picture)
    let reader = try sealed.reader(videoDigest)
    #expect(reader.size == video.count)
    #expect(try reader.read(at: GotItVault.chunk - 5, count: 10) == video[(GotItVault.chunk - 5)..<(GotItVault.chunk + 5)])
    #expect(try reader.read(at: video.count - 3, count: 100) == video.suffix(3))
    // Locked, nothing reads; a vault that was only loaded is locked.
    let locked = LibraryFiles(folder: assets, vault: try GotItVault.load(vault.keyfile))
    #expect(throws: (any Error).self) { try locked.data(pictureDigest) }
    // Running again does nothing; a new picture goes straight into the vault.
    try sealed.sealAll()
    let (newDigest, _) = try sealed.store(Data("nova".utf8), ext: ".png")
    #expect(sealed.file(newDigest)?.pathExtension == "gotitc")

    // Unused files go, after a grace period; the ones in use stay.
    for name in try FileManager.default.contentsOfDirectory(atPath: assets.path) { try old(assets.appendingPathComponent(name)) }
    let removed = try sealed.removeUnused(retained: [pictureDigest, videoDigest], known: [newDigest], before: Date(timeIntervalSinceNow: -86400))
    #expect(removed == [newDigest])
    #expect(!sealed.exists(newDigest) && sealed.exists(pictureDigest))

    try sealed.unsealAll([pictureDigest, videoDigest])
    #expect(try plain.data(pictureDigest) == picture)
    #expect(try plain.data(videoDigest) == video)
    #expect(sealed.sealedLeftovers().isEmpty)
}

@Test func aPlainFileWhoseContentChangedIsNotSealedUnderItsName() throws {
    let root = try temporaryFolder(); defer { try? FileManager.default.removeItem(at: root) }
    let assets = root.appendingPathComponent("assets")
    let (digest, _) = try LibraryFiles(folder: assets, vault: nil).store(Data("original".utf8))
    try Data("trocado".utf8).write(to: assets.appendingPathComponent(digest))
    let (vault, _) = try GotItVault.create(in: root, password: "senha do cofre 2026 teste", memoryKiB: 8192, iterations: 1)
    #expect(throws: GotItVault.damaged) { try LibraryFiles(folder: assets, vault: vault).sealAll() }
}
