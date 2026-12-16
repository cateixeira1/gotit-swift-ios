import Foundation
import Testing
import GotItDomain
@testable import GotItPersistence

/// A stand-in for the vault: bytes scrambled and tied to their row name (the real one is AES-GCM).
private struct FakeSealer: RecordSealer {
    let vaultID: String
    var key: UInt8 = 0x5A
    static func tag(_ aad: String, _ id: String) -> Data {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in (id + "|" + aad).utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return withUnsafeBytes(of: hash.bigEndian) { Data($0) }
    }
    func seal(_ data: Data, aad: String) throws -> Data { Data("SEAL".utf8) + Self.tag(aad, vaultID) + Data(data.map { $0 ^ key }) }
    func open(_ data: Data, aad: String) throws -> Data {
        guard data.prefix(4) == Data("SEAL".utf8), data.dropFirst(4).prefix(8) == Self.tag(aad, vaultID) else { throw CocoaError(.fileReadCorruptFile) }
        return Data(data.dropFirst(12).map { $0 ^ key })
    }
}

private struct Fixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gotit-vault-\(UUID())")
    var url: URL { directory.appendingPathComponent("notes.sqlite") }
    init() throws { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
    func clean() { try? FileManager.default.removeItem(at: directory) }
    /// Every byte SQLite keeps for this library (database, log, shared memory).
    func allBytes() throws -> Data {
        var all = Data()
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) { all += try Data(contentsOf: directory.appendingPathComponent(name)) }
        return all
    }
}

private func text(_ words: String, order: Int = 0) -> CanvasBlock {
    var block = CanvasBlock(order: order, layout: .init(mode: .absolute, frame: .init(x: 0, y: Double(order) * 60, width: 300, height: 44)),
                            content: .text(RichText(words)))
    block.textFlowID = block.id
    return block
}

private func contains(_ data: Data, _ words: String) -> Bool { data.range(of: Data(words.utf8)) != nil }

