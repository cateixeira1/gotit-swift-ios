import Foundation
import GotItDomain

public struct DocumentSummary: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let title: String
    public let revision: Int64
    public let updatedAt: Date
    public let createdAt: Date
    public let kind: DocumentKind
    /// When it went to the Lixeira; nil for documents in use.
    public let trashedAt: Date?
    public var isTrashed: Bool { trashedAt != nil }
    /// The folder it is filed in; nil at the top level.
    public var folderID: UUID? = nil
}

/// A place in a note where the words searched for appear.
public struct SearchHit: Equatable, Sendable {
    public let documentID: UUID
    /// The block holding them; nil when it is the note's title.
    public let blockID: UUID?
    public let kind: SearchText.Kind
    /// A short excerpt; the words found are between `SearchHit.markStart` and `markEnd`.
    public let snippet: String
    public static let markStart: Character = "\u{2}", markEnd: Character = "\u{3}"
    public init(documentID: UUID, blockID: UUID?, kind: SearchText.Kind, snippet: String) {
        self.documentID = documentID; self.blockID = blockID; self.kind = kind; self.snippet = snippet
    }
}

/// A note to read (again) for the search by meaning: the passages whose vectors are missing.
public struct SemanticWork: Sendable {
    public let documentID: UUID
    public let revision: Int64
    public let title: String
    /// Every passage of this revision (the others are dropped when the work is stored).
    public let passages: [SemanticChunks.Chunk]
    /// The passages without a vector for this text.
    public let missing: [SemanticChunks.Chunk]
}

/// A passage close in meaning to what was searched.
public struct SemanticHit: Equatable, Sendable {
    public let documentID: UUID
    public let blockID: UUID
    public let text: String
    /// Cosine similarity, −1…1.
    public let score: Float
}

/// A folder of notes and Teias, possibly inside another one.
public struct Folder: Equatable, Sendable, Identifiable {
    public let id: UUID
    public var name: String
    public var parentID: UUID?
    public let createdAt: Date
    public init(id: UUID = UUID(), name: String, parentID: UUID? = nil, createdAt: Date = Date()) {
        self.id = id; self.name = name; self.parentID = parentID; self.createdAt = createdAt
    }

    /// Names are trimmed, not empty and at most 120 characters.
    public static func validName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DocumentError.invalid("Dê um nome à pasta.") }
        guard trimmed.count <= 120 else { throw DocumentError.invalid("O nome da pasta pode ter até 120 caracteres.") }
        return trimmed
    }

    /// The generic name for a folder made without one: "Pasta N", N one more than the highest
    /// number already used in a generic name ("Pasta 3" when "Pasta 1" and "Pasta 2" exist, also
    /// after "Pasta 1" was renamed; "Pasta 1" when there is none). Case and accents do not matter.
    public static func genericName(after names: [String]) -> String {
        let highest = names.compactMap { name -> Int? in
            let words = name.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ", omittingEmptySubsequences: true)
            guard words.count == 2, words[0].compare("pasta", options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame,
                  words[1].allSatisfy(\.isASCII), let number = Int(words[1]), number >= 0 else { return nil }
            return number
        }.max() ?? 0
        return "Pasta \(highest + 1)"
    }
}

