import Foundation
import GotItDomain

/// Seals and opens the contents of the database's rows when the library is in the vault. The
/// app provides it (the vault of the Got It!, cofre-gotit v1); this module only needs these calls.
/// `aad` names the row and column, so a sealed value moved to another row does not open.
public protocol RecordSealer: Sendable {
    /// The vault's ID: a database sealed by one vault is never opened with another.
    var vaultID: String { get }
    func seal(_ data: Data, aad: String) throws -> Data
    func open(_ data: Data, aad: String) throws -> Data
}

/// The database is in a vault and was opened without it, or with another vault.
public enum VaultedLibraryError: Error, Equatable, Sendable, LocalizedError {
    case locked
    case otherVault
    case notSealed
    public var errorDescription: String? {
        switch self {
        case .locked: "A biblioteca está no cofre: destranque o cofre para abri-la."
        case .otherVault: "A biblioteca está em outro cofre do Got It!."
        case .notSealed: "A biblioteca não está no cofre."
        }
    }
}

/// What every read and write of a sealed column goes through. Without a sealer the bytes are kept
/// as they are (the library outside the vault).
struct RowSeal {
    let sealer: RecordSealer?

    func put(_ data: Data, _ aad: @autoclosure () -> String) throws -> SQLValue {
        guard let sealer else { return .blob(data) }
        return .blob(try sealer.seal(data, aad: aad()))
    }

    func take(_ value: SQLValue, _ aad: @autoclosure () -> String) throws -> Data {
        guard let data = value.data else { throw PersistenceError.corruptData("Expected a blob") }
        guard let sealer else { return data }
        return try sealer.open(data, aad: aad())
    }

    /// Text columns (folder names): kept as text outside the vault, as a sealed blob inside it.
    func putText(_ text: String, _ aad: @autoclosure () -> String) throws -> SQLValue {
        guard let sealer else { return .text(text) }
        return .blob(try sealer.seal(Data(text.utf8), aad: aad()))
    }

    func takeText(_ value: SQLValue, _ aad: @autoclosure () -> String) throws -> String {
        switch value {
        case .text(let text) where sealer == nil: return text
        case .blob(let data) where sealer != nil:
            guard let text = String(data: try sealer!.open(data, aad: aad()), encoding: .utf8) else { throw PersistenceError.corruptData("Invalid sealed text") }
            return text
        default: throw PersistenceError.corruptData("Unexpected text value")
        }
    }

    // The names of each sealed value: table/column/row.
    static func document(_ id: String) -> String { "documents/metadata/\(id)" }
    static func block(_ document: String, _ id: String) -> String { "blocks/metadata/\(document)/\(id)" }
    static func text(_ document: String, _ block: String) -> String { "text_contents/content/\(document)/\(block)" }
    static func asset(_ document: String, _ hash: String) -> String { "assets/metadata/\(document)/\(hash)" }
    static func derivative(_ document: String, _ hash: String, _ role: String) -> String { "asset_derivatives/metadata/\(document)/\(hash)/\(role)" }
    static func relation(_ document: String, _ id: String) -> String { "block_relations/metadata/\(document)/\(id)" }
    static func history(_ column: String, _ document: String, _ sequence: Int64) -> String { "history/\(column)/\(document)/\(sequence)" }
    static func receipt(_ id: String) -> String { "edit_receipts/commands/\(id)" }
    static func folder(_ id: String) -> String { "folders/name/\(id)" }
}

enum VaultedLibrary {
    /// The vault this database is sealed with; nil outside the vault.
    static func vaultID(_ db: SQLiteConnection) throws -> String? {
        guard case .text(let id) = try db.execute("SELECT value FROM vault_state WHERE key = 'vault_id'").first?.first else { return nil }
        return id
    }

    /// Inside the vault the search index, the links between notes and the search by meaning hold
    /// the notes' words: they are kept in memory only (rebuilt after each unlock), in TEMP tables
    /// of the same names, which SQLite finds before the (empty) ones in the file.
    static func useMemoryIndexes(_ db: SQLiteConnection) throws {
        try db.execute("PRAGMA temp_store = MEMORY")
        try db.execute("PRAGMA secure_delete = ON")
        try db.script("""
        CREATE VIRTUAL TABLE IF NOT EXISTS temp.search_text USING fts5(document_id UNINDEXED, block_id UNINDEXED, kind UNINDEXED, text,
                                                                      tokenize = 'unicode61 remove_diacritics 2');
        CREATE TABLE IF NOT EXISTS temp.search_state (key TEXT PRIMARY KEY NOT NULL, value INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS temp.note_links (source_id TEXT NOT NULL, target_id TEXT NOT NULL, PRIMARY KEY(source_id, target_id));
        CREATE INDEX IF NOT EXISTS temp.note_links_target ON note_links(target_id);
        CREATE TABLE IF NOT EXISTS temp.semantic_chunks (document_id TEXT NOT NULL, block_id TEXT NOT NULL, chunk INTEGER NOT NULL,
                                                         text_hash TEXT NOT NULL, text TEXT NOT NULL, vector BLOB NOT NULL,
                                                         PRIMARY KEY(document_id, block_id, chunk));
        CREATE TABLE IF NOT EXISTS temp.semantic_documents (document_id TEXT PRIMARY KEY NOT NULL, revision INTEGER NOT NULL, model TEXT NOT NULL);
        """)
    }

