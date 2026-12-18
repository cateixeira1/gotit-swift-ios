import SwiftUI
import PencilKit
import UniformTypeIdentifiers
import PDFKit
import CryptoKit
import GotItDomain
import GotItPersistence
import GotItCanvas
import GotItCanvasUI
import GotItDocx
import GotItVault
import GotItCloud

/// The cloud on iPhone and iPad: the same "Got It" folder (gotit-nuvem v1) that Got It! for Windows
/// uses, in iCloud Drive (iCloud for Windows brings it to the PC) or any other cloud folder the Files
/// app reaches. The person chooses the folder once; the app keeps a bookmark to it and syncs when it
/// comes to the screen, every minute while it is there, when it leaves it and on request.
@Observable @MainActor
final class AppCloud {
    static let bookmarkKey = "nuvemPasta"
    static let interval: Duration = .seconds(60)

    @ObservationIgnored weak var app: AppModel?
    /// The folder chosen (its name, shown in Ajustes › Nuvem); nil: the cloud is off.
    private(set) var folderName: String?
    private(set) var busy = false
    private(set) var lastSync: Date?
    private(set) var lastResult: CloudSync.Result?
    /// What went wrong in the last round (shown in Ajustes › Nuvem).
    var failure: String?
    /// The folder is sealed by a vault this device does not have yet (adopt it with its password).
    private(set) var needsVault = false
    /// What Windows had that this device does not show, told once per round.
    var losses: Set<WindowsNote.Loss> = []

    @ObservationIgnored private var folder: URL?
    @ObservationIgnored private var scoped = false
    @ObservationIgnored private var engine: CloudSync?
    @ObservationIgnored private var library: AppCloudLibrary?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var again = false

