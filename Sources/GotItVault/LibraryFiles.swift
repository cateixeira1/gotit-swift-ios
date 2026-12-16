import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The media files of the library (pictures, drawings, PDFs, audio, video), outside or inside the vault.
///
/// - Outside: `assets/<sha256>`, the bytes as they are.
/// - Inside: `assets/<assetName(sha256)>.gotitc`, sealed (cofre-gotit v1, the same format as Got It! for
///   Windows), so neither the content nor the name tells which picture or video it is.
///
/// While the library goes into the vault (or comes out) both kinds can be there: reading tries the sealed
/// file first, then the plain one, and `sealAll`/`unsealAll` can run again after an interruption.
public struct LibraryFiles: Sendable {
    public let folder: URL
    /// The unlocked vault; nil outside the vault.
    public let vault: GotItVault?

    public init(folder: URL, vault: GotItVault?) {
        self.folder = folder
        self.vault = vault
    }

    public static func isDigest(_ name: String) -> Bool { name.count == 64 && name.allSatisfy { $0.isHexDigit && !$0.isUppercase } }

    /// A file that holds the media, or nil when there is none.
    public func file(_ digest: String) -> URL? {
        guard Self.isDigest(digest) else { return nil }
        if let sealed = try? sealedURL(digest), FileManager.default.fileExists(atPath: sealed.path) { return sealed }
        let plain = plainURL(digest)
        return FileManager.default.fileExists(atPath: plain.path) ? plain : nil
    }

    public func exists(_ digest: String) -> Bool { file(digest) != nil }

    /// Whether `file(digest)` is sealed (it must be read through `reader`).
    public func isSealed(_ url: URL) -> Bool { url.pathExtension == GotItVault.mediaExtension }

    /// The whole content (pictures, drawings, PDFs).
    public func data(_ digest: String) throws -> Data {
        guard let url = file(digest) else { throw CocoaError(.fileNoSuchFile) }
        guard isSealed(url) else { return try Data(contentsOf: url) }
        return try needVault().openMedia(at: url).readAll()
    }

    /// Reads the content in pieces (audio and video), sealed or not.
    public func reader(_ digest: String) throws -> MediaReader {
        guard let url = file(digest) else { throw CocoaError(.fileNoSuchFile) }
        guard isSealed(url) else { return try MediaReader(plain: url) }
        return MediaReader(sealed: try needVault().openMedia(at: url))
    }

    /// Reads a file of the library's kind kept elsewhere (a copy checked before it takes its name).
    public func reader(at url: URL, sealed: Bool) throws -> MediaReader {
        guard sealed else { return try MediaReader(plain: url) }
        return MediaReader(sealed: try needVault().openMedia(at: url))
    }

