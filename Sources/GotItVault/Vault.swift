import CArgon2
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The vault of Got It! ("cofre-gotit" version 1): the same keyfile, the same sealed values and the same
/// sealed media as Got It! for Windows (specification: docs/cofre-gotit-v1.md in gotit-windows; reference
/// implementation: app/vault.py). A vault made on one device opens on the other with the same password or
/// the same recovery key. Ported from the vault of Prumo PDF for iPhone (the same structure with Prumo's
/// labels), with Got It!'s labels, so a file of one app never opens in the other by mistake.
///
/// - Master key: 256 random bits, wrapped (AES-256-GCM) by the password (Argon2id, 64 MiB, 3 passes, 1 lane)
///   and by the recovery key (160 bits, HKDF-SHA256), in `cofre.gotit`.
/// - Values (database fields): `GIR1` ‖ nonce ‖ AES-256-GCM(key `registros`, text, aad = "table/field/id").
/// - Media: `.gotitc`, a header with the vault id, the file id and the wrapped file key; encrypted metadata;
///   the content in blocks of 1 MiB. Every write uses a new file key.
/// - Local data (thumbnails, caches): `GIL1` ‖ nonce ‖ AES-256-GCM(key `local <purpose>`).
///
/// Locking drops the master key and the derived keys (Swift and CryptoKit may have made internal copies
/// that cannot be zeroed: the design reduces that risk but cannot remove it).
public final class GotItVault: @unchecked Sendable {
    public static let format = "cofre-gotit"
    public static let version = 1
    public static let keyfileName = "cofre.gotit"
    public static let mediaExtension = "gotitc"
    static let magic: [UInt8] = Array("GOTITCF".utf8) + [0x01]
    static let rowMagic = Data("GIR1".utf8)
    static let localMagic = Data("GIL1".utf8)
    public static let chunk = 1_048_576
    static let tagSize = 16
    static let headSize = 120
    static let maxMeta = 1_048_576
    public static let defaultMemoryKiB = 65_536
    public static let defaultIterations = 3
    public static let defaultLanes = 1
    static let recoveryAlphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    public let keyfile: URL
    public let vaultID: String
    let idBytes: Data
    private var data: [String: Any]
    private var master: SymmetricKey?
    private var subkeys: [String: SymmetricKey] = [:]
    private let lock = NSLock()

    private init(keyfile: URL, data: [String: Any], vaultID: String, idBytes: Data) {
        self.keyfile = keyfile
        self.data = data
        self.vaultID = vaultID
        self.idBytes = idBytes
    }

    // MARK: - Errors

    public struct Failure: Error, LocalizedError, Equatable, CustomStringConvertible {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
        public var description: String { message }
    }

    public static let damaged = Failure("Um arquivo do cofre está danificado ou foi alterado.")
    public static let locked = Failure("O cofre do Got It! está trancado.")
    public static let wrongVault = Failure("Este arquivo é de outro cofre do Got It!.")

    // MARK: - Create and open

    public static func keyfileURL(in folder: URL) -> URL { folder.appendingPathComponent(keyfileName) }

