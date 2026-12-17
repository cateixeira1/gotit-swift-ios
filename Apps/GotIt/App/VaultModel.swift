import SwiftUI
import GotItDomain
import GotItPersistence
import GotItVault

/// The vault of the library on iPhone and iPad (cofre-gotit v1, the same as Got It! for Windows):
/// turning it on and off, unlocking (password, recovery key, Face ID), locking.
///
/// In the vault, on disk: the rows of the database sealed field by field (titles, texts, drawings'
/// references, history, folder names), the media as .gotitc named by an HMAC, the thumbnails and the
/// smaller copies of pictures, the gallery of headers and footers, the links to Word files and the
/// journal of edits in progress sealed with the vault's local keys. The search index, the links
/// between notes and the search by meaning live in memory only, made again after each unlock.
extension AppModel {
    var databaseURL: URL? { directory?.appendingPathComponent("notes.sqlite") }
    private var assetsFolder: URL? { directory?.appendingPathComponent("assets") }
    /// Written before the library comes out of the vault and removed at the end: an interrupted
    /// exit goes on at the next unlock.
    private var leavingMarker: URL? { directory?.appendingPathComponent("cofre-desligando") }
    private static let cachesClearedKey = "cofreCachesLimpos"

    var biometricsOn: Bool { vault.map { BiometricKey.isStored(for: $0.vaultID) } ?? false }

    // MARK: Unlocking

    /// Opens the library with the password; nil when it opened, otherwise what to tell.
    func unlock(password: String) async -> String? {
        guard let vault, isLocked else { return nil }
        if let wait = VaultLockSettings.waitUntil {
            return "Muitas senhas erradas. Tente de novo em \(Int(wait.timeIntervalSinceNow.rounded(.up))) s."
        }
        let opened = (try? await Task.detached(priority: .userInitiated) { try vault.unlock(password: password) }.value) ?? false
        guard opened else {
            VaultLockSettings.failed()
            return "Senha incorreta."
        }
        VaultLockSettings.succeeded()
        return await openUnlocked()
    }

    /// Unlocks with the recovery key (the password was forgotten). The library opens after a new
    /// password is saved (`openAfterRecovery`). nil when the key is right.
    func unlock(recovery code: String) async -> String? {
        guard let vault, isLocked else { return nil }
        if let wait = VaultLockSettings.waitUntil {
            return "Muitas tentativas erradas. Tente de novo em \(Int(wait.timeIntervalSinceNow.rounded(.up))) s."
        }
        do {
            guard try vault.unlock(recovery: code) else {
                VaultLockSettings.failed()
                return "Esta chave não abre este cofre."
            }
        } catch { return error.localizedDescription }
        VaultLockSettings.succeeded()
        return nil
    }

    func openAfterRecovery(newPassword: String) async -> String? {
        do { try await changeVaultPassword(newPassword) } catch { return "Não foi possível salvar a senha nova. \(error.localizedDescription)" }
        return await openUnlocked()
    }

    /// Face ID (or Touch ID). nil when it opened; "" when it was cancelled.
    func unlockWithBiometrics() async -> String? {
        guard let vault, isLocked, BiometricKey.isStored(for: vault.vaultID) else { return "" }
        guard let master = await BiometricKey.load(vaultID: vault.vaultID, reason: "Destrancar os documentos e as notas do Got It!") else { return "" }
        guard vault.unlock(master: master) else {
            BiometricKey.remove()
            return "O \(BiometricKey.name) não abre mais este cofre. Use a senha."
        }
        return await openUnlocked()
    }

    private func openUnlocked() async -> String? {
        do {
            try await openLibrary()
            return nil
        } catch {
            await closeLibrary()
            vault?.lockNow(); LocalSeal.vault = nil
            isLocked = true
            return "Não foi possível abrir a biblioteca. \(error.localizedDescription)"
        }
    }

    // MARK: Locking

    /// Saves what is being saved, closes the notes and forgets the keys and everything read.
    func lockVault() async {
        guard let vault, !isLocked, vaultWork == nil else { return }
        await closeLibrary()
        vault.lockNow()
        LocalSeal.vault = nil
        isLocked = true
        lockingSoon = false
        TemporaryFiles.removeAll()          // copies made to share (Word, PDF, media) are in clear
    }

