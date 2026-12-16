import Foundation
import Testing
@testable import GotItVault
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The vectors in CofreV1 were written by Got It! for Windows (app/vault.py, 14/12/2026): its keyfile,
/// sealed values, a sealed thumbnail and two sealed media (one of two blocks). The iPhone must open them, and
/// what the iPhone writes must have the same shape.
private struct Vectors {
    let dir: URL
    let info: [String: Any]

    init() throws {
        let src = try #require(Bundle.module.url(forResource: "CofreV1", withExtension: nil))
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cofre-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: src, to: dir)
        info = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("vetores.json"))) as! [String: Any]
    }

    var password: String { info["password"] as! String }
    func file(_ name: String) throws -> Data { try Data(contentsOf: dir.appendingPathComponent(name)) }
}

private func sha(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

private let fast = (memory: 8 * 1024, iterations: 1, lanes: 1)

@Test func opensTheWindowsVaultWithPasswordAndRecovery() throws {
    let v = try Vectors()
    let vault = try GotItVault.load(GotItVault.keyfileURL(in: v.dir))
    #expect(try vault.unlock(password: "senha errada do cofre") == false)
    #expect(!vault.isUnlocked)
    #expect(try vault.unlock(password: v.password))
    let (small, meta) = try vault.open(media: v.file("exemplo.gotitc"))
    #expect(sha(small) == v.info["exemplo_sha256"] as? String)
    #expect(meta["ext"] as? String == ".txt")

    let big = try vault.openMedia(at: v.dir.appendingPathComponent("grande.gotitc"))
    #expect(big.size == v.info["grande_size"] as? Int)
    #expect(sha(try big.readAll()) == v.info["grande_sha256"] as? String)
    // Reading across the border of the two blocks.
    let whole = try big.readAll()
    #expect(try big.read(at: GotItVault.chunk - 10, count: 30) == whole.subdata(in: GotItVault.chunk - 10..<GotItVault.chunk + 20))
    #expect(try big.read(at: whole.count - 5, count: 100).count == 5)

    let r = try GotItVault.load(GotItVault.keyfileURL(in: v.dir))
    let code = (v.info["recovery"] as! String).lowercased().replacingOccurrences(of: "-", with: " ")
    #expect(try r.unlock(recovery: code))
    #expect(sha(try r.open(media: v.file("exemplo.gotitc")).data) == v.info["exemplo_sha256"] as? String)
}

@Test func opensWindowsValuesLocalDataAndNames() throws {
    let v = try Vectors()
    let vault = try GotItVault.load(GotItVault.keyfileURL(in: v.dir))
    #expect(try vault.unlock(password: v.password))
    let values = v.info["values"] as! [String: String]
    let sealed = v.info["sealed_values"] as! [String: String]
    for (aad, text) in values {
        let blob = try #require(Data(base64Encoded: sealed[aad]!))
        #expect(try vault.open(value: blob, aad: aad) == text)
        #expect(throws: GotItVault.Failure.self) { try vault.open(value: blob, aad: aad + "x") }   // moved to another row
    }
    let blob = try #require(Data(base64Encoded: v.info["blob"] as! String))
    #expect(try vault.open(blob: blob, aad: v.info["blob_aad"] as! String).map { String(format: "%02x", $0) }.joined() == v.info["blob_plain_hex"] as? String)
    let local = try #require(Data(base64Encoded: v.info["local"] as! String))
    #expect(String(decoding: try vault.open(local: local, purpose: "miniaturas"), as: UTF8.self) == v.info["local_plain"] as? String)
    #expect(try vault.assetName(v.info["asset_digest"] as! String) == v.info["asset_name"] as? String)
}

@Test func tamperedOrForeignFilesAreRefused() throws {
    let v = try Vectors()
    let vault = try GotItVault.load(GotItVault.keyfileURL(in: v.dir))
    #expect(try vault.unlock(password: v.password))
    var blob = try v.file("exemplo.gotitc")
    blob[blob.count - 40] ^= 0x01
    #expect(throws: GotItVault.Failure.self) { try vault.open(media: blob) }
    let good = try v.file("grande.gotitc")
    let piece = GotItVault.chunk + 16
    #expect(throws: GotItVault.Failure.self) { try vault.open(media: good.prefix(good.count - 16)) }
    // Dropping the last block: the one left says "not the last", so it is refused.
    let metaLen = Int(GotItVault.readLE32(good, at: 104))
    let bodyStart = 120 + metaLen
    #expect(throws: GotItVault.Failure.self) { try vault.open(media: good.prefix(bodyStart + piece)) }

    let other = FileManager.default.temporaryDirectory.appendingPathComponent("outro-\(UUID().uuidString)")
    let (mine, _) = try GotItVault.create(in: other, password: "outra senha do cofre", memoryKiB: fast.memory, iterations: fast.iterations, lanes: fast.lanes)
    #expect(throws: GotItVault.wrongVault) { try mine.open(media: v.file("exemplo.gotitc")) }
    #expect(throws: GotItVault.locked) {
        let fresh = try GotItVault.load(GotItVault.keyfileURL(in: v.dir))
        return try fresh.seal(value: "x", aad: "y")
    }
}

