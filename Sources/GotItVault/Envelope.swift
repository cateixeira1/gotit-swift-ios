import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// "Envelope Color v1": a document sent from one Color Software vault to another (Got It! ↔ Prumo PDF).
///
/// The same format as app/envelope.py in Got It! and Prumo PDF for Windows (docs/envelope-color-v1.md there),
/// checked against their test vectors (Tests/GotItVaultTests/EnvelopeV1).
/// - Each vault has an exchange identity: an X25519 pair (to receive) and an Ed25519 pair (to sign), kept
///   sealed by the vault itself, with the partners the user connected after checking the pairing code.
/// - An envelope: a random file key; the content in 1 MiB blocks with AES-256-GCM, as in the vaults; the key
///   wrapped by HPKE (base mode, X25519, HKDF-SHA256, AES-256-GCM) for the partner; the header signed.
public enum ColorEnvelope {
    public static let magic = Data("COLRENV".utf8) + Data([1])
    public static let chunk = 1024 * 1024
    static let tag = 16
    public static let maxMeta = 1024 * 1024
    public static let maxContent = 1 << 30
    public static let headSize = 220
    static let signedSize = 140
    static let hpkeBound = 60
    static let hpkeInfo = Data("envelope-color v1".utf8)
    static let fingerprintLabel = Data("cartao-color v1 impressao".utf8)
    public static let apps = ["prumo": "Prumo PDF", "gotit": "Got It!"]
    public static let extensions = ["prumo": "prumoenv", "gotit": "gotitenv"]
    public static let maxPartners = 64
    /// The largest envelope worth reading: 1 GiB of document and what goes around it.
    public static let maxEnvelope = maxContent + headSize + maxMeta + 1024 * tag + 1024

    public struct Failure: Error, LocalizedError, Equatable {
        public enum Kind: Equatable, Sendable { case notEnvelope, damaged, notForThisVault, unknownSender, other }
        public let kind: Kind
        public let message: String
        public var errorDescription: String? { message }
        public init(kind: Kind, message: String) { self.kind = kind; self.message = message }
        static let notEnvelope = Failure(kind: .notEnvelope, message: "Este arquivo não é um envio cifrado da Color Software.")
        static let damaged = Failure(kind: .damaged, message: "O envio cifrado está danificado ou foi alterado.")
        static let notForThisVault = Failure(kind: .notForThisVault, message: "Este envio cifrado foi feito para outro cofre.")
        static let unknownSender = Failure(kind: .unknownSender, message: "Este envio cifrado veio de um cofre que não está conectado a este.")
        static func other(_ message: String) -> Failure { Failure(kind: .other, message: message) }
    }

    static var suite: HPKE.Ciphersuite { HPKE.Ciphersuite(kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .AES_GCM_256) }