    var isOn: Bool { folderName != nil }
    /// The "Got It" folder inside the folder chosen. Launch review: when the person chose the "Got It" folder
    /// itself (it already has the cloud's files, or has that name), it is the root, as on Windows; before, a
    /// second, empty "Got It" was made inside it and nothing synced with the PC.
    var root: URL? {
        guard let folder else { return nil }
        let manifest = folder.appendingPathComponent(CloudSync.manifestName)
        let fm = FileManager.default
        if folder.lastPathComponent == CloudSync.folderName || fm.fileExists(atPath: manifest.path)
            || fm.fileExists(atPath: CloudDisks.placeholder(for: manifest).path) {
            return folder
        }
        return folder.appendingPathComponent(CloudSync.folderName)
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) { resolve(data) }
    }

    // MARK: The folder

    private func resolve(_ data: Data) {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            failure = "A pasta da nuvem escolhida não foi encontrada. Escolha de novo em Ajustes › Nuvem."
            return
        }
        scoped = url.startAccessingSecurityScopedResource()
        folder = url
        folderName = FileManager.default.displayName(atPath: url.path)
        if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(fresh, forKey: Self.bookmarkKey)
        }
    }

    /// The folder picked in Files (iCloud Drive itself, usually): "Got It" is made inside it.
    func choose(_ url: URL) async {
        stop()
        let access = url.startAccessingSecurityScopedResource()
        do {
            let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey)
            if access { url.stopAccessingSecurityScopedResource() }
            resolve(bookmark)
            failure = nil
            await sync()
        } catch {
            if access { url.stopAccessingSecurityScopedResource() }
            failure = "Não foi possível guardar o acesso a esta pasta. \(error.localizedDescription)"
        }
    }

    /// Stops syncing (nothing is deleted, here or in the cloud).
    func stop() {
        timer?.cancel(); timer = nil
        engine = nil; library = nil
        if scoped, let folder { folder.stopAccessingSecurityScopedResource() }
        scoped = false; folder = nil; folderName = nil
        needsVault = false; failure = nil; lastResult = nil; lastSync = nil
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
    }

    // MARK: When to sync

    /// The library was opened (at start, after unlocking, after the vault changed).
    func libraryOpened() {
        engine = nil; library = nil
        guard isOn else { return }
        startTimer()
        Task { await sync() }
    }

    /// The library is closing (locked, or the vault is changing): nothing runs until it opens again.
    func libraryClosed() {
        timer?.cancel(); timer = nil
        engine = nil; library = nil
    }

    func sceneChanged(_ phase: ScenePhase) {
        guard isOn else { return }
        switch phase {
        case .active:
            startTimer()
            Task { await sync() }
        case .background:
            timer?.cancel(); timer = nil
            // What was just written goes before the app is suspended (iOS gives a few seconds).
            let task = UIApplication.shared.beginBackgroundTask(withName: "nuvem")
            Task {
                await sync()
                if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
            }
        default: break
        }
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.interval)
                guard !Task.isCancelled else { return }
                await self?.sync()
            }
        }
    }

    // MARK: A round

    /// Waits for a round in progress to end (at most a few seconds), before the library closes.
    func waitIdle() async {
        var waited = 0
        while busy && waited < 400 { try? await Task.sleep(for: .milliseconds(25)); waited += 1 }
    }

    func sync() async {
        guard let app, let root, app.store != nil, !app.isLocked, app.vaultWork == nil else { return }
        guard !busy else { again = true; return }
        busy = true
        defer { busy = false }
        repeat {
            again = false
            await app.flushSaves()
            guard app.store != nil, !app.isLocked, app.vaultWork == nil else { return }
            if engine == nil || library?.isStale(app) == true {
                let library = AppCloudLibrary(app: app, cloud: self)
                self.library = library
                engine = CloudSync(root: root, library: library, disk: CoordinatedDisk())
            }
            guard let current = engine else { return }
            do {
                let result = try await current.run()
                lastResult = result; lastSync = Date()
                failure = result.rejected.isEmpty ? nil
                    : "Itens da nuvem recusados (danificados ou fora do formato): " + result.rejected.prefix(5).joined(separator: ", ")
                needsVault = false
                if app.vault != nil { app.exchange.syncWithCloud(root: root, disk: CoordinatedDisk()) }
                let drawn = await library?.finishPendingPictures() ?? []
                if result.received + result.removed + result.conflicts > 0 || result.mediaReceived > 0 || !drawn.isEmpty {
                    await app.cloudChanged(result.receivedIDs.union(drawn))
                }
                if !losses.isEmpty {
                    app.error = "Documentos vindos do Windows têm o que o iPhone e o iPad não mostram:\n"
                        + losses.map { "• " + $0.text }.sorted().joined(separator: "\n")
                    losses = []
                }
            } catch CloudSync.Failure.needsVault {
                needsVault = true
                failure = CloudSync.Failure.needsVault(keyfile: root).errorDescription
                return
            } catch {
                failure = error.localizedDescription
                engine = nil
                return
            }
        } while again
    }

    /// The exchange keys changed here (connected or disconnected Prumo): they go to the cloud now.
    func exchangeChanged() {
        guard isOn else { return }
        Task { await sync() }
    }

    var statusText: String {
        if busy { return "Sincronizando…" }
        if needsVault { return "Falta o cofre" }
        if failure != nil { return "Com problema" }
        guard let lastSync else { return isOn ? "Ainda não sincronizou" : "Desligada" }
        return "Sincronizada às " + lastSync.formatted(date: .omitted, time: .shortened)
    }

    // MARK: Adopting the cloud's vault

    /// The folder is sealed by the vault of another device: the same vault (keyfile and password) is
    /// turned on here, and the library goes into it. nil when done, otherwise what to tell.
    func adoptVault(password: String) async -> String? {
        guard let app, let root, let directory = app.directory else { return "A nuvem não está ligada." }
        guard app.vault == nil else { return CloudSync.Failure.otherVault.errorDescription }
        let disk = CoordinatedDisk()
        do {
            let keyfileData = try disk.read(root.appendingPathComponent(GotItVault.keyfileName))
            let manifest = try JSONSerialization.jsonObject(with: try disk.read(root.appendingPathComponent("gotit-nuvem.json"))) as? [String: Any]
            let target = GotItVault.keyfileURL(in: directory)
            let vault = try GotItVault.load(keyfileData, keyfile: target)
            guard let expected = manifest?["vault"] as? String, expected == vault.vaultID else {
                return "O arquivo do cofre na nuvem não corresponde à pasta. Abra o Got It! no aparelho que ligou o cofre e sincronize de novo."
            }
            let right = try await Task.detached(priority: .userInitiated) { try vault.unlock(password: password) }.value
            guard right else { return "Senha incorreta." }
            try await app.adoptVault(vault)
            needsVault = false; failure = nil
            await sync()
            return nil
        } catch {
            return "Não foi possível ligar o cofre da nuvem. \(error.localizedDescription)"
        }
    }
}

extension AppModel {
    /// Notes or folders came from the cloud: the list, and the open note if it was one of them.
    func cloudChanged(_ ids: Set<String>) async {
        try? await refresh()
        guard let current = document else { return }
        if ids.contains(WindowsNote.id(current.id)) || !summaries.contains(where: { $0.id == current.id }) {
            let page = selectedPageID
            document = nil
            if summaries.contains(where: { $0.id == current.id && !$0.isTrashed }) {
                await open(current.id)
                if let page, document?.pages.contains(where: { $0.id == page }) == true { selectedPageID = page }
            }
        }
    }

    /// The cloud's vault becomes this library's vault (the library was outside any vault).
    func adoptVault(_ adopted: GotItVault) async throws {
        guard vault == nil, let root = directory else { throw VaultMessage("O cofre já está ligado.") }
        vaultWork = "Ligando o cofre da nuvem…"
        defer { vaultWork = nil }
        await flushSaves()
        guard pending.isEmpty, journal?.entries.isEmpty ?? true else {
            throw VaultMessage("Ainda há edições sendo salvas. Tente de novo em instantes.")
        }
        await closeLibrary()
        try? FileManager.default.removeItem(at: root.appendingPathComponent("pending-edits.jsonl"))
        do {
            try adopted.save()
            vault = adopted
            vaultWork = "Passando os documentos, as notas e as mídias para o cofre…"
            try await openLibrary()
        } catch {
            if vault == nil { try? await openLibrary() }
            throw error
        }
    }
}

