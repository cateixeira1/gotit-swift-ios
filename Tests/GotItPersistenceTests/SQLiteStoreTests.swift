import Foundation
import Testing
import GotItDomain
@testable import GotItPersistence

private struct DatabaseFixture {
    let directory: URL
    var url: URL { directory.appendingPathComponent("notes.sqlite") }
    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("gotit-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    func clean() { try? FileManager.default.removeItem(at: directory) }
}

private func multimediaDocument() -> CanvasDocument {
    let hash = String(repeating: "a", count: 64)
    var document = CanvasDocument(title: "Got It! \0 — multimídia", defaultStyle: .init(fontSize: 18))
    let container = CanvasBlock(content: .container)
    let text = CanvasBlock(parentID: container.id, style: .init(bold: false), content: .text(RichText(runs: [
        TextRun("Olá 👨‍👩‍👧‍👦 e\u{301}\n\0", style: .init(bold: true)), TextRun("漢字", style: .init(italic: true))
    ])))
    let ref = AssetReference(hash: hash, caption: "Original")
    document.assets = [Asset(hash: hash, mediaType: "application/octet-stream", byteCount: 100,
        derivatives: [.init(role: "thumbnail", hash: String(repeating: "b", count: 64), mediaType: "image/png", byteCount: 10)])]
    // Child before parent exercises deferred foreign keys.
    document.blocks = [text, container]
    let contents: [BlockContent] = [.image(ref), .drawing(ref), .pdf(ref), .audio(ref), .video(ref), .shape(.init(kind: .ellipse))]
    for (index, content) in contents.enumerated() {
        document.blocks.append(CanvasBlock(order: index + 1, layout: .init(mode: .absolute), content: content))
    }
    document.blocks.append(CanvasBlock(order: 7, layout: .init(mode: .anchored, anchorID: container.id), content: .text(RichText("Anchor"))))
    document.relations = [.init(sourceID: text.id, targetID: document.blocks[2].id, kind: .annotation)]
    return document
}

@Test func allContentRoundTripsAfterClosingAndReopening() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    let document = multimediaDocument()
    try await store.create(document)
    try await store.close()
    let reopened = try SQLiteStore(url: fixture.url)
    #expect(try await reopened.load(document.id) == document)
    #expect(try await reopened.listDocuments().first?.title == document.title)
    try await reopened.close()
}

@Test func undoRedoSurvivesRestartWithMonotonicRevisions() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    let original = multimediaDocument()
    try await store.create(original)
    let edited = try await store.execute([.rename("Edited"), .removeSubtree(original.blocks[0].id)], documentID: original.id, expectedRevision: 0)
    #expect(edited.revision == 1)
    try await store.close()
    let reopened = try SQLiteStore(url: fixture.url)
    let undone = try await reopened.undo(documentID: original.id, expectedRevision: 1)
    #expect(undone.blocks == original.blocks)
    #expect(undone.relations == original.relations)
    #expect(undone.assets == original.assets)
    #expect(undone.title == original.title)
    #expect(undone.revision == 2)
    try await reopened.close()
    let again = try SQLiteStore(url: fixture.url)
    let redone = try await again.redo(documentID: original.id, expectedRevision: 2)
    #expect(redone.blocks == edited.blocks)
    #expect(redone.title == "Edited")
    #expect(redone.revision == 3)
    try await again.close()
}

@Test func newEditAfterUndoDiscardsRedo() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    let document = try await store.create(CanvasDocument(title: "A"))
    try await store.execute([.rename("B")], documentID: document.id, expectedRevision: 0)
    try await store.undo(documentID: document.id, expectedRevision: 1)
    try await store.execute([.rename("C")], documentID: document.id, expectedRevision: 2)
    #expect(try await store.historyState(documentID: document.id).canRedo == false)
    await #expect(throws: DocumentError.nothingToRedo) { try await store.redo(documentID: document.id, expectedRevision: 3) }
    #expect(try await store.load(document.id).title == "C")
    try await store.close()
}

@Test func staleRevisionCannotOverwriteAnotherConnection() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let first = try SQLiteStore(url: fixture.url)
    let second = try SQLiteStore(url: fixture.url)
    let document = try await first.create(CanvasDocument(title: "A"))
    try await first.execute([.rename("Winner")], documentID: document.id, expectedRevision: 0)
    await #expect(throws: DocumentError.revisionConflict(expected: 0, actual: 1)) {
        try await second.execute([.rename("Stale")], documentID: document.id, expectedRevision: 0)
    }
    #expect(try await second.load(document.id).title == "Winner")
    #expect(try await second.historyState(documentID: document.id).retainedEntries == 1)
    try await first.close(); try await second.close()
}

@Test func concurrentWritersHaveExactlyOneWinner() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let first = try SQLiteStore(url: fixture.url)
    let second = try SQLiteStore(url: fixture.url)
    let document = try await first.create(CanvasDocument(title: "A"))
    let outcomes = await withTaskGroup(of: String.self) { group in
        for store in [first, second] {
            group.addTask {
                do {
                    try await store.execute([.rename("Winner")], documentID: document.id, expectedRevision: 0)
                    return "success"
                } catch DocumentError.revisionConflict { return "conflict" }
                catch { return "unexpected: \(error)" }
            }
        }
        var results: [String] = []
        for await result in group { results.append(result) }
        return results.sorted()
    }
    #expect(outcomes == ["conflict", "success"])
    #expect(try await first.load(document.id).revision == 1)
    try await first.close(); try await second.close()
}

@Test func invalidBatchRollsBackDocumentRevisionAndHistory() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    let original = try await store.create(CanvasDocument(title: "Original"))
    let orphan = CanvasBlock(parentID: UUID(), content: .text(RichText("Orphan")))
    await #expect(throws: DocumentError.self) {
        try await store.execute([.rename("Changed"), .insertBlock(orphan)], documentID: original.id, expectedRevision: 0)
    }
    #expect(try await store.load(original.id) == original)
    #expect(try await store.historyState(documentID: original.id).retainedEntries == 0)
    try await store.close()
}

@Test func sqlFailureRollsBackRowsAndHistory() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    let original = try await store.create(multimediaDocument())
    let fault = try SQLiteConnection(path: fixture.url.path)
    try fault.script("CREATE TRIGGER fail_write BEFORE UPDATE ON documents BEGIN SELECT RAISE(ABORT, 'injected disk write failure'); END;")
    await #expect(throws: PersistenceError.self) {
        try await store.execute([.rename("Must roll back")], documentID: original.id, expectedRevision: 0)
    }
    try fault.script("DROP TRIGGER fail_write;")
    try fault.close()
    #expect(try await store.load(original.id) == original)
    #expect(try await store.historyState(documentID: original.id).retainedEntries == 0)
    try await store.close()
    let reopened = try SQLiteStore(url: fixture.url)
    #expect(try await reopened.load(original.id) == original)
    try await reopened.close()
}

@Test func failedUndoDoesNotAdvanceHistoryCursor() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    let original = try await store.create(multimediaDocument())
    let edited = try await store.execute([.rename("B")], documentID: original.id, expectedRevision: 0)
    let fault = try SQLiteConnection(path: fixture.url.path)
    try fault.script("CREATE TRIGGER fail_undo BEFORE UPDATE ON documents BEGIN SELECT RAISE(ABORT, 'injected'); END;")
    await #expect(throws: PersistenceError.self) { try await store.undo(documentID: original.id, expectedRevision: 1) }
    try fault.script("DROP TRIGGER fail_undo;")
    try fault.close()
    #expect(try await store.load(original.id) == edited)
    #expect(try await store.historyState(documentID: original.id).canUndo)
    let restored = try await store.undo(documentID: original.id, expectedRevision: 1)
    #expect(restored.title == original.title)
    try await store.close()
}

