import SwiftUI
import GotItCloud
import GotItDomain
import GotItVault

/// Encrypted sending between Got It! and Prumo PDF (Envelope Color v1), as in Got It! for Windows 0.5.0:
/// - Ajustes › Cofre › Prumo PDF: the exchange folder (picked in Files, iCloud Drive usually) holds the two
///   apps' cards; both apps show the same code and only after the person confirms it the Prumo vault is a partner.
/// - "Enviar ao Prumo PDF (cifrado)": with the vault on and Prumo connected, the document leaves as a PDF
///   sealed for Prumo's vault (.prumoenv), written to the exchange folder and offered to share. The PDF is made
///   and sealed in memory: it is never on disk unencrypted.
/// - A .gotitenv from Prumo (opened from Files or "Abrir em…", or waiting in the exchange folder) becomes a new
///   note with the PDF's pages, kept in the vault; the envelope is deleted.
/// The exchange keys are sealed by the vault (troca.gotit, as on Windows) and travel with the sealed cloud,
/// so every device of the same vault has the same identity (Prumo keeps one partner per vault).
@Observable @MainActor
final class AppExchange {
    static let bookmarkKey = "trocaPasta"
    static let fileName = "troca.gotit"
    static let folderName = "Envios cifrados"
    static let me = "gotit", peer = "prumo"

    private(set) var folderTitle: String?
    private(set) var partner: ColorEnvelope.Partner?
    /// Envelopes for this vault waiting in the exchange folder.
    private(set) var waiting: [URL] = []
    /// Envelopes opened from Files while the library was locked: received after the unlock.
    @ObservationIgnored private var queued: [URL] = []