// MARK: - The library as the cloud sees it

@MainActor
final class AppCloudLibrary: CloudLibrary {
    private weak var app: AppModel?
    private weak var cloud: AppCloud?
    private let store: SQLiteStore
    private let files: LibraryFiles
    let vault: GotItVault?
    private let directory: URL
    /// The media type of each media the notes use (the extension of its file in the cloud).
    private var mediaTypes: [String: String] = [:]

    init(app: AppModel, cloud: AppCloud) {
        self.app = app; self.cloud = cloud
        store = app.store!; files = app.files!
        vault = app.vault.flatMap { $0.isUnlocked ? $0 : nil }
        directory = app.directory!
    }

    /// The library was closed or changed since this was made.
    func isStale(_ app: AppModel) -> Bool { app.store !== store || app.vault !== vault }

    static func uuid(_ id: String) -> UUID? { UUID(uuidString: id) }

    var keyfileModified: Date? {
        guard let vault else { return nil }
        return try? vault.keyfile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    // MARK: Notes

    func cloudNotes() async throws -> [CloudNote] {
        try await store.listDocuments().map(Self.cloudNote)
    }

    static func cloudNote(_ s: DocumentSummary) -> CloudNote {
        CloudNote(id: WindowsNote.id(s.id), kind: s.kind.rawValue, updated: ISODates.string(s.updatedAt), revision: s.revision,
                  folderID: s.folderID.map(WindowsNote.id), trashedAt: s.trashedAt.map(ISODates.string))
    }

    func cloudNoteExists(_ id: String) async -> Bool {
        guard let uuid = Self.uuid(id) else { return false }
        return (try? await store.listDocuments().contains { $0.id == uuid }) ?? false
    }

    func cloudNoteData(_ id: String) async throws -> [String: Any] {
        guard let uuid = Self.uuid(id), let summary = try await store.listDocuments().first(where: { $0.id == uuid }) else {
            throw DocumentError.missingDocument(Self.uuid(id) ?? UUID())
        }
        let document = try await store.load(uuid)
        for asset in document.assets { mediaTypes[asset.hash] = asset.mediaType }
        let note = Self.cloudNote(summary)
        let doc = WindowsNote.exporting(document, strokes: strokes(of: document))
        return ["kind": note.kind, "title": document.title, "created": ISODates.string(document.createdAt), "updated": note.updated,
                "revision": NSNumber(value: note.revision), "folder_id": note.folderID.map { $0 as Any } ?? NSNull(), "trashed_at": note.trashedAt.map { $0 as Any } ?? NSNull(),
                "doc": doc]
    }

    func applyCloudNote(_ id: String, data: [String: Any]) async throws -> [String] {
        guard Self.uuid(id) != nil, let doc = data["doc"] as? [String: Any], (doc["id"] as? String)?.lowercased() == id else {
            refused(id, DocumentError.invalid("nota da nuvem sem id"))
            throw DocumentError.invalid("nota da nuvem sem id")
        }
        let converted: Converted
        do { converted = try notes(from: doc) } catch { refused(id, error); throw error }
        let folders = Set(try await store.listFolders().map(\.id))
        let folder = (data["folder_id"] as? String).flatMap(Self.uuid).flatMap { folders.contains($0) ? $0 : nil }
        let trashed = (data["trashed_at"] as? String).flatMap(ISODates.parse)
        // The best form first; a simpler one when the store refuses it (never the note lost).
        var lastError: Error = DocumentError.invalid("nota vazia")
        for candidate in converted.candidates {
            var placed = candidate
            placed.title = (data["title"] as? String).map { String($0.prefix(200)) } ?? placed.title
            if let created = (data["created"] as? String).flatMap(ISODates.parse) { placed.createdAt = created }
            if let updated = (data["updated"] as? String).flatMap(ISODates.parse) { placed.updatedAt = updated }
            placed.revision = (data["revision"] as? NSNumber)?.int64Value ?? placed.revision
            do {
                try await store.put(placed, folder: folder, trashedAt: trashed)
                var pending = Self.loadPending()
                pending[id] = converted.pending
                Self.savePending(pending)
                return converted.media
            } catch {
                refused(id, error); lastError = error
            }
        }
        throw lastError
    }

    /// Why notes from the cloud were not taken as they came (Diagnóstico and the tests).
    private(set) var refusals: [String] = []
    private func refused(_ id: String, _ error: Error) {
        refusals.append("\(id.prefix(8)): \(error)")
        if refusals.count > 20 { refusals.removeFirst() }
    }

    func addCloudConflictCopy(_ data: [String: Any], title: String) async throws {
        guard let doc = data["doc"] as? [String: Any] else { return }
        guard let document = try notes(from: doc).candidates.first else { return }
        // The same note under a new id: every mention of the old id (the note, its first page) changes.
        let encoded = String(decoding: try JSONEncoder().encode(document), as: UTF8.self)
        let fresh = UUID()
        var copy = try JSONDecoder().decode(CanvasDocument.self, from: Data(encoded.replacingOccurrences(of: document.id.uuidString, with: fresh.uuidString).utf8))
        copy.title = String(title.prefix(200))
        copy.updatedAt = Date()
        let folders = Set(try await store.listFolders().map(\.id))
        let folder = (data["folder_id"] as? String).flatMap(Self.uuid).flatMap { folders.contains($0) ? $0 : nil }
        try await store.put(copy, folder: folder, trashedAt: nil)
    }

    func trashCloudNote(_ id: String) async throws -> Bool {
        guard let uuid = Self.uuid(id), let summary = try await store.listDocuments().first(where: { $0.id == uuid }), !summary.isTrashed else { return false }
        try await store.moveToTrash(uuid)
        return true
    }

    // MARK: Folders

    func cloudFolders() async throws -> [CloudFolder] {
        try await store.listFolders().map { CloudFolder(id: WindowsNote.id($0.id), name: $0.name, parentID: $0.parentID.map(WindowsNote.id), created: ISODates.string($0.createdAt)) }
    }

    func applyCloudFolder(_ folder: CloudFolder) async throws {
        guard let id = Self.uuid(folder.id) else { throw DocumentError.invalid("pasta da nuvem sem id") }
        let name = (try? Folder.validName(folder.name)) ?? Folder.genericName(after: [])
        try await store.putFolder(id: id, name: name, createdAt: ISODates.parse(folder.created) ?? Date())
    }

    func setCloudFolderParent(_ id: String, parent: String?) async throws {
        guard let uuid = Self.uuid(id) else { return }
        let target = parent.flatMap(Self.uuid)
        do { try await store.moveFolder(uuid, to: target) }
        catch { try await store.moveFolder(uuid, to: nil) }     // missing here, or it would make a loop
    }

    func removeCloudFolder(_ id: String) async throws -> Bool {
        guard let uuid = Self.uuid(id), try await store.listFolders().contains(where: { $0.id == uuid }) else { return false }
        try await store.deleteFolder(uuid)
        return true
    }

    // MARK: Media

    private func media(of document: CanvasDocument) -> Set<String> {
        var out = Set(document.assets.map(\.hash))
        for asset in document.assets { mediaTypes[asset.hash] = asset.mediaType }
        // The PDFs that pictures stand for (page backgrounds, header and footer) go too.
        for pdf in WindowsNote.derivedMedia(document) { out.insert(pdf); mediaTypes[pdf] = "application/pdf" }
        for band in [document.canvas.header, document.canvas.footer] { if let image = band?.image { out.insert(image) } }
        return out
    }

    func cloudMedia(of id: String) async throws -> [String] {
        guard let uuid = Self.uuid(id) else { return [] }
        return Array(media(of: try await store.load(uuid))).sorted()
    }

    func cloudMediaUsed() async throws -> Set<String> {
        var out: Set<String> = app?.bandLibrary.retainedHashes ?? []
        for summary in try await store.listDocuments() {
            guard let document = try? await store.load(summary.id) else { continue }
            out.formUnion(media(of: document))
        }
        return out
    }

    func mediaFile(_ digest: String) -> CloudMediaFile? {
        guard let url = files.file(digest) else { return nil }
        if files.isSealed(url) { return CloudMediaFile(url: url, sealed: true, ext: "") }
        var ext = mediaTypes[digest].map(AppModel.extensionMeta) ?? ""
        if !CloudMedia.allowedExtensions.contains(ext) { ext = "" }
        return CloudMediaFile(url: url, sealed: false, ext: ext)
    }

    func hasMedia(_ digest: String) -> Bool { files.exists(digest) }

    func receiveMedia(_ digest: String, from url: URL, sealed: Bool, ext: String) async throws {
        let files = self.files, vault = self.vault
        try await Task.detached(priority: .utility) {
            try CoordinatedDisk.reading(url) { source in
                if sealed {
                    // The cloud's sealed file is checked against the digest, then kept as it is
                    // (same vault, same name): it is never written in the clear.
                    guard let vault else { throw GotItVault.locked }
                    let media = try vault.openMedia(at: source)
                    var hasher = SHA256Stream()
                    var offset = 0
                    while offset < media.size {
                        let piece = try media.read(at: offset, count: min(GotItVault.chunk, media.size - offset))
                        guard !piece.isEmpty else { break }
                        hasher.update(piece); offset += piece.count
                    }
                    guard hasher.hex() == digest else { throw GotItVault.damaged }
                    let name = try vault.assetName(digest) + "." + GotItVault.mediaExtension
                    let dest = files.folder.appendingPathComponent(name)
                    let temporary = files.folder.appendingPathComponent(".\(UUID().uuidString).part")
                    try FileManager.default.createDirectory(at: files.folder, withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: source, to: temporary)
                    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: temporary.path)
                    do { try FileManager.default.moveItem(at: temporary, to: dest) }
                    catch {
                        try? FileManager.default.removeItem(at: temporary)
                        if !FileManager.default.fileExists(atPath: dest.path) { throw error }
                    }
                } else {
                    guard try LibraryFiles.sha256(of: source) == digest else { throw GotItVault.damaged }
                    try files.store(fileAt: source, ext: ext)
                }
            }
        }.value
    }