    /// Re-seals every sealed column from `old` to `new` (nil: outside the vault), in one
    /// transaction; then the file is rewritten so no page keeps the old bytes.
    static func convert(_ db: SQLiteConnection, from old: RecordSealer?, to new: RecordSealer?) throws {
        try db.execute("PRAGMA secure_delete = ON")
        try db.transaction {
            let stored = try vaultID(db)
            guard stored == old?.vaultID else { throw stored == nil ? VaultedLibraryError.notSealed : (old == nil ? VaultedLibraryError.locked : VaultedLibraryError.otherVault) }
            let from = RowSeal(sealer: old), to = RowSeal(sealer: new)
            func text(_ value: SQLValue) throws -> String {
                guard case .text(let text) = value else { throw PersistenceError.corruptData("Expected text key") }
                return text
            }
            for row in try db.execute("SELECT id, metadata FROM documents") {
                let id = try text(row[0])
                try db.execute("UPDATE documents SET metadata = ? WHERE id = ?", [try to.put(try from.take(row[1], RowSeal.document(id)), RowSeal.document(id)), row[0]])
            }
            for row in try db.execute("SELECT document_id, id, metadata FROM blocks") {
                let aad = RowSeal.block(try text(row[0]), try text(row[1]))
                try db.execute("UPDATE blocks SET metadata = ? WHERE document_id = ? AND id = ?", [try to.put(try from.take(row[2], aad), aad), row[0], row[1]])
            }
            for row in try db.execute("SELECT document_id, block_id, content FROM text_contents") {
                let aad = RowSeal.text(try text(row[0]), try text(row[1]))
                try db.execute("UPDATE text_contents SET content = ? WHERE document_id = ? AND block_id = ?", [try to.put(try from.take(row[2], aad), aad), row[0], row[1]])
            }
            for row in try db.execute("SELECT document_id, hash, metadata FROM assets") {
                let aad = RowSeal.asset(try text(row[0]), try text(row[1]))
                try db.execute("UPDATE assets SET metadata = ? WHERE document_id = ? AND hash = ?", [try to.put(try from.take(row[2], aad), aad), row[0], row[1]])
            }
            for row in try db.execute("SELECT document_id, asset_hash, role, metadata FROM asset_derivatives") {
                let aad = RowSeal.derivative(try text(row[0]), try text(row[1]), try text(row[2]))
                try db.execute("UPDATE asset_derivatives SET metadata = ? WHERE document_id = ? AND asset_hash = ? AND role = ?",
                               [try to.put(try from.take(row[3], aad), aad), row[0], row[1], row[2]])
            }
            for row in try db.execute("SELECT document_id, id, metadata FROM block_relations") {
                let aad = RowSeal.relation(try text(row[0]), try text(row[1]))
                try db.execute("UPDATE block_relations SET metadata = ? WHERE document_id = ? AND id = ?", [try to.put(try from.take(row[2], aad), aad), row[0], row[1]])
            }
            for row in try db.execute("SELECT document_id, sequence, commands, before_snapshot, after_snapshot FROM history") {
                let document = try text(row[0])
                guard let sequence = row[1].int else { throw PersistenceError.corruptData("Invalid history row") }
                var values: [SQLValue] = []
                for (index, column) in ["commands", "before_snapshot", "after_snapshot"].enumerated() {
                    let aad = RowSeal.history(column, document, sequence)
                    values.append(try to.put(try from.take(row[2 + index], aad), aad))
                }
                try db.execute("UPDATE history SET commands = ?, before_snapshot = ?, after_snapshot = ? WHERE document_id = ? AND sequence = ?", values + [row[0], row[1]])
            }
            for row in try db.execute("SELECT id, commands FROM edit_receipts") {
                let aad = RowSeal.receipt(try text(row[0]))
                try db.execute("UPDATE edit_receipts SET commands = ? WHERE id = ?", [try to.put(try from.take(row[1], aad), aad), row[0]])
            }
            for row in try db.execute("SELECT id, name FROM folders") {
                let aad = RowSeal.folder(try text(row[0]))
                try db.execute("UPDATE folders SET name = ? WHERE id = ?", [try to.putText(try from.takeText(row[1], aad), aad), row[0]])
            }
            // What the file kept in plain words is dropped: built again from the notes when needed.
            // The search index is made again rather than emptied: FTS5 keeps deleted words in its
            // segments until they are merged.
            try db.script("""
            DROP TABLE main.search_text;
            CREATE VIRTUAL TABLE main.search_text USING fts5(document_id UNINDEXED, block_id UNINDEXED, kind UNINDEXED, text,
                                                             tokenize = 'unicode61 remove_diacritics 2');
            """)
            for table in ["search_state", "note_links", "semantic_chunks", "semantic_documents"] {
                try db.execute("DELETE FROM main.\(table)")
            }
            if let new {
                try db.execute("INSERT OR REPLACE INTO vault_state(key, value) VALUES ('vault_id', ?)", [.text(new.vaultID)])
            } else {
                try db.execute("DELETE FROM vault_state WHERE key = 'vault_id'")
            }
        }
        try db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        try db.execute("VACUUM")
        try db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    }
}