    @ObservationIgnored private var folder: URL?
    @ObservationIgnored private var scopedRoot: URL?
    @ObservationIgnored private var cached: (vault: String, identity: ColorEnvelope.Identity)?
    @ObservationIgnored weak var app: AppModel?

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) { resolve(data) }
    }

    // MARK: The exchange folder

    private func resolve(_ data: Data) {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return }
        if url.startAccessingSecurityScopedResource() { scopedRoot = url }
        folder = url.lastPathComponent == Self.folderName ? url
            : url.appendingPathComponent("Color Software", isDirectory: true).appendingPathComponent(Self.folderName, isDirectory: true)
        folderTitle = folder.map { FileManager.default.displayName(atPath: $0.deletingLastPathComponent().path) + " › " + Self.folderName }
        if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(fresh, forKey: Self.bookmarkKey)
        }
    }

    /// The folder picked in Files: "Color Software/Envios cifrados" is made inside it (unless it is that folder).
    func choose(_ url: URL) throws {
        scopedRoot?.stopAccessingSecurityScopedResource(); scopedRoot = nil
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey)
        resolve(bookmark)
        refresh()
    }

    // MARK: The identity (kept in the vault)

    private var localFile: URL? { app?.directory?.appendingPathComponent(Self.fileName) }

    /// The exchange keys of the open vault, made at the first connection. nil without the vault or locked.
    func identity(creating: Bool = true) throws -> ColorEnvelope.Identity? {
        guard let app, let vault = app.vault, !app.isLocked, let file = localFile else { return nil }
        if let cached, cached.vault == vault.vaultID { return cached.identity }
        if FileManager.default.fileExists(atPath: file.path) {
            let identity = try ColorEnvelope.Identity(data: try vault.open(blob: Data(contentsOf: file), aad: "troca"))
            cached = (vault.vaultID, identity)
            return identity
        }
        guard creating else { return nil }
        let identity = ColorEnvelope.Identity.new()
        try save(identity)
        return identity
    }

    private func save(_ identity: ColorEnvelope.Identity) throws {
        guard let app, let vault = app.vault, let file = localFile else { throw GotItVault.locked }
        try vault.seal(blob: identity.data, aad: "troca").write(to: file, options: [.atomic, .completeFileProtection])
        cached = (vault.vaultID, identity)
        partner = identity.partner(app: Self.peer)
    }

    func myCard() throws -> ColorEnvelope.Card? {
        guard let vault = app?.vault, let identity = try self.identity() else { return nil }
        return try identity.card(app: Self.me, vaultID: vault.vaultID)
    }

    /// The library closed (locked, or the vault changed): the keys are forgotten.
    func forget() { cached = nil; partner = nil; waiting = [] }

    /// Reads the partner again and looks for envelopes waiting in the folder.
    func refresh() {
        partner = (try? self.identity(creating: false))?.partner(app: Self.peer)
        waiting = lookForEnvelopes()
        if !queued.isEmpty, app?.store != nil, app?.isLocked == false {
            let urls = queued; queued = []
            Task { for url in urls { await self.opened(url) } }
        }
    }

    /// A .gotitenv opened from Files or "Abrir em…".
    func opened(_ url: URL) async {
        guard let app else { return }
        guard app.store != nil, !app.isLocked else { queued.append(url); return }
        do { _ = try await receive(url) }
        catch let failure as ColorEnvelope.Failure where failure.kind == .unknownSender {
            app.error = "Este envio veio de um cofre do Prumo PDF que não está conectado ao Got It!. Conecte os dois em Ajustes › Cofre › Prumo PDF e abra o envio de novo."
        } catch {
            app.error = "Não foi possível abrir o envio: \(error.localizedDescription)"
        }
    }

    // MARK: Connecting

    enum Step { case needsVault, needsFolder, waitingForPrumo, confirm(code: String, card: ColorEnvelope.Card) }

    /// Publishes this vault's card in the exchange folder and reads Prumo's: what the person does next.
    func prepareConnection() throws -> Step {
        guard app?.vault != nil, app?.isLocked == false else { return .needsVault }
        guard let folder, let mine = try myCard() else { return .needsFolder }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try write(mine.data, to: folder.appendingPathComponent("cartao-\(Self.me).json"))
        guard let theirs = publishedCard() else { return .waitingForPrumo }
        return .confirm(code: ColorEnvelope.pairingCode(mine, theirs), card: theirs)
    }

    /// Prumo's card in the folder (or nil). Not trusted by itself: the code is checked on both screens.
    private func publishedCard() -> ColorEnvelope.Card? {
        guard let folder else { return nil }
        let url = folder.appendingPathComponent("cartao-\(Self.peer).json")
        guard let data = try? read(url), let card = try? ColorEnvelope.Card(data: data), card.app == Self.peer else { return nil }
        return card
    }

    func connect(_ card: ColorEnvelope.Card) throws {
        guard var identity = try self.identity() else { throw GotItVault.locked }
        try identity.add(card)
        try save(identity)
        app?.cloud.exchangeChanged()
    }

    func disconnect() throws {
        guard var identity = try self.identity(creating: false), let partner else { return }
        identity.remove(partner.card)
        try save(identity)
        app?.cloud.exchangeChanged()
    }

    // MARK: Sending

    /// The PDF (in memory) sealed for the connected Prumo vault: written to the exchange folder (or, without
    /// one, to the temporary folder) as "<name>.prumoenv". Returns where, to offer it to share.
    func send(pdf: Data, name: String) throws -> URL {
        guard let app, let vault = app.vault, let identity = try self.identity(), let partner else { throw GotItVault.locked }
        let fileName = ColorEnvelope.safeName(name)
        let meta: [String: Any] = ["name": fileName, "kind": "pdf", "from_app": Self.me,
                                   "from_version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"]
        let envelope = try ColorEnvelope.seal(pdf, meta: meta, from: identity, senderCard: try identity.card(app: Self.me, vaultID: vault.vaultID), to: partner.card)
        let target = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("Envio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let stem = (fileName as NSString).deletingPathExtension.isEmpty ? "Documento" : (fileName as NSString).deletingPathExtension
        let ext = ColorEnvelope.extensions[Self.peer]!
        var dest = target.appendingPathComponent("\(stem).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) { dest = target.appendingPathComponent("\(stem) (\(n)).\(ext)"); n += 1 }
        try write(envelope, to: dest)
        return dest
    }

    // MARK: Receiving

    static func isEnvelope(_ url: URL) -> Bool { url.pathExtension.lowercased() == ColorEnvelope.extensions[me] }

    /// An envelope from Prumo → a new note with the PDF's pages; the envelope is deleted. The note's id.
    func receive(_ url: URL) async throws -> UUID {
        guard let app, let vault = app.vault, !app.isLocked else {
            throw ColorEnvelope.Failure(kind: .other, message: "Para receber envios cifrados do Prumo PDF, ligue o cofre (Ajustes › Cofre) e conecte-o ao Prumo PDF.")
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let identity = try self.identity() else { throw GotItVault.locked }
        let opened = try coordinated(url, writing: false) { try ColorEnvelope.open(fileAt: $0, as: identity, vaultID: vault.vaultID) }
        let name = ColorEnvelope.safeName(opened.meta["name"])
        guard name.lowercased().hasSuffix(".pdf"), opened.data.prefix(5) == Data("%PDF-".utf8) else {
            throw ColorEnvelope.Failure(kind: .other, message: "O envio não é um PDF.")
        }
        let id = try await app.createNote(fromPDF: opened.data, title: (name as NSString).deletingPathExtension)
        try? coordinated(url, writing: true) { try FileManager.default.removeItem(at: $0) }
        waiting.removeAll { $0 == url }
        return id
    }

    /// .gotitenv files in the exchange folder sent to this vault.
    private func lookForEnvelopes() -> [URL] {
        guard let folder, let vault = app?.vault, app?.isLocked == false,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        return names.compactMap { name -> URL? in
            if let target = CloudDisks.placeholderTarget(name), target.lowercased().hasSuffix(".gotitenv") {
                try? FileManager.default.startDownloadingUbiquitousItem(at: folder.appendingPathComponent(name))
                return nil
            }
            let url = folder.appendingPathComponent(name)
            guard Self.isEnvelope(url), let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            guard let head = try? handle.read(upToCount: ColorEnvelope.headSize), let ends = try? ColorEnvelope.peek(head),
                  ends.to == vault.vaultID else { return nil }
            return url
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: The cloud carries the keys (as Got It! for Windows 0.6.4)

    /// After a round of the sealed cloud: troca.gotit here and in the cloud folder become one.
    func syncWithCloud(root: URL, disk: any CloudDisk) {
        guard let app, let vault = app.vault, !app.isLocked, let file = localFile else { return }
        let cloudFile = root.appendingPathComponent(Self.fileName)
        let local = (try? Data(contentsOf: file)).map { ($0, (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        let cloud = disk.isPlainFile(cloudFile) ? (try? disk.read(cloudFile)).map { ($0, disk.modified(cloudFile) ?? .distantPast) } : nil
        if cloud == nil, disk.exists(CloudDisks.placeholder(for: cloudFile)) { disk.requestDownload(cloudFile); return }
        let writes = ColorEnvelope.syncIdentity(local: local.map { (data: $0.0, date: $0.1) }, cloud: cloud.map { (data: $0.0, date: $0.1) },
                                                open: { try vault.open(blob: $0, aad: "troca") }, seal: { try vault.seal(blob: $0, aad: "troca") })
        if let up = writes.cloud { try? disk.write(up, to: cloudFile) }
        if let down = writes.local, (try? down.write(to: file, options: [.atomic, .completeFileProtection])) != nil {
            cached = nil
            refresh()
        }
    }

    // MARK: Files in iCloud Drive

    private func coordinated<T>(_ url: URL, writing: Bool, _ body: (URL) throws -> T) throws -> T {
        var failure: NSError?, result: Result<T, Error>?
        let coordinator = NSFileCoordinator()
        if writing {
            coordinator.coordinate(writingItemAt: url, options: .forDeleting, error: &failure) { target in result = Result { try body(target) } }
        } else {
            coordinator.coordinate(readingItemAt: url, options: [], error: &failure) { target in result = Result { try body(target) } }
        }
        if let failure { throw failure }
        return try result!.get()
    }

    private func read(_ url: URL) throws -> Data { try coordinated(url, writing: false) { try Data(contentsOf: $0) } }

    private func write(_ data: Data, to url: URL) throws {
        var failure: NSError?, thrown: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &failure) { target in
            do { try data.write(to: target, options: .atomic) } catch { thrown = error }
        }
        if let error = failure ?? thrown { throw error }
    }
}

extension AppModel {
    /// A PDF that arrived (from Prumo PDF) as a new note: one page per PDF page, drawn as the page's background,
    /// with the PDF kept beside the pictures (it goes to Windows as the PDF). Opened at once.
    func createNote(fromPDF data: Data, title: String) async throws -> UUID {
        guard let store else { throw GotItVault.locked }
        await flushSaves()
        var note = CanvasDocument(title: String((title.isEmpty ? "PDF" : title).prefix(200)), defaultStyle: .init(fontSize: 18))
        note.canvas.margins = .word
        let size = note.canvas.size
        let rendered = try await Task.detached(priority: .userInitiated) { try Self.renderPDFPages(data, fitting: size, limit: Self.pdfPageLimit) }.value
        let original = try storeAsset(data, mediaType: "application/pdf")
        for (index, picture) in rendered.pages.enumerated() {
            var asset = try storeAsset(picture, mediaType: "image/jpeg")
            asset.derivatives = [WindowsNote.pdfDerivative(.init(hash: original.hash, page: index), byteCount: original.byteCount)]
            if !note.assets.contains(where: { $0.hash == asset.hash }) { note.assets.append(asset) }
            if index == 0 { note.pages[0].background = asset.hash }
            else { note.pages.append(CanvasPage(title: "\(note.title) – \(index + 1)", background: asset.hash)) }
        }
        let created = try await store.create(note)
        try await file(created)
        try await refresh()
        await open(created.id)
        if rendered.total > rendered.pages.count {
            self.error = "O PDF tem \(rendered.total) páginas; foram trazidas as \(rendered.pages.count) primeiras."
        }
        return created.id
    }
}