    // MARK: Sync state (ids and signatures of what was synced), beside the notes

    private var stateURL: URL { directory.appendingPathComponent(AppCloud.stateFileName) }
    func loadSyncState() -> Data? { LocalSeal.read(stateURL, .cloud) }
    func saveSyncState(_ data: Data) throws { try LocalSeal.write(data, to: stateURL, .cloud) }

    // MARK: Conversion

    struct Converted { var candidates: [CanvasDocument]; var media: [String]; var pending: PendingPictures? }

    /// A note from the cloud as this app keeps it: the iPhone's own copy when Windows did not change
    /// it; otherwise converted, with the main text laid out on the pages, the handwriting as drawings,
    /// emoji stickers and PDF pages (backgrounds, header and footer) drawn as pictures.
    /// Simpler forms follow, in case the store refuses one (the text in one box; without drawings).
    private func notes(from doc: [String: Any]) throws -> Converted {
        let known = mediaTypes
        let imported = try WindowsNote.importing(doc) { hash, _ in
            known[hash].map { Asset(hash: hash, mediaType: $0, byteCount: 0) }
        }
        let media = Array(Set(imported.media.keys).union(imported.document.assets.map(\.hash)).union(WindowsNote.derivedMedia(imported.document)))
        if imported.native { return Converted(candidates: [imported.document], media: media, pending: nil) }
        pictureCache = [:]
        let id = WindowsNote.id(imported.document.id)
        var candidates: [CanvasDocument] = []
        var complete = true
        func finish(_ document: CanvasDocument, strokes: Bool) {
            var out = dressEmoji(document, imported.emojis)
            complete = drawPDFs(&out, backgrounds: imported.backgrounds, bands: imported.bandPDFs) && complete
            if strokes {
                do { out = try drawStrokes(imported.strokes, into: out) } catch { refused(id, error) }
            }
            out.revision = imported.document.revision
            out.updatedAt = imported.document.updatedAt
            candidates.append(out)
        }
        do { finish(try layOut(imported), strokes: true) } catch { refused(id, error) }
        finish(imported.flattened(), strokes: true)
        finish(imported.flattened(), strokes: false)
        cloud?.losses.formUnion(imported.losses)
        let pending = complete ? nil : PendingPictures(
            backgrounds: Dictionary(uniqueKeysWithValues: imported.backgrounds.map { ($0.key.uuidString, $0.value) }),
            bands: Dictionary(uniqueKeysWithValues: imported.bandPDFs.map { ($0.key.rawValue, $0.value) }))
        return Converted(candidates: candidates, media: media, pending: pending)
    }