    /// The app left the screen or came back to it (Ajustes › Cofre › Trancar).
    func sceneChanged(_ phase: ScenePhase) {
        guard vault != nil, !isLocked else { leftAt = nil; return }
        switch phase {
        case .background:
            leftAt = leftAt ?? Date()
            if VaultLockSettings.delayMinutes == 0 { lockingSoon = true; Task { await lockVault() } }
        case .active:
            if let leftAt, Date().timeIntervalSince(leftAt) >= Double(VaultLockSettings.delayMinutes) * 60 {
                // Covered at once, so nothing shows while the notes are being closed.
                lockingSoon = true
                Task { await lockVault() }
            }
            leftAt = nil
        default: break
        }
    }

    /// Waits for the edits on screen to be saved (at most a few seconds).
    func flushSaves() async {
        var waited = 0
        while (isSaving || !pending.isEmpty) && waited < 200 {
            try? await Task.sleep(for: .milliseconds(25)); waited += 1
        }
    }

    /// Closes the store and lets go of everything read from the library (the vault stays as it is).
    func closeLibrary() async {
        await flushSaves()
        cloud.libraryClosed()
        exchange.forget()
        await cloud.waitIdle()
        semantic.detach()
        assistant.clear(); assistant.scope = []
        try? await store?.close()
        store = nil; journal = nil; pending = []; committedOperations = []
        document = nil; selectedPageID = nil; summaries = []; folders = []
        noteMetadata = [:]; previewRevisions = [:]; lastPreviewTime = .distantPast
        returnStack = []; reveal = nil
        images.removeAllObjects(); mediaLoaders = [:]
        bandLibrary = BandLibrary(); files = nil
        nextAssetCleanup = .distantPast
    }

    // MARK: Into the vault and out of it

    /// Creates the vault and puts the library in it. Returns the recovery key, to show once.
    func enableVault(password: String) async throws -> String {
        guard vault == nil, let root = directory else { throw VaultMessage("O cofre já está ligado.") }
        vaultWork = "Criando o cofre…"
        defer { vaultWork = nil }
        await flushSaves()
        guard pending.isEmpty, journal?.entries.isEmpty ?? true else {
            throw VaultMessage("Ainda há edições sendo salvas. Tente de novo em instantes.")
        }
        await closeLibrary()
        // The journal is empty: a new one starts sealed.
        try? FileManager.default.removeItem(at: root.appendingPathComponent("pending-edits.jsonl"))
        do {
            let (created, code) = try await Task.detached(priority: .userInitiated) { try GotItVault.create(in: root, password: password) }.value
            vault = created
            vaultWork = "Passando os documentos, as notas e as mídias para o cofre…"
            try await openLibrary()
            return code
        } catch {
            // The library stays as it was (outside the vault, or partly in it if the vault was made:
            // then the next unlock finishes).
            if vault == nil { try? await openLibrary() }
            throw error
        }
    }

    /// Finishes what an interrupted change left (called by `openLibrary` once the vault is unlocked).
    func finishVaultWork(_ vault: GotItVault) async throws {
        guard let databaseURL, let assetsFolder else { return }
        if let leavingMarker, FileManager.default.fileExists(atPath: leavingMarker.path) {
            try await finishLeaving(vault)
            return
        }
        let sealer = VaultSealer(vault: vault)
        let files = LibraryFiles(folder: assetsFolder, vault: vault)
        try await Task.detached(priority: .userInitiated) {
            if try SQLiteStore.vaultID(at: databaseURL) == nil { try SQLiteStore.convert(url: databaseURL, from: nil, to: sealer) }
            try files.sealAll()
        }.value
        reseal(bandLibraryURL, .bands)
        reseal(WordLinks.file, .wordLinks)
        reseal(directory?.appendingPathComponent(AppCloud.stateFileName), .cloud)
        // Copies made outside the vault go once (they are made again, sealed). Since A-5 (17/12/2026) the copies
        // are named by the media's vault name: those named by the SHA-256 go once more.
        let cleared = vault.vaultID + "/a5"
        if UserDefaults.standard.string(forKey: Self.cachesClearedKey) != cleared {
            DerivedImages.removeAll(); PreviewCache.removeAll()
            UserDefaults.standard.set(cleared, forKey: Self.cachesClearedKey)
        }
        CloudPictures.resealPending()
    }