@Test func libraryGoesIntoTheVaultAndComesBackOut() async throws {
    let fixture = try Fixture(); defer { fixture.clean() }
    var store = try SQLiteStore(url: fixture.url)
    let note = try await store.create(CanvasDocument(title: "Segredo do processo"))
    let target = try await store.create(CanvasDocument(title: "Outra"))
    var edited = try await store.execute([.insertBlock(text("Testemunha Joaquim Silveira"))], documentID: note.id, expectedRevision: 0)
    edited = try await store.execute([.insertBlock(text("Valor do acordo combinado", order: 1))], documentID: note.id, expectedRevision: edited.revision)
    let folder = try await store.createFolder(named: "Clientes confidenciais", containing: [note.id])
    #expect(try await store.search("joaquim").count == 1)
    try await store.close()
    #expect(contains(try fixture.allBytes(), "Joaquim"))

    let vault = FakeSealer(vaultID: "0123456789abcdef0123456789abcdef")
    try SQLiteStore.convert(url: fixture.url, from: nil, to: vault)
    #expect(try SQLiteStore.vaultID(at: fixture.url) == vault.vaultID)
    let sealed = try fixture.allBytes()
    for words in ["Joaquim", "acordo", "Segredo", "Clientes confidenciais", "Testemunha"] { #expect(!contains(sealed, words), "\(words)") }

    // Locked, or the wrong vault: the library does not open.
    #expect(throws: VaultedLibraryError.locked) { _ = try SQLiteStore(url: fixture.url) }
    #expect(throws: VaultedLibraryError.otherVault) { _ = try SQLiteStore(url: fixture.url, sealer: FakeSealer(vaultID: String(repeating: "f", count: 32))) }
    #expect(throws: VaultedLibraryError.locked) { try SQLiteStore.convert(url: fixture.url, from: nil, to: vault) }

    store = try SQLiteStore(url: fixture.url, sealer: vault)
    #expect(try await store.load(note.id) == edited)
    #expect(try await store.listDocuments().map(\.title).sorted() == ["Outra", "Segredo do processo"])
    #expect(try await store.listFolders().map(\.name) == ["Clientes confidenciais"])
    #expect(try await store.search("joaquim").map(\.documentID) == [note.id])
    edited = try await store.undo(documentID: note.id, expectedRevision: edited.revision)
    #expect(try await store.search("acordo").isEmpty)
    edited = try await store.redo(documentID: note.id, expectedRevision: edited.revision)
    edited = try await store.execute([.insertBlock(text("Nota nova com sigilo", order: 2))], documentID: note.id, expectedRevision: edited.revision,
                                     historyGroup: "typing", operationID: UUID())
    try await store.renameFolder(folder.id, to: "Pasta renomeada sigilosa")
    let work = try await store.semanticWork(model: "m")
    #expect(Set(work.map(\.documentID)) == [note.id, target.id])
    try await store.close()
    let after = try fixture.allBytes()
    for words in ["Joaquim", "sigilo", "renomeada"] { #expect(!contains(after, words), "\(words)") }

    // Out of the vault again: everything reads as before, the search is built again.
    try SQLiteStore.convert(url: fixture.url, from: vault, to: nil)
    #expect(try SQLiteStore.vaultID(at: fixture.url) == nil)
    store = try SQLiteStore(url: fixture.url)
    #expect(try await store.load(note.id) == edited)
    #expect(try await store.listFolders().map(\.name) == ["Pasta renomeada sigilosa"])
    #expect(try await store.search("sigilo").map(\.documentID) == [note.id])
    try await store.close()
}

@Test func aSealedRowMovedElsewhereDoesNotOpen() async throws {
    let fixture = try Fixture(); defer { fixture.clean() }
    let vault = FakeSealer(vaultID: "0123456789abcdef0123456789abcdef")
    var store = try SQLiteStore(url: fixture.url)
    try await store.close()
    #expect(throws: VaultedLibraryError.notSealed) { try SQLiteStore.convert(url: fixture.url, from: vault, to: nil) }
    #expect(throws: VaultedLibraryError.notSealed) { _ = try SQLiteStore(url: fixture.url, sealer: vault) }
    try SQLiteStore.convert(url: fixture.url, from: nil, to: vault)
    store = try SQLiteStore(url: fixture.url, sealer: vault)
    let first = try await store.create(CanvasDocument(title: "Primeira"))
    let second = try await store.create(CanvasDocument(title: "Segunda"))
    #expect(try await store.backlinks(to: first.id).isEmpty)
    try await store.close()
    let db = try SQLiteConnection(path: fixture.url.path)
    try db.execute("UPDATE documents SET metadata = (SELECT metadata FROM documents WHERE id = ?) WHERE id = ?", [.text(first.id.uuidString), .text(second.id.uuidString)])
    try db.close()
    store = try SQLiteStore(url: fixture.url, sealer: vault)
    await #expect(throws: (any Error).self) { try await store.load(second.id) }
    #expect(try await store.load(first.id).title == "Primeira")
    try await store.close()
}

@Test func deletingANoteInTheVaultForgetsItsMemoryIndexes() async throws {
    let fixture = try Fixture(); defer { fixture.clean() }
    let vault = FakeSealer(vaultID: "0123456789abcdef0123456789abcdef")
    try await SQLiteStore(url: fixture.url).close()
    try SQLiteStore.convert(url: fixture.url, from: nil, to: vault)
    let store = try SQLiteStore(url: fixture.url, sealer: vault)
    let target = try await store.create(CanvasDocument(title: "Alvo"))
    var note = try await store.create(CanvasDocument(title: "Origem"))
    var link = text("ver nota")
    link.content = .text(RichText(runs: [TextRun("ver nota", style: .init(link: NoteLinks.prefix + target.id.uuidString))]))
    note = try await store.execute([.insertBlock(link)], documentID: note.id, expectedRevision: 0)
    #expect(try await store.backlinks(to: target.id) == [note.id])
    try await store.deleteDocument(note.id, expectedRevision: note.revision)
    #expect(try await store.backlinks(to: target.id).isEmpty)
    #expect(try await store.search("origem").isEmpty)
    try await store.close()
}

@Test @MainActor func journalLinesAreSealedInTheVault() throws {
    let fixture = try Fixture(); defer { fixture.clean() }
    let url = fixture.directory.appendingPathComponent("pending.jsonl")
    let vault = FakeSealer(vaultID: "0123456789abcdef0123456789abcdef")
    let sealer = LineSealer(seal: { try vault.seal($0, aad: "journal") }, open: { try vault.open($0, aad: "journal") })
    let journal = try PendingEditJournal(url: url, sealer: sealer)
    let edit = PendingEdit(documentID: UUID(), expectedRevision: 1, commands: [.rename("Título sigiloso")])
    try journal.append(edit)
    #expect(!contains(try Data(contentsOf: url), "sigiloso"))
    #expect(try PendingEditJournal(url: url, sealer: sealer).entries == [edit])
    #expect(throws: (any Error).self) { try PendingEditJournal(url: url) }
    let other = FakeSealer(vaultID: String(repeating: "f", count: 32))
    #expect(throws: (any Error).self) { try PendingEditJournal(url: url, sealer: LineSealer(seal: { try other.seal($0, aad: "journal") }, open: { try other.open($0, aad: "journal") })) }
}

@Test func backupOfASealedLibraryStaysSealedAndOpens() async throws {
    let fixture = try Fixture(); defer { fixture.clean() }
    let vault = FakeSealer(vaultID: "0123456789abcdef0123456789abcdef")
    try SQLiteStore.convert(url: fixture.url, from: nil, to: vault)
    let store = try SQLiteStore(url: fixture.url, sealer: vault)
    let note = try await store.create(CanvasDocument(title: "Acordo sigiloso"))
    _ = try await store.execute([.insertBlock(text("Testemunha Joaquim"))], documentID: note.id, expectedRevision: 0)
    #expect(try await store.search("joaquim").count == 1)     // the TEMP index exists on this connection
    let copy = fixture.directory.appendingPathComponent("copia.sqlite")
    try await store.backup(to: copy)
    let bytes = try Data(contentsOf: copy)
    #expect(!contains(bytes, "Joaquim") && !contains(bytes, "sigiloso"))
    let restored = try SQLiteStore(url: copy, sealer: vault)
    #expect(try await restored.load(note.id).title == "Acordo sigiloso")
    #expect(try await restored.search("joaquim").count == 1)
    try await restored.close()
    try await store.close()
}

/// Security review of 16/12/2026: a backup's database is checked before it is used (as on Windows).
@Test func inspectingABackupRefusesADamagedFileAndAcceptsAGoodOne() async throws {
    let fixture = try Fixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    _ = try await store.create(CanvasDocument(title: "Nota"))
    let copy = fixture.directory.appendingPathComponent("copia.sqlite")
    try await store.backup(to: copy)
    try await store.close()
    try SQLiteStore.inspect(at: copy)
    #expect(throws: (any Error).self) { try SQLiteStore.inspect(at: copy, maxDocuments: 0) }
    var bytes = try Data(contentsOf: copy)
    for i in stride(from: 4096, to: min(bytes.count, 8192), by: 1) { bytes[i] = 0xA5 }    // a page overwritten
    let broken = fixture.directory.appendingPathComponent("quebrada.sqlite")
    try bytes.write(to: broken)
    #expect(throws: (any Error).self) { try SQLiteStore.inspect(at: broken) }
}