    /// Windows' emoji stickers as the iPhone's: the emoji drawn as a picture that keeps the emoji with it.
    private func dressEmoji(_ original: CanvasDocument, _ emojis: [UUID: String]) -> CanvasDocument {
        var document = original
        for (blockID, emoji) in emojis {
            guard let index = document.blocks.firstIndex(where: { $0.id == blockID }), let app, let png = AppModel.emojiPNG(emoji),
                  var asset = try? app.storeAsset(png, mediaType: "image/png") else { continue }
            asset.derivatives = [WindowsNote.emojiDerivative(emoji)]
            register(asset, in: &document)
            document.blocks[index].content = .sticker(AssetReference(hash: asset.hash))
            document.blocks[index].style = BlockStyle()
        }
        return document
    }

    private func register(_ asset: Asset, in document: inout CanvasDocument) {
        if let i = document.assets.firstIndex(where: { $0.hash == asset.hash }) {
            if document.assets[i].derivatives.isEmpty { document.assets[i].derivatives = asset.derivatives }
        } else {
            document.assets.append(asset)
        }
    }

    /// PDF pages under pages and in the header or footer, drawn as pictures that keep the PDF page they
    /// show (it goes back to Windows as the PDF). false when a PDF has not arrived yet: drawn in a later round.
    private func drawPDFs(_ document: inout CanvasDocument, backgrounds: [UUID: WindowsNote.PDFPage],
                          bands: [WindowsNote.BandPlace: String]) -> Bool {
        var complete = true
        for (pageID, pdf) in backgrounds {
            guard let index = document.pages.firstIndex(where: { $0.id == pageID }) else { continue }
            guard let asset = pdfPicture(pdf, fitting: document.canvas.size, png: false) else { complete = false; continue }
            register(asset, in: &document)
            document.pages[index].background = asset.hash
        }
        for (place, hash) in bands {
            guard let asset = pdfPicture(.init(hash: hash, page: 0), fitting: CanvasSize(width: 800, height: 400), png: true) else { complete = false; continue }
            register(asset, in: &document)
            switch place {
            case .header: document.canvas.header?.image = asset.hash
            case .footer: document.canvas.footer?.image = asset.hash
            }
        }
        return complete
    }