@Test func boundedHistoryHasCorrectUndoFloor() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url, historyLimit: 2)
    let document = try await store.create(CanvasDocument(title: "0"))
    for revision in 0..<4 {
        try await store.execute([.rename(String(revision + 1))], documentID: document.id, expectedRevision: Int64(revision))
    }
    #expect(try await store.historyState(documentID: document.id).retainedEntries == 2)
    try await store.undo(documentID: document.id, expectedRevision: 4)
    let floor = try await store.undo(documentID: document.id, expectedRevision: 5)
    #expect(floor.title == "2")
    await #expect(throws: DocumentError.nothingToUndo) { try await store.undo(documentID: document.id, expectedRevision: 6) }
    #expect(try await store.redo(documentID: document.id, expectedRevision: 6).title == "3")
    try await store.close()
}

@Test func historyByteBudgetDropsOldestEntriesButKeepsTheNewestUndoable() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url, historyLimit: 50, historyByteLimit: 6_000)
    let document = try await store.create(CanvasDocument(title: "Bytes"))
    var revision: Int64 = 0
    for index in 0..<8 {
        let block = CanvasBlock(order: index, content: .text(RichText(String(repeating: "x", count: 1_000))))
        revision = try await store.execute([.insertBlock(block)], documentID: document.id, expectedRevision: revision).revision
    }
    let retained = try await store.historyState(documentID: document.id).retainedEntries
    #expect(retained >= 1 && retained < 8)
    // Every retained step is still undoable, newest first, and the floor is a real earlier state.
    var current = revision, steps = 0
    while true {
        do { current = try await store.undo(documentID: document.id, expectedRevision: current).revision; steps += 1 }
        catch DocumentError.nothingToUndo { break }
    }
    #expect(steps == retained)
    try await store.close()
}

@Test func historyByteBudgetNeverDropsTheLastEditEvenWhenItAloneExceedsTheBudget() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url, historyLimit: 50, historyByteLimit: 500)
    let document = try await store.create(CanvasDocument(title: "Big"))
    let big = CanvasBlock(content: .text(RichText(String(repeating: "y", count: 20_000))))
    let edited = try await store.execute([.insertBlock(big)], documentID: document.id, expectedRevision: 0)
    #expect(try await store.historyState(documentID: document.id).retainedEntries == 1)
    let undone = try await store.undo(documentID: document.id, expectedRevision: edited.revision)
    #expect(undone.blocks.isEmpty)
    #expect(try await store.redo(documentID: document.id, expectedRevision: undone.revision).blocks.count == 1)
    try await store.close()
}

@Test func nonPositiveHistoryByteBudgetIsRejected() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    #expect(throws: DocumentError.self) { try SQLiteStore(url: fixture.url, historyByteLimit: 0) }
}

@Test func documentsAndTheirHistoriesRemainIsolated() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    let a = try await store.create(multimediaDocument())
    var b = a; b.id = UUID(); b.title = "Other"
    try await store.create(b)
    try await store.execute([.rename("Changed")], documentID: a.id, expectedRevision: 0)
    #expect(try await store.load(b.id) == b)
    try await store.deleteDocument(a.id, expectedRevision: 1)
    #expect(try await store.load(b.id) == b)
    #expect(try await store.listDocuments().count == 1)
    await #expect(throws: DocumentError.missingDocument(a.id)) { try await store.load(a.id) }
    try await store.close()
}

@Test func refusesFutureSchemaWithoutResettingDatabase() throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let db = try SQLiteConnection(path: fixture.url.path)
    try db.script("PRAGMA user_version = 99; CREATE TABLE sentinel(value TEXT); INSERT INTO sentinel VALUES ('keep');")
    #expect(throws: PersistenceError.unsupportedSchema(99)) { try SQLiteStore(url: fixture.url) }
    #expect(try db.execute("SELECT COUNT(*) FROM sentinel").first?.first?.int == 1)
    #expect(try db.execute("PRAGMA user_version").first?.first?.int == 99)
    try db.close()
}

@Test func migrationIsAtomicAndSafeToReopen() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    try await store.close()
    let reopened = try SQLiteStore(url: fixture.url)
    try await reopened.close()
    let db = try SQLiteConnection(path: fixture.url.path)
    #expect(try db.execute("PRAGMA user_version").first?.first?.int == 12)
    #expect(try db.execute("PRAGMA foreign_key_check").isEmpty)
    let failingFixture = try DatabaseFixture(); defer { failingFixture.clean() }
    let failing = try SQLiteConnection(path: failingFixture.url.path)
    try failing.script("CREATE TABLE blocks(sentinel INTEGER);")
    #expect(throws: PersistenceError.self) { try MigrationManager.migrate(failing) }
    #expect(try failing.execute("PRAGMA user_version").first?.first?.int == 0)
    #expect(try failing.execute("SELECT COUNT(*) FROM sqlite_master WHERE name = 'documents'").first?.first?.int == 0)
    try failing.close(); try db.close()
}

@Test func duplicateCreationAndClosedStoreFailExplicitly() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    let original = try await store.create(CanvasDocument(title: "Keep"))
    await #expect(throws: PersistenceError.self) { try await store.create(original) }
    #expect(try await store.load(original.id) == original)
    try await store.close()
    await #expect(throws: PersistenceError.closed) { try await store.load(original.id) }
}

@Test func stageTwoMetadataAndTeiaRoundTripWithUndo() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    var web = multimediaDocument(); web.kind = .web
    web.blocks[0].style = .init(underline: true, strikethrough: true, baseline: .superscript, link: "https://example.com", paragraph: .init(lineSpacing: 4, headIndent: 18, list: .numbered))
    web.blocks[2].presentation = .init(wrap: .contour, rotationRadians: .pi / 4, imageCrop: .init(x: 0.1, y: 0.2, width: 0.5, height: 0.6))
    web.blocks.append(.init(order: 8, content: .noteReference(.init(documentID: UUID()))))
    web.blocks.append(.init(order: 9, content: .sticker(.init(hash: web.assets[0].hash))))
    web.blocks.append(.init(order: 10, content: .ink(.init(points: [.init(x: 0, y: 0), .init(x: 10, y: 10)]))))
    web.relations[0].style = .init(color: "#FFAA00", width: 3, routing: .orthogonal)
    try await store.create(web)
    var settings = web.canvas
    settings.size = try .init(width: 1200, height: 900, unit: .pixels)
    settings.recognizeDiagrams = false; settings.solveEquations = false
    let modified = try await store.execute([.setCanvasSettings(settings)], documentID: web.id, expectedRevision: 0)
    try await store.close()
    let reopened = try SQLiteStore(url: fixture.url)
    #expect(try await reopened.load(web.id) == modified)
    let undone = try await reopened.undo(documentID: web.id, expectedRevision: 1)
    #expect(undone.canvas == web.canvas)
    #expect(undone.blocks == web.blocks)
    try await reopened.close()
}