/// Offline document repository. No async suspension occurs inside a database transaction.
public actor SQLiteStore {
    private let db: SQLiteConnection
    /// The database file (for the backup's second connection).
    private let path: String
    private let historyLimit: Int
    private let historyByteLimit: Int
    private var cachedDocument: CanvasDocument?
    /// Whether the search index matches the notes (checked once, built if needed).
    private var searchReady = false
    /// One decoder and one encoder for the whole store (every row read or written uses them).
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()
    /// Seals the rows when the library is in the vault.
    private let seal: RowSeal

    /// Use an app-owned Application Support URL. Parent directory must already exist.
    /// History keeps at most `historyLimit` groups and about `historyByteLimit` bytes of deltas per document.
    /// With `sealer`, the library must be in that vault (`convert`); without it, outside any vault.
    public init(url: URL, historyLimit: Int = 50, historyByteLimit: Int = 32 * 1024 * 1024, sealer: RecordSealer? = nil) throws {
        guard url.isFileURL, !url.path.utf8.contains(0), historyLimit > 0, historyByteLimit > 0 else {
            throw DocumentError.invalid("Expected a file URL and positive history limits")
        }
        let db = try SQLiteConnection(path: url.path)
        try MigrationManager.migrate(db)
        switch (try VaultedLibrary.vaultID(db), sealer) {
        case (nil, nil): break
        case (nil, _?): try? db.close(); throw VaultedLibraryError.notSealed
        case (_?, nil): try? db.close(); throw VaultedLibraryError.locked
        case (let stored?, let sealer?):
            guard stored == sealer.vaultID else { try? db.close(); throw VaultedLibraryError.otherVault }
            do { try VaultedLibrary.keyAssets(db, sealer: sealer) } catch { try? db.close(); throw error }     // A-5, once
            try VaultedLibrary.useMemoryIndexes(db)
        }
        self.db = db
        self.path = url.path
        self.seal = RowSeal(sealer: sealer)
        self.historyLimit = historyLimit
        self.historyByteLimit = historyByteLimit
    }

    public func close() throws { try db.close() }

    /// A compact copy of the whole library (sealed rows stay sealed) in a new file: the backup's database.
    public func backup(to url: URL) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else { throw PersistenceError.corruptData("A cópia já existe.") }
        // From a second connection: in the vault this one has TEMP tables and indexes with the same names as
        // the file's, and VACUUM INTO, re-creating the file's schema here, ran into them.
        let copy = try SQLiteConnection(path: path)
        defer { try? copy.close() }
        try copy.script("VACUUM INTO '\(url.path.replacingOccurrences(of: "'", with: "''"))'")
    }

    /// A database from elsewhere (a backup someone else could have changed), checked before it is used:
    /// SQLite's own check of the file, then how many documents and folders it holds (the same limits as the
    /// restore of Got It! for Windows). Throws `corruptData` with the reason.
    public static func inspect(at url: URL, maxDocuments: Int = 100_000, maxFolders: Int = 10_000) throws {
        let db = try SQLiteConnection(path: url.path)
        defer { try? db.close() }
        try db.execute("PRAGMA trusted_schema = OFF")
        guard case .text(let check)? = try db.execute("PRAGMA quick_check").first?.first, check == "ok" else {
            throw PersistenceError.corruptData("o SQLite recusou o arquivo")
        }
        try MigrationManager.migrate(db)
        let documents = try db.execute("SELECT count(*) FROM documents").first?.first?.int ?? 0
        let folders = try db.execute("SELECT count(*) FROM folders").first?.first?.int ?? 0
        guard documents <= maxDocuments, folders <= maxFolders else {
            throw PersistenceError.corruptData("documentos ou pastas demais para uma cópia do Got It!")
        }
    }

    /// The vault the library at `url` is sealed with; nil when it is outside the vault.
    public static func vaultID(at url: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let db = try SQLiteConnection(path: url.path)
        defer { try? db.close() }
        try MigrationManager.migrate(db)
        return try VaultedLibrary.vaultID(db)
    }

    /// Puts the library at `url` in a vault, takes it out (`to` nil) or moves it to another one.
    /// No store may have it open. The search index and the search by meaning start again.
    public static func convert(url: URL, from old: RecordSealer?, to new: RecordSealer?) throws {
        let db = try SQLiteConnection(path: url.path)
        defer { try? db.close() }
        try MigrationManager.migrate(db)
        try VaultedLibrary.convert(db, from: old, to: new)
    }

    @discardableResult
    public func create(_ document: CanvasDocument) throws -> CanvasDocument {
        cachedDocument = nil
        guard document.revision == 0 else { throw DocumentError.invalid("New documents start at revision zero") }
        try DocumentValidator.validate(document)
        return try db.transaction {
            try db.execute("INSERT INTO documents(id, metadata, revision) VALUES (?, ?, ?)",
                           [.text(document.id.uuidString), try seal.put(try metadata(document), RowSeal.document(document.id.uuidString)), .integer(document.revision)])
            try writeContents(document)
            try index(from: nil, to: document)
            return document
        }
    }

    /// A note received from elsewhere (the cloud folder), put in as it is: revision and dates
    /// included, filed in `folder` (when it exists here) and in the Lixeira or not. A note with the
    /// same id is replaced; its undo history goes, since it described the version replaced.
    public func put(_ document: CanvasDocument, folder: UUID?, trashedAt: Date?) throws {
        cachedDocument = nil
        try DocumentValidator.validate(document)
        let key = SQLValue.text(document.id.uuidString)
        try db.transaction {
            if try db.execute("SELECT 1 FROM documents WHERE id = ?", [key]).isEmpty {
                try db.execute("INSERT INTO documents(id, metadata, revision) VALUES (?, ?, ?)",
                               [key, try seal.put(try metadata(document), RowSeal.document(document.id.uuidString)), .integer(document.revision)])
                try writeContents(document)
                try index(from: nil, to: document)
            } else {
                let previous = try readDocument(document.id)
                try db.execute("DELETE FROM history WHERE document_id = ?", [key])
                try writeContents(document, previous: previous)
                try index(from: previous, to: document)
            }
            if let folder, try !db.execute("SELECT 1 FROM folders WHERE id = ?", [.text(folder.uuidString)]).isEmpty {
                try db.execute("INSERT OR REPLACE INTO document_folders(document_id, folder_id) VALUES (?, ?)", [key, .text(folder.uuidString)])
            } else {
                try db.execute("DELETE FROM document_folders WHERE document_id = ?", [key])
            }
            if let trashedAt {
                try db.execute("INSERT OR REPLACE INTO trash(document_id, trashed_at) VALUES (?, ?)", [key, .integer(Int64((trashedAt.timeIntervalSince1970 * 1000).rounded()))])
            } else {
                try db.execute("DELETE FROM trash WHERE document_id = ?", [key])
            }
        }
    }

    public func load(_ id: UUID) throws -> CanvasDocument {
        let document = try db.transaction(write: false) { try readDocument(id) }
        cachedDocument = document
        return document
    }

    public func listDocuments() throws -> [DocumentSummary] {
        try db.execute("""
            SELECT documents.metadata, trash.trashed_at, document_folders.folder_id, documents.id FROM documents
            LEFT JOIN trash ON trash.document_id = documents.id LEFT JOIN document_folders ON document_folders.document_id = documents.id
            ORDER BY documents.id
            """).map { row in
            guard case .text(let key) = row[3] else { throw PersistenceError.corruptData("Invalid document ID") }
            let document: CanvasDocument = try decode(row[0], RowSeal.document(key))
            // Milliseconds since 1970; NULL when the document is not in the Lixeira.
            let trashedAt = row[1].int.map { Date(timeIntervalSince1970: Double($0) / 1000) }
            var folder: UUID?
            if case .text(let id) = row[2] { folder = UUID(uuidString: id) }
            return DocumentSummary(id: document.id, title: document.title, revision: document.revision, updatedAt: document.updatedAt,
                                   createdAt: document.createdAt, kind: document.kind, trashedAt: trashedAt, folderID: folder)
        }.sorted { $0.updatedAt == $1.updatedAt ? $0.id.uuidString < $1.id.uuidString : $0.updatedAt > $1.updatedAt }
    }

    /// The revision is checked while holding SQLite's write lock, including across connections.
    @discardableResult
    public func execute(_ commands: [DocumentCommand], documentID: UUID, expectedRevision: Int64, historyGroup: String? = nil, operationID: UUID? = nil) throws -> CanvasDocument {
        let saved = try db.transaction {
            if let operationID, let receipt = try db.execute("SELECT document_id, expected_revision, commands FROM edit_receipts WHERE id = ?", [.text(operationID.uuidString)]).first {
                guard case .text(let owner) = receipt[0], owner == documentID.uuidString, receipt[1].int == expectedRevision,
                      let bytes = try? seal.take(receipt[2], RowSeal.receipt(operationID.uuidString)), try JSONDecoder().decode([DocumentCommand].self, from: bytes) == commands else {
                    throw DocumentError.invalid("Operation ID reused with different contents")
                }
                return try readDocument(documentID)
            }
            let before = try readDocument(documentID)
            try checkRevision(before, expected: expectedRevision)
            var after = try CommandEngine.applying(commands, to: before)
            try advance(&after, from: before)
            try writeContents(after, previous: before)
            try index(from: before, to: after)
            try HistoryStore.record(db, seal: seal, before: before, after: after, commands: commands, limit: historyLimit, byteLimit: historyByteLimit, group: historyGroup)
            if let operationID {
                try db.execute("INSERT INTO edit_receipts VALUES (?, ?, ?, ?)", [.text(operationID.uuidString), .text(documentID.uuidString), .integer(expectedRevision), try seal.put(try JSONEncoder().encode(commands), RowSeal.receipt(operationID.uuidString))])
            }
            return after
        }
        cachedDocument = saved
        return saved
    }

    /// Acknowledge only after the host has durably removed this entry from its journal.
    public func acknowledgeOperation(_ id: UUID) throws {
        try db.execute("DELETE FROM edit_receipts WHERE id = ?", [.text(id.uuidString)])
    }

    /// Several acknowledgements in one transaction.
    public func acknowledgeOperations(_ ids: [UUID]) throws {
        guard !ids.isEmpty else { return }
        try db.transaction {
            for id in ids { try db.execute("DELETE FROM edit_receipts WHERE id = ?", [.text(id.uuidString)]) }
        }
    }

    @discardableResult
    public func undo(documentID: UUID, expectedRevision: Int64) throws -> CanvasDocument {
        try restore(documentID, expectedRevision: expectedRevision, undo: true)
    }

    @discardableResult
    public func redo(documentID: UUID, expectedRevision: Int64) throws -> CanvasDocument {
        try restore(documentID, expectedRevision: expectedRevision, undo: false)
    }

    public func historyState(documentID: UUID) throws -> HistoryState {
        try db.transaction(write: false) { try HistoryStore.state(db, id: documentID) }
    }

    /// Run while the asset writer is idle. Both sides of retained undo/redo are roots.
    ///
    /// Only each note's list of assets is followed through its history: an edit that does not
    /// touch the list (typing, moving, formatting — nearly all of them) is skipped. Building every
    /// earlier and later state of every note whole, as `retainedAssetHashesByReplay` does, encoded
    /// and decoded each note twice per history entry, every few minutes. A note whose history
    /// cannot be followed this way is replayed whole, so the answer is the same.
    public func retainedAssetHashes() throws -> Set<String> {
        try db.transaction(write: false) {
            var hashes: Set<String> = []
            for row in try db.execute("SELECT id FROM documents ORDER BY id") {
                guard case .text(let value) = row[0], let id = UUID(uuidString: value) else { throw PersistenceError.corruptData("Invalid document ID") }
                if let followed = try? assetHashesFollowingHistory(id) { hashes.formUnion(followed) }
                else { hashes.formUnion(try assetHashesReplayingHistory(id)) }
            }
            return hashes
        }
    }

    /// The same answer by building every state the history can reach. Kept as the fallback for
    /// `retainedAssetHashes` and as the reference its tests compare it with.
    func retainedAssetHashesByReplay() throws -> Set<String> {
        try db.transaction(write: false) {
            var hashes: Set<String> = []
            for row in try db.execute("SELECT id FROM documents ORDER BY id") {
                guard case .text(let value) = row[0], let id = UUID(uuidString: value) else { throw PersistenceError.corruptData("Invalid document ID") }
                hashes.formUnion(try assetHashesReplayingHistory(id))
            }
            return hashes
        }
    }

    private func assetHashesFollowingHistory(_ id: UUID) throws -> Set<String> {
        let key = SQLValue.text(id.uuidString)
        let assets = try readAssets(key)
        var hashes: Set<String> = []
        for asset in assets { hashes.insert(asset.hash); hashes.formUnion(asset.derivatives.map(\.hash)) }
        let rows = try db.execute("SELECT sequence, before_snapshot, after_snapshot FROM history WHERE document_id = ? ORDER BY sequence", [key])
        guard !rows.isEmpty else { return hashes }
        let cursor = try HistoryStore.cursor(db, id: id)
        let current = try JSONValue.of(assets)
        func follow(_ row: [SQLValue], _ column: Int, from state: JSONValue) throws -> JSONValue {
            let data = try seal.take(row[column], RowSeal.history(column == 1 ? "before_snapshot" : "after_snapshot", id.uuidString, row[0].int ?? 0))
            guard let next = try decoder.decode(DocumentDelta.self, from: data).applying(toAssets: state),
                  let found = DocumentDelta.assetHashes(in: next) else { throw PersistenceError.corruptData("Delta cannot be followed by its assets") }
            hashes.formUnion(found)
            return next
        }
        var state = current
        for row in rows.reversed() where (row[0].int ?? 0) <= cursor { state = try follow(row, 1, from: state) }
        state = current
        for row in rows where (row[0].int ?? 0) > cursor { state = try follow(row, 2, from: state) }
        return hashes
    }

    private func assetHashesReplayingHistory(_ id: UUID) throws -> Set<String> {
        var hashes: Set<String> = []
        func retain(_ d: CanvasDocument) {
            for asset in d.assets { hashes.insert(asset.hash); hashes.formUnion(asset.derivatives.map(\.hash)) }
        }
        let current = try readDocument(id)
        retain(current)
        let cursor = try HistoryStore.cursor(db, id: id)
        let rows = try db.execute("SELECT sequence, before_snapshot, after_snapshot FROM history WHERE document_id = ? ORDER BY sequence", [.text(id.uuidString)])
        var state = current
        for row in rows.reversed() where (row[0].int ?? 0) <= cursor {
            let data = try seal.take(row[1], RowSeal.history("before_snapshot", id.uuidString, row[0].int ?? 0))
            state = try decoder.decode(DocumentDelta.self, from: data).applying(to: state); retain(state)
        }
        state = current
        for row in rows where (row[0].int ?? 0) > cursor {
            let data = try seal.take(row[2], RowSeal.history("after_snapshot", id.uuidString, row[0].int ?? 0))
            state = try decoder.decode(DocumentDelta.self, from: data).applying(to: state); retain(state)
        }
        return hashes
    }

    /// Explicit permanent deletion, including its history. Ordinary block deletion is undoable.
    public func deleteDocument(_ id: UUID, expectedRevision: Int64) throws {
        try db.transaction {
            try checkRevision(readDocument(id), expected: expectedRevision)
            try db.execute("DELETE FROM search_text WHERE document_id = ?", [.text(id.uuidString)])
            // Inside the vault these live in memory, where nothing deletes them with the note.
            try db.execute("DELETE FROM note_links WHERE source_id = ?", [.text(id.uuidString)])
            try db.execute("DELETE FROM semantic_chunks WHERE document_id = ?", [.text(id.uuidString)])
            try db.execute("DELETE FROM semantic_documents WHERE document_id = ?", [.text(id.uuidString)])
            try db.execute("DELETE FROM documents WHERE id = ?", [.text(id.uuidString)])
        }
        if cachedDocument?.id == id { cachedDocument = nil }
    }

    /// Moves a note or Teia to the Lixeira. Its contents and history stay as they are, so
    /// restoring it brings back exactly what was there (undo included).
    public func moveToTrash(_ id: UUID, at date: Date = Date()) throws {
        try db.transaction {
            _ = try readHeader(id)
            try db.execute("INSERT OR REPLACE INTO trash(document_id, trashed_at) VALUES (?, ?)", [.text(id.uuidString), .integer(Int64((date.timeIntervalSince1970 * 1000).rounded()))])
        }
    }

    public func restoreFromTrash(_ id: UUID) throws {
        try db.transaction {
            _ = try readHeader(id)
            try db.execute("DELETE FROM trash WHERE document_id = ?", [.text(id.uuidString)])
        }
    }

    /// Deletes for good everything in the Lixeira; returns how many documents went.
    @discardableResult
    public func emptyTrash() throws -> Int {
        let count = try db.transaction {
            let ids = try db.execute("SELECT document_id FROM trash")
            try db.execute("DELETE FROM search_text WHERE document_id IN (SELECT document_id FROM trash)")
            try db.execute("DELETE FROM note_links WHERE source_id IN (SELECT document_id FROM trash)")
            try db.execute("DELETE FROM semantic_chunks WHERE document_id IN (SELECT document_id FROM trash)")
            try db.execute("DELETE FROM semantic_documents WHERE document_id IN (SELECT document_id FROM trash)")
            try db.execute("DELETE FROM documents WHERE id IN (SELECT document_id FROM trash)")
            return ids.count
        }
        cachedDocument = nil
        return count
    }

    // MARK: Search

    /// Notes (not in the Lixeira) where every word typed appears, best matches first; at most one
    /// hit per block. Accents and case are ignored; each word may be the start of a longer one.
    public func search(_ input: String, limit: Int = 60) throws -> [SearchHit] {
        guard let query = SearchText.query(input) else { return [] }
        try ensureSearchIndex()
        let rows = try db.execute("""
            SELECT document_id, block_id, kind, snippet(search_text, 3, char(2), char(3), '…', 12) FROM search_text
            WHERE search_text MATCH ? AND document_id NOT IN (SELECT document_id FROM trash)
            ORDER BY bm25(search_text) LIMIT ?
            """, [.text(query), .integer(Int64(max(1, limit)))])
        return rows.compactMap { row in
            guard case .text(let document) = row[0], let id = UUID(uuidString: document), case .text(let kind) = row[2],
                  let kind = SearchText.Kind(rawValue: kind), case .text(let snippet) = row[3] else { return nil }
            var block: UUID?
            if case .text(let value) = row[1] { block = UUID(uuidString: value) }
            return SearchHit(documentID: id, blockID: block, kind: kind, snippet: snippet)
        }
    }

    /// Blocks where any of `words` appears (for the assistant to find passages of a question in
    /// plain language when the search by meaning is off), best first.
    public func searchAny(_ words: [String], limit: Int = 20) throws -> [SearchHit] {
        guard let query = SearchText.anyQuery(words) else { return [] }
        try ensureSearchIndex()
        let rows = try db.execute("""
            SELECT document_id, block_id, kind, snippet(search_text, 3, char(2), char(3), '…', 14) FROM search_text
            WHERE search_text MATCH ? AND document_id NOT IN (SELECT document_id FROM trash)
            ORDER BY bm25(search_text) LIMIT ?
            """, [.text(query), .integer(Int64(max(1, limit)))])
        return rows.compactMap { row in
            guard case .text(let document) = row[0], let id = UUID(uuidString: document), case .text(let kind) = row[2],
                  let kind = SearchText.Kind(rawValue: kind), case .text(let snippet) = row[3] else { return nil }
            var block: UUID?
            if case .text(let value) = row[1] { block = UUID(uuidString: value) }
            return SearchHit(documentID: id, blockID: block, kind: kind, snippet: snippet)
        }
    }

    /// Builds the index from every note when it was never built or was built by an older version.
    public func ensureSearchIndex() throws {
        guard !searchReady else { return }
        let built = try db.execute("SELECT value FROM search_state WHERE key = 'version'").first?.first?.int
        if built != Int64(SearchText.indexVersion) {
            try db.transaction {
                try db.execute("DELETE FROM search_text")
                try db.execute("DELETE FROM note_links")
                for row in try db.execute("SELECT id FROM documents") {
                    guard case .text(let value) = row[0], let id = UUID(uuidString: value) else { continue }
                    let document = try readDocument(id)
                    try write(SearchText.entries(document), documentID: id)
                    try link(id, adding: NoteLinks.targets(in: document), removing: [])
                }
                try db.execute("INSERT OR REPLACE INTO search_state(key, value) VALUES ('version', ?)", [.integer(Int64(SearchText.indexVersion))])
            }
        }
        searchReady = true
    }

    /// Only the blocks whose searchable text changed are rewritten. Before the index is built
    /// (first use, older version) nothing is written: building it reads every note anyway.
    private func index(from old: CanvasDocument?, to new: CanvasDocument) throws {
        if !searchReady {
            let built = try db.execute("SELECT value FROM search_state WHERE key = 'version'").first?.first?.int
            guard built == Int64(SearchText.indexVersion) else { return }
        }
        let change = SearchText.changes(from: old, to: new)
        // Each entry is found by its own row number. Asking the index for "the row of this note
        // and block" instead makes it read every row it has: with 20 000 blocks in the library
        // that was about 12 ms per keystroke, against 0.03 ms by row number.
        let rewritten = Set(change.written.map(\.blockID))
        for block in change.removed where !rewritten.contains(block) {
            try db.execute("DELETE FROM search_text WHERE rowid = ?", [.integer(SearchText.rowID(document: new.id, block: block))])
        }
        try write(change.written, documentID: new.id)
        let before = old.map(NoteLinks.targets) ?? [], after = NoteLinks.targets(in: new)
        if before != after { try link(new.id, adding: after.subtracting(before), removing: before.subtracting(after)) }
    }

    private func link(_ source: UUID, adding: Set<UUID>, removing: Set<UUID>) throws {
        for target in removing {
            try db.execute("DELETE FROM note_links WHERE source_id = ? AND target_id = ?", [.text(source.uuidString), .text(target.uuidString)])
        }
        for target in adding {
            try db.execute("INSERT OR IGNORE INTO note_links(source_id, target_id) VALUES (?, ?)", [.text(source.uuidString), .text(target.uuidString)])
        }
    }

    /// Notes and Teias (not in the Lixeira) that point to `id`: links in their text, Teia cards.
    public func backlinks(to id: UUID) throws -> [UUID] {
        try ensureSearchIndex()
        return try db.execute("""
            SELECT source_id FROM note_links WHERE target_id = ? AND source_id NOT IN (SELECT document_id FROM trash) ORDER BY source_id
            """, [.text(id.uuidString)]).compactMap { row in
            if case .text(let value) = row[0] { return UUID(uuidString: value) }; return nil
        }
    }

    private func write(_ entries: [SearchText.Entry], documentID: UUID) throws {
        for entry in entries {
            // REPLACE: the entry's row number is its identity, so writing it again takes the old one's place.
            try db.execute("INSERT OR REPLACE INTO search_text(rowid, document_id, block_id, kind, text) VALUES (?, ?, ?, ?, ?)",
                           [.integer(SearchText.rowID(document: documentID, block: entry.blockID)), .text(documentID.uuidString),
                            entry.blockID.map { SQLValue.text($0.uuidString) } ?? .null, .text(entry.kind.rawValue), .text(entry.text)])
        }
    }

    // MARK: Search by meaning

    /// Up to `limit` notes (not in the Lixeira) whose vectors are missing or older than the note,
    /// or made by another model.
    public func semanticWork(model: String, limit: Int = 8) throws -> [SemanticWork] {
        let rows = try db.execute("""
            SELECT documents.id, semantic_documents.model FROM documents
            LEFT JOIN semantic_documents ON semantic_documents.document_id = documents.id
            WHERE documents.id NOT IN (SELECT document_id FROM trash)
              AND (semantic_documents.document_id IS NULL OR semantic_documents.model != ?1
                   OR semantic_documents.revision != \(Self.revisionSQL))
            ORDER BY documents.id LIMIT ?2
            """, [.text(model), .integer(Int64(max(1, limit)))])
        return try rows.compactMap { row -> SemanticWork? in
            guard case .text(let value) = row[0], let id = UUID(uuidString: value) else { return nil }
            var sameModel = false
            if case .text(let stored) = row[1] { sameModel = stored == model }
            let document = try readDocument(id)
            // The title goes into what the model reads, so a new title means new vectors.
            let passages = SemanticChunks.chunks(document).map { passage -> SemanticChunks.Chunk in
                var passage = passage
                passage.hash = SemanticChunks.hash(SemanticChunks.documentPrompt(title: document.title, text: passage.text))
                return passage
            }
            var kept: Set<String> = []
            if sameModel {
                for stored in try db.execute("SELECT block_id, chunk, text_hash FROM semantic_chunks WHERE document_id = ?", [.text(value)]) {
                    if case .text(let block) = stored[0], case .text(let hash) = stored[2] { kept.insert("\(block)#\(stored[1].int ?? -1)#\(hash)") }
                }
            }
            let missing = passages.filter { !kept.contains("\($0.blockID.uuidString)#\($0.index)#\($0.hash)") }
            return SemanticWork(documentID: id, revision: document.revision, title: document.title, passages: passages, missing: missing)
        }
    }

    /// The revision of a document, for comparing in SQL (kept beside its sealed metadata).
    private static let revisionSQL = "documents.revision"

    /// Keeps the vectors made for `work` (keyed by passage hash) and drops passages the note no
    /// longer has, then records the revision read. One transaction.
    public func storeSemantic(_ work: SemanticWork, vectors: [String: [Float]], model: String) throws {
        try db.transaction {
            guard try !db.execute("SELECT 1 FROM documents WHERE id = ?", [.text(work.documentID.uuidString)]).isEmpty else { return }
            let key = SQLValue.text(work.documentID.uuidString)
            let modelRow = try db.execute("SELECT model FROM semantic_documents WHERE document_id = ?", [key]).first
            if let modelRow, case .text(let stored) = modelRow[0], stored != model {
                try db.execute("DELETE FROM semantic_chunks WHERE document_id = ?", [key])
            }
            let wanted = Set(work.passages.map { "\($0.blockID.uuidString)#\($0.index)#\($0.hash)" })
            for stored in try db.execute("SELECT block_id, chunk, text_hash FROM semantic_chunks WHERE document_id = ?", [key]) {
                guard case .text(let block) = stored[0], case .text(let hash) = stored[2], let chunk = stored[1].int else { continue }
                if !wanted.contains("\(block)#\(chunk)#\(hash)") {
                    try db.execute("DELETE FROM semantic_chunks WHERE document_id = ? AND block_id = ? AND chunk = ?", [key, .text(block), .integer(chunk)])
                }
            }
            for passage in work.missing {
                guard let vector = vectors[passage.hash], !vector.isEmpty else { continue }
                let data = SemanticChunks.normalized(vector).withUnsafeBufferPointer { Data(buffer: $0) }
                try db.execute("INSERT OR REPLACE INTO semantic_chunks(document_id, block_id, chunk, text_hash, text, vector) VALUES (?, ?, ?, ?, ?, ?)",
                               [key, .text(passage.blockID.uuidString), .integer(Int64(passage.index)), .text(passage.hash), .text(passage.text), .blob(data)])
            }
            try db.execute("INSERT OR REPLACE INTO semantic_documents(document_id, revision, model) VALUES (?, ?, ?)",
                           [key, .integer(work.revision), .text(model)])
        }
    }

    /// Passages closest in meaning to `query` (a vector from the same model), best first, at most
    /// one per block. Notes in the Lixeira are left out; with `documents`, only those notes count.
    public func semanticSearch(_ query: [Float], model: String, limit: Int = 30, in documents: Set<UUID>? = nil) throws -> [SemanticHit] {
        let target = SemanticChunks.normalized(query)
        let only = documents.map { Set($0.map(\.uuidString)) }
        // First every vector is scored where SQLite keeps it (nothing but a row number and a
        // score is kept per passage); then the text is read for the best ones only. Reading each
        // passage's text and a copy of its vector for every search grew with the whole library.
        var scored: [(row: Int64, score: Float)] = []
        try db.scan("""
            SELECT semantic_chunks.rowid, vector, semantic_chunks.document_id FROM semantic_chunks
            JOIN semantic_documents ON semantic_documents.document_id = semantic_chunks.document_id
            WHERE semantic_documents.model = ? AND semantic_chunks.document_id NOT IN (SELECT document_id FROM trash)
            """, [.text(model)]) { row in
            if let only, !(row.text(2).map(only.contains) ?? false) { return }
            scored.append((row.int(0), row.withBlob(1) { SemanticChunks.similarity(target, stored: $0) }))
        }
        scored.sort { $0.score == $1.score ? $0.row < $1.row : $0.score > $1.score }
        var hits: [SemanticHit] = [], seen: Set<String> = []
        for candidate in scored where hits.count < max(1, limit) {
            guard let row = try db.execute("SELECT document_id, block_id, text FROM semantic_chunks WHERE rowid = ?", [.integer(candidate.row)]).first,
                  case .text(let documentValue) = row[0], let document = UUID(uuidString: documentValue),
                  case .text(let blockValue) = row[1], let block = UUID(uuidString: blockValue), case .text(let text) = row[2] else { continue }
            // Best first: the first passage met of a block is that block's best.
            guard seen.insert(documentValue + blockValue).inserted else { continue }
            hits.append(SemanticHit(documentID: document, blockID: block, text: text, score: candidate.score))
        }
        return hits
    }

    /// Notes read for the search by meaning with `model`, out of the notes not in the Lixeira.
    public func semanticProgress(model: String) throws -> (indexed: Int, total: Int) {
        let total = try db.execute("SELECT COUNT(*) FROM documents WHERE id NOT IN (SELECT document_id FROM trash)").first?.first?.int ?? 0
        let indexed = try db.execute("""
            SELECT COUNT(*) FROM documents JOIN semantic_documents ON semantic_documents.document_id = documents.id
            WHERE semantic_documents.model = ? AND semantic_documents.revision = \(Self.revisionSQL)
              AND documents.id NOT IN (SELECT document_id FROM trash)
            """, [.text(model)]).first?.first?.int ?? 0
        return (Int(indexed), Int(total))
    }

    /// Forgets every vector (the model was removed from the device).
    public func clearSemantic() throws {
        try db.transaction {
            try db.execute("DELETE FROM semantic_chunks")
            try db.execute("DELETE FROM semantic_documents")
        }
    }

    // MARK: Folders

    /// Every folder, by name (case and accents ignored) within each parent.
    public func listFolders() throws -> [Folder] {
        try db.execute("SELECT id, parent_id, name, created_at FROM folders").compactMap { row -> Folder? in
            guard case .text(let id) = row[0], let uuid = UUID(uuidString: id) else { return nil }
            let name = try seal.takeText(row[2], RowSeal.folder(id))
            var parent: UUID?
            if case .text(let value) = row[1] { parent = UUID(uuidString: value) }
            return Folder(id: uuid, name: name, parentID: parent, createdAt: Date(timeIntervalSince1970: Double(row[3].int ?? 0) / 1000))
        }.sorted { $0.name.compare($1.name, options: [.caseInsensitive, .diacriticInsensitive, .numeric]) == .orderedAscending }
    }

    @discardableResult
    public func createFolder(named name: String, in parent: UUID? = nil, at date: Date = Date()) throws -> Folder {
        let folder = Folder(name: try Folder.validName(name), parentID: parent, createdAt: date)
        try db.transaction {
            if let parent { try requireFolder(parent) }
            try db.execute("INSERT INTO folders(id, parent_id, name, created_at) VALUES (?, ?, ?, ?)",
                           [.text(folder.id.uuidString), parent.map { SQLValue.text($0.uuidString) } ?? .null, try seal.putText(folder.name, RowSeal.folder(folder.id.uuidString)),
                            .integer(Int64((date.timeIntervalSince1970 * 1000).rounded()))])
        }
        return folder
    }

    /// A new folder holding `documents` (taken out of wherever they were filed), made in one
    /// transaction: either the folder exists with all of them inside, or nothing changed.
    @discardableResult
    public func createFolder(named name: String, in parent: UUID? = nil, containing documents: [UUID], at date: Date = Date()) throws -> Folder {
        let folder = Folder(name: try Folder.validName(name), parentID: parent, createdAt: date)
        try db.transaction {
            if let parent { try requireFolder(parent) }
            for id in documents { _ = try readHeader(id) }
            try db.execute("INSERT INTO folders(id, parent_id, name, created_at) VALUES (?, ?, ?, ?)",
                           [.text(folder.id.uuidString), parent.map { SQLValue.text($0.uuidString) } ?? .null, try seal.putText(folder.name, RowSeal.folder(folder.id.uuidString)),
                            .integer(Int64((date.timeIntervalSince1970 * 1000).rounded()))])
            for id in Set(documents) {
                try db.execute("INSERT OR REPLACE INTO document_folders(document_id, folder_id) VALUES (?, ?)", [.text(id.uuidString), .text(folder.id.uuidString)])
            }
        }
        return folder
    }

    /// A folder received from elsewhere: created with its id, or renamed (its place stays).
    public func putFolder(id: UUID, name: String, createdAt: Date) throws {
        let valid = try Folder.validName(name)
        try db.transaction {
            let sealed = try seal.putText(valid, RowSeal.folder(id.uuidString))
            if try db.execute("SELECT 1 FROM folders WHERE id = ?", [.text(id.uuidString)]).isEmpty {
                try db.execute("INSERT INTO folders(id, parent_id, name, created_at) VALUES (?, NULL, ?, ?)",
                               [.text(id.uuidString), sealed, .integer(Int64((createdAt.timeIntervalSince1970 * 1000).rounded()))])
            } else {
                try db.execute("UPDATE folders SET name = ? WHERE id = ?", [sealed, .text(id.uuidString)])
            }
        }
    }

    public func renameFolder(_ id: UUID, to name: String) throws {
        let valid = try Folder.validName(name)
        try db.transaction {
            try requireFolder(id)
            try db.execute("UPDATE folders SET name = ? WHERE id = ?", [try seal.putText(valid, RowSeal.folder(id.uuidString)), .text(id.uuidString)])
        }
    }

    /// Puts a folder inside another (nil: the top level). A folder never goes inside itself or
    /// inside one of its own subfolders.
    public func moveFolder(_ id: UUID, to parent: UUID?) throws {
        try db.transaction {
            try requireFolder(id)
            if let parent {
                try requireFolder(parent)
                var current: UUID? = parent
                var seen: Set<UUID> = []
                while let folder = current, seen.insert(folder).inserted {
                    guard folder != id else { throw DocumentError.invalid("Uma pasta não pode ir para dentro dela mesma.") }
                    current = try db.execute("SELECT parent_id FROM folders WHERE id = ?", [.text(folder.uuidString)]).first.flatMap { row in
                        if case .text(let value) = row[0] { return UUID(uuidString: value) }; return nil
                    }
                }
            }
            try db.execute("UPDATE folders SET parent_id = ? WHERE id = ?", [parent.map { SQLValue.text($0.uuidString) } ?? .null, .text(id.uuidString)])
        }
    }

    /// Deletes a folder, never its contents: its notes and subfolders move up to its parent.
    public func deleteFolder(_ id: UUID) throws {
        try db.transaction {
            try requireFolder(id)
            let parent: SQLValue = try db.execute("SELECT parent_id FROM folders WHERE id = ?", [.text(id.uuidString)]).first?[0] ?? .null
            try db.execute("UPDATE folders SET parent_id = ? WHERE parent_id = ?", [parent, .text(id.uuidString)])
            if case .text = parent {
                try db.execute("UPDATE document_folders SET folder_id = ? WHERE folder_id = ?", [parent, .text(id.uuidString)])
            } else {
                try db.execute("DELETE FROM document_folders WHERE folder_id = ?", [.text(id.uuidString)])
            }
            try db.execute("DELETE FROM folders WHERE id = ?", [.text(id.uuidString)])
        }
    }

    /// Files a note or Teia in a folder (nil: the top level). Not an edit of the note: no history.
    public func moveDocument(_ id: UUID, to folder: UUID?) throws {
        try db.transaction {
            _ = try readHeader(id)
            if let folder {
                try requireFolder(folder)
                try db.execute("INSERT OR REPLACE INTO document_folders(document_id, folder_id) VALUES (?, ?)", [.text(id.uuidString), .text(folder.uuidString)])
            } else {
                try db.execute("DELETE FROM document_folders WHERE document_id = ?", [.text(id.uuidString)])
            }
        }
    }

    private func requireFolder(_ id: UUID) throws {
        guard try !db.execute("SELECT 1 FROM folders WHERE id = ?", [.text(id.uuidString)]).isEmpty else {
            throw DocumentError.invalid("A pasta não existe mais.")
        }
    }

    private func readHeader(_ id: UUID) throws -> CanvasDocument {
        guard let row = try db.execute("SELECT metadata FROM documents WHERE id = ?", [.text(id.uuidString)]).first else {
            throw DocumentError.missingDocument(id)
        }
        return try decode(row[0], RowSeal.document(id.uuidString))
    }

    private func restore(_ id: UUID, expectedRevision: Int64, undo: Bool) throws -> CanvasDocument {
        try db.transaction {
            let before = try readDocument(id)
            try checkRevision(before, expected: expectedRevision)
            var restored = try HistoryStore.restore(db, seal: seal, document: before, undo: undo)
            try advance(&restored, from: before)
            try DocumentValidator.validate(restored)
            try writeContents(restored, previous: before)
            try index(from: before, to: restored)
            return restored
        }
    }

    private func checkRevision(_ document: CanvasDocument, expected: Int64) throws {
        guard document.revision == expected else {
            throw DocumentError.revisionConflict(expected: expected, actual: document.revision)
        }
    }

    private func advance(_ document: inout CanvasDocument, from before: CanvasDocument) throws {
        guard before.revision < Int64.max else { throw DocumentError.invalid("Revision exhausted") }
        document.revision = before.revision + 1
        document.createdAt = before.createdAt
        document.updatedAt = max(Date(), before.updatedAt)
    }

    private func metadata(_ document: CanvasDocument) throws -> Data {
        var header = document
        header.blocks = []; header.assets = []; header.relations = []
        return try encoder.encode(header)
    }

    private func decode<T: Decodable>(_ value: SQLValue, _ aad: @autoclosure () -> String) throws -> T {
        try decoder.decode(T.self, from: try seal.take(value, aad()))
    }

    private func readDocument(_ id: UUID) throws -> CanvasDocument {
        let key = SQLValue.text(id.uuidString)
        guard let row = try db.execute("SELECT metadata FROM documents WHERE id = ?", [key]).first else {
            throw DocumentError.missingDocument(id)
        }
        var document: CanvasDocument = try decode(row[0], RowSeal.document(id.uuidString))
        guard document.id == id else { throw PersistenceError.corruptData("Document ID mismatch") }
        // Read the revision while holding SQLite's transaction lock: another connection
        // invalidates this single-document cache by committing a new revision.
        if let cachedDocument, cachedDocument.id == id, cachedDocument.revision == document.revision {
            var cachedHeader = cachedDocument
            cachedHeader.blocks = []; cachedHeader.assets = []; cachedHeader.relations = []
            if cachedHeader == document { return cachedDocument }
        }
        let textRows = try db.execute("SELECT block_id, content FROM text_contents WHERE document_id = ?", [key])
        var texts: [String: RichText] = [:]
        for row in textRows {
            guard case .text(let blockID) = row[0] else { throw PersistenceError.corruptData("Invalid text owner") }
            texts[blockID] = try decode(row[1], RowSeal.text(id.uuidString, blockID))
        }
        document.blocks = try db.execute("SELECT id, metadata FROM blocks WHERE document_id = ? ORDER BY ordinal", [key]).map { row in
            guard case .text(let storedID) = row[0] else { throw PersistenceError.corruptData("Block ID mismatch") }
            var block: CanvasBlock = try decode(row[1], RowSeal.block(id.uuidString, storedID))
            guard storedID == block.id.uuidString else { throw PersistenceError.corruptData("Block ID mismatch") }
            if case .text = block.content {
                guard let text = texts.removeValue(forKey: block.id.uuidString) else {
                    throw PersistenceError.corruptData("Missing rich text")
                }
                block.content = .text(text)
            }
            return block
        }
        guard texts.isEmpty else { throw PersistenceError.corruptData("Unexpected rich text row") }
        document.assets = try readAssets(key)
        document.relations = try db.execute("SELECT id, metadata FROM block_relations WHERE document_id = ? ORDER BY ordinal", [key]).map { row in
            guard case .text(let relationID) = row[0] else { throw PersistenceError.corruptData("Invalid relation ID") }
            return try decode(row[1], RowSeal.relation(id.uuidString, relationID))
        }
        try DocumentValidator.validate(document)
        return document
    }

    /// A note's assets with their derivatives, in order.
    private func readAssets(_ key: SQLValue) throws -> [Asset] {
        guard case .text(let document) = key else { throw PersistenceError.corruptData("Invalid document ID") }
        let derivatives = try db.execute("SELECT asset_hash, role, metadata FROM asset_derivatives WHERE document_id = ? ORDER BY ordinal", [key])
        var byHash: [String: [AssetDerivative]] = [:]
        for row in derivatives {
            guard case .text(let stored) = row[0], case .text(let role) = row[1] else { throw PersistenceError.corruptData("Invalid derivative owner") }
            byHash[stored, default: []].append(try decode(row[2], RowSeal.derivative(document, stored, role)))
        }
        let assets: [Asset] = try db.execute("SELECT hash, metadata FROM assets WHERE document_id = ? ORDER BY ordinal", [key]).map { row in
            // `stored`: the SHA-256 outside the vault, a keyed hash of it inside (A-5).
            guard case .text(let stored) = row[0] else { throw PersistenceError.corruptData("Asset hash mismatch") }
            var asset: Asset = try decode(row[1], RowSeal.asset(document, stored))
            guard try seal.key(asset.hash) == stored else { throw PersistenceError.corruptData("Asset hash mismatch") }
            asset.derivatives = byHash.removeValue(forKey: stored) ?? []
            return asset
        }
        guard byHash.isEmpty else { throw PersistenceError.corruptData("Unexpected derivative row") }
        return assets
    }

    /// Upsert only changed rows; never delete/reinsert unrelated blocks on typing.
    private func writeContents(_ document: CanvasDocument, previous: CanvasDocument? = nil) throws {
        let key = SQLValue.text(document.id.uuidString)
        let documentID = document.id.uuidString
        try db.execute("UPDATE documents SET metadata = ?, revision = ? WHERE id = ?",
                       [try seal.put(try metadata(document), RowSeal.document(documentID)), .integer(document.revision), key])
        let oldBlocks = Dictionary(uniqueKeysWithValues: (previous?.blocks ?? []).enumerated().map { ($0.element.id, ($0.offset, $0.element)) })
        let oldAssets = Dictionary(uniqueKeysWithValues: (previous?.assets ?? []).enumerated().map { ($0.element.hash, ($0.offset, $0.element)) })
        let oldRelations = Dictionary(uniqueKeysWithValues: (previous?.relations ?? []).enumerated().map { ($0.element.id, ($0.offset, $0.element)) })
        if let previous {
            // What the note no longer has. Sets: looking each old row up in the new arrays grew
            // with the square of the note's size, on every keystroke.
            let relations = Set(document.relations.map(\.id)), blocks = Set(document.blocks.map(\.id)), assets = Set(document.assets.map(\.hash))
            for old in previous.relations where !relations.contains(old.id) {
                try db.execute("DELETE FROM block_relations WHERE document_id = ? AND id = ?", [key, .text(old.id.uuidString)])
            }
            for old in previous.blocks where !blocks.contains(old.id) {
                try db.execute("DELETE FROM blocks WHERE document_id = ? AND id = ?", [key, .text(old.id.uuidString)])
            }
            for old in previous.assets where !assets.contains(old.hash) {
                try db.execute("DELETE FROM assets WHERE document_id = ? AND hash = ?", [key, .text(try seal.key(old.hash))])
            }
        }
        for (ordinal, asset) in document.assets.enumerated() {
            if let old = oldAssets[asset.hash], old.0 == ordinal, old.1 == asset { continue }
            let stored = try seal.key(asset.hash)          // in the vault the SHA-256 is never written (A-5)
            try db.execute("DELETE FROM asset_derivatives WHERE document_id = ? AND asset_hash = ?", [key, .text(stored)])
            var header = asset
            header.derivatives = []
            try db.execute("INSERT INTO assets VALUES (?, ?, ?, ?) ON CONFLICT(document_id, hash) DO UPDATE SET ordinal=excluded.ordinal, metadata=excluded.metadata",
                           [key, .text(stored), .integer(Int64(ordinal)), try seal.put(try encoder.encode(header), RowSeal.asset(documentID, stored))])
            for (index, derivative) in asset.derivatives.enumerated() {
                try db.execute("INSERT INTO asset_derivatives VALUES (?, ?, ?, ?, ?)",
                               [key, .text(stored), .text(derivative.role), .integer(Int64(index)), try seal.put(try encoder.encode(derivative), RowSeal.derivative(documentID, stored, derivative.role))])
            }
        }
        for (ordinal, block) in document.blocks.enumerated() {
            if let old = oldBlocks[block.id], old.0 == ordinal, old.1 == block { continue }
            var header = block
            if case .text = block.content { header.content = .text(RichText(runs: [])) }
            try db.execute("INSERT INTO blocks VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(document_id, id) DO UPDATE SET parent_id=excluded.parent_id, anchor_id=excluded.anchor_id, asset_hash=excluded.asset_hash, ordinal=excluded.ordinal, metadata=excluded.metadata", [key, .text(block.id.uuidString),
                block.parentID.map { .text($0.uuidString) } ?? .null,
                block.layout.anchorID.map { .text($0.uuidString) } ?? .null,
                try block.content.assetHash.map { .text(try seal.key($0)) } ?? .null,
                .integer(Int64(ordinal)), try seal.put(try encoder.encode(header), RowSeal.block(documentID, block.id.uuidString))])
            try db.execute("DELETE FROM text_contents WHERE document_id = ? AND block_id = ?", [key, .text(block.id.uuidString)])
            if case .text(let text) = block.content {
                try db.execute("INSERT INTO text_contents VALUES (?, ?, ?)",
                               [key, .text(block.id.uuidString), try seal.put(try encoder.encode(text), RowSeal.text(documentID, block.id.uuidString))])
            }
        }
        for (ordinal, relation) in document.relations.enumerated() {
            if let old = oldRelations[relation.id], old.0 == ordinal, old.1 == relation { continue }
            try db.execute("INSERT INTO block_relations VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(document_id, id) DO UPDATE SET source_id=excluded.source_id, target_id=excluded.target_id, ordinal=excluded.ordinal, metadata=excluded.metadata", [key, .text(relation.id.uuidString),
                .text(relation.sourceID.uuidString), .text(relation.targetID.uuidString),
                .integer(Int64(ordinal)), try seal.put(try encoder.encode(relation), RowSeal.relation(documentID, relation.id.uuidString))])
        }
    }
}