    /// Pictures drawn for the note being converted (its simpler forms use them again).
    private var pictureCache: [WindowsNote.PDFPage: Asset] = [:]

    private func pdfPicture(_ pdf: WindowsNote.PDFPage, fitting size: CanvasSize, png: Bool) -> Asset? {
        if let kept = pictureCache[pdf] { return kept }
        guard let app, files.exists(pdf.hash), let data = try? files.data(pdf.hash),
              let document = PDFDocument(data: data), !document.isLocked, let page = document.page(at: min(pdf.page, max(0, document.pageCount - 1))) else { return nil }
        let bounds = page.bounds(for: .mediaBox)
        let rotated = page.rotation % 180 != 0
        let source = CGSize(width: rotated ? bounds.height : bounds.width, height: rotated ? bounds.width : bounds.height)
        guard source.width > 0, source.height > 0 else { return nil }
        let scale = 2 * min(size.width / source.width, size.height / source.height)
        let picture = page.thumbnail(of: CGSize(width: source.width * scale, height: source.height * scale), for: .mediaBox)
        guard let bytes = png ? picture.pngData() : picture.jpegData(compressionQuality: 0.85),
              var asset = try? app.storeAsset(bytes, mediaType: png ? "image/png" : "image/jpeg") else { return nil }
        asset.derivatives = [WindowsNote.pdfDerivative(pdf, byteCount: Int64(data.count))]
        pictureCache[pdf] = asset
        return asset
    }

    // MARK: PDF pages waiting for their PDF

    /// Pages and bands of a note whose PDF had not arrived when the note came.
    struct PendingPictures: Codable {
        var backgrounds: [String: WindowsNote.PDFPage]
        var bands: [String: String]
    }
    static let pendingKey = CloudPictures.pendingKey
    static func loadPending() -> [String: PendingPictures] { CloudPictures.load() }
    static func savePending(_ pending: [String: PendingPictures]) { CloudPictures.save(pending) }