@Test(arguments: [1, 2, 3]) func migratesLegacyDocumentsAndHistoryWithoutLoss(version: Int) async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    let original = try await store.create(multimediaDocument())
    try await store.execute([.rename("After")], documentID: original.id, expectedRevision: 0)
    try await store.close()
    let db = try SQLiteConnection(path: fixture.url.path)
    func legacy(_ data: Data) throws -> Data {
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        if version == 1 { object.removeValue(forKey: "kind"); object.removeValue(forKey: "canvas") }
        object.removeValue(forKey: "pages")
        return try JSONSerialization.data(withJSONObject: object)
    }
    let metadata = try #require(db.execute("SELECT metadata FROM documents").first?.first?.data)
    try db.execute("UPDATE documents SET metadata = ?", [.blob(try legacy(metadata))])
    var after = original; after.title = "After"; after.revision = 1
    try db.execute("UPDATE history SET before_snapshot = ?, after_snapshot = ?", [.blob(try legacy(JSONEncoder().encode(original))), .blob(try legacy(JSONEncoder().encode(after)))])
    try db.execute("PRAGMA user_version = \(version)"); try db.close()
    let reopened = try SQLiteStore(url: fixture.url)
    let loaded = try await reopened.load(original.id)
    #expect(loaded.canvas == .init())
    #expect(loaded.kind == .note)
    #expect(loaded.pages.first?.id == original.id)
    let undone = try await reopened.undo(documentID: original.id, expectedRevision: 1)
    #expect(undone.blocks == original.blocks)
    #expect(undone.title == original.title)
    try await reopened.close()
}

@Test func pagesAndDrawingAssetsSurviveReopenAndUndo() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    let original = try await store.create(CanvasDocument(title: "Notebook"))
    let page = CanvasPage(title: "Second")
    let asset = Asset(hash: String(repeating: "a", count: 64), mediaType: "application/x-pencilkit", byteCount: 512)
    let block = CanvasBlock(layout: .init(mode: .absolute), content: .drawing(.init(hash: asset.hash)), presentation: .init(wrap: .none), pageID: page.id)
    let saved = try await store.execute([.appendPage(page), .registerAsset(asset), .insertBlock(block)], documentID: original.id, expectedRevision: 0)
    try await store.close()
    let reopened = try SQLiteStore(url: fixture.url)
    #expect(try await reopened.load(original.id) == saved)
    let undone = try await reopened.undo(documentID: original.id, expectedRevision: 1)
    #expect(undone.pages == original.pages)
    #expect(undone.blocks.isEmpty)
    let redone = try await reopened.redo(documentID: original.id, expectedRevision: 2)
    #expect(redone.pages == saved.pages)
    #expect(redone.blocks == saved.blocks)
    try await reopened.close()
}

@Test func groupedTypingUsesDeltasAndLeavesUnrelatedRowsUntouched() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    var note = CanvasDocument(title: "Large")
    let large = CanvasBlock(order: 1, content: .text(.init(String(repeating: "unchanged", count: 100_000))))
    var text = CanvasBlock(content: .text(.init("")))
    note.blocks = [text, large]
    note = try await store.create(note)
    let db = try SQLiteConnection(path: fixture.url.path)
    try db.script("CREATE TABLE touched(id TEXT); CREATE TRIGGER block_updated AFTER UPDATE ON blocks BEGIN INSERT INTO touched VALUES (new.id); END;")
    for i in 1...80 {
        text.content = .text(.init(String(repeating: "é👨‍👩‍👧‍👦", count: i)))
        note = try await store.execute([.replaceBlock(text)], documentID: note.id, expectedRevision: note.revision, historyGroup: "typing")
    }
    #expect(try await store.historyState(documentID: note.id).retainedEntries == 1)
    #expect(try db.execute("SELECT id FROM touched WHERE id = ?", [.text(large.id.uuidString)]).isEmpty)
    let size = try #require(db.execute("SELECT length(before_snapshot) + length(after_snapshot) FROM history").first?.first?.int)
    #expect(size < 80_000)
    try await store.close(); try db.close()
    let reopened = try SQLiteStore(url: fixture.url)
    let undone = try await reopened.undo(documentID: note.id, expectedRevision: note.revision)
    #expect(undone.blocks[0].content == .text(.init("")))
    let redone = try await reopened.redo(documentID: note.id, expectedRevision: undone.revision)
    #expect(redone.blocks == note.blocks)
    let branched = try await reopened.undo(documentID: note.id, expectedRevision: redone.revision)
    text.content = .text(.init("branch"))
    let replacement = try await reopened.execute([.replaceBlock(text)], documentID: note.id, expectedRevision: branched.revision, historyGroup: "typing")
    #expect(try await reopened.historyState(documentID: note.id).canRedo == false)
    #expect(try await reopened.undo(documentID: note.id, expectedRevision: replacement.revision).blocks[0].content == .text(.init("")))
    try await reopened.close()
}

@Test func drawingAssetsRemainReachableOnlyWhileUndoOrRedoNeedsThem() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url, historyLimit: 2)
    var note = try await store.create(.init(title: "Ink"))
    var block = CanvasBlock(content: .drawing(.init(hash: String(repeating: "a", count: 64))))
    var hashes: [String] = []
    for letter in ["a", "b", "c", "d"] {
        let hash = String(repeating: letter, count: 64); hashes.append(hash)
        block.content = .drawing(.init(hash: hash))
        var commands: [DocumentCommand] = [.registerAsset(.init(hash: hash, mediaType: "application/x-pencilkit", byteCount: 100))]
        commands.append(note.blocks.isEmpty ? .insertBlock(block) : .replaceBlock(block))
        if hashes.count > 1 { commands.append(.unregisterAsset(hashes[hashes.count - 2])) }
        note = try await store.execute(commands, documentID: note.id, expectedRevision: note.revision)
    }
    #expect(note.assets.count == 1)
    #expect(try await store.retainedAssetHashes() == Set(hashes.dropFirst()))
    note = try await store.undo(documentID: note.id, expectedRevision: note.revision)
    #expect(try await store.retainedAssetHashes() == Set(hashes.dropFirst()))
    note = try await store.execute([.rename("branch")], documentID: note.id, expectedRevision: note.revision)
    #expect(try await store.retainedAssetHashes() == Set(hashes[1...2]))
    try await store.close()
}

@Test func deltasPreserveLargeIntegerMetadataAndFormatting() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    var original = CanvasDocument(title: "Precision")
    let asset = Asset(hash: String(repeating: "a", count: 64), mediaType: "application/octet-stream", byteCount: Int64.max)
    var block = CanvasBlock(content: .text(.init(runs: [TextRun("e\u{301} 👩🏽‍💻", style: .init(fontSize: 17.25, bold: true))])))
    original.assets = [asset]; original.blocks = [block]
    try await store.create(original)
    block.style = .init(italic: true)
    let edited = try await store.execute([.replaceBlock(block)], documentID: original.id, expectedRevision: 0)
    let undone = try await store.undo(documentID: original.id, expectedRevision: edited.revision)
    #expect(undone.assets == original.assets)
    #expect(undone.blocks == original.blocks)
    try await store.close()
}

@Test func committedOperationCanReplayAfterCrashWithoutDuplicatingHistory() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    let note = try await store.create(.init(title: "Before"))
    let operation = UUID()
    let saved = try await store.execute([.rename("After")], documentID: note.id, expectedRevision: 0, operationID: operation)
    try await store.close()
    let reopened = try SQLiteStore(url: fixture.url)
    let replayed = try await reopened.execute([.rename("After")], documentID: note.id, expectedRevision: 0, operationID: operation)
    #expect(replayed == saved)
    #expect(try await reopened.historyState(documentID: note.id).retainedEntries == 1)
    await #expect(throws: DocumentError.self) { try await reopened.execute([.rename("Different")], documentID: note.id, expectedRevision: 0, operationID: operation) }
    try await reopened.acknowledgeOperation(operation)
    try await reopened.close()
}