    public static func exists(in folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: keyfileURL(in: folder).path)
    }

    /// Creates the vault and writes the keyfile. Returns the open vault and the recovery key to show once.
    /// The optional parameters exist for the tests (fixed vectors, fast Argon2id).
    public static func create(in folder: URL, password: String, memoryKiB: Int = defaultMemoryKiB,
                              iterations: Int = defaultIterations, lanes: Int = defaultLanes) throws -> (GotItVault, String) {
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        guard let idBytes = hexData(id), idBytes.count == 16 else { throw damaged }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let v = GotItVault(keyfile: keyfileURL(in: folder),
                           data: ["format": format, "version": version, "vault_id": id, "created": formatter.string(from: Date())],
                           vaultID: id, idBytes: idBytes)
        v.master = SymmetricKey(data: randomBytes(32))
        let raw = randomBytes(20)
        try v.wrapPassword(password, memoryKiB: memoryKiB, iterations: iterations, lanes: lanes)
        try v.wrapRecovery(raw)
        v.data["check"] = try v.derive("controle").withUnsafeBytes { Data($0.prefix(16)) }.base64EncodedString()
        try v.save()
        return (v, recoveryCode(raw))
    }

    public static func load(_ keyfile: URL) throws -> GotItVault {
        let raw: Data
        do { raw = try Data(contentsOf: keyfile) } catch {
            throw Failure("Não foi possível ler o arquivo de chaves do cofre.")
        }
        return try load(raw, keyfile: keyfile)
    }

    /// A keyfile read from elsewhere (the cloud folder, a backup): checked the same way.
    public static func load(_ raw: Data, keyfile: URL) throws -> GotItVault {
        guard raw.count <= maxMeta,
              let obj = try? JSONSerialization.jsonObject(with: raw), let d = obj as? [String: Any],
              d["format"] as? String == format else { throw damaged }
        guard (d["version"] as? NSNumber)?.intValue == version else {
            throw Failure("Este cofre foi criado por uma versão mais nova do Got It!. Atualize o Got It!.")
        }
        guard let id = d["vault_id"] as? String, id.count == 32, let idBytes = hexData(id), idBytes.count == 16,
              d["password"] is [String: Any], d["recovery"] is [String: Any] else { throw damaged }
        return GotItVault(keyfile: keyfile, data: d, vaultID: id.lowercased(), idBytes: idBytes)
    }

    /// The keyfile as it is written to disk.
    public func keyfileData() throws -> Data {
        lock.lock(); defer { lock.unlock() }
        return try JSONSerialization.data(withJSONObject: data, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// Writes the keyfile atomically (with the iOS file protection of its folder).
    public func save() throws {
        try FileManager.default.createDirectory(at: keyfile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try keyfileData().write(to: keyfile, options: .atomic)
    }

    private func wrapPassword(_ password: String, memoryKiB: Int, iterations: Int, lanes: Int) throws {
        let salt = Self.randomBytes(16)
        let kek = try Self.argon2id(password, salt: salt, memoryKiB: memoryKiB, iterations: iterations, lanes: lanes)
        let info: [String: Any] = ["kdf": "argon2id", "memory_kib": memoryKiB, "iterations": iterations,
                                   "lanes": lanes, "salt": salt.base64EncodedString()]
        let nonce = Self.randomBytes(12)
        let ct = try Self.seal(try needMaster().withUnsafeBytes { Data($0) }, key: kek, nonce: nonce, aad: keyfileAAD("password", info))
        var entry = info
        entry["nonce"] = nonce.base64EncodedString()
        entry["wrapped"] = ct.base64EncodedString()
        lock.lock(); data["password"] = entry; lock.unlock()
    }

    private func wrapRecovery(_ raw: Data) throws {
        let salt = Self.randomBytes(16)
        let kek = Self.hkdf(SymmetricKey(data: raw), salt: salt, info: "cofre-gotit v1 recuperacao")
        let info: [String: Any] = ["kdf": "hkdf-sha256", "salt": salt.base64EncodedString()]
        let nonce = Self.randomBytes(12)
        let ct = try Self.seal(try needMaster().withUnsafeBytes { Data($0) }, key: kek, nonce: nonce, aad: keyfileAAD("recovery", info))
        var entry = info
        entry["nonce"] = nonce.base64EncodedString()
        entry["wrapped"] = ct.base64EncodedString()
        lock.lock(); data["recovery"] = entry; lock.unlock()
    }

    /// Authenticated data of the keyfile: canonical JSON (sorted keys, no spaces), as Windows'
    /// `json.dumps(..., sort_keys=True, separators=(",", ":"))`. The values are numbers and ASCII text.
    private func keyfileAAD(_ label: String, _ extra: [String: Any]) -> Data {
        var all: [String: Any] = ["format": Self.format, "version": Self.version, "vault_id": vaultID, "wrap": label]
        for (k, v) in extra { all[k] = v }
        let parts = all.keys.sorted().map { key -> String in
            let value: String
            if let s = all[key] as? String {
                value = "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
            } else if let n = all[key] as? Int {
                value = String(n)
            } else {
                value = "null"
            }
            return "\"\(key)\":\(value)"
        }
        return Data(("{" + parts.joined(separator: ",") + "}").utf8)
    }

    // MARK: - Unlock and lock

    public var isUnlocked: Bool {
        lock.lock(); defer { lock.unlock() }
        return master != nil
    }

    private func unwrap(_ kek: SymmetricKey, label: String, info: [String: Any]) throws -> Bool {
        lock.lock()
        let entry = data[label] as? [String: Any]
        lock.unlock()
        guard let entry, let nonce = Self.b64(entry["nonce"]), let wrapped = Self.b64(entry["wrapped"]) else { throw Self.damaged }
        guard let m = try? Self.open(wrapped, key: kek, nonce: nonce, aad: keyfileAAD(label, info)) else { return false }
        guard m.count == 32 else { throw Self.damaged }
        let key = SymmetricKey(data: m)
        guard checks(key) else { throw Self.damaged }
        setMaster(key)
        return true
    }

    /// The master key matches the keyfile's control value (a wrap that opens but does not match = damaged).
    private func checks(_ key: SymmetricKey) -> Bool {
        lock.lock()
        let stored = Self.b64(data["check"])
        lock.unlock()
        guard let stored else { return false }
        let mine = Self.hkdf(key, salt: idBytes, info: "cofre-gotit v1 controle").withUnsafeBytes { Data($0.prefix(16)) }
        return Self.constantTimeEqual(mine, stored)
    }

    private func setMaster(_ key: SymmetricKey?) {
        lock.lock(); defer { lock.unlock() }
        master = key
        subkeys.removeAll()
    }

    /// The Argon2id parameters of the password wrap, checked (8 MiB–4 GiB, 1–64 passes, 1–64 lanes: a changed
    /// file cannot make the device run out of memory).
    private func passwordParameters() throws -> (memory: Int, iterations: Int, lanes: Int, salt: Data) {
        lock.lock()
        let e = data["password"] as? [String: Any]
        lock.unlock()
        guard let e, e["kdf"] as? String == "argon2id",
              let memory = (e["memory_kib"] as? NSNumber)?.intValue,
              let iterations = (e["iterations"] as? NSNumber)?.intValue,
              let lanes = (e["lanes"] as? NSNumber)?.intValue,
              (8 * 1024...4 * 1024 * 1024).contains(memory), (1...64).contains(iterations), (1...64).contains(lanes),
              let salt = Self.b64(e["salt"]) else { throw Self.damaged }
        return (memory, iterations, lanes, salt)
    }

    /// Unlocks with the password. False when the password does not match.
    public func unlock(password: String) throws -> Bool {
        let p = try passwordParameters()
        let kek = try Self.argon2id(password, salt: p.salt, memoryKiB: p.memory, iterations: p.iterations, lanes: p.lanes)
        return try unwrap(kek, label: "password", info: ["kdf": "argon2id", "memory_kib": p.memory, "iterations": p.iterations,
                                                         "lanes": p.lanes, "salt": p.salt.base64EncodedString()])
    }

    /// Unlocks with the recovery key. False when the key does not match.
    public func unlock(recovery code: String) throws -> Bool {
        let raw = try Self.parseRecovery(code)
        lock.lock()
        let e = data["recovery"] as? [String: Any]
        lock.unlock()
        guard let e, e["kdf"] as? String == "hkdf-sha256", let salt = Self.b64(e["salt"]) else { throw Self.damaged }
        let kek = Self.hkdf(SymmetricKey(data: raw), salt: salt, info: "cofre-gotit v1 recuperacao")
        return try unwrap(kek, label: "recovery", info: ["kdf": "hkdf-sha256", "salt": salt.base64EncodedString()])
    }

    /// Unlocks with the master key kept on the device (Face ID). Checked against the control value.
    public func unlock(master m: Data) -> Bool {
        guard m.count == 32 else { return false }
        let key = SymmetricKey(data: m)
        guard checks(key) else { return false }
        setMaster(key)
        return true
    }

    public func lockNow() { setMaster(nil) }

    /// The Argon2id parameters are the current ones (a vault made with fewer passes or less memory is
    /// re-wrapped at the next password change).
    public var passwordIsCurrent: Bool {
        guard let p = try? passwordParameters() else { return false }
        return p.memory >= Self.defaultMemoryKiB && p.iterations >= Self.defaultIterations
    }

    private func needMaster() throws -> SymmetricKey {
        lock.lock(); defer { lock.unlock() }
        guard let m = master else { throw Self.locked }
        return m
    }

    func derive(_ purpose: String) throws -> SymmetricKey {
        lock.lock(); defer { lock.unlock() }
        if let k = subkeys[purpose] { return k }
        guard let m = master else { throw Self.locked }
        let k = Self.hkdf(m, salt: idBytes, info: "cofre-gotit v1 \(purpose)")
        subkeys[purpose] = k
        return k
    }

    // MARK: - Password and recovery (with the vault open)

    /// Changes the password: only the master key is re-wrapped. No document is rewritten.
    public func changePassword(_ newPassword: String) throws {
        _ = try needMaster()
        try wrapPassword(newPassword, memoryKiB: Self.defaultMemoryKiB, iterations: Self.defaultIterations, lanes: Self.defaultLanes)
        try save()
    }

    /// Another recovery key (the previous one stops working).
    public func newRecovery() throws -> String {
        _ = try needMaster()
        let raw = Self.randomBytes(20)
        try wrapRecovery(raw)
        try save()
        return Self.recoveryCode(raw)
    }

    /// A copy of the master key to keep on the device (Keychain with Face ID). Use and drop.
    public func masterCopy() throws -> Data { try needMaster().withUnsafeBytes { Data($0) } }

    // MARK: - Values ("GIR1")

    public func seal(value text: String, aad: String) throws -> Data { try seal(blob: Data(text.utf8), aad: aad) }

    public func open(value blob: Data, aad: String) throws -> String {
        guard let text = String(data: try open(blob: blob, aad: aad), encoding: .utf8) else { throw Self.damaged }
        return text
    }

    public func seal(blob: Data, aad: String) throws -> Data {
        let nonce = Self.randomBytes(12)
        return Self.rowMagic + nonce + (try Self.seal(blob, key: try derive("registros"), nonce: nonce, aad: Data(aad.utf8)))
    }

    public func open(blob: Data, aad: String) throws -> Data {
        let b = Data(blob)
        guard b.count >= 4 + 12 + Self.tagSize, b.prefix(4) == Self.rowMagic else { throw Self.damaged }
        let key = try derive("registros")
        do { return try Self.open(b.subdata(in: 16..<b.count), key: key, nonce: b.subdata(in: 4..<16), aad: Data(aad.utf8)) }
        catch { throw Self.damaged }
    }

    public static func isSealedValue(_ data: Data) -> Bool { data.prefix(4) == rowMagic }

    // MARK: - Media names

    /// The name of a media file in the vault: HMAC-SHA256(key `nomes`, the media's SHA-256 in hex). The file
    /// name does not tell which picture or video it is.
    public func assetName(_ digest: String) throws -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(digest.utf8), using: try derive("nomes"))
        return Data(mac).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Local data ("GIL1": thumbnails, caches)

    public func seal(local content: Data, purpose: String) throws -> Data {
        let nonce = Self.randomBytes(12)
        return Self.localMagic + nonce + (try Self.seal(content, key: try derive("local " + purpose), nonce: nonce, aad: Data(purpose.utf8)))
    }

    public func open(local blob: Data, purpose: String) throws -> Data {
        let b = Data(blob)
        guard b.count >= 4 + 12 + Self.tagSize, b.prefix(4) == Self.localMagic else { throw Self.damaged }
        let key = try derive("local " + purpose)
        do { return try Self.open(b.subdata(in: 16..<b.count), key: key, nonce: b.subdata(in: 4..<16), aad: Data(purpose.utf8)) }
        catch { throw Self.damaged }
    }

    // MARK: - Media (.gotitc)

    /// Header of a new sealed file and its key: the file key wrapped by the `midias` key, the metadata
    /// (with the size) encrypted by the file key.
    private func newHeader(meta: [String: Any], size: Int) throws -> (head: Data, fileID: Data, key: SymmetricKey) {
        var meta = meta
        meta["size"] = size
        let fileKey = Self.randomBytes(32)
        let fileID = Self.randomBytes(16)
        let prefix = Data(Self.magic) + idBytes + fileID + Self.le32(UInt32(Self.chunk))
        let wrapNonce = Self.randomBytes(12)
        let wrapped = try Self.seal(fileKey, key: try derive("midias"), nonce: wrapNonce, aad: prefix)
        let metaJSON = try JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys, .withoutEscapingSlashes])
        let metaNonce = Self.randomBytes(12)
        var head = prefix + wrapNonce + wrapped + Self.le32(UInt32(metaJSON.count + Self.tagSize)) + metaNonce
        let key = SymmetricKey(data: fileKey)
        head += try Self.seal(metaJSON, key: key, nonce: metaNonce, aad: head)
        return (head, fileID, key)
    }

    /// Content → a whole .gotitc in memory.
    public func seal(media content: Data, meta: [String: Any] = [:]) throws -> Data {
        let (head, fileID, key) = try newHeader(meta: meta, size: content.count)
        var out = head
        let n = max(1, (content.count + Self.chunk - 1) / Self.chunk)
        for i in 0..<n {
            let start = content.startIndex + i * Self.chunk
            let end = min(start + Self.chunk, content.endIndex)
            out += try Self.seal(content[start..<end], key: key, nonce: Self.chunkNonce(i, last: i == n - 1), aad: fileID)
        }
        return out
    }

    /// A file → a .gotitc file, one block at a time (videos of gigabytes), written to `<dest>.part` and moved
    /// into place at the end.
    public func seal(mediaAt source: URL, to dest: URL, meta: [String: Any] = [:]) throws {
        let size = try (FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.intValue ?? 0
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let (head, fileID, key) = try newHeader(meta: meta, size: size)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let part = dest.appendingPathExtension("part")
        FileManager.default.createFile(atPath: part.path, contents: nil)
        let output = try FileHandle(forWritingTo: part)
        do {
            try output.write(contentsOf: head)
            let n = max(1, (size + Self.chunk - 1) / Self.chunk)
            for i in 0..<n {
                let piece = try input.read(upToCount: Self.chunk) ?? Data()
                guard piece.count == min(Self.chunk, size - i * Self.chunk) else { throw Failure("A mídia mudou enquanto era guardada no cofre.") }
                try output.write(contentsOf: try Self.seal(piece, key: key, nonce: Self.chunkNonce(i, last: i == n - 1), aad: fileID))
            }
            try output.synchronize()
            try output.close()
            if FileManager.default.fileExists(atPath: dest.path) { _ = try FileManager.default.replaceItemAt(dest, withItemAt: part) }
            else { try FileManager.default.moveItem(at: part, to: dest) }
        } catch {
            try? output.close()
            try? FileManager.default.removeItem(at: part)
            throw error
        }
    }

    /// A whole .gotitc in memory → content and metadata. Any change is refused.
    public func open(media blob: Data) throws -> (data: Data, meta: [String: Any]) {
        let reader = try SealedMedia(vault: self, source: .memory(Data(blob)))
        return (try reader.readAll(), reader.meta)
    }

    /// A .gotitc on disk, read in pieces without decrypting the whole file.
    public func openMedia(at url: URL) throws -> SealedMedia { try SealedMedia(vault: self, source: .file(url)) }

    public static func isSealedMedia(_ data: Data) -> Bool { Array(data.prefix(8)) == magic }

    public static func isSealedMedia(url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        return (try? fh.read(upToCount: 8)).map { Array($0) == magic } ?? false
    }

    /// The file key of a sealed media header (checks magic, vault id, block size; opens the metadata).
    func openHeader(_ head: Data, meta: Data) throws -> (fileID: Data, key: SymmetricKey, meta: [String: Any]) {
        guard head.count == Self.headSize, Array(head.prefix(8)) == Self.magic else { throw Failure("Este arquivo não é do cofre do Got It!.") }
        guard head.subdata(in: 8..<24) == idBytes else { throw Self.wrongVault }
        guard Int(Self.readLE32(head, at: 40)) == Self.chunk else { throw Self.damaged }
        let mediaKey = try derive("midias")
        do {
            let fileKey = try Self.open(head.subdata(in: 56..<104), key: mediaKey, nonce: head.subdata(in: 44..<56), aad: head.prefix(44))
            let key = SymmetricKey(data: fileKey)
            let raw = try Self.open(meta, key: key, nonce: head.subdata(in: 108..<120), aad: head)
            let m = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] ?? [:]
            return (head.subdata(in: 24..<40), key, m)
        } catch { throw Self.damaged }
    }

    // MARK: - Recovery key

    /// 20 bytes → 32 letters and digits in 8 groups of 4, plus a check group.
    public static func recoveryCode(_ raw: Data) -> String {
        let body = base32(raw)
        let check = String(base32(Data(SHA256.hash(data: Data("cofre-gotit recuperacao".utf8) + raw))).prefix(4))
        let chars = Array(body)
        var groups: [String] = stride(from: 0, to: 32, by: 4).map { String(chars[$0..<$0 + 4]) }
        groups.append(check)
        return groups.joined(separator: "-")
    }

    /// Typed text → 20 bytes. Lower case, spaces and hyphens are fine; 0, 1 and 8 become O, I and B.
    public static func parseRecovery(_ code: String) throws -> Data {
        var s = code.uppercased().filter { !$0.isWhitespace && !"-_.".contains($0) }
        s = String(s.map { $0 == "0" ? "O" : $0 == "1" ? "I" : $0 == "8" ? "B" : $0 })
        guard s.count == 36, s.allSatisfy({ recoveryAlphabet.contains($0) }), let raw = unbase32(String(s.prefix(32))), raw.count == 20 else {
            throw Failure("A chave de recuperação tem 36 letras e números, em 9 grupos de 4.")
        }
        guard recoveryCode(raw).replacingOccurrences(of: "-", with: "").suffix(4) == s.suffix(4) else {
            throw Failure("A chave de recuperação está com algum erro de digitação.")
        }
        return raw
    }

    static func base32(_ data: Data) -> String {
        var out = ""
        var buffer = 0, bits = 0
        for byte in data {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                out.append(recoveryAlphabet[(buffer >> (bits - 5)) & 31])
                bits -= 5
            }
            buffer &= (1 << bits) - 1
        }
        if bits > 0 { out.append(recoveryAlphabet[(buffer << (5 - bits)) & 31]) }
        return out
    }

    static func unbase32(_ s: String) -> Data? {
        var out = Data()
        var buffer = 0, bits = 0
        for ch in s {
            guard let v = recoveryAlphabet.firstIndex(of: ch) else { return nil }
            buffer = (buffer << 5) | v
            bits += 5
            if bits >= 8 {
                out.append(UInt8((buffer >> (bits - 8)) & 0xFF))
                bits -= 8
                buffer &= (1 << bits) - 1
            }
        }
        return out
    }

    // MARK: - Primitives

    static func argon2id(_ password: String, salt: Data, memoryKiB: Int, iterations: Int, lanes: Int) throws -> SymmetricKey {
        let pwd = Array(password.utf8)
        let s = Array(salt)
        var out = [UInt8](repeating: 0, count: 32)
        let rc = argon2id_hash_raw(UInt32(iterations), UInt32(memoryKiB), UInt32(lanes), pwd, pwd.count, s, s.count, &out, out.count)
        guard rc == Int32(ARGON2_OK.rawValue) else {
            throw Failure("Não foi possível calcular a chave do cofre (memória insuficiente?).")
        }
        defer { for i in out.indices { out[i] = 0 } }
        return SymmetricKey(data: out)
    }

    static func hkdf(_ key: SymmetricKey, salt: Data, info: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt, info: Data(info.utf8), outputByteCount: 32)
    }

    static func seal<D: DataProtocol>(_ plain: D, key: SymmetricKey, nonce: Data, aad: Data) throws -> Data {
        let box = try AES.GCM.seal(plain, using: key, nonce: try AES.GCM.Nonce(data: nonce), authenticating: aad)
        return box.ciphertext + box.tag
    }

    static func open(_ blob: Data, key: SymmetricKey, nonce: Data, aad: Data) throws -> Data {
        guard blob.count >= tagSize else { throw damaged }
        let box = try AES.GCM.SealedBox(nonce: try AES.GCM.Nonce(data: nonce), ciphertext: blob.prefix(blob.count - tagSize),
                                        tag: blob.suffix(tagSize))
        return try AES.GCM.open(box, using: key, authenticating: aad)
    }

    static func chunkNonce(_ index: Int, last: Bool) -> Data {
        var n = Data(count: 12)
        var be = UInt64(index).bigEndian
        withUnsafeBytes(of: &be) { n.replaceSubrange(0..<8, with: $0) }
        n[11] = last ? 1 : 0
        return n
    }

    static func le32(_ v: UInt32) -> Data {
        var x = v.littleEndian
        return withUnsafeBytes(of: &x) { Data($0) }
    }

    static func readLE32(_ d: Data, at offset: Int) -> UInt32 {
        let s = d.startIndex + offset
        return UInt32(d[s]) | UInt32(d[s + 1]) << 8 | UInt32(d[s + 2]) << 16 | UInt32(d[s + 3]) << 24
    }

    static func randomBytes(_ n: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &g) })
    }

    static func b64(_ value: Any?) -> Data? {
        guard let s = value as? String else { return nil }
        return Data(base64Encoded: s)
    }

    static func hexData(_ s: String) -> Data? {
        let chars = Array(s.lowercased())
        guard chars.count % 2 == 0 else { return nil }
        var out = Data()
        var i = 0
        while i < chars.count {
            guard let b = UInt8(String(chars[i...i + 1]), radix: 16) else { return nil }
            out.append(b)
            i += 2
        }
        return out
    }

    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }
}