    /// Draws the PDF pages whose PDF has arrived since. Returns the notes changed (the note keeps its
    /// date and revision: nothing goes back to the cloud for it).
    func finishPendingPictures() async -> Set<String> {
        var all = Self.loadPending()
        pictureCache = [:]
        guard !all.isEmpty, let summaries = try? await store.listDocuments() else { return [] }
        var changed: Set<String> = []
        for (id, pending) in all {
            guard let uuid = Self.uuid(id), let summary = summaries.first(where: { $0.id == uuid }) else { all[id] = nil; continue }
            let needed = Set(pending.backgrounds.values.map(\.hash)).union(pending.bands.values)
            guard needed.allSatisfy({ files.exists($0) }), var document = try? await store.load(uuid) else { continue }
            let backgrounds = Dictionary(uniqueKeysWithValues: pending.backgrounds.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } })
            let bands = Dictionary(uniqueKeysWithValues: pending.bands.compactMap { key, value in WindowsNote.BandPlace(rawValue: key).map { ($0, value) } })
            guard drawPDFs(&document, backgrounds: backgrounds, bands: bands) else { continue }
            do {
                try await store.put(document, folder: summary.folderID, trashedAt: summary.trashedAt)
                changed.insert(id)
            } catch { refused(id, error) }
            all[id] = nil
        }
        Self.savePending(all)
        return changed
    }

    /// The main text in one story laid out on the pages (as Word documents are), its pictures and
    /// tables put where they fall in the text.
    private func layOut(_ imported: WindowsNote.Imported) throws -> CanvasDocument {
        var document = imported.document
        guard let story = imported.story else { return document }
        document.defaultStyle = imported.storyStyle
        let area = document.canvas.textArea
        var pictures: [Int: Asset] = [:]
        var objects: [DocxObject] = []
        for object in story.objects {
            switch object.kind {
            case .image(let hash, let width, let height):
                let asset = document.assets.first { $0.hash == hash } ?? Asset(hash: hash, mediaType: "image/png", byteCount: 0)
                var size = CGSize(width: width ?? 0, height: height ?? 0)
                if size.width <= 0 || size.height <= 0 {
                    if let picture = app?.image(hash), picture.size.width > 0 {
                        let w = width ?? min(Double(picture.size.width), area.width)
                        size = CGSize(width: w, height: w * Double(picture.size.height / picture.size.width))
                    } else {
                        size = CGSize(width: min(240, area.width), height: 180)
                    }
                }
                if size.width > area.width { size = CGSize(width: area.width, height: size.height * area.width / size.width) }
                pictures[objects.count] = asset
                objects.append(DocxObject(kind: .image(DocxImage(data: Data(), mediaType: asset.mediaType, width: size.width, height: size.height)),
                                          placement: .inline(object.alignment), offset: object.offset))
            case .table(let table):
                let columns = max(1, table.cells.map(\.count).max() ?? 1)
                var canvasTable = CanvasTable(rows: max(1, table.cells.count), columns: columns, width: area.width, headerRow: false,
                                              borderColor: table.borderColor, borderWidth: table.borderWidth)
                for (r, row) in table.cells.enumerated() where r < canvasTable.rowCount {
                    for (c, cell) in row.enumerated() where c < columns { canvasTable.cells[r][c] = cell }
                }
                if let fractions = table.columnFractions, fractions.count == columns {
                    canvasTable.columnWidths = fractions.map { max(CanvasTable.minimumColumnWidth, $0 * area.width) }
                }
                objects.append(DocxObject(kind: .table(canvasTable), placement: .inline(object.alignment), offset: object.offset))
            }
        }
        // The text is laid out on the pages alone; Windows' objects go back on top of it after.
        var empty = document
        empty.blocks = []; empty.relations = []
        let content = DocxContent(runs: story.runs, objects: objects)
        let commands = try WordDocuments.commands(for: content, into: empty, pictures: pictures)
        var laid = try CommandEngine.applying(commands, to: empty)
        let above = (laid.blocks.filter { $0.parentID == nil }.map(\.order).max() ?? -1) + 1
        laid.blocks += document.blocks.map { block in
            var moved = block
            if moved.parentID == nil { moved.order += above }
            return moved
        }
        laid.relations = document.relations
        return laid
    }

    /// Each page's handwriting from Windows becomes the page's drawing.
    private func drawStrokes(_ strokes: [UUID: [WindowsNote.Stroke]], into original: CanvasDocument) throws -> CanvasDocument {
        var document = original
        for page in document.pages {
            guard let list = strokes[page.id], !list.isEmpty else { continue }
            let drawing = PKDrawing(strokes: list.compactMap(Self.pkStroke))
            guard !drawing.strokes.isEmpty, let app else { continue }
            let asset = try app.storeAsset(drawing.dataRepresentation(), mediaType: "application/x-pencilkit")
            if !document.assets.contains(where: { $0.hash == asset.hash }) { document.assets.append(asset) }
            let order = (document.blocks.filter { $0.parentID == nil }.map(\.order).max() ?? -1) + 1
            let block = CanvasBlock(order: order, layout: .init(mode: .absolute, frame: .init(x: 0, y: 0, width: document.canvas.size.width, height: document.canvas.size.height), zIndex: 1000),
                                    content: .drawing(AssetReference(hash: asset.hash)), presentation: .init(wrap: .none), pageID: page.id)
            document.blocks.append(block)
        }
        return document
    }

    static func pkStroke(_ s: WindowsNote.Stroke) -> PKStroke? {
        guard !s.points.isEmpty else { return nil }
        let type: PKInk.InkType = s.tool == "marker" ? .marker : s.tool == "pencil" ? .pencil : .pen
        let ink = PKInk(type, color: color(s.color))
        let width = max(0.5, s.width)
        let points = s.points.enumerated().map { index, point -> PKStrokePoint in
            let pressure = index < s.pressures.count ? s.pressures[index] : 0.5
            return PKStrokePoint(location: CGPoint(x: point.x, y: point.y), timeOffset: Double(index) * 0.008,
                                 size: CGSize(width: width, height: width), opacity: 1, force: CGFloat(max(0.05, min(1, pressure)) * 2),
                                 azimuth: 0, altitude: .pi / 2)
        }
        return PKStroke(ink: ink, path: PKStrokePath(controlPoints: points, creationDate: Date()))
    }

    /// The handwriting of each page, in page coordinates (Windows keeps strokes, not drawings).
    private func strokes(of document: CanvasDocument) -> [UUID: [WindowsNote.Stroke]] {
        var out: [UUID: [WindowsNote.Stroke]] = [:]
        let data: (String) -> Data? = { [files] in try? files.data($0) }
        for block in document.blocks {
            guard case .drawing(let reference) = block.content, let page = document.pageID(for: block.id),
                  let drawing = try? DrawingStorage.drawing(reference, data: data) else { continue }
            let origin = CGPoint(x: block.layout.frame.x, y: block.layout.frame.y)
            for stroke in drawing.strokes {
                var points: [CanvasPoint] = [], pressures: [Double] = [], widths: [Double] = []
                for point in stroke.path {
                    let location = point.location.applying(stroke.transform)
                    points.append(CanvasPoint(x: Double(location.x + origin.x), y: Double(location.y + origin.y)))
                    pressures.append(point.force > 0 ? min(1, max(0.05, Double(point.force) / 2)) : 0.5)
                    widths.append(Double(point.size.width))
                }
                guard !points.isEmpty else { continue }
                let tool: String
                switch stroke.ink.inkType {
                case .marker: tool = "marker"
                case .pencil: tool = "pencil"
                default: tool = "pen"
                }
                let width = widths.isEmpty ? 2 : (widths.reduce(0, +) / Double(widths.count) * 100).rounded() / 100
                out[page, default: []].append(.init(tool: tool, color: hex(stroke.ink.color), width: width, points: points, pressures: pressures))
            }
        }
        return out
    }

    static func color(_ hex: String) -> UIColor {
        let text = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard text.count == 6 || text.count == 8, let value = UInt64(text, radix: 16) else { return .black }
        let rgba = text.count == 8 ? value : (value << 8) | 255
        return UIColor(red: CGFloat((rgba >> 24) & 255) / 255, green: CGFloat((rgba >> 16) & 255) / 255,
                       blue: CGFloat((rgba >> 8) & 255) / 255, alpha: CGFloat(rgba & 255) / 255)
    }

    private func hex(_ color: UIColor) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)).getRed(&r, green: &g, blue: &b, alpha: &a)
        func byte(_ v: CGFloat) -> Int { Int((min(1, max(0, v)) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(r), byte(g), byte(b))
    }
}