@Test @MainActor func journalSurvivesRestartAndRejectsCorruption() throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let url = fixture.directory.appendingPathComponent("pending.jsonl")
    let journal = try PendingEditJournal(url: url)
    let edit = PendingEdit(documentID: UUID(), expectedRevision: 7, commands: [.rename("Recovered")])
    let next = PendingEdit(documentID: edit.documentID, expectedRevision: 8, commands: [.rename("Again")])
    try journal.append(edit); try journal.append(next)
    let restored = try PendingEditJournal(url: url)
    #expect(restored.entries == [edit, next])
    try restored.removeFirst(edit.id)
    #expect(try PendingEditJournal(url: url).entries == [next])
    try restored.remove(next.id)
    #expect(try PendingEditJournal(url: url).entries.isEmpty)
    #expect(try Data(contentsOf: url).isEmpty)                    // nothing pending: the log starts over
    // A malformed complete line is never skipped silently, and the file is left as it was.
    try Data("invalid\n".utf8).write(to: url)
    #expect(throws: (any Error).self) { try PendingEditJournal(url: url) }
    #expect(try Data(contentsOf: url) == Data("invalid\n".utf8))
}

@Test @MainActor func aLastLineCutShortByACrashIsIgnored() throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let url = fixture.directory.appendingPathComponent("pending.jsonl")
    let journal = try PendingEditJournal(url: url)
    let edit = PendingEdit(documentID: UUID(), expectedRevision: 0, commands: [.rename("Kept")])
    try journal.append(edit)
    let handle = try FileHandle(forWritingTo: url); try handle.seekToEnd()
    try handle.write(contentsOf: Data(#"{"edit":{"id":"#.utf8)); try handle.close()
    #expect(try PendingEditJournal(url: url).entries == [edit])
}

@Test @MainActor func editsPendingWhenTheAppStoppedAreRecoveredOnce() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let url = fixture.directory.appendingPathComponent("pending.jsonl")
    let store = try SQLiteStore(url: fixture.url)
    let note = try await store.create(.init(title: "Antes"))
    let journal = try PendingEditJournal(url: url)
    // Committed, but the app stopped before taking it off the journal.
    let committed = PendingEdit(documentID: note.id, expectedRevision: 0, commands: [.rename("Um")])
    try journal.append(committed)
    _ = try await store.execute(committed.commands, documentID: note.id, expectedRevision: 0, operationID: committed.id)
    // Shown on screen, never committed.
    let page = CanvasPage(title: "Página 2")
    let shown = PendingEdit(documentID: note.id, expectedRevision: 1, commands: [.rename("Dois")])
    let shownToo = PendingEdit(documentID: note.id, expectedRevision: 2, commands: [.appendPage(page)])
    try journal.append(shown); try journal.append(shownToo)
    try await store.close()

    let reopened = try SQLiteStore(url: fixture.url)
    let recovering = try PendingEditJournal(url: url)
    #expect(recovering.entries.count == 3)
    let touched = try await recovering.replay(into: reopened)
    #expect(touched == [note.id])
    let recovered = try await reopened.load(note.id)
    #expect(recovered.title == "Dois")
    #expect(recovered.pages.map(\.id).contains(page.id))
    #expect(recovered.revision == 3)                               // the committed edit was not applied twice
    #expect(try await reopened.historyState(documentID: note.id).retainedEntries == 3)
    #expect(recovering.entries.isEmpty)
    #expect(try PendingEditJournal(url: url).entries.isEmpty)
    // Replaying again (another crash right after recovery) changes nothing.
    #expect(try await recovering.replay(into: reopened).isEmpty)
    try await reopened.close()
}

@Test @MainActor func editsThatCannotBeRecoveredAreSetAsideNotLost() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let url = fixture.directory.appendingPathComponent("pending.jsonl")
    let store = try SQLiteStore(url: fixture.url)
    let note = try await store.create(.init(title: "Nota"))
    let journal = try PendingEditJournal(url: url)
    try journal.append(PendingEdit(documentID: note.id, expectedRevision: 5, commands: [.rename("Fora de ordem")]))
    await #expect(throws: DocumentError.self) { try await journal.replay(into: store) }
    let kept = try journal.quarantine(now: Date(timeIntervalSince1970: 1_000))
    #expect(kept.lastPathComponent == "pending-unrecovered-1000.jsonl")
    #expect(try PendingEditJournal(url: kept).entries.count == 1)
    #expect(journal.entries.isEmpty)
    #expect(try PendingEditJournal(url: url).entries.isEmpty)
    #expect(try await store.load(note.id).title == "Nota")
    try await store.close()
}

@Test func trashKeepsDocumentsUntilEmptiedAndRestoresThemIntact() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    let note = try await store.create(CanvasDocument(title: "Nota"))
    let web = try await store.create(CanvasDocument(title: "Teia", kind: .web))
    let block = CanvasBlock(layout: .init(mode: .absolute, frame: .init(x: 0, y: 0, width: 100, height: 40)), content: .text(.init("guardado")))
    let edited = try await store.execute([.insertBlock(block)], documentID: note.id, expectedRevision: 0)
    let when = Date(timeIntervalSince1970: 1_800_000_000.25)
    try await store.moveToTrash(note.id, at: when)
    try await store.moveToTrash(web.id)
    var listed = try await store.listDocuments()
    #expect(listed.allSatisfy { $0.isTrashed })
    #expect(abs((listed.first { $0.id == note.id }?.trashedAt?.timeIntervalSince1970 ?? 0) - when.timeIntervalSince1970) < 0.002)
    // Still loadable, with its history: restoring brings everything back.
    try await store.restoreFromTrash(note.id)
    listed = try await store.listDocuments()
    #expect(listed.first { $0.id == note.id }?.isTrashed == false)
    let reloaded = try await store.load(note.id)
    #expect(reloaded == edited)
    let history = try await store.historyState(documentID: note.id)
    #expect(history.canUndo)
    await #expect(throws: DocumentError.self) { try await store.moveToTrash(UUID()) }
    // Emptying deletes only what is in the Lixeira, for good.
    let emptied = try await store.emptyTrash()
    #expect(emptied == 1)
    listed = try await store.listDocuments()
    #expect(listed.map(\.id) == [note.id])
    await #expect(throws: DocumentError.self) { try await store.load(web.id) }
    // Deleting a trashed document for good also clears its Lixeira row.
    try await store.moveToTrash(note.id)
    try await store.deleteDocument(note.id, expectedRevision: edited.revision)
    let none = try await store.emptyTrash()
    #expect(none == 0)
    try await store.close()
}