/// A sealed media (.gotitc) read in pieces: any position, one block decrypted at a time (the last one kept),
/// as Windows' SealedFile (videos played straight from the encrypted file).
public final class SealedMedia: @unchecked Sendable {
    enum Source { case memory(Data), file(URL) }

    public let size: Int
    public let meta: [String: Any]
    private let fileID: Data
    private let key: SymmetricKey
    private let bodyStart: Int
    private let blocks: Int
    private let totalLength: Int
    private let memory: Data?
    private let handle: FileHandle?
    private var cached: (index: Int, data: Data)?
    private let lock = NSLock()

    init(vault: GotItVault, source: Source) throws {
        let head: Data, metaBlob: Data
        switch source {
        case let .memory(d):
            memory = d; handle = nil; totalLength = d.count
            guard d.count >= GotItVault.headSize else { throw GotItVault.Failure("Este arquivo não é do cofre do Got It!.") }
            head = d.subdata(in: 0..<GotItVault.headSize)
        case let .file(url):
            let fh = try FileHandle(forReadingFrom: url)
            memory = nil; handle = fh
            totalLength = Int(try fh.seekToEnd())
            try fh.seek(toOffset: 0)
            head = try fh.read(upToCount: GotItVault.headSize) ?? Data()
            guard head.count == GotItVault.headSize else { throw GotItVault.Failure("Este arquivo não é do cofre do Got It!.") }
        }
        guard Array(head.prefix(8)) == GotItVault.magic else { throw GotItVault.Failure("Este arquivo não é do cofre do Got It!.") }
        let metaLen = Int(GotItVault.readLE32(head, at: 104))
        guard (GotItVault.tagSize...GotItVault.maxMeta).contains(metaLen), GotItVault.headSize + metaLen <= totalLength else { throw GotItVault.damaged }
        if let memory { metaBlob = memory.subdata(in: GotItVault.headSize..<GotItVault.headSize + metaLen) }
        else { metaBlob = try handle!.read(upToCount: metaLen) ?? Data() }
        let opened = try vault.openHeader(head, meta: metaBlob)
        fileID = opened.fileID; key = opened.key; meta = opened.meta
        bodyStart = GotItVault.headSize + metaLen
        let piece = GotItVault.chunk + GotItVault.tagSize
        let body = totalLength - bodyStart
        blocks = max(1, (body + piece - 1) / piece)
        // The size the blocks hold, which must match the size in the metadata.
        let lastLen = body - (blocks - 1) * piece - GotItVault.tagSize
        guard lastLen >= 0 else { throw GotItVault.damaged }
        size = (blocks - 1) * GotItVault.chunk + lastLen
        if let declared = (meta["size"] as? NSNumber)?.intValue, declared != size { throw GotItVault.damaged }
    }

