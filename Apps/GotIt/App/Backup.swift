import SwiftUI
import CryptoKit
import GotItDomain
import GotItPersistence
import GotItVault

/// Ajustes › Biblioteca › Cópia de segurança, as in Got It! for Windows: a folder "Got It - cópia <date>" with
/// the library's database (a compact copy, sealed rows stay sealed), the media as they are on disk, the gallery
/// of headers and footers and, in the vault, the vault's keyfile (the same password opens it). Restoring brings
/// the documents back without duplicating them: one that exists here stays with the newer version.
/// The backup folder may have been changed by someone else (a cloud, a pen drive): nothing in it is taken without
/// a check (the database is opened from a copy, each media must match its SHA-256).
extension AppModel {
    static let backupBands = "cabecalhos.json"
    static let backupDatabase = "notes.sqlite"
    /// The largest backup database taken (as Windows: 4 GB).
    static let maxBackupDatabase = 4 << 30

    struct BackupResult { var restored: Int; var rejected: [String] }

    enum BackupProblem: Error, LocalizedError {
        case notABackup, needsPassword, wrongPassword, damaged(String)
        var errorDescription: String? {
            switch self {
            case .notABackup: "Esta pasta não tem uma cópia de segurança do Got It! para iPhone e iPad."
            case .needsPassword: "Esta cópia está cifrada com outro cofre: digite a senha dele."
            case .wrongPassword: "Senha incorreta para o cofre desta cópia."
            case .damaged(let why): "A cópia está danificada ou foi alterada (\(why))."
            }
        }
    }

    /// Makes the backup inside `parent` and returns its folder.
    func backup(to parent: URL) async throws -> URL {
        guard let store, let files, let directory else { throw GotItVault.locked }
        let access = parent.startAccessingSecurityScopedResource()
        defer { if access { parent.stopAccessingSecurityScopedResource() } }
        await flushSaves()
        let stamp = DateFormatter.backupStamp.string(from: Date())
        var dest = parent.appendingPathComponent("Got It - cópia \(stamp)", isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) { dest = parent.appendingPathComponent("Got It - cópia \(stamp) (\(n))", isDirectory: true); n += 1 }
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        do {
            try await store.backup(to: dest.appendingPathComponent(Self.backupDatabase))
            let bands = try JSONEncoder().encode(bandLibrary)
            try (vault.map { try $0.seal(blob: bands, aad: "copia/cabecalhos") } ?? bands).write(to: dest.appendingPathComponent(Self.backupBands))
            let keyfile = vault.map { _ in GotItVault.keyfileURL(in: directory) }
            let assets = files.folder, target = dest
            try await Task.detached(priority: .userInitiated) {
                try Self.copyTree(assets, to: target.appendingPathComponent("assets", isDirectory: true))
                if let keyfile { try FileManager.default.copyItem(at: keyfile, to: target.appendingPathComponent(GotItVault.keyfileName)) }
            }.value
        } catch {
            try? FileManager.default.removeItem(at: dest)
            throw error
        }
        return dest
    }