@Test func foldersFileNotesAndDeletingOneNeverDeletesItsNotes() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    var store = try SQLiteStore(url: fixture.url)
    let note = try await store.create(CanvasDocument(title: "Nota"))
    let web = try await store.create(CanvasDocument(title: "Teia", kind: .web))
    let work = try await store.createFolder(named: "  Trabalho  ")
    #expect(work.name == "Trabalho")
    let cases = try await store.createFolder(named: "Processos", in: work.id)
    await #expect(throws: DocumentError.self) { try await store.createFolder(named: "   ") }
    await #expect(throws: DocumentError.self) { try await store.createFolder(named: "X", in: UUID()) }
    try await store.moveDocument(note.id, to: cases.id)
    try await store.moveDocument(web.id, to: work.id)
    // Filing a note is not an edit of it: same revision, no history.
    #expect(try await store.load(note.id).revision == note.revision)
    #expect(try await store.historyState(documentID: note.id).canUndo == false)
    // Kept after reopening, and listed by name.
    try await store.close()
    store = try SQLiteStore(url: fixture.url)
    var listed = try await store.listDocuments()
    #expect(listed.first { $0.id == note.id }?.folderID == cases.id)
    #expect(listed.first { $0.id == web.id }?.folderID == work.id)
    _ = try await store.createFolder(named: "arquivo")
    #expect(try await store.listFolders().map(\.name) == ["arquivo", "Processos", "Trabalho"])
    try await store.renameFolder(cases.id, to: "Casos")
    await #expect(throws: DocumentError.self) { try await store.renameFolder(cases.id, to: "") }
    // A folder cannot go inside itself or its own subfolder.
    await #expect(throws: DocumentError.self) { try await store.moveFolder(work.id, to: cases.id) }
    await #expect(throws: DocumentError.self) { try await store.moveFolder(work.id, to: work.id) }
    // Deleting "Trabalho": "Casos" and the Teia move to the top level; the note stays in "Casos".
    try await store.deleteFolder(work.id)
    let folders = try await store.listFolders()
    #expect(folders.first { $0.id == cases.id }?.parentID == nil && folders.first { $0.id == cases.id }?.name == "Casos")
    listed = try await store.listDocuments()
    #expect(listed.first { $0.id == web.id }?.folderID == nil)
    #expect(listed.first { $0.id == note.id }?.folderID == cases.id)
    // A trashed note keeps its folder; deleting it for good takes its filing with it.
    try await store.moveToTrash(note.id)
    #expect(try await store.listDocuments().first { $0.id == note.id }?.folderID == cases.id)
    try await store.deleteDocument(note.id, expectedRevision: note.revision)
    try await store.moveDocument(web.id, to: nil)
    try await store.deleteFolder(cases.id)
    #expect(try await store.listDocuments().map(\.id) == [web.id])
    try await store.close()
    let db = try SQLiteConnection(path: fixture.url.path)
    #expect(try db.execute("PRAGMA foreign_key_check").isEmpty)
    #expect(try db.execute("SELECT COUNT(*) FROM document_folders").first?.first?.int == 0)
    try db.close()
}

@Test func droppingANoteOnAnotherMakesAFolderWithBothOrNothing() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    let first = try await store.create(CanvasDocument(title: "A"))
    let second = try await store.create(CanvasDocument(title: "B"))
    let web = try await store.create(CanvasDocument(title: "Teia", kind: .web))
    let work = try await store.createFolder(named: "Trabalho")
    try await store.moveDocument(second.id, to: work.id)
    // Both go into the new folder (made inside the folder being shown), wherever they were.
    let folder = try await store.createFolder(named: "Pasta 1", in: work.id, containing: [first.id, second.id])
    var listed = try await store.listDocuments()
    #expect(listed.first { $0.id == first.id }?.folderID == folder.id)
    #expect(listed.first { $0.id == second.id }?.folderID == folder.id)
    #expect(try await store.listFolders().first { $0.id == folder.id }?.parentID == work.id)
    // A document that does not exist: no folder is left behind and nothing moves.
    await #expect(throws: DocumentError.self) { try await store.createFolder(named: "Pasta 2", containing: [web.id, UUID()]) }
    #expect(try await store.listFolders().count == 2)
    listed = try await store.listDocuments()
    #expect(listed.first { $0.id == web.id }?.folderID == nil)
    // Teias too.
    let other = try await store.create(CanvasDocument(title: "Outra Teia", kind: .web))
    let webs = try await store.createFolder(named: "Pasta 2", containing: [web.id, other.id])
    #expect(try await store.listDocuments().filter { $0.folderID == webs.id }.count == 2)
    try await store.close()
}

@Test func foldersWithoutANameAreNumberedAfterTheHighestGenericOne() {
    #expect(Folder.genericName(after: []) == "Pasta 1")
    #expect(Folder.genericName(after: ["Trabalho", "Casos"]) == "Pasta 1")
    #expect(Folder.genericName(after: ["Pasta 1", "Pasta 2"]) == "Pasta 3")
    // The number follows the highest one, not the count (a gap is not filled).
    #expect(Folder.genericName(after: ["Pasta 4", "Pasta 1"]) == "Pasta 5")
    #expect(Folder.genericName(after: ["pasta 7", "PASTA 2"]) == "Pasta 8")
    // Only the generic name counts: other names with numbers do not.
    #expect(Folder.genericName(after: ["Pasta 2 de 2026", "Pasta azul", "Projeto 9", "Pasta"]) == "Pasta 1")
}

@Test func searchFindsWordsIgnoringAccentsAndFollowsEveryEdit() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    var store = try SQLiteStore(url: fixture.url)
    let note = try await store.create(CanvasDocument(title: "Audiência"))
    let other = try await store.create(CanvasDocument(title: "Compras"))
    var story = CanvasBlock(order: 0, layout: .init(mode: .absolute, frame: .init(x: 0, y: 0, width: 300, height: 44)),
                            content: .text(RichText("Petição inicial contra o hospital, ação de indenização")))
    story.textFlowID = story.id
    var edited = try await store.execute([.insertBlock(story)], documentID: note.id, expectedRevision: 0)
    var hits = try await store.search("acao HOSP")
    #expect(hits.map(\.documentID) == [note.id])
    #expect(hits.first?.blockID == story.id && hits.first?.kind == .text)
    #expect(hits.first?.snippet.contains("\u{2}hospital\u{3}") == true)
    #expect(try await store.search("audiencia").first?.kind == .title)
    #expect(try await store.search("ação inexistente").isEmpty)
    #expect(try await store.search("  ,.  ").isEmpty)
    // Editing the text changes what is found; undo and redo follow.
    story.content = .text(RichText("Laudo pericial"))
    edited = try await store.execute([.replaceBlock(story)], documentID: note.id, expectedRevision: edited.revision)
    #expect(try await store.search("hospital").isEmpty)
    #expect(try await store.search("peric").map(\.blockID) == [story.id])
    edited = try await store.undo(documentID: note.id, expectedRevision: edited.revision)
    #expect(try await store.search("hospital").map(\.documentID) == [note.id])
    edited = try await store.redo(documentID: note.id, expectedRevision: edited.revision)
    #expect(try await store.search("hospital").isEmpty)
    // Tables and captions are found too.
    let table = CanvasBlock(order: 1, layout: .init(mode: .absolute, frame: .init(x: 0, y: 100, width: 300, height: 90)),
                            content: .table(CanvasTable(rows: 1, columns: 1, width: 300)))
    guard case .table(var grid) = table.content else { return }
    grid.cells[0][0].text = RichText("Honorários")
    var filled = table; filled.content = .table(grid); filled.layout.frame.height = grid.height
    _ = try await store.execute([.insertBlock(filled)], documentID: other.id, expectedRevision: 0)
    #expect(try await store.search("honorarios").first?.kind == .table)
    // Not in the Lixeira; gone for good when the note is deleted. Kept across reopening.
    try await store.moveToTrash(other.id)
    #expect(try await store.search("honorarios").isEmpty)
    try await store.restoreFromTrash(other.id)
    try await store.close()
    store = try SQLiteStore(url: fixture.url)
    #expect(try await store.search("honorarios").count == 1)
    try await store.deleteDocument(note.id, expectedRevision: edited.revision)
    #expect(try await store.search("pericial").isEmpty)
    try await store.close()
}

@Test func searchIndexIsBuiltForNotesWrittenBeforeIt() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    var store = try SQLiteStore(url: fixture.url)
    _ = try await store.search("x")          // builds the (empty) index
    let note = try await store.create(CanvasDocument(title: "Antiga"))
    try await store.close()
    // As in a database from before search existed: no index, no version.
    let db = try SQLiteConnection(path: fixture.url.path)
    try db.execute("DELETE FROM search_text"); try db.execute("DELETE FROM search_state"); try db.close()
    store = try SQLiteStore(url: fixture.url)
    #expect(try await store.search("antiga").map(\.documentID) == [note.id])
    try await store.close()
}