    /// JSON with sorted keys and no spaces, UTF-8 unescaped: as Python's json.dumps(sort_keys=True, separators=(",", ":")).
    static func canonical(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func base64(_ value: Any?, size: Int) throws -> Data {
        guard let text = value as? String, let raw = Data(base64Encoded: text), raw.count == size, raw.base64EncodedString() == text else {
            throw Failure.other("base64")
        }
        return raw
    }

    static func vaultBytes(_ id: String) throws -> Data {
        guard id.count == 32, let uuid = UUID(uuidString: hyphenated(id)) else { throw Failure.other("cofre") }
        return withUnsafeBytes(of: uuid.uuid) { Data($0) }
    }

    static func hyphenated(_ hex: String) -> String {
        let c = Array(hex)
        guard c.count == 32 else { return hex }
        return [c[0..<8], c[8..<12], c[12..<16], c[16..<20], c[20..<32]].map { String($0) }.joined(separator: "-")
    }

    static func vaultID(_ bytes: Data) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func chunkNonce(_ index: Int, last: Bool) -> Data {
        var n = Data(count: 12)
        var be = UInt64(index).bigEndian
        withUnsafeBytes(of: &be) { n.replaceSubrange(0..<8, with: $0) }
        n[11] = last ? 1 : 0
        return n
    }

    static func le32(_ v: Int) -> Data { var x = UInt32(v).littleEndian; return withUnsafeBytes(of: &x) { Data($0) } }
    static func readLE32(_ d: Data, _ at: Int) -> Int {
        let s = d.startIndex + at
        return Int(d[s]) | Int(d[s + 1]) << 8 | Int(d[s + 2]) << 16 | Int(d[s + 3]) << 24
    }

    // MARK: Cards

    /// A partner's public keys, as one app shows them to the other.
    public struct Card: Equatable, Sendable {
        public let app: String
        public let vaultID: String
        public let kx: Data
        public let sig: Data

        public init(app: String, vaultID: String, kx: Data, sig: Data) throws {
            guard apps[app] != nil, (try? vaultBytes(vaultID)) != nil, vaultID == vaultID.lowercased(), kx.count == 32, sig.count == 32 else {
                throw Failure.other("O cartão de conexão está danificado.")
            }
            self.app = app; self.vaultID = vaultID; self.kx = kx; self.sig = sig
        }

        public init(json: Any) throws {
            guard let d = json as? [String: Any], d["format"] as? String == "cartao-color" else {
                throw Failure.other("O cartão de conexão está danificado.")
            }
            guard (d["version"] as? NSNumber)?.intValue == 1 else {
                throw Failure.other("Este cartão é de uma versão mais nova do app. Atualize este app.")
            }
            do {
                try self.init(app: d["app"] as? String ?? "", vaultID: d["vault_id"] as? String ?? "",
                              kx: try base64(d["kx"], size: 32), sig: try base64(d["sig"], size: 32))
            } catch { throw Failure.other("O cartão de conexão está danificado.") }
        }

        public init(data: Data) throws {
            guard data.count <= 64 * 1024, let json = try? JSONSerialization.jsonObject(with: data) else {
                throw Failure.other("O cartão de conexão está danificado.")
            }
            try self.init(json: json)
        }

        public var json: [String: Any] {
            ["format": "cartao-color", "version": 1, "app": app, "vault_id": vaultID,
             "kx": kx.base64EncodedString(), "sig": sig.base64EncodedString()]
        }

        public var data: Data { (try? canonical(json)) ?? Data() }

        /// 24 digits (about 80 bits) in 6 groups of 4.
        public var fingerprint: String {
            let digest = Array(SHA256.hash(data: fingerprintLabel + Data("\n".utf8) + data))
            let modulus = UInt128(1_000_000_000_000) * UInt128(1_000_000_000_000)
            var r: UInt128 = 0
            for byte in digest.prefix(16) { r = (r * 256 + UInt128(byte)) % modulus }
            let digits = String(repeating: "0", count: max(0, 24 - String(r).count)) + String(r)
            return stride(from: 0, to: 24, by: 4).map { i in
                String(digits[digits.index(digits.startIndex, offsetBy: i)..<digits.index(digits.startIndex, offsetBy: i + 4)])
            }.joined(separator: " ")
        }
    }

    /// The code both apps show: each card's fingerprint, in order, one per line.
    public static func pairingCode(_ a: Card, _ b: Card) -> String {
        [a.fingerprint, b.fingerprint].sorted().joined(separator: "\n")
    }

    // MARK: Identity

    public struct Partner: Equatable, Sendable {
        public let card: Card
        public let paired: Int
    }

    /// A disconnection kept in the identity (security review A-6, 17/12/2026): an older copy of the identity (put
    /// back in the cloud folder, say) cannot bring back a partner that was disconnected, because when two copies are
    /// merged the newer of pairing and disconnection wins.
    public struct Removal: Equatable, Sendable {
        public let vaultID: String
        public let app: String
        public let at: Int
    }
    public static let maxRemoved = 256

    /// This vault's exchange keys and its partners. Kept sealed by the vault (troca.gotit).
    public struct Identity: Sendable {
        public let kxPrivate: Data
        public let sigPrivate: Data
        public var partners: [Partner] = []
        public var removed: [Removal] = []

        public init(kxPrivate: Data, sigPrivate: Data, partners: [Partner] = [], removed: [Removal] = []) {
            self.kxPrivate = kxPrivate; self.sigPrivate = sigPrivate; self.partners = partners; self.removed = removed
        }

        public static func new() -> Identity {
            Identity(kxPrivate: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
                     sigPrivate: Curve25519.Signing.PrivateKey().rawRepresentation)
        }

        public func card(app: String, vaultID: String) throws -> Card {
            try Card(app: app, vaultID: vaultID,
                     kx: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: kxPrivate).publicKey.rawRepresentation,
                     sig: try Curve25519.Signing.PrivateKey(rawRepresentation: sigPrivate).publicKey.rawRepresentation)
        }

        public func partner(app: String) -> Partner? {
            partners.filter { $0.card.app == app }.max { $0.paired < $1.paired }
        }

        /// A partner's card (the same vault and app replaces the one before). Connecting again beats an earlier
        /// disconnection, even with the clock behind.
        public mutating func add(_ card: Card, at time: Int = Int(Date().timeIntervalSince1970)) throws {
            let gone = removed.first { $0.vaultID == card.vaultID && $0.app == card.app }
            partners.removeAll { $0.card.vaultID == card.vaultID && $0.card.app == card.app }
            guard partners.count < maxPartners else { throw Failure.other("Há cofres conectados demais. Desconecte algum antes.") }
            partners.append(Partner(card: card, paired: max(time, (gone?.at ?? -1) + 1)))
            removed.removeAll { $0.vaultID == card.vaultID && $0.app == card.app }
        }

        /// Disconnects and keeps the disconnection (dated after the pairing), so that it wins when merging.
        public mutating func remove(_ card: Card, at time: Int = Int(Date().timeIntervalSince1970)) {
            let key = { (v: String, a: String) in v == card.vaultID && a == card.app }
            let paired = partners.filter { key($0.card.vaultID, $0.card.app) }.map { $0.paired + 1 }
            let before = removed.filter { key($0.vaultID, $0.app) }.map(\.at)
            partners.removeAll { key($0.card.vaultID, $0.card.app) }
            removed.removeAll { key($0.vaultID, $0.app) }
            removed.append(Removal(vaultID: card.vaultID, app: card.app, at: ([time] + paired + before).max()!))
            removed = Array(removed.suffix(maxRemoved))
        }

        /// Two copies of one vault's identity: the keys of `keys`; for each vault and app, the latest pairing and
        /// the latest disconnection; a partner goes when its disconnection is as new as its pairing or newer.
        /// The same rule as Got It! for Windows 0.6.5 (envelope.Identity.merge).
        public static func merge(keys: Identity, other: Identity?) -> Identity {
            struct Key: Hashable { let vault: String; let app: String }
            var partners: [Key: Partner] = [:], gone: [Key: Removal] = [:]
            for identity in [keys] + (other.map { [$0] } ?? []) {
                for p in identity.partners {
                    let k = Key(vault: p.card.vaultID, app: p.card.app)
                    if let had = partners[k], had.paired >= p.paired { continue }
                    partners[k] = p
                }
                for r in identity.removed {
                    let k = Key(vault: r.vaultID, app: r.app)
                    if let had = gone[k], had.at >= r.at { continue }
                    gone[k] = r
                }
            }
            let kept = partners.filter { k, p in gone[k].map { p.paired > $0.at } ?? true }.values
                .sorted { ($0.paired, $0.card.vaultID, $0.card.app) < ($1.paired, $1.card.vaultID, $1.card.app) }
            let removals = gone.values.sorted { ($0.at, $0.vaultID, $0.app) < ($1.at, $1.vaultID, $1.app) }
            return Identity(kxPrivate: keys.kxPrivate, sigPrivate: keys.sigPrivate, partners: Array(kept.suffix(maxPartners)),
                            removed: Array(removals.suffix(maxRemoved)))
        }

        /// The cloud's keys; partners and disconnections of both.
        public static func merged(cloud: Identity, local: Identity?) -> Identity { merge(keys: cloud, other: local) }

        public var data: Data {
            let list: [[String: Any]] = partners.map { var j = $0.card.json; j["paired"] = $0.paired; return j }
            var d: [String: Any] = ["format": "troca-color", "version": 1, "kx": kxPrivate.base64EncodedString(),
                                    "sig": sigPrivate.base64EncodedString(), "partners": list]
            // Only when there is one: older identities keep the same bytes, as on Windows.
            if !removed.isEmpty { d["removed"] = removed.map { ["vault_id": $0.vaultID, "app": $0.app, "at": $0.at] as [String: Any] } }
            return (try? canonical(d)) ?? Data()
        }

        public init(data: Data) throws {
            let broken = Failure.other("O registro das conexões do cofre está danificado.")
            guard let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any], d["format"] as? String == "troca-color",
                  (d["version"] as? NSNumber)?.intValue == 1,
                  let kx = try? base64(d["kx"], size: 32), let sig = try? base64(d["sig"], size: 32) else { throw broken }
            var partners: [Partner] = []
            for entry in d["partners"] as? [[String: Any]] ?? [] {
                guard let card = try? Card(json: entry) else { throw broken }
                partners.append(Partner(card: card, paired: (entry["paired"] as? NSNumber)?.intValue ?? 0))
            }
            var removed: [Removal] = []
            for entry in d["removed"] as? [[String: Any]] ?? [] {
                guard let vault = entry["vault_id"] as? String, vault.count == 32, vault == vault.lowercased(),
                      (try? vaultBytes(vault)) != nil, let app = entry["app"] as? String, apps[app] != nil,
                      let number = entry["at"] as? NSNumber else { throw broken }
                removed.append(Removal(vaultID: vault, app: app, at: number.intValue))
            }
            if d["removed"] != nil, !(d["removed"] is [[String: Any]]) { throw broken }
            self.init(kxPrivate: kx, sigPrivate: sig, partners: Array(partners.prefix(maxPartners)),
                      removed: Array(removed.suffix(maxRemoved)))
        }
    }

    // MARK: The same identity on every device of a vault

    /// What to write so that this device and the cloud folder keep one exchange identity (troca.gotit, sealed by the
    /// vault), as Got It! for Windows 0.6.4 does (nuvem.Sync._sync_exchange): Prumo keeps one partner per vault, so two
    /// identities in the same vault would knock each other out. Only one side: it is copied to the other. Otherwise
    /// the cloud's keys (every device converges to them) and the two copies merged (`Identity.merge`). Since the
    /// security review of 16/12 (A-6, decided by Caio) the copy written last no longer wins: a disconnection stays in
    /// the identity and beats the older pairing, so an old copy put back in the cloud does not reconnect anyone.
    public static func syncIdentity(local: (data: Data, date: Date)?, cloud: (data: Data, date: Date)?,
                                    open: (Data) throws -> Data, seal: (Data) throws -> Data) -> (local: Data?, cloud: Data?) {
        guard local?.data != cloud?.data else { return (nil, nil) }
        guard let cloud else { return (nil, local?.data) }
        guard let theirs = try? Identity(data: open(cloud.data)) else { return (nil, nil) }
        guard let local else { return (cloud.data, nil) }
        guard let mine = try? Identity(data: open(local.data)) else { return (nil, nil) }
        let merged = Identity.merged(cloud: theirs, local: mine)
        let cloudChanged = merged.data != theirs.data
        guard let sealed = cloudChanged ? try? seal(merged.data) : cloud.data else { return (nil, nil) }
        return (merged.data != mine.data ? sealed : nil, cloudChanged ? sealed : nil)
    }

    // MARK: Envelopes

    public struct Opened {
        public let data: Data
        public let meta: [String: Any]
        public let sender: Card
    }

    /// Content → envelope, written block by block to `write`.
    public static func seal(_ content: Data, meta: [String: Any], from sender: Identity, senderCard: Card, to recipient: Card,
                            write: (Data) throws -> Void) throws {
        guard content.count <= maxContent else { throw Failure.other("O documento é grande demais para um envio cifrado (até 1 GB).") }
        var meta = meta
        if meta["sha256"] == nil { meta["sha256"] = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined() }
        if meta["sent"] == nil { meta["sent"] = Int(Date().timeIntervalSince1970) }
        let fileKey = SymmetricKey(size: .bits256)
        let fileID = random(16)
        let prefix = magic + (try vaultBytes(senderCard.vaultID)) + (try vaultBytes(recipient.vaultID)) + fileID + le32(chunk)
        var hpke = try HPKE.Sender(recipientKey: try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipient.kx),
                                   ciphersuite: suite, info: hpkeInfo + prefix)
        let wrappedKey = try hpke.seal(fileKey.withUnsafeBytes { Data($0) }, authenticating: Data())
        let wrapped = hpke.encapsulatedKey + wrappedKey
        guard wrapped.count == 80 else { throw Failure.other("Falha ao cifrar o envio.") }
        let signature = try Curve25519.Signing.PrivateKey(rawRepresentation: sender.sigPrivate).signature(for: prefix + wrapped)
        let metaJSON = try JSONSerialization.data(withJSONObject: meta, options: [.withoutEscapingSlashes])
        guard metaJSON.count + tag <= maxMeta else { throw Failure.other("Os dados do envio são grandes demais.") }
        let metaNonce = random(12)
        let head = prefix + wrapped + signature + le32(metaJSON.count + tag) + metaNonce
        guard head.count == headSize else { throw Failure.other("Falha ao cifrar o envio.") }
        try write(head)
        try write(try GotItVault.seal(metaJSON, key: fileKey, nonce: metaNonce, aad: head))
        let n = max(1, (content.count + chunk - 1) / chunk)
        for i in 0..<n {
            let start = content.startIndex + i * chunk, end = min(content.endIndex, start + chunk)
            try write(try GotItVault.seal(content[start..<end], key: fileKey, nonce: chunkNonce(i, last: i == n - 1), aad: fileID))
        }
    }

    public static func seal(_ content: Data, meta: [String: Any], from sender: Identity, senderCard: Card, to recipient: Card) throws -> Data {
        var out = Data()
        try seal(content, meta: meta, from: sender, senderCard: senderCard, to: recipient) { out += $0 }
        return out
    }

    public static func isEnvelope(_ prefix: Data) -> Bool { prefix.prefix(8) == magic }

    /// (sending vault, receiving vault), with no key: to choose the message.
    public static func peek(_ head: Data) throws -> (from: String, to: String) {
        guard head.count >= headSize, isEnvelope(head) else { throw Failure.notEnvelope }
        let s = head.startIndex
        return (vaultID(head[s + 8..<s + 24]), vaultID(head[s + 24..<s + 40]))
    }

    /// Envelope → content, metadata and the partner who sent it. Any change refuses the whole envelope.
    /// `read(n)` gives the next n bytes (fewer at the end); `size` is the whole envelope's.
    public static func open(size: Int, read: (Int) throws -> Data, as me: Identity, vaultID: String) throws -> Opened {
        let first = try read(headSize)
        guard first.count >= 8, isEnvelope(first) else {
            if first.count >= 7, first.prefix(7) == magic.prefix(7) {
                throw Failure.other("Este envio foi feito por uma versão mais nova do app. Atualize este app.")
            }
            throw Failure.notEnvelope
        }
        guard first.count == headSize else { throw Failure.damaged }
        let head = Data(first)
        guard size <= maxEnvelope else { throw Failure.other("O envio cifrado é grande demais (até 1 GB).") }
        guard head[24..<40] == (try vaultBytes(vaultID)) else { throw Failure.notForThisVault }
        let from = head[8..<24]
        guard let sender = me.partners.first(where: { (try? vaultBytes($0.card.vaultID)) == from })?.card else { throw Failure.unknownSender }
        let fileID = head[40..<56]
        let metaLength = readLE32(head, 204)
        let bodyLength = size - headSize - metaLength
        guard readLE32(head, 56) == chunk, (tag...maxMeta).contains(metaLength), bodyLength >= tag else { throw Failure.damaged }
        let n = (bodyLength + chunk + tag - 1) / (chunk + tag)
        let plainLength = bodyLength - n * tag
        let rest = bodyLength % (chunk + tag)
        guard plainLength >= 0, rest == 0 || rest >= tag else { throw Failure.damaged }
        guard plainLength <= maxContent else { throw Failure.other("O envio cifrado é grande demais (até 1 GB).") }
        guard (try? Curve25519.Signing.PublicKey(rawRepresentation: sender.sig))?.isValidSignature(head[140..<204], for: head.prefix(signedSize)) == true else {
            throw Failure.other("A assinatura do envio não confere: ele foi alterado ou não veio do cofre conectado.")
        }
        do {
            var recipient = try HPKE.Recipient(privateKey: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: me.kxPrivate),
                                               ciphersuite: suite, info: hpkeInfo + head.prefix(hpkeBound),
                                               encapsulatedKey: head[60..<92])
            let rawKey = try recipient.open(head[92..<140], authenticating: Data())
            guard rawKey.count == 32 else { throw Failure.damaged }
            let fileKey = SymmetricKey(data: rawKey)
            let metaCipher = try read(metaLength)
            guard metaCipher.count == metaLength else { throw Failure.damaged }
            let metaRaw = try GotItVault.open(Data(metaCipher), key: fileKey, nonce: head[208..<220], aad: head)
            var data = Data(capacity: plainLength)
            var hash = SHA256()
            for i in 0..<n {
                let piece = try read(chunk + tag)
                guard piece.count >= tag else { throw Failure.damaged }
                let part = try GotItVault.open(Data(piece), key: fileKey, nonce: chunkNonce(i, last: i == n - 1), aad: Data(fileID))
                hash.update(data: part)
                data += part
            }
            guard data.count == plainLength, try read(1).isEmpty else { throw Failure.damaged }
            guard let meta = try JSONSerialization.jsonObject(with: metaRaw) as? [String: Any] else { throw Failure.damaged }
            if let want = meta["sha256"] as? String, want != hash.finalize().map({ String(format: "%02x", $0) }).joined() { throw Failure.damaged }
            return Opened(data: data, meta: meta, sender: sender)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.damaged
        }
    }

    public static func open(_ blob: Data, as me: Identity, vaultID: String) throws -> Opened {
        var offset = blob.startIndex
        return try open(size: blob.count, read: { n in
            let end = min(blob.endIndex, offset + n)
            defer { offset = end }
            return blob[offset..<end]
        }, as: me, vaultID: vaultID)
    }

    public static func open(fileAt url: URL, as me: Identity, vaultID: String) throws -> Opened {
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size <= maxEnvelope else { throw Failure.other("O envio cifrado é grande demais (até 1 GB).") }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try open(size: size, read: { n in try handle.read(upToCount: n) ?? Data() }, as: me, vaultID: vaultID)
    }

    /// A file name from an envelope: the name alone, without folders or characters Windows forbids.
    public static func safeName(_ name: Any?, fallback: String = "Documento.pdf") -> String {
        var s = String(describing: name ?? "").replacingOccurrences(of: "\\", with: "/")
        if name == nil { s = "" }
        s = String(s.split(separator: "/", omittingEmptySubsequences: false).last ?? "")
        let forbidden = CharacterSet(charactersIn: "<>:\"/\\|?*").union(.controlCharacters)
        var out = ""; var lastDash = false
        for scalar in s.unicodeScalars {
            if forbidden.contains(scalar) { if !lastDash { out += "-" }; lastDash = true } else { out.unicodeScalars.append(scalar); lastDash = false }
        }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        let reserved = Set(["CON", "PRN", "AUX", "NUL"]).union((0...9).flatMap { ["COM\($0)", "LPT\($0)"] })
        if out.isEmpty || reserved.contains(String(out.uppercased().split(separator: ".", omittingEmptySubsequences: false).first ?? "")) { out = fallback }
        return String(out.prefix(180))
    }

    static func random(_ count: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &g) })
    }
}