    /// Files of a folder, kept in their subfolders (temporary and hidden files left out).
    nonisolated static func copyTree(_ source: URL, to dest: URL) throws {
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        guard let walker = FileManager.default.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return }
        let base = source.standardizedFileURL.path
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  !url.lastPathComponent.hasSuffix(".part"), !url.lastPathComponent.hasSuffix(".tmp") else { continue }
            let relative = String(url.standardizedFileURL.path.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let target = dest.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: target)
        }
    }

    /// Brings back what a backup has. `password`: of the backup's vault, when it is not this library's.
    func restore(from folder: URL, password: String? = nil) async throws -> BackupResult {
        guard let store, let files, let directory, !isLocked else { throw GotItVault.locked }
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        let database = folder.appendingPathComponent(Self.backupDatabase)
        guard Self.isPlainFile(database) else { throw BackupProblem.notABackup }
        await flushSaves()
        // The backup's vault: this library's own, or another one opened with its password.
        var source: GotItVault?
        let keyfile = folder.appendingPathComponent(GotItVault.keyfileName)
        if FileManager.default.fileExists(atPath: keyfile.path) {
            guard Self.isPlainFile(keyfile), let raw = try? Data(contentsOf: keyfile), raw.count < 1 << 20 else { throw BackupProblem.damaged("arquivo de chaves") }
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("cofre-copia-\(UUID().uuidString)")
            let theirs: GotItVault
            do { theirs = try GotItVault.load(raw, keyfile: scratch) } catch { throw BackupProblem.damaged("arquivo de chaves") }
            if let vault, vault.vaultID == theirs.vaultID { source = vault }
            else {
                guard let password else { throw BackupProblem.needsPassword }
                let right = try await Task.detached(priority: .userInitiated) { try theirs.unlock(password: password) }.value
                guard right else { throw BackupProblem.wrongPassword }
                source = theirs
            }
        }
        // Opened from a copy: the backup's folder is never written to.
        let working = directory.appendingPathComponent("restaurar-\(UUID().uuidString).sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: working.path + suffix) } }
        let bytes = (try? database.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? .max
        guard bytes <= Self.maxBackupDatabase else { throw BackupProblem.damaged("banco grande demais") }
        try FileManager.default.copyItem(at: database, to: working)
        let backup: SQLiteStore
        do {
            try SQLiteStore.inspect(at: working)
            if try SQLiteStore.vaultID(at: working) != source?.vaultID { throw BackupProblem.damaged("o banco não é do cofre da cópia") }
            backup = try SQLiteStore(url: working, sealer: source.map { VaultSealer(vault: $0) })
        } catch let problem as BackupProblem { throw problem } catch { throw BackupProblem.damaged(error.localizedDescription) }
        defer { Task { try? await backup.close() } }

        var rejected: [String] = []
        // Folders: missing ones made with their ids, then put inside their parents.
        let mine = Set(try await store.listFolders().map(\.id))
        let theirs = try await backup.listFolders()
        for folder in theirs where !mine.contains(folder.id) {
            do { try await store.putFolder(id: folder.id, name: try Folder.validName(folder.name), createdAt: folder.createdAt) }
            catch { rejected.append("pasta \(folder.id.uuidString.prefix(8))") }
        }
        let known = Set(try await store.listFolders().map(\.id))
        for folder in theirs where !mine.contains(folder.id) && known.contains(folder.id) {
            if let parent = folder.parentID, known.contains(parent) { try? await store.moveFolder(folder.id, to: parent) }
        }
        // Documents: the newer version of each.
        let here = Dictionary(try await store.listDocuments().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var mediaTypes: [String: String] = [:]
        var restored = 0
        for summary in try await backup.listDocuments() {
            do {
                let document = try await backup.load(summary.id)
                for asset in document.assets {
                    mediaTypes[asset.hash] = asset.mediaType
                    for derivative in asset.derivatives { mediaTypes[derivative.hash] = derivative.mediaType }
                }
                if let current = here[summary.id], current.updatedAt >= summary.updatedAt { continue }
                try await store.put(document, folder: summary.folderID.flatMap { known.contains($0) ? $0 : nil }, trashedAt: summary.trashedAt)
                restored += 1
            } catch { rejected.append("documento \(summary.id.uuidString.prefix(8))") }
        }
        var wanted = try await backup.retainedAssetHashes()
        // The gallery of headers and footers joins this one; its defaults only where this one has none.
        let bandsFile = folder.appendingPathComponent(Self.backupBands)
        if Self.isPlainFile(bandsFile), let raw = try? Data(contentsOf: bandsFile), raw.count < 4 << 20 {
            if let plain = try? (source.map { try $0.open(blob: raw, aad: "copia/cabecalhos") } ?? raw),
               let library = try? JSONDecoder().decode(BandLibrary.self, from: plain).sanitized() {
                var merged = bandLibrary
                let have = Set(merged.gallery.map(\.asset.hash))
                for item in library.gallery where !have.contains(item.asset.hash) && merged.gallery.count < BandLibrary.maxItems {
                    merged.gallery.append(item); wanted.insert(item.asset.hash); mediaTypes[item.asset.hash] = item.asset.mediaType
                }
                merged.header = merged.header ?? library.header
                merged.footer = merged.footer ?? library.footer
                for band in [library.header, library.footer].compactMap({ $0 }) { if let image = band.image { wanted.insert(image) } }
                bandLibrary = merged
                saveBandLibrary()
            } else { rejected.append("galeria de cabeçalhos e rodapés") }
        }
        // Media: only what is missing here, each checked against its SHA-256.
        let sourceFiles = LibraryFiles(folder: folder.appendingPathComponent("assets", isDirectory: true), vault: source)
        let sameKeys = source?.vaultID == vault?.vaultID
        let missing = wanted.filter { Self.isDigest($0) && !files.exists($0) }
        let types = mediaTypes
        rejected += await Task.detached(priority: .userInitiated) {
            var refused: [String] = []
            for digest in missing.sorted() {
                guard let found = sourceFiles.file(digest) else { continue }
                do {
                    if sameKeys {
                        // The same keys (or none): the file as it is, checked by reading it through.
                        // Copied first and checked in the copy: the backup's file could change between a check
                        // and the copy (security review, 16/12/2026).
                        let relative = String(found.standardizedFileURL.path.dropFirst(sourceFiles.folder.standardizedFileURL.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        let target = files.folder.appendingPathComponent(relative)
                        guard !FileManager.default.fileExists(atPath: target.path) else { continue }
                        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                        let temporary = files.folder.appendingPathComponent(".\(UUID().uuidString).part")
                        defer { try? FileManager.default.removeItem(at: temporary) }
                        try FileManager.default.copyItem(at: found, to: temporary)
                        let copied = try files.reader(at: temporary, sealed: files.isSealed(target))
                        guard try Self.digest(of: copied) == digest else { throw BackupProblem.damaged("mídia") }
                        try FileManager.default.moveItem(at: temporary, to: target)
                    } else {
                        let data = try sourceFiles.data(digest)
                        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else { throw BackupProblem.damaged("mídia") }
                        _ = try files.store(data, ext: Self.extensionMeta(types[digest] ?? ""))
                    }
                } catch { refused.append("mídia \(digest.prefix(8))") }
            }
            return refused
        }.value
        try await refresh()
        return BackupResult(restored: restored, rejected: rejected)
    }

    nonisolated static func isPlainFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    nonisolated static func isDigest(_ text: String) -> Bool {
        text.count == 64 && text.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    nonisolated static func digest(of reader: MediaReader) throws -> String {
        var hash = SHA256()
        var offset = 0
        while offset < reader.size {
            let piece = try reader.read(at: offset, count: 1 << 20)
            if piece.isEmpty { break }
            hash.update(data: piece); offset += piece.count
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

extension DateFormatter {
    static let backupStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH-mm"
        return f
    }()
}

/// Ajustes › Cópia de segurança.
struct BackupSettingsView: View {
    @Bindable var model: AppModel
    private enum Choosing { case destination, backup }
    @State private var importMode = Choosing.destination
    @State private var importing = false
    @State private var askPlain = false
    @State private var working: String?
    @State private var message: String?
    @State private var passwordFor: URL?
    @State private var password = ""

    var body: some View {
        Form {
            Section {
                Button("Fazer cópia de segurança…", systemImage: "externaldrive.badge.plus") {
                    if model.vault == nil { askPlain = true } else { importMode = .destination; importing = true }
                }.accessibilityIdentifier("makeBackup")
                Button("Restaurar de uma cópia…", systemImage: "arrow.counterclockwise") { importMode = .backup; importing = true }
                    .accessibilityIdentifier("restoreBackup")
                if let working { HStack { ProgressView(); Text(working) } }
                if let message { Text(message).font(.footnote) }
            } footer: {
                Text("A cópia é uma pasta com os documentos, as notas, as pastas, as mídias e a galeria de cabeçalhos e rodapés. Com o cofre ligado, ela sai cifrada e abre com a mesma senha. Restaurar não duplica nada: um documento que já existe aqui fica com a versão mais nova. A sincronização com o Windows e os outros aparelhos fica em Ajustes › Nuvem.")
            }
        }
        .navigationTitle("Cópia de segurança")
        .disabled(working != nil)
        .confirmationDialog("Sem o cofre, a cópia sai sem cifra.", isPresented: $askPlain, titleVisibility: .visible) {
            Button("Copiar sem cifra") { importMode = .destination; importing = true }
        } message: {
            Text("Quem tiver acesso à pasta da cópia (iCloud Drive, outro aparelho) consegue ler os documentos e as mídias. Com o cofre ligado (Ajustes › Cofre), a cópia sai cifrada e só abre com a senha.")
        }
        // One file importer for both (two on the same view do not both work).
        .fileImporter(isPresented: $importing, allowedContentTypes: [.folder]) { result in
            let mode = importMode
            guard case .success(let url) = result else { return }
            if mode == .backup { restore(url, password: nil); return }
            run("Fazendo a cópia…") {
                let dest = try await model.backup(to: url)
                return "Cópia feita em “\(dest.lastPathComponent)”."
            }
        }
        .alert("Senha do cofre da cópia", isPresented: Binding(get: { passwordFor != nil }, set: { if !$0 { passwordFor = nil } })) {
            SecureField("Senha", text: $password)
            Button("Cancelar", role: .cancel) { password = "" }
            Button("Restaurar") {
                guard let url = passwordFor else { return }
                let typed = password; password = ""
                restore(url, password: typed)
            }
        } message: { Text("Esta cópia foi feita com outro cofre. Digite a senha dele.") }
    }

    private func restore(_ url: URL, password: String?) {
        run("Restaurando…") {
            do {
                let result = try await model.restore(from: url, password: password)
                var text = result.restored == 1 ? "1 documento trazido da cópia." : "\(result.restored) documentos trazidos da cópia."
                if !result.rejected.isEmpty {
                    text += " \(result.rejected.count) item(ns) foram recusados por não conferirem (conteúdo diferente do esperado ou formato estranho)."
                }
                return text
            } catch AppModel.BackupProblem.needsPassword {
                passwordFor = url
                return nil
            }
        }
    }

    private func run(_ title: String, _ work: @escaping () async throws -> String?) {
        working = title; message = nil
        Task {
            do { message = try await work() } catch { message = error.localizedDescription }
            working = nil
        }
    }
}
