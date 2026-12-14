import XCTest
import AVFoundation
import UIKit
import GotItVault
@testable import GotItApp

/// The app's side of the vault: sealed caches and local files, sealed audio and video played without a
/// decrypted copy on disk.
@MainActor
final class VaultAppTests: XCTestCase {
    private var folder: URL!
    private var vault: GotItVault!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("vault-app-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        vault = try GotItVault.create(in: folder, password: "senha do cofre 2026 teste", memoryKiB: 8192, iterations: 1).0
    }

    override func tearDown() async throws {
        LocalSeal.vault = nil
        try? FileManager.default.removeItem(at: folder)
    }

    func testLocalFilesAreSealedInTheVaultAndOnlyThere() throws {
        let url = folder.appendingPathComponent("galeria.json")
        let words = Data("Timbrado do escritório".utf8)
        LocalSeal.vault = vault
        try LocalSeal.write(words, to: url, .bands)
        XCTAssertNil(try Data(contentsOf: url).range(of: Data("Timbrado".utf8)))
        XCTAssertEqual(LocalSeal.read(url, .bands), words)
        // Another purpose's key does not open it.
        XCTAssertNil(LocalSeal.read(url, .wordLinks))
        // Out of the vault (or locked) a sealed file is not read; a plain one is not read in the vault.
        LocalSeal.vault = nil
        XCTAssertNil(LocalSeal.read(url, .bands))
        try words.write(to: url)
        XCTAssertEqual(LocalSeal.read(url, .bands), words)
        LocalSeal.vault = vault
        XCTAssertNil(LocalSeal.read(url, .bands))
        XCTAssertEqual(LocalSeal.readMigrating(url, .bands)?.sealed, false)
    }

    func testThumbnailsAreSealedInTheVault() throws {
        LocalSeal.vault = vault
        let id = UUID()
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30)).image { context in
            UIColor.systemRed.setFill(); context.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
        }
        PreviewCache.store(image, id: id, revision: 2, in: folder)
        let file = try XCTUnwrap(PreviewCache.url(id, revision: 2, in: folder))
        XCTAssertTrue(GotItVault.isSealedLocal(try Data(contentsOf: file)))
        XCTAssertNotNil(PreviewCache.load(id, revision: 2, in: folder))
        LocalSeal.vault = nil
        XCTAssertNil(PreviewCache.load(id, revision: 2, in: folder))
    }

    func testSealedAudioPlaysThroughTheLoader() async throws {
        // One second of a 440 Hz tone, 16-bit mono WAV.
        let rate = 8000
        var samples = Data()
        for i in 0..<rate {
            let value = Int16(sin(Double(i) * 2 * .pi * 440 / Double(rate)) * 12000)
            withUnsafeBytes(of: value.littleEndian) { samples.append(contentsOf: $0) }
        }
        func le32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) } }
        func le16(_ v: Int) -> Data { withUnsafeBytes(of: UInt16(v).littleEndian) { Data($0) } }
        var wav = Data("RIFF".utf8) + le32(36 + samples.count) + Data("WAVEfmt ".utf8)
        wav += le32(16) + le16(1) + le16(1) + le32(rate) + le32(rate * 2) + le16(2) + le16(16)
        wav += Data("data".utf8) + le32(samples.count) + samples
        let files = LibraryFiles(folder: folder.appendingPathComponent("assets"), vault: vault)
        let (digest, _) = try files.store(wav, ext: ".wav")
        let url = try XCTUnwrap(files.file(digest))
        XCTAssertTrue(files.isSealed(url))
        let loader = SealedMediaLoader(reader: try files.reader(digest), mediaType: "audio/wav")
        let asset = loader.asset(name: digest + ".wav")
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 1, accuracy: 0.05)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 1)
        withExtendedLifetime(loader) {}
    }
}