    /// Takes the library out of the vault and deletes the vault. Asks for the password again.
    func disableVault(password: String) async throws {
        guard let vault, !isLocked, let leavingMarker else { return }
        let check = try GotItVault.load(vault.keyfile)
        let right = try await Task.detached(priority: .userInitiated) { try check.unlock(password: password) }.value
        check.lockNow()
        guard right else { throw VaultMessage("Senha incorreta.") }
        vaultWork = "Tirando os documentos, as notas e as mídias do cofre…"
        defer { vaultWork = nil }
        await flushSaves()
        guard pending.isEmpty else { throw VaultMessage("Ainda há edições sendo salvas. Tente de novo em instantes.") }
        try Data().write(to: leavingMarker, options: .atomic)
        await closeLibrary()
        try await finishLeaving(vault)
        try await openLibrary()
    }

    private func finishLeaving(_ vault: GotItVault) async throws {
        guard let databaseURL, let assetsFolder, let leavingMarker else { return }
        LocalSeal.vault = vault
        let sealer = VaultSealer(vault: vault)
        var bandHashes: Set<String> = []
        if let url = bandLibraryURL, let found = LocalSeal.readMigrating(url, .bands),
           let library = try? JSONDecoder().decode(BandLibrary.self, from: found.data) {
            bandHashes = library.retainedHashes
        }
        let keptByBands = bandHashes
        try await Task.detached(priority: .userInitiated) {
            // Which media the notes keep (their history included): those come out of the vault.
            let sealed = try SQLiteStore.vaultID(at: databaseURL) != nil
            let store = try SQLiteStore(url: databaseURL, sealer: sealed ? sealer : nil)
            let retained = try await store.retainedAssetHashes()
            try await store.close()
            let files = LibraryFiles(folder: assetsFolder, vault: vault)
            try files.unsealAll(retained.union(keptByBands))
            if sealed { try SQLiteStore.convert(url: databaseURL, from: sealer, to: nil) }
            // Sealed media that no note has any more.
            for url in files.sealedLeftovers() { try? FileManager.default.removeItem(at: url) }
        }.value
        unseal(bandLibraryURL, .bands)
        unseal(WordLinks.file, .wordLinks)
        unseal(directory?.appendingPathComponent(AppCloud.stateFileName), .cloud)
        if let root = directory { try? FileManager.default.removeItem(at: root.appendingPathComponent("pending-edits.jsonl")) }
        // The exchange keys with Prumo PDF lived in the vault: without it, there is no encrypted sending.
        if let root = directory { try? FileManager.default.removeItem(at: root.appendingPathComponent(AppExchange.fileName)) }
        DerivedImages.removeAll(); PreviewCache.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.cachesClearedKey)
        BiometricKey.remove()
        try FileManager.default.removeItem(at: vault.keyfile)
        try? FileManager.default.removeItem(at: leavingMarker)
        vault.lockNow()
        self.vault = nil
        LocalSeal.vault = nil
    }

    /// A file written before the vault, written again sealed.
    private func reseal(_ url: URL?, _ purpose: LocalSeal.Purpose) {
        guard let url, let found = LocalSeal.readMigrating(url, purpose), !found.sealed else { return }
        try? LocalSeal.write(found.data, to: url, purpose)
    }

    /// A sealed file written again as it is (the library is leaving the vault).
    private func unseal(_ url: URL?, _ purpose: LocalSeal.Purpose) {
        guard let url, let found = LocalSeal.readMigrating(url, purpose), found.sealed else { return }
        try? found.data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
    }

    // MARK: Password, recovery key, Face ID

    func changeVaultPassword(_ password: String) async throws {
        guard let vault else { return }
        try await Task.detached(priority: .userInitiated) { try vault.changePassword(password) }.value
    }

    /// A new recovery key (the previous one stops working).
    func newRecoveryKey() throws -> String {
        guard let vault else { throw GotItVault.locked }
        return try vault.newRecovery()
    }

    func setBiometrics(_ on: Bool) throws {
        guard let vault else { return }
        if on { try BiometricKey.store(try vault.masterCopy(), vaultID: vault.vaultID) } else { BiometricKey.remove() }
    }
}

/// A message about the vault, shown as it is.
struct VaultMessage: LocalizedError {
    let text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}