@Test func backlinksFollowLinksAndTeiaCardsAcrossEditsAndRenames() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    let target = try await store.create(CanvasDocument(title: "Laudo"))
    let source = try await store.create(CanvasDocument(title: "Petição"))
    var web = CanvasDocument(title: "Teia", kind: .web)
    web.blocks = [CanvasBlock(layout: .init(mode: .absolute), content: .noteReference(.init(documentID: target.id)))]
    let teia = try await store.create(web)
    #expect(try await store.backlinks(to: target.id) == [teia.id])
    var text = CanvasBlock(order: 0, layout: .init(mode: .absolute), content: .text(RichText(runs: [
        TextRun("ver "), TextRun("Laudo", style: .init(link: NoteLinks.url(for: target.id))),
    ])))
    var edited = try await store.execute([.insertBlock(text)], documentID: source.id, expectedRevision: 0)
    #expect(Set(try await store.backlinks(to: target.id)) == [teia.id, source.id])
    // Renaming the cited note keeps the link (it names the note by its identifier).
    _ = try await store.execute([.rename("Laudo pericial")], documentID: target.id, expectedRevision: target.revision)
    #expect(Set(try await store.backlinks(to: target.id)) == [teia.id, source.id])
    // Removing the link removes the reference; undo brings it back.
    text.content = .text(RichText("ver laudo"))
    edited = try await store.execute([.replaceBlock(text)], documentID: source.id, expectedRevision: edited.revision)
    #expect(try await store.backlinks(to: target.id) == [teia.id])
    _ = try await store.undo(documentID: source.id, expectedRevision: edited.revision)
    #expect(Set(try await store.backlinks(to: target.id)) == [teia.id, source.id])
    // A Teia in the Lixeira does not count; deleted for good, its reference goes.
    try await store.moveToTrash(teia.id)
    #expect(try await store.backlinks(to: target.id) == [source.id])
    _ = try await store.emptyTrash()
    #expect(try await store.backlinks(to: target.id) == [source.id])
    try await store.close()
}

/// A stand-in for the embedding model: one axis per known word, so passages sharing words are close.
private func fakeVector(_ text: String) -> [Float] {
    let words = ["contrato", "aluguel", "hospital", "laudo", "receita", "bolo"]
    let lower = text.lowercased()
    return words.map { lower.contains($0) ? 1 : 0 } + [0.01]
}

private func indexAll(_ store: SQLiteStore, model: String = "fake") async throws -> Int {
    var embedded = 0
    while true {
        let work = try await store.semanticWork(model: model)
        if work.isEmpty { return embedded }
        for item in work {
            var vectors: [String: [Float]] = [:]
            for passage in item.missing { vectors[passage.hash] = fakeVector(passage.text); embedded += 1 }
            try await store.storeSemantic(item, vectors: vectors, model: model)
        }
    }
}

@Test func searchByMeaningKeepsVectorsOfUnchangedPassagesAndFollowsEdits() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    let rent = try await store.create(CanvasDocument(title: "Locação"))
    let cake = try await store.create(CanvasDocument(title: "Cozinha"))
    func story(_ text: String, y: Double = 0) -> CanvasBlock {
        var block = CanvasBlock(order: Int(y), layout: .init(mode: .absolute, frame: .init(x: 0, y: y, width: 300, height: 44)),
                                content: .text(RichText(text)))
        block.textFlowID = block.id
        return block
    }
    let first = story("Contrato de aluguel do apartamento"), second = story("Laudo do hospital", y: 100)
    var edited = try await store.execute([.insertBlock(first), .insertBlock(second)], documentID: rent.id, expectedRevision: 0)
    _ = try await store.execute([.insertBlock(story("Receita de bolo de cenoura"))], documentID: cake.id, expectedRevision: 0)
    #expect(try await indexAll(store) == 3)
    #expect(try await store.semanticProgress(model: "fake") == (2, 2))
    var hits = try await store.semanticSearch(fakeVector("aluguel"), model: "fake")
    #expect(hits.first?.documentID == rent.id && hits.first?.blockID == first.id)
    #expect(try await store.semanticSearch(fakeVector("bolo"), model: "fake").first?.documentID == cake.id)
    // Limited to chosen notes: only their passages, however far in meaning.
    #expect(try await store.semanticSearch(fakeVector("bolo"), model: "fake", in: [rent.id]).allSatisfy { $0.documentID == rent.id })
    #expect(try await store.semanticSearch(fakeVector("bolo"), model: "fake", in: [rent.id]).count == 2)
    // Editing one passage re-reads only that one.
    var changed = second; changed.content = .text(RichText("Receita médica do hospital"))
    edited = try await store.execute([.replaceBlock(changed)], documentID: rent.id, expectedRevision: edited.revision)
    #expect(try await store.semanticProgress(model: "fake") == (1, 2))
    #expect(try await indexAll(store) == 1)
    hits = try await store.semanticSearch(fakeVector("laudo"), model: "fake")
    #expect(!hits.contains { $0.text.contains("Laudo") })
    // Removed passages go; another model starts over; the Lixeira is left out.
    edited = try await store.execute([.removeSubtree(first.id)], documentID: rent.id, expectedRevision: edited.revision)
    #expect(try await indexAll(store) == 0)
    #expect(try await store.semanticSearch(fakeVector("contrato aluguel"), model: "fake").allSatisfy { $0.blockID != first.id })
    #expect(try await indexAll(store, model: "other") == 2)
    // Renaming changes what the model reads (the title goes with every passage).
    _ = try await store.execute([.rename("Aluguel")], documentID: rent.id, expectedRevision: edited.revision)
    #expect(try await indexAll(store, model: "other") == 1)
    #expect(try await store.semanticSearch(fakeVector("bolo"), model: "fake").isEmpty)
    try await store.moveToTrash(cake.id)
    #expect(try await store.semanticSearch(fakeVector("bolo"), model: "other").allSatisfy { $0.documentID != cake.id })
    #expect(try await store.semanticProgress(model: "other") == (1, 1))
    _ = try await store.emptyTrash()
    try await store.clearSemantic()
    #expect(try await store.semanticSearch(fakeVector("hospital"), model: "other").isEmpty)
    try await store.close()
    let db = try SQLiteConnection(path: fixture.url.path)
    #expect(try db.execute("SELECT COUNT(*) FROM semantic_documents").first?.first?.int == 0)
    #expect(try db.execute("PRAGMA foreign_key_check").isEmpty)
    try db.close()
}

