import Foundation
import Testing
@testable import GotItVault
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The vectors in EnvelopeV1 were written by Got It! and Prumo PDF for Windows (app/envelope.py): the iPhone
/// opens what Windows sent and Windows opens what the iPhone sends (Tools/interop).
private struct EnvelopeVectors {
    let dir: URL
    let info: [String: Any]
    init() throws {
        dir = try #require(Bundle.module.url(forResource: "EnvelopeV1", withExtension: nil))
        info = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("vetores.json"))) as! [String: Any]
    }
    func side(_ app: String) throws -> (identity: ColorEnvelope.Identity, card: ColorEnvelope.Card, vault: String) {
        let d = info[app] as! [String: Any]
        let identity = try ColorEnvelope.Identity(data: try #require(Data(base64Encoded: d["identity"] as! String)))
        return (identity, try ColorEnvelope.Card(json: d["card"]!), d["vault_id"] as! String)
    }
    func file(_ name: String) throws -> Data { try Data(contentsOf: dir.appendingPathComponent(name)) }
}

private func sha(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

@Test func windowsEnvelopesOpenOnTheIPhone() throws {
    let v = try EnvelopeVectors()
    let gotit = try v.side("gotit"), prumo = try v.side("prumo")
    // The identity reads back byte for byte, and gives the published card.
    #expect(gotit.identity.data == Data(base64Encoded: (v.info["gotit"] as! [String: Any])["identity"] as! String))
    #expect(try gotit.identity.card(app: "gotit", vaultID: gotit.vault) == gotit.card)
    #expect(ColorEnvelope.pairingCode(gotit.card, prumo.card) == v.info["pairing_code"] as? String)
    for entry in v.info["envelopes"] as! [[String: Any]] {
        let to = entry["to"] as! String
        let me = to == "gotit" ? gotit : prumo
        let blob = try v.file(entry["file"] as! String)
        let opened = try ColorEnvelope.open(blob, as: me.identity, vaultID: me.vault)
        #expect(sha(opened.data) == entry["sha256"] as? String)
        #expect(opened.meta["name"] as? String == (entry["meta"] as! [String: Any])["name"] as? String)
        #expect(opened.sender == (to == "gotit" ? prumo.card : gotit.card))
        // Read from a file too, block by block.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("env-\(UUID().uuidString)")
        try blob.write(to: url); defer { try? FileManager.default.removeItem(at: url) }
        #expect(sha(try ColorEnvelope.open(fileAt: url, as: me.identity, vaultID: me.vault).data) == entry["sha256"] as? String)
    }
}

@Test func iPhoneEnvelopesComeBackAndEveryChangeIsRefused() throws {
    let v = try EnvelopeVectors()
    let gotit = try v.side("gotit"), prumo = try v.side("prumo")
    for size in [0, 10, ColorEnvelope.chunk, ColorEnvelope.chunk + 5] {
        let content = Data((0..<size).map { UInt8($0 % 251) })
        let blob = try ColorEnvelope.seal(content, meta: ["name": "Nota.pdf", "kind": "pdf", "from_app": "gotit"],
                                          from: gotit.identity, senderCard: gotit.card, to: prumo.card)
        let opened = try ColorEnvelope.open(blob, as: prumo.identity, vaultID: prumo.vault)
        #expect(opened.data == content)
        #expect(opened.meta["sha256"] as? String == sha(content))
        #expect(try ColorEnvelope.peek(blob).from == gotit.vault)
    }
    let blob = try ColorEnvelope.seal(Data("%PDF-1.7 teste".utf8), meta: ["name": "a.pdf"], from: gotit.identity, senderCard: gotit.card, to: prumo.card)
    for position in [7, 30, 50, 70, 100, 150, 210, 230, blob.count - 1] {
        var changed = blob
        changed[position] ^= 1
        #expect(throws: ColorEnvelope.Failure.self) { try ColorEnvelope.open(changed, as: prumo.identity, vaultID: prumo.vault) }
    }
    #expect(throws: ColorEnvelope.Failure.self) { try ColorEnvelope.open(blob.dropLast(), as: prumo.identity, vaultID: prumo.vault) }
    #expect(throws: ColorEnvelope.Failure.self) { try ColorEnvelope.open(blob + Data([0]), as: prumo.identity, vaultID: prumo.vault) }
    // Not for this vault, or from a vault that is not connected.
    do { _ = try ColorEnvelope.open(blob, as: gotit.identity, vaultID: gotit.vault); Issue.record("abriu") }
    catch let f as ColorEnvelope.Failure { #expect(f.kind == .notForThisVault) }
    var stranger = prumo.identity
    stranger.partners = []
    do { _ = try ColorEnvelope.open(blob, as: stranger, vaultID: prumo.vault); Issue.record("abriu") }
    catch let f as ColorEnvelope.Failure { #expect(f.kind == .unknownSender) }
}

@Test func identitiesAndCardsAreChecked() throws {
    var me = ColorEnvelope.Identity.new()
    let other = ColorEnvelope.Identity.new()
    let card = try other.card(app: "prumo", vaultID: "00112233445566778899aabbccddeeff")
    try me.add(card, at: 10)
    try me.add(card, at: 20)
    #expect(me.partners.count == 1)
    let back = try ColorEnvelope.Identity(data: me.data)
    #expect(back.partner(app: "prumo")?.paired == 20)
    #expect(back.kxPrivate == me.kxPrivate)
    #expect(try ColorEnvelope.Card(data: card.data) == card)
    #expect(card.fingerprint.count == 29)
    #expect(throws: ColorEnvelope.Failure.self) { try ColorEnvelope.Card(data: Data("{}".utf8)) }
    var json = card.json; json["app"] = "outro"
    #expect(throws: ColorEnvelope.Failure.self) { try ColorEnvelope.Card(json: json) }
    #expect(throws: ColorEnvelope.Failure.self) { try ColorEnvelope.Identity(data: Data("x".utf8)) }
    #expect(ColorEnvelope.safeName("../pasta\\Ata: final?.pdf") == "Ata- final-.pdf")
    #expect(ColorEnvelope.safeName("CON.pdf") == "Documento.pdf")
    #expect(ColorEnvelope.safeName(nil) == "Documento.pdf")
}

@Test func writeForWindowsInterop() throws {
    guard let out = ProcessInfo.processInfo.environment["ENVELOPE_INTEROP_OUT"] else { return }
    let v = try EnvelopeVectors()
    let gotit = try v.side("gotit"), prumo = try v.side("prumo")
    let content = Data((0..<(ColorEnvelope.chunk + 77)).map { UInt8($0 % 13) })
    try ColorEnvelope.seal(content, meta: ["name": "Ação.pdf", "kind": "pdf", "from_app": "gotit", "from_version": "0.5"],
                           from: gotit.identity, senderCard: gotit.card, to: prumo.card).write(to: URL(fileURLWithPath: out))
}

@Test func everyDeviceOfAVaultKeepsOneExchangeIdentity() throws {
    // A toy seal: the content reversed (the app uses the vault, aad "troca").
    func s(_ d: Data) -> Data { Data(d.reversed()) }
    let seal: (Data) -> Data = s, open = s
    let card = try ColorEnvelope.Identity.new().card(app: "prumo", vaultID: "00112233445566778899aabbccddeeff")
    var a = ColorEnvelope.Identity.new(); try a.add(card, at: 10)
    let early = Date(timeIntervalSince1970: 100), late = Date(timeIntervalSince1970: 200)
    // One side only: copied to the other.
    #expect(ColorEnvelope.syncIdentity(local: (s(a.data), early), cloud: nil, open: open, seal: seal).cloud == (s(a.data)))
    #expect(ColorEnvelope.syncIdentity(local: nil, cloud: (s(a.data), early), open: open, seal: seal).local == (s(a.data)))
    // The same keys: a disconnection here reaches the cloud ...
    var disconnected = a; disconnected.remove(card, at: 50)
    let newer = ColorEnvelope.syncIdentity(local: (s(disconnected.data), late), cloud: (s(a.data), early), open: open, seal: seal)
    #expect(newer.cloud == (s(disconnected.data)) && newer.local == nil)
    // ... and an older copy put back in the cloud, even written later, does not undo it (A-6).
    let older = ColorEnvelope.syncIdentity(local: (s(disconnected.data), early), cloud: (s(a.data), late), open: open, seal: seal)
    #expect(older.local == nil && older.cloud == (s(disconnected.data)))
    // Connecting again on purpose wins over the disconnection.
    var again = disconnected; try again.add(card, at: 5)
    #expect(again.partner(app: "prumo")?.paired == 51 && again.removed.isEmpty)
    let back = ColorEnvelope.syncIdentity(local: (s(again.data), early), cloud: (s(disconnected.data), late), open: open, seal: seal)
    #expect(try ColorEnvelope.Identity(data: open(try #require(back.cloud))).partner(app: "prumo") != nil)
    // Different keys: the cloud's, with the partners of both.
    var b = ColorEnvelope.Identity.new()
    try b.add(try ColorEnvelope.Identity.new().card(app: "prumo", vaultID: "ffeeddccbbaa99887766554433221100"), at: 20)
    let both = ColorEnvelope.syncIdentity(local: (s(b.data), late), cloud: (s(a.data), early), open: open, seal: seal)
    let merged = try ColorEnvelope.Identity(data: try open(try #require(both.local)))
    #expect(both.cloud == both.local)
    #expect(merged.kxPrivate == a.kxPrivate && merged.partners.count == 2)
    // Nothing to do when they are the same.
    #expect(ColorEnvelope.syncIdentity(local: (s(a.data), late), cloud: (s(a.data), early), open: open, seal: seal) == (nil, nil))
}

@Test func disconnectionsAreKeptAndChecked() throws {
    let card = try ColorEnvelope.Identity.new().card(app: "prumo", vaultID: "00112233445566778899aabbccddeeff")
    var a = ColorEnvelope.Identity.new()
    try a.add(card, at: 2_000_000_000)                    // paired with the clock ahead
    let before = a
    #expect(!String(decoding: a.data, as: UTF8.self).contains("removed"))   // same bytes as before A-6
    a.remove(card, at: 10)
    #expect(a.removed.first?.at == 2_000_000_001)
    let back = try ColorEnvelope.Identity(data: a.data)
    #expect(back.removed == a.removed && back.partners.isEmpty)
    #expect(ColorEnvelope.Identity.merge(keys: before, other: a).partners.isEmpty)
    #expect(ColorEnvelope.Identity.merge(keys: a, other: before).partners.isEmpty)
    var json = try #require(try JSONSerialization.jsonObject(with: a.data) as? [String: Any])
    json["removed"] = [["vault_id": "../x", "app": "prumo", "at": 1]]
    #expect(throws: ColorEnvelope.Failure.self) { try ColorEnvelope.Identity(data: try JSONSerialization.data(withJSONObject: json)) }
}

@Test func windowsIdentityWithDisconnectionsReads() throws {
    // Written by Got It! for Windows 0.6.5 (envelope.Identity.to_bytes), keys are zeros.
    let raw = #"{"format":"troca-color","kx":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","partners":[],"removed":[{"app":"prumo","at":1797000000,"vault_id":"00112233445566778899aabbccddeeff"}],"sig":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","version":1}"#
    let identity = try ColorEnvelope.Identity(data: Data(raw.utf8))
    #expect(identity.removed == [ColorEnvelope.Removal(vaultID: "00112233445566778899aabbccddeeff", app: "prumo", at: 1797000000)])
    #expect(String(decoding: identity.data, as: UTF8.self) == raw)
}