    deinit { try? handle?.close() }

    private func block(_ i: Int) throws -> Data {
        if let cached, cached.index == i { return cached.data }
        let piece = GotItVault.chunk + GotItVault.tagSize
        let start = bodyStart + i * piece
        let end = min(start + piece, totalLength)
        let raw: Data
        if let memory { raw = memory.subdata(in: start..<end) }
        else {
            try handle!.seek(toOffset: UInt64(start))
            raw = try handle!.read(upToCount: end - start) ?? Data()
        }
        let plain: Data
        do { plain = try GotItVault.open(raw, key: key, nonce: GotItVault.chunkNonce(i, last: i == blocks - 1), aad: fileID) }
        catch { throw GotItVault.damaged }
        cached = (i, plain)
        return plain
    }

    /// Up to `count` bytes from `offset` (fewer at the end).
    public func read(at offset: Int, count: Int) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard offset >= 0, count >= 0, offset < size else { return Data() }
        var out = Data()
        var position = offset
        let end = min(size, offset + count)
        while position < end {
            let i = position / GotItVault.chunk
            let b = try block(i)
            let from = position - i * GotItVault.chunk
            let take = min(b.count - from, end - position)
            out += b.subdata(in: from..<from + take)
            position += take
        }
        return out
    }

    public func readAll() throws -> Data {
        lock.lock(); defer { lock.unlock() }
        var out = Data()
        out.reserveCapacity(size)
        for i in 0..<blocks { out += try block(i) }
        return out
    }

    /// Decrypts into a file (one block at a time).
    public func copy(to dest: URL) throws {
        lock.lock(); defer { lock.unlock() }
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let out = try FileHandle(forWritingTo: dest)
        defer { try? out.close() }
        for i in 0..<blocks { try out.write(contentsOf: try block(i)) }
    }
}