extension AppCloud {
    static let stateFileName = "nuvem-estado.json"
}

/// SHA-256 fed in pieces.
struct SHA256Stream {
    private var hasher = CryptoKit.SHA256()
    mutating func update(_ data: Data) { hasher.update(data: data) }
    func hex() -> String { hasher.finalize().map { String(format: "%02x", $0) }.joined() }
    static func hex(_ data: Data) -> String { var stream = SHA256Stream(); stream.update(data); return stream.hex() }
}

// MARK: - iCloud Drive

/// Files in iCloud Drive (or another provider's folder) read and written through file coordination,
/// and files still in the cloud asked for (since iOS 18.4 they are not downloaded by themselves).
final class CoordinatedDisk: LocalDisk {
    static func reading<T>(_ url: URL, options: NSFileCoordinator.ReadingOptions = [], _ body: (URL) throws -> T) throws -> T {
        var failure: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: options, error: &failure) { coordinated in
            result = Result { try body(coordinated) }
        }
        if let failure { throw failure }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    static func writing<T>(_ url: URL, options: NSFileCoordinator.WritingOptions, _ body: (URL) throws -> T) throws -> T {
        var failure: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: options, error: &failure) { coordinated in
            result = Result { try body(coordinated) }
        }
        if let failure { throw failure }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        return try result.get()
    }

    /// Launch review: only the names. A coordinated read of a folder in iCloud Drive otherwise downloads all
    /// that is in it first (every media of a "midias" subfolder), with the screen waiting; the items the round
    /// needs are asked for one by one (requestDownload) and read when they are here.
    override func list(_ url: URL) throws -> [String] {
        try Self.reading(url, options: .immediatelyAvailableMetadataOnly) { try super.list($0) }
    }
    override func read(_ url: URL) throws -> Data { try Self.reading(url) { try super.read($0) } }
    override func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.writing(url, options: .forReplacing) { try super.write(data, to: $0) }
    }
    override func copy(_ source: URL, to dest: URL) throws {
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.reading(source) { from in
            try Self.writing(dest, options: .forReplacing) { to in try super.copy(from, to: to) }
        }
    }
    override func remove(_ url: URL) throws { try Self.writing(url, options: .forDeleting) { try super.remove($0) } }
    override func requestDownload(_ url: URL) {
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
    }
}

/// The PDF pages waiting for their PDF, kept in the app's settings. They name the PDFs by their SHA-256, so in
/// the vault the list is sealed ("GIL1", purpose "nuvem"): security review A-5.
enum CloudPictures {
    static let pendingKey = "nuvemPDFsPendentes"

    static func load() -> [String: AppCloudLibrary.PendingPictures] {
        guard var data = UserDefaults.standard.data(forKey: pendingKey) else { return [:] }
        if GotItVault.isSealedLocal(data) {
            guard let vault = LocalSeal.vault, let open = try? vault.open(local: data, purpose: LocalSeal.Purpose.cloud.rawValue) else { return [:] }
            data = open
        }
        return (try? JSONDecoder().decode([String: AppCloudLibrary.PendingPictures].self, from: data)) ?? [:]
    }

    static func save(_ pending: [String: AppCloudLibrary.PendingPictures]) {
        guard !pending.isEmpty, var data = try? JSONEncoder().encode(pending) else {
            UserDefaults.standard.removeObject(forKey: pendingKey); return
        }
        if let vault = LocalSeal.vault {
            guard let sealed = try? vault.seal(local: data, purpose: LocalSeal.Purpose.cloud.rawValue) else { return }
            data = sealed
        }
        UserDefaults.standard.set(data, forKey: pendingKey)
    }

    /// After the vault opens: a list written in clear before (an older version, or before the vault) is sealed.
    static func resealPending() {
        guard LocalSeal.vault != nil, let data = UserDefaults.standard.data(forKey: pendingKey), !GotItVault.isSealedLocal(data) else { return }
        save((try? JSONDecoder().decode([String: AppCloudLibrary.PendingPictures].self, from: data)) ?? [:])
    }
}