    /// Bytes → the library. Returns the SHA-256 (hex) and the size.
    @discardableResult
    public func store(_ data: Data, ext: String = "") throws -> (digest: String, size: Int) {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if !exists(digest) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if let vault {
                let sealed = try vault.seal(media: data, meta: ["ext": ext])
                try sealed.write(to: try sealedURL(digest), options: .atomic)
            } else {
                try data.write(to: plainURL(digest), options: .atomic)
            }
        }
        return (digest, data.count)
    }

    /// A file → the library, read in pieces of 1 MiB (videos of gigabytes): hashed, then copied (outside
    /// the vault) or sealed (inside it). A half-written file never has the final name.
    @discardableResult
    public func store(fileAt source: URL, ext: String = "") throws -> (digest: String, size: Int) {
        let digest = try Self.sha256(of: source)
        let size = try (FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.intValue ?? 0
        if !exists(digest) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if let vault {
                try vault.seal(mediaAt: source, to: try sealedURL(digest), meta: ["ext": ext])
            } else {
                let destination = plainURL(digest)
                let temporary = folder.appendingPathComponent(".\(UUID().uuidString).part")
                try FileManager.default.copyItem(at: source, to: temporary)
                // A copy keeps the source's date; a fresh one keeps it out of the cleanup of old orphans.
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: temporary.path)
                do { try FileManager.default.moveItem(at: temporary, to: destination) }
                catch {
                    try? FileManager.default.removeItem(at: temporary)
                    if !FileManager.default.fileExists(atPath: destination.path) { throw error }
                }
            }
        }
        return (digest, size)
    }

    /// Removes the files (sealed or not) of the media not in `retained` and older than `before` (files
    /// being imported are new). Returns the digests removed that could be named (plain files and the
    /// sealed ones of `known` digests).
    @discardableResult
    public func removeUnused(retained: Set<String>, known: Set<String> = [], before: Date) throws -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        var keepSealed: Set<String> = []
        var sealedOwner: [String: String] = [:]
        if let vault, vault.isUnlocked {
            for digest in retained { keepSealed.insert(try vault.assetName(digest) + "." + GotItVault.mediaExtension) }
            for digest in known.subtracting(retained) { sealedOwner[try vault.assetName(digest) + "." + GotItVault.mediaExtension] = digest }
        }
        var removed: [String] = []
        for name in names {
            let url = folder.appendingPathComponent(name)
            let modified = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantFuture
            guard modified < before else { continue }
            if Self.isDigest(name) {
                guard !retained.contains(name) else { continue }
                try FileManager.default.removeItem(at: url); removed.append(name)
            } else if name.hasSuffix("." + GotItVault.mediaExtension), vault?.isUnlocked == true {
                let stem = String(name.dropLast(GotItVault.mediaExtension.count + 1))
                guard Self.isDigest(stem), !keepSealed.contains(name) else { continue }
                try FileManager.default.removeItem(at: url)
                if let digest = sealedOwner[name] { removed.append(digest) }
            } else if name.hasPrefix("."), name.hasSuffix(".part") {
                try? FileManager.default.removeItem(at: url)     // a copy cut short
            }
        }
        return removed
    }

    /// Puts every plain file in the vault (each sealed, then the plain one removed). Safe to run again.
    public func sealAll(progress: (Int, Int) -> Void = { _, _ in }) throws {
        let vault = try needVault()
        let plain = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter(Self.isDigest)
        for (index, digest) in plain.enumerated() {
            let source = plainURL(digest)
            let destination = try sealedURL(digest)
            if !FileManager.default.fileExists(atPath: destination.path) {
                // The name must match the content: a plain file is checked before it is sealed.
                guard try Self.sha256(of: source) == digest else { throw GotItVault.damaged }
                try vault.seal(mediaAt: source, to: destination)
            }
            try FileManager.default.removeItem(at: source)
            progress(index + 1, plain.count)
        }
    }

    /// Takes every sealed file of the `digests` out of the vault (the library knows which media it has; a
    /// sealed name cannot be read back). Sealed files of other media are left (`removeUnused` later).
    public func unsealAll(_ digests: Set<String>, progress: (Int, Int) -> Void = { _, _ in }) throws {
        let vault = try needVault()
        for (index, digest) in digests.sorted().enumerated() {
            let sealed = try sealedURL(digest)
            guard FileManager.default.fileExists(atPath: sealed.path) else { progress(index + 1, digests.count); continue }
            let destination = plainURL(digest)
            if !FileManager.default.fileExists(atPath: destination.path) {
                let temporary = folder.appendingPathComponent(".\(UUID().uuidString).part")
                do {
                    try vault.openMedia(at: sealed).copy(to: temporary)
                    guard try Self.sha256(of: temporary) == digest else { throw GotItVault.damaged }
                    try FileManager.default.moveItem(at: temporary, to: destination)
                } catch { try? FileManager.default.removeItem(at: temporary); throw error }
            }
            try FileManager.default.removeItem(at: sealed)
            progress(index + 1, digests.count)
        }
    }

    /// Sealed files left in the folder (after `unsealAll`, those of media no note has any more).
    public func sealedLeftovers() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasSuffix("." + GotItVault.mediaExtension) }.map { folder.appendingPathComponent($0) }
    }

    public static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func plainURL(_ digest: String) -> URL { folder.appendingPathComponent(digest) }

    func sealedURL(_ digest: String) throws -> URL {
        guard let vault, vault.isUnlocked else { throw GotItVault.locked }
        return folder.appendingPathComponent(try vault.assetName(digest) + "." + GotItVault.mediaExtension)
    }

    private func needVault() throws -> GotItVault {
        guard let vault, vault.isUnlocked else { throw GotItVault.locked }
        return vault
    }
}

/// Reads a media in pieces, sealed or not (the player asks for ranges of bytes).
public final class MediaReader: @unchecked Sendable {
    public let size: Int
    private let sealed: SealedMedia?
    private let handle: FileHandle?
    private let lock = NSLock()

    init(sealed: SealedMedia) { self.sealed = sealed; self.handle = nil; self.size = sealed.size }

    init(plain url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        self.handle = handle
        self.sealed = nil
        self.size = Int(try handle.seekToEnd())
    }

    deinit { try? handle?.close() }

    public func read(at offset: Int, count: Int) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard offset >= 0, count >= 0, offset <= size else { throw GotItVault.damaged }
        let count = min(count, size - offset)
        if let sealed { return try sealed.read(at: offset, count: count) }
        guard let handle else { return Data() }
        try handle.seek(toOffset: UInt64(offset))
        return try handle.read(upToCount: count) ?? Data()
    }

    /// The whole content into a file (a copy for a framework that only reads files).
    public func copy(to dest: URL) throws {
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let output = try FileHandle(forWritingTo: dest)
        defer { try? output.close() }
        var offset = 0
        while offset < size {
            let piece = try read(at: offset, count: GotItVault.chunk)
            try output.write(contentsOf: piece)
            offset += piece.count
            if piece.isEmpty { break }
        }
    }
}