@Test func searchIndexRowsAreNumberedByNoteAndBlockAndReplacedInPlace() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    var store = try SQLiteStore(url: fixture.url)
    _ = try await store.search("x")          // builds the (empty) index, so edits keep it up to date
    let note = try await store.create(CanvasDocument(title: "Contrato"))
    var story = CanvasBlock(order: 0, content: .text(RichText("locação do apartamento")))
    var edited = try await store.execute([.insertBlock(story)], documentID: note.id, expectedRevision: 0)
    func rows() throws -> [Int64] {
        let db = try SQLiteConnection(path: fixture.url.path); defer { try? db.close() }
        return try db.execute("SELECT rowid FROM search_text ORDER BY rowid").compactMap { $0.first?.int }
    }
    let title = SearchText.rowID(document: note.id, block: nil), text = SearchText.rowID(document: note.id, block: story.id)
    #expect(try rows() == [title, text].sorted())
    // Typing rewrites the same row; a text left empty and a title left blank give theirs up.
    for word in ["um", "dois", "três"] {
        story.content = .text(RichText("locação \(word)"))
        edited = try await store.execute([.replaceBlock(story)], documentID: note.id, expectedRevision: edited.revision)
    }
    #expect(try rows() == [title, text].sorted())
    #expect(try await store.search("tres").map(\.blockID) == [story.id])
    #expect(try await store.search("dois").isEmpty)
    story.content = .text(RichText("  "))
    edited = try await store.execute([.replaceBlock(story), .rename(" ")], documentID: note.id, expectedRevision: edited.revision)
    #expect(try rows().isEmpty)
    edited = try await store.undo(documentID: note.id, expectedRevision: edited.revision)
    #expect(try rows() == [title, text].sorted())
    try await store.close()

    // An index written by the version before (rows numbered as they came) is built again.
    let db = try SQLiteConnection(path: fixture.url.path)
    try db.execute("DELETE FROM search_text")
    try db.execute("INSERT INTO search_text(document_id, block_id, kind, text) VALUES (?, ?, 'text', 'sobra antiga')", [.text(note.id.uuidString), .text(story.id.uuidString)])
    try db.execute("INSERT OR REPLACE INTO search_state(key, value) VALUES ('version', 2)")
    try db.close()
    store = try SQLiteStore(url: fixture.url)
    #expect(try await store.search("sobra").isEmpty)
    #expect(try await store.search("tres").map(\.blockID) == [story.id])
    #expect(try rows() == [title, text].sorted())
    try await store.close()
}

@Test func assetsFollowedThroughHistoryMatchReplayingEveryState() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url, historyLimit: 20)
    func hash(_ letter: Character) -> String { String(repeating: String(letter), count: 64) }
    func same() async throws -> Set<String> {
        let followed = try await store.retainedAssetHashes(), replayed = try await store.retainedAssetHashesByReplay()
        #expect(followed == replayed)
        return followed
    }
    var note = try await store.create(.init(title: "Mídia"))
    var text = CanvasBlock(order: 0, content: .text(RichText("")))
    note = try await store.execute([.insertBlock(text)], documentID: note.id, expectedRevision: note.revision)
    #expect(try await same().isEmpty)
    // A picture with a derivative, then typing (edits that never touch the assets).
    var picture = CanvasBlock(order: 1, layout: .init(mode: .absolute), content: .image(.init(hash: hash("a"))))
    let asset = Asset(hash: hash("a"), mediaType: "image/png", byteCount: 10,
                      derivatives: [.init(role: "thumbnail", hash: hash("e"), mediaType: "image/jpeg", byteCount: 2)])
    note = try await store.execute([.registerAsset(asset), .insertBlock(picture)], documentID: note.id, expectedRevision: note.revision)
    for word in ["um", "um dois", "um dois três"] {
        text.content = .text(RichText(word))
        note = try await store.execute([.replaceBlock(text)], documentID: note.id, expectedRevision: note.revision, historyGroup: "typing")
    }
    #expect(try await same() == [hash("a"), hash("e")])
    // Replaced in the same position (the list keeps its length: the change is a splice of the hash).
    picture.content = .image(.init(hash: hash("b")))
    note = try await store.execute([.registerAsset(.init(hash: hash("b"), mediaType: "image/png", byteCount: 11)), .replaceBlock(picture), .unregisterAsset(hash("a"))],
                                   documentID: note.id, expectedRevision: note.revision)
    #expect(note.assets.map(\.hash) == [hash("b")])
    #expect(try await same() == [hash("a"), hash("b"), hash("e")])
    // A second one, removed again; then undone twice and a new branch.
    let video = CanvasBlock(order: 2, layout: .init(mode: .absolute), content: .video(.init(hash: hash("c"))))
    note = try await store.execute([.registerAsset(.init(hash: hash("c"), mediaType: "video/mp4", byteCount: 12)), .insertBlock(video)], documentID: note.id, expectedRevision: note.revision)
    note = try await store.execute([.removeSubtree(video.id), .unregisterAsset(hash("c"))], documentID: note.id, expectedRevision: note.revision)
    #expect(try await same() == [hash("a"), hash("b"), hash("c"), hash("e")])
    note = try await store.undo(documentID: note.id, expectedRevision: note.revision)
    note = try await store.undo(documentID: note.id, expectedRevision: note.revision)
    #expect(try await same() == [hash("a"), hash("b"), hash("c"), hash("e")])
    note = try await store.execute([.rename("Outro ramo")], documentID: note.id, expectedRevision: note.revision)
    #expect(try await same() == [hash("a"), hash("b"), hash("e")])
    // A second note is counted too, and one deleted for good is not.
    let other = try await store.create(.init(title: "Outra"))
    let sound = CanvasBlock(order: 0, layout: .init(mode: .absolute), content: .audio(.init(hash: hash("d"))))
    let filled = try await store.execute([.registerAsset(.init(hash: hash("d"), mediaType: "audio/mp4", byteCount: 13)), .insertBlock(sound)], documentID: other.id, expectedRevision: 0)
    #expect(try await same() == [hash("a"), hash("b"), hash("d"), hash("e")])
    try await store.deleteDocument(other.id, expectedRevision: filled.revision)
    #expect(try await same() == [hash("a"), hash("b"), hash("e")])
    try await store.close()
}