@Test func whatTheIPhoneWritesReadsBack() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cofre-novo-\(UUID().uuidString)", isDirectory: true)
    let (vault, recovery) = try GotItVault.create(in: dir, password: "minha frase de 2026", memoryKiB: fast.memory, iterations: fast.iterations, lanes: fast.lanes)
    #expect(recovery.split(separator: "-").count == 9)
    #expect(try GotItVault.parseRecovery(recovery).count == 20)
    let sealed = try vault.seal(value: "Título çã", aad: "documents/metadata/1")
    #expect(GotItVault.isSealedValue(sealed))
    #expect(try vault.open(value: sealed, aad: "documents/metadata/1") == "Título çã")

    // Media through a file, three blocks and an empty one.
    let content = Data((0..<(2 * GotItVault.chunk + 77)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    let src = dir.appendingPathComponent("video.bin")
    try content.write(to: src)
    let dest = dir.appendingPathComponent("assets/ab/x.gotitc")
    try vault.seal(mediaAt: src, to: dest, meta: ["ext": ".mp4"])
    #expect(GotItVault.isSealedMedia(url: dest))
    let reader = try vault.openMedia(at: dest)
    #expect(reader.size == content.count)
    #expect(reader.meta["ext"] as? String == ".mp4")
    #expect(try reader.readAll() == content)
    #expect(try vault.open(media: vault.seal(media: Data())).data.isEmpty)

    // Reopened from the file: password, recovery, the master key kept by Face ID; new password and key.
    let again = try GotItVault.load(GotItVault.keyfileURL(in: dir))
    #expect(try again.unlock(password: "minha frase de 2026"))
    let master = try again.masterCopy()
    again.lockNow()
    #expect(!again.isUnlocked)
    #expect(again.unlock(master: Data(repeating: 7, count: 32)) == false)
    #expect(again.unlock(master: master))
    #expect(try again.open(value: sealed, aad: "documents/metadata/1") == "Título çã")
    let newCode = try again.newRecovery()
    let third = try GotItVault.load(GotItVault.keyfileURL(in: dir))
    #expect(try third.unlock(recovery: recovery) == false, "a chave antiga deixa de valer")
    #expect(try third.unlock(recovery: newCode))
}

@Test func recoveryKeyTyping() throws {
    let raw = Data((0..<20).map { UInt8($0 * 13) })
    let code = GotItVault.recoveryCode(raw)
    #expect(try GotItVault.parseRecovery(code.lowercased()) == raw)
    var wrong = Array(code)
    wrong[0] = wrong[0] == "A" ? "B" : "A"
    #expect(throws: GotItVault.Failure.self) { try GotItVault.parseRecovery(String(wrong)) }
    #expect(throws: GotItVault.Failure.self) { try GotItVault.parseRecovery("curta") }
}

@Test func changedArgon2ParametersAreRefused() throws {
    let v = try Vectors()
    let url = GotItVault.keyfileURL(in: v.dir)
    var json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    var pw = json["password"] as! [String: Any]
    pw["memory_kib"] = 64 * 1024 * 1024        // 64 GiB: would exhaust the device
    json["password"] = pw
    try JSONSerialization.data(withJSONObject: json).write(to: url)
    let vault = try GotItVault.load(url)
    #expect(throws: GotItVault.damaged) { try vault.unlock(password: v.password) }
}

/// Security review of 16/12/2026: a changed keyfile cannot ask Argon2id for more than 1 GiB.
@Test func keyfileAskingTooMuchMemoryIsRefused() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let (vault, _) = try GotItVault.create(in: folder, password: "senha-de-teste-forte-9", memoryKiB: 8 * 1024, iterations: 1)
    var json = try #require(JSONSerialization.jsonObject(with: try vault.keyfileData()) as? [String: Any])
    var password = try #require(json["password"] as? [String: Any])
    password["memory_kib"] = 2 * 1024 * 1024
    json["password"] = password
    let changed = try GotItVault.load(try JSONSerialization.data(withJSONObject: json), keyfile: vault.keyfile)
    #expect(throws: (any Error).self) { try changed.unlock(password: "senha-de-teste-forte-9") }
}