@Test func keptStatementsGiveFreshRowsAndSurviveSchemaChangesAndClosing() throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let db = try SQLiteConnection(path: fixture.url.path)
    try db.script("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT, bytes BLOB);")
    for (id, name) in [(1, "um"), (2, "dois"), (3, "três")] {
        try db.execute("INSERT INTO items VALUES (?, ?, ?)", [.integer(Int64(id)), .text(name), .blob(Data([UInt8(id), 0, 0, 0]))])
    }
    // The same statement, run again with other values, starts over each time.
    for (id, name) in [(2, "dois"), (3, "três"), (2, "dois"), (9, nil)] as [(Int, String?)] {
        let rows = try db.execute("SELECT name FROM items WHERE id = ?", [.integer(Int64(id))])
        if let name { if case .text(let found)? = rows.first?.first { #expect(found == name) } else { Issue.record("no row for \(id)") } }
        else { #expect(rows.isEmpty) }
    }
    #expect(throws: PersistenceError.self) { try db.execute("SELECT name FROM items WHERE id = ?", []) }
    // A failed statement is kept usable; a change of schema compiles it again by itself.
    #expect(throws: PersistenceError.self) { try db.execute("INSERT INTO items VALUES (?, ?, ?)", [.integer(1), .text("de novo"), .null]) }
    try db.execute("INSERT INTO items VALUES (?, ?, ?)", [.integer(4), .text("quatro"), .null])
    try db.script("ALTER TABLE items ADD COLUMN extra TEXT;")
    #expect(try db.execute("SELECT name FROM items WHERE id = ?", [.integer(4)]).count == 1)
    // Rows read in place, with other statements run meanwhile.
    var seen: [String] = [], total = 0
    try db.scan("SELECT id, name, bytes FROM items WHERE id <= ? ORDER BY id", [.integer(3)]) { row in
        seen.append(row.text(1) ?? "")
        total += row.withBlob(2) { Int($0.first ?? 0) }
        let count = try db.execute("SELECT COUNT(*) FROM items").first?.first?.int
        #expect(count == 4 && row.int(0) == Int64(seen.count))
    }
    #expect(seen == ["um", "dois", "três"] && total == 6)
    #expect(try db.execute("SELECT bytes FROM items WHERE id = 4").first.map { row in row[0].data == nil } == true)
    try db.close()
    #expect(throws: PersistenceError.self) { try db.execute("SELECT 1") }
}

@Test func jsonTextIsReadAsTheDecoderReadsIt() throws {
    struct Sample: Codable {
        var text: [String], integers: [Int64], doubles: [Double], flags: [Bool], nothing: String?, nested: [String: [String: [Int]]], empty: [String: String], list: [[Double]]
    }
    let sample = Sample(
        text: ["", "simples", "aspas \" barra \\ e / inclinada", "linha\nnova\ttab\r\u{8}\u{c}", "nulo \0 e controle \u{1}\u{1f}\u{7f}", "Olá 👨‍👩‍👧‍👦 e\u{301} 漢字 🇧🇷",
               "\u{2028}\u{2029}\u{feff}", "عربى עברית", String(repeating: "longo ", count: 400) + "\n" + String(repeating: "\"x\"\n", count: 300)],
        integers: [0, 1, -1, 42, Int64.max, Int64.min, 9_007_199_254_740_993],
        doubles: [0, -0.0, 0.1, 0.30000000000000004, -12.5, 595.2756, 1e-7, 1.5e300, 123_456_789.125, 1_000_000_000_000_000, .greatestFiniteMagnitude, .leastNonzeroMagnitude, 18, 44.0],
        flags: [true, false], nothing: nil, nested: ["a": ["b": [1, 2, 3], "c": []], "d": [:]], empty: [:], list: [[], [1.5], [2, 3]])
    let encoders: [JSONEncoder] = [JSONEncoder(), JSONEncoder(), JSONEncoder()]
    encoders[1].outputFormatting = [.prettyPrinted, .sortedKeys]
    encoders[2].outputFormatting = [.withoutEscapingSlashes]
    var documents: [CanvasDocument] = [multimediaDocument(), CanvasDocument(title: "vazia")]
    var styled = CanvasDocument(title: "Estilos \"e\" páginas", defaultStyle: .init(fontSize: 18))
    styled.canvas.margins = .word
    styled.blocks = [CanvasBlock(order: 0, layout: .init(mode: .absolute, frame: .init(x: 85.03937, y: 70.866142, width: 425.19685, height: 44)),
                                 content: .text(RichText(runs: [TextRun("um\n", style: .init(bold: true, link: "https://exemplo.com/a?b=c&d=e")), TextRun("dois", style: .init(italic: true))])))]
    documents.append(styled)
    for encoder in encoders {
        var texts = [try encoder.encode(sample)]
        for document in documents { texts.append(try encoder.encode(document)); texts.append(try encoder.encode(document.blocks)) }
        for data in texts {
            let read = try JSONText.parse(data), decoded = try JSONDecoder().decode(JSONValue.self, from: data)
            #expect(read == decoded)
        }
    }
    #expect(try JSONValue.of(sample) == JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(sample)))
    // Escapes an encoder may or may not use.
    #expect(try JSONText.parse(Data(#"["\u00e9\ud83d\ude00\/\u0000", -0, 1E2, 2.50, {"a" : null} ]"#.utf8))
            == .array([.string("é😀/\0"), .integer(0), .number(100), .number(2.5), .object(["a": .null])]))
    // What is not JSON is refused (the decoder is then the one that reads, or refuses, it).
    for bad in ["", " ", "{", "[1,]", #"{"a":}"#, #"{"a" 1}"#, #"{a:1}"#, "01", "1.", "-", "1e", ".5", #""abc"#, #""\x""#, "nul", "tru", #""\ud800""#, #""\ud800\u0041""#,
                #""\udc00""#, "\"a\u{1}b\"", "1 2", "[1] x", #"{"a":1,}"#, "[", "\"\\u12\""] {
        #expect(throws: JSONText.Malformed.self, "\(bad)") { try JSONText.parse(Data(bad.utf8)) }
    }
    #expect(throws: JSONText.Malformed.self) { try JSONText.parse(Data([0x22, 0xC3, 0x28, 0x22])) }          // "Ã(" cut short: not UTF-8
    #expect(throws: JSONText.Malformed.self) { try JSONText.parse(Data([0x22, 0xF0, 0x9F, 0x98, 0x22])) }    // an emoji missing its last byte
    #expect(throws: JSONText.Malformed.self) { try JSONText.parse(Data(String(repeating: "[", count: 300).utf8)) }
}

@Test func searchAnyFindsPassagesByAnyWordOfAQuestion() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    let note = try await store.create(CanvasDocument(title: "Apartamento"))
    var story = CanvasBlock(order: 0, layout: .init(mode: .absolute, frame: .init(x: 0, y: 0, width: 300, height: 44)),
                            content: .text(RichText("O contrato de locação vence em março de 2027.")))
    story.textFlowID = story.id
    _ = try await store.execute([.insertBlock(story)], documentID: note.id, expectedRevision: 0)
    // Every word together finds nothing; any of them finds the passage.
    let words = AssistantPrompts.keywords("Quando vence o contrato do apartamento da praia?")
    #expect(try await store.search(words.joined(separator: " ")).isEmpty)
    let hits = try await store.searchAny(words)
    #expect(hits.contains { $0.blockID == story.id })
    #expect(try await store.searchAny([]).isEmpty)
    try await store.close()
}

@Test func notesFromTheCloudArePutInAsTheyAre() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    var document = CanvasDocument(title: "Da nuvem")
    document.blocks = [CanvasBlock(layout: .init(mode: .absolute), content: .text(RichText("primeira")))]
    document.revision = 7
    let folder = UUID()
    try await store.putFolder(id: folder, name: "Trabalho", createdAt: Date(timeIntervalSince1970: 1000))
    try await store.put(document, folder: folder, trashedAt: nil)
    #expect(try await store.load(document.id) == document)
    #expect(try await store.listDocuments().first?.folderID == folder)
    // Edited here, then replaced by a newer version from the cloud: the history goes.
    let edited = try await store.execute([.rename("editada")], documentID: document.id, expectedRevision: 7)
    #expect(try await store.historyState(documentID: document.id).canUndo)
    var newer = document
    newer.revision = 3
    newer.blocks[0].content = .text(RichText("segunda"))
    try await store.put(newer, folder: UUID(), trashedAt: nil)
    #expect(try await store.load(document.id) == newer)
    #expect(edited.revision == 8)
    #expect(try await !store.historyState(documentID: document.id).canUndo)
    #expect(try await store.search("segunda").count == 1)
    #expect(try await store.search("primeira").isEmpty)
    try await store.put(newer, folder: nil, trashedAt: Date(timeIntervalSince1970: 5000))
    let summary = try #require(try await store.listDocuments().first)
    #expect(summary.folderID == nil && summary.trashedAt == Date(timeIntervalSince1970: 5000))
    try await store.putFolder(id: folder, name: "Outro nome", createdAt: Date())
    #expect(try await store.listFolders().map(\.name) == ["Outro nome"])
}

@Test func backupIsAWholeCompactCopy() async throws {
    let fixture = try DatabaseFixture(); defer { fixture.clean() }
    let store = try SQLiteStore(url: fixture.url)
    let document = multimediaDocument()
    try await store.create(document)
    let folder = try await store.createFolder(named: "Contratos")
    try await store.moveDocument(document.id, to: folder.id)
    let copy = fixture.directory.appendingPathComponent("cópia 'um'.sqlite")
    try await store.backup(to: copy)
    await #expect(throws: (any Error).self) { try await store.backup(to: copy) }
    try await store.close()
    let restored = try SQLiteStore(url: copy)
    #expect(try await restored.load(document.id) == document)
    #expect(try await restored.listDocuments().first?.folderID == folder.id)
    #expect(try await restored.listFolders().map(\.name) == ["Contratos"])
    try await restored.close()
}
