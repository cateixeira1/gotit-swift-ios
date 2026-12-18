import Foundation
#if canImport(Glibc)
import Glibc
#endif
import GotItVault
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The cloud folder of Got It! ("gotit-nuvem" v1, docs/nuvem-gotit-v1.md in the Windows app), the
/// same folder and rules as Got It! for Windows (app/nuvem.py), so iPhones, iPads and Windows
/// computers share notes through iCloud Drive (or any cloud folder the Files app reaches):
///
///     Got It/gotit-nuvem.json     format, version and the vault (vault_id) that seals the folder
///     Got It/cofre.gotit          the vault's keyfile, when sealed (same password as the vault)
///     Got It/notas/<id>.json      one note (or the notice that it was deleted)
///     Got It/pastas/<id>.json     one folder
///     Got It/midias/<xx>/<name>   pictures, drawings, PDFs, audio and video
///
/// The library's database never goes to the cloud. For each note or folder: changed on one side,
/// that side wins; changed on both, the newer stamp wins and, if the contents differed, the other
/// version becomes a new note "(conflito …)". Deleted elsewhere goes to the Lixeira here. With the
/// vault, every item is sealed (AES-256-GCM, aad "gotit-nuvem/<kind>/<id>/<stamp>") and media go as
/// they are stored (sealed, HMAC names); a sealed cloud folder never takes anything in the clear.
@MainActor
public final class CloudSync {
    public static let folderName = "Got It"
    static let format = "gotit-nuvem"
    static let itemFormat = "gotit-nuvem-item"
    static let version = 1
    public static let manifestName = "gotit-nuvem.json"
    static let notes = "notas", folders = "pastas", media = "midias"
    static let maxItem = (64 << 20) * 3 / 2
    static let maxItems = 100_000
    static let mediaPerRun: Int64 = 2 << 30
    static let tombstone = "{\"gone\": true}"

    public enum Kind: String, Sendable { case note, folder }

    public struct Result: Equatable, Sendable {
        public var sent = 0, received = 0, conflicts = 0, removed = 0
        public var mediaSent = 0, mediaReceived = 0, mediaWaiting = 0
        /// Items in the cloud that could not be read this round (still downloading): they go in a later round.
        public var waiting = 0
        public var sealedNow = false
        public var rejected: [String] = []
        public var receivedIDs: Set<String> = []
        public init() {}
    }

    public enum Failure: Error, Equatable, LocalizedError {
        case message(String)
        /// The folder is sealed by a vault and this device has none: adopt it (same password).
        case needsVault(keyfile: URL)
        case otherVault
        /// The folder was sealed with this device's vault and now says it is not: someone changed it.
        case downgraded

        public var errorDescription: String? {
            switch self {
            case .message(let text): text
            case .needsVault: "Os documentos desta nuvem estão no cofre de outro aparelho. Para sincronizar, ligue aqui o mesmo cofre (com a mesma senha)."
            case .otherVault: "Os documentos desta nuvem estão num cofre diferente do cofre deste aparelho. Escolha outra pasta na nuvem ou use o Got It! com o mesmo cofre nos dois aparelhos."
            case .downgraded: "A pasta da nuvem foi alterada: ela estava cifrada com o seu cofre e agora diz que não está. Por segurança, o Got It! parou de sincronizar com ela. Confira quem tem acesso à sua conta da nuvem e escolha uma pasta nova em Ajustes › Nuvem."
            }
        }
    }

    public enum FolderState: Equatable, Sendable { case new, ok, seal, needsVault, otherVault }

    static let stillArriving = "A pasta Got It da nuvem ainda está chegando do iCloud a este aparelho. A sincronização tenta de novo em instantes."

    public let root: URL
    let library: CloudLibrary
    let disk: CloudDisk
    var state: SyncState
    /// Media the notes use that the cloud has not brought yet.
    public private(set) var missing: Set<String> = []
    var fullDone = false
    var budget: Int64 = 0
    var rejected: [String] = []
    /// "kind/id" of the cloud items that are still iCloud placeholders (asked for, not here yet).
    var pending: Set<String> = []

    /// `root` is the "Got It" folder inside the cloud folder the person chose.
    public init(root: URL, library: CloudLibrary, disk: CloudDisk = LocalDisk()) {
        self.root = root
        self.library = library
        self.disk = disk
        self.state = (library.loadSyncState().flatMap { try? JSONDecoder().decode(SyncState.self, from: $0) }) ?? SyncState()
    }

    var vault: GotItVault? { library.vault }
    var sealed: Bool { vault != nil }

    // MARK: - The folder

    func manifest() throws -> [String: Any]? {
        let url = root.appendingPathComponent(Self.manifestName)
        guard disk.exists(url) else {
            // Launch review: the manifest still in the cloud only (an iCloud placeholder) is not a new folder.
            // Taking it for one wrote this device's manifest over the PC's (with or without the vault).
            if disk.exists(CloudDisks.placeholder(for: url)) {
                disk.requestDownload(url)
                throw Failure.message(Self.stillArriving)
            }
            return nil
        }
        guard disk.isPlainFile(url), (disk.size(url) ?? 0) <= 64 * 1024 else {
            throw Failure.message("A pasta da nuvem tem um gotit-nuvem.json estranho (não é um arquivo comum).")
        }
        guard let raw = try? disk.read(url), let obj = try? JSONSerialization.jsonObject(with: raw) else {
            throw Failure.message("O arquivo gotit-nuvem.json da nuvem está danificado.")
        }
        guard let data = obj as? [String: Any], data["format"] as? String == Self.format else {
            throw Failure.message("A pasta escolhida não é uma pasta de nuvem do Got It!.")
        }
        guard (data["version"] as? NSNumber)?.intValue == Self.version else {
            throw Failure.message("A pasta da nuvem foi criada por uma versão mais nova do Got It!. Atualize o Got It!.")
        }
        if let id = data["vault"], !(id is NSNull) {
            guard let text = id as? String, text.count == 32, text.allSatisfy({ "0123456789abcdef".contains($0) }) else {
                throw Failure.message("O arquivo gotit-nuvem.json da nuvem está danificado.")
            }
        }
        return data
    }

    func writeManifest(vault: String?, converting: Bool = false) throws {
        var data: [String: Any] = ["format": Self.format, "version": Self.version, "vault": vault ?? NSNull()]
        if converting { data["converting"] = true }
        try disk.write(try JSONSerialization.data(withJSONObject: data, options: [.prettyPrinted, .sortedKeys]),
                       to: root.appendingPathComponent(Self.manifestName))
    }

    /// What the folder is to this device.
    public func folderState() throws -> FolderState {
        guard let m = try manifest() else { return .new }
        let local = vault?.vaultID
        let cloud = m["vault"] as? String
        let converting = m["converting"] as? Bool ?? false
        if let local, cloud == nil || (cloud == local && converting), wasSealed(local) { throw Failure.downgraded }
        guard let cloud else { return local != nil ? .seal : .ok }
        guard let local else { return .needsVault }
        if local != cloud { return .otherVault }
        return converting ? .seal : .ok
    }

    public var cloudKeyfile: URL { root.appendingPathComponent(GotItVault.keyfileName) }

    var rootKey: String { root.standardizedFileURL.path }

    func wasSealed(_ vaultID: String) -> Bool { state.sealed == SyncState.Sealed(root: rootKey, vault: vaultID) }

    func checkDirectories() throws {
        for url in [root, root.appendingPathComponent(Self.notes), root.appendingPathComponent(Self.folders), root.appendingPathComponent(Self.media)] {
            if disk.exists(url), !disk.isPlainDirectory(url) {
                throw Failure.message("“\(url.lastPathComponent)” na pasta da nuvem não é uma pasta comum (atalho ou link).")
            }
            try disk.makeDirectory(url)
        }
    }

    /// Another cloud folder (the person chose a new one): what was agreed with the old one does not hold.
    func sameRoot() {
        if state.root != rootKey {
            state = SyncState(root: rootKey)
            fullDone = false
            missing.removeAll()
        }
    }

    func saveState() {
        if let data = try? JSONEncoder().encode(state) { try? library.saveSyncState(data) }
    }

    // MARK: - A round

    /// One complete round. A locked vault must be unlocked first (the caller does not run then).
    @discardableResult
    public func run() async throws -> Result {
        var res = Result()
        rejected = []
        pending = []
        defer { saveState() }
        // The cloud folder is still there: the "Got It" folder itself, or the folder it goes in (the person may
        // have chosen either; the app may not reach the parent of a folder chosen in Files).
        guard disk.isPlainDirectory(root) || disk.isPlainDirectory(root.deletingLastPathComponent()) else {
            throw Failure.message("A pasta da nuvem não está mais disponível (a nuvem foi desconectada?).")
        }
        try checkDirectories()
        sameRoot()
        var folderState = try self.folderState()
        switch folderState {
        case .needsVault: throw Failure.needsVault(keyfile: cloudKeyfile)
        case .otherVault: throw Failure.otherVault
        case .new:
            // A folder with documents but no manifest is still arriving (or was changed by hand): never start it over.
            for dir in [Self.notes, Self.folders] {
                let names = (try? disk.list(root.appendingPathComponent(dir))) ?? []
                if names.contains(where: { (CloudDisks.placeholderTarget($0) ?? $0).hasSuffix(".json") }) {
                    throw Failure.message(Self.stillArriving)
                }
            }
            if disk.exists(CloudDisks.placeholder(for: cloudKeyfile)) {
                disk.requestDownload(cloudKeyfile)
                throw Failure.message(Self.stillArriving)
            }
            if let vault { try disk.write(try vault.keyfileData(), to: cloudKeyfile) }
            try writeManifest(vault: vault?.vaultID)
            folderState = .ok
        default: break
        }
        let allowPlain = folderState == .seal || !sealed
        if folderState == .seal, let vault {
            try writeManifest(vault: vault.vaultID, converting: true)     // devices without the vault stop here
            try disk.write(try vault.keyfileData(), to: cloudKeyfile)
        }
        try await pushGone(&res)
        try await pass(.folder, &res, allowPlain: allowPlain)
        try await pass(.note, &res, allowPlain: allowPlain)
        if res.conflicts > 0 { try await pass(.note, &res, allowPlain: allowPlain) }   // the conflict copies go now too
        if folderState == .seal, let vault {
            try await sealCloud(&res)
            try writeManifest(vault: vault.vaultID)
            res.sealedNow = true
        }
        try await mediaRound(&res)
        if let vault {
            pushKeyfile()
            state.sealed = SyncState.Sealed(root: rootKey, vault: vault.vaultID)   // from now on, never in the clear
        }
        res.rejected = rejected
        fullDone = true
        return res
    }

    // MARK: - Local and cloud listings

    static func signature(_ parts: [String?]) -> String {
        let text = parts.map { $0 ?? "" }.joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32).description
    }

    struct Local { var sig: String; var note: CloudNote?; var folder: CloudFolder? }

    func local(_ kind: Kind) async throws -> [String: Local] {
        var out: [String: Local] = [:]
        switch kind {
        case .note:
            for n in try await library.cloudNotes() {
                out[n.id] = Local(sig: Self.signature([n.kind, n.updated, String(n.revision), n.folderID, n.trashedAt]), note: n)
            }
        case .folder:
            for f in try await library.cloudFolders() {
                out[f.id] = Local(sig: Self.signature([f.parentID, f.name]), folder: f)
            }
        }
        return out
    }

    func localSig(_ kind: Kind, _ id: String) async throws -> String? { try await local(kind)[id]?.sig }

    func directory(_ kind: Kind) -> URL { root.appendingPathComponent(kind == .note ? Self.notes : Self.folders) }
    func path(_ kind: Kind, _ id: String) -> URL { directory(kind).appendingPathComponent(id + ".json") }

    static func validID(_ id: String) -> Bool {
        guard let first = id.first, first.isASCII, first.isLetter || first.isNumber, id.count <= 64 else { return false }
        return id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    /// The items in the cloud: id → (file, signature). Files still in the cloud only (iCloud's
    /// placeholders) are asked for and taken in a later round.
    func cloud(_ kind: Kind) throws -> [String: (URL, String)] {
        var out: [String: (URL, String)] = [:]
        let folder = directory(kind)
        for name in try disk.list(folder) {
            if let real = CloudDisks.placeholderTarget(name) {
                if real.hasSuffix(".json"), Self.validID(String(real.dropLast(5))) {
                    disk.requestDownload(folder.appendingPathComponent(real))
                    pending.insert(SyncState.key(kind, String(real.dropLast(5))))
                }
                continue
            }
            guard name.hasSuffix(".json") else { continue }
            let id = String(name.dropLast(5))
            guard Self.validID(id) else { continue }       // the cloud app's conflict copies, temporary files
            let url = folder.appendingPathComponent(name)
            guard disk.isPlainFile(url), let sig = disk.signature(url) else { continue }
            out[id] = (url, sig)
            if out.count > Self.maxItems { throw Failure.message("A pasta da nuvem tem itens demais para ser do Got It!.") }
        }
        return out
    }

    // MARK: - Item files

    func aad(_ kind: Kind, _ id: String, _ stamp: String) -> String { "\(Self.format)/\(kind.rawValue)/\(id)/\(stamp)" }

    @discardableResult
    func writeItem(_ kind: Kind, _ id: String, stamp: String, data: [String: Any]?) throws -> String {
        var item: [String: Any] = ["format": Self.itemFormat, "version": Self.version, "kind": kind.rawValue, "id": id, "stamp": stamp]
        if data == nil {
            item["gone"] = true
            if let vault { item["sealed"] = try vault.seal(value: Self.tombstone, aad: aad(kind, id, stamp)).base64EncodedString() }
        } else if let vault {
            let text = String(decoding: try JSONSerialization.data(withJSONObject: data!, options: [.withoutEscapingSlashes]), as: UTF8.self)
            item["sealed"] = try vault.seal(value: text, aad: aad(kind, id, stamp)).base64EncodedString()
        } else {
            item["data"] = data!
        }
        let url = path(kind, id)
        try disk.write(try JSONSerialization.data(withJSONObject: item, options: [.withoutEscapingSlashes]), to: url)
        return disk.signature(url) ?? ""
    }

    struct BadItem: Error { let reason: String }

    /// A file the system could not give now (I/O, still downloading, coordination), as opposed to a file that
    /// is there and is not a Got It! item (BadItem, JSON that does not parse).
    static func isUnreadableNow(_ error: Error) -> Bool {
        if error is BadItem { return false }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain {
            return ns.code != 3840                           // 3840: JSON that does not parse (a bad file)
        }
        return ns.domain == NSPOSIXErrorDomain || ns.domain == NSURLErrorDomain
    }

    /// (stamp, data or nil when deleted).
    func readItem(_ kind: Kind, _ id: String, at url: URL, allowPlain: Bool) throws -> (String, [String: Any]?) {
        guard disk.isPlainFile(url), (disk.size(url) ?? .max) <= Self.maxItem else { throw BadItem(reason: "arquivo estranho ou grande demais") }
        guard let item = try JSONSerialization.jsonObject(with: try disk.read(url)) as? [String: Any],
              item["format"] as? String == Self.itemFormat, (item["version"] as? NSNumber)?.intValue == Self.version,
              item["kind"] as? String == kind.rawValue, item["id"] as? String == id else { throw BadItem(reason: "formato") }
        guard let stamp = item["stamp"] as? String, !stamp.isEmpty, stamp.count <= 40 else { throw BadItem(reason: "carimbo") }
        let gone = item["gone"] as? Bool == true
        if gone, item["sealed"] == nil {
            // In a sealed cloud anyone with access to the account could write an unsealed notice
            // (the file names show the ids): it sends nothing to the Lixeira.
            guard allowPlain else { throw BadItem(reason: "aviso de apagada sem selo numa nuvem cifrada") }
            return (stamp, nil)
        }
        var data: Any?
        var isTombstone = false
        if let sealedText = item["sealed"] {
            guard let vault, let text = sealedText as? String, let blob = Data(base64Encoded: text) else { throw BadItem(reason: "cifrado sem cofre") }
            guard let opened = try? vault.open(value: blob, aad: aad(kind, id, stamp)) else { throw BadItem(reason: "não confere com o cofre") }
            let parsed = try JSONSerialization.jsonObject(with: Data(opened.utf8))
            if let dict = parsed as? [String: Any], dict.count == 1, dict["gone"] as? Bool == true { isTombstone = true }
            data = parsed
        } else {
            guard allowPlain else { throw BadItem(reason: "às claras numa nuvem cifrada") }
            data = item["data"]
        }
        if isTombstone || gone {
            guard isTombstone && gone else { throw BadItem(reason: "aviso de apagada que não confere") }
            return (stamp, nil)
        }
        guard let dict = data as? [String: Any] else { throw BadItem(reason: "dados") }
        return (stamp, dict)
    }

    // MARK: - Passes

    static func now() -> String { ISODates.string(Date()) }

    static func after(_ stamp: String) -> String {
        let now = now()
        return now > stamp ? now : stamp + "+"
    }

    func localStamp(_ kind: Kind, _ local: Local?, _ known: SyncState.Known?) -> String {
        let last = known?.stamp ?? ""
        if kind == .note, let n = local?.note {
            let t = max(n.updated, n.trashedAt ?? "")
            if t > last { return t }
        }
        return last.isEmpty ? Self.now() : Self.after(last)
    }

    func remember(_ kind: Kind, _ id: String, localSig: String, stamp: String, cloudSig: String) {
        state.items[SyncState.key(kind, id)] = .init(localSig: localSig, stamp: stamp, cloudSig: cloudSig)
    }

    func known(_ kind: Kind, _ id: String) -> SyncState.Known? { state.items[SyncState.key(kind, id)] }

    func itemData(_ kind: Kind, _ id: String) async throws -> [String: Any] {
        switch kind {
        case .note: return try await library.cloudNoteData(id)
        case .folder:
            guard let f = try await library.cloudFolders().first(where: { $0.id == id }) else { throw Failure.message("Pasta não encontrada.") }
            return ["name": f.name, "parent_id": f.parentID ?? NSNull(), "created": f.created]
        }
    }

    func upload(_ kind: Kind, _ id: String, stamp: String, _ res: inout Result) async throws {
        let data = try await itemData(kind, id)
        let csig = try writeItem(kind, id, stamp: stamp, data: data)
        remember(kind, id, localSig: try await localSig(kind, id) ?? "gone", stamp: stamp, cloudSig: csig)
        res.sent += 1
        if kind == .note { for digest in try await library.cloudMedia(of: id) { try await sendMedia(digest, &res) } }
    }

    /// Deleted here (no longer in the library, known from an earlier round): the cloud gets a notice.
    func pushGone(_ res: inout Result) async throws {
        for kind in [Kind.folder, .note] {
            let here = try await local(kind)
            for (key, k) in state.items where key.hasPrefix(kind.rawValue + "/") && k.localSig != "gone" {
                let id = String(key.dropFirst(kind.rawValue.count + 1))
                guard here[id] == nil else { continue }
                let url = path(kind, id)
                if !disk.exists(url), disk.exists(CloudDisks.placeholder(for: url)) {
                    disk.requestDownload(url)                // a newer version may be arriving: decide when it is here
                    res.waiting += 1
                    continue
                }
                let now = disk.exists(url) ? disk.signature(url) : nil
                if let now, now != k.cloudSig { continue }   // changed in the cloud after: it comes back in the pass
                let stamp = max(k.stamp, Self.now())
                let csig = try writeItem(kind, id, stamp: stamp, data: nil)
                remember(kind, id, localSig: "gone", stamp: stamp, cloudSig: csig)
                res.sent += 1
            }
        }
    }

    func pass(_ kind: Kind, _ res: inout Result, allowPlain: Bool) async throws {
        let localItems = try await local(kind)
        let cloudItems = try cloud(kind)
        var parents: [String: String?] = [:]
        for id in Set(localItems.keys).union(cloudItems.keys).sorted() {
            if cloudItems[id] == nil, pending.contains(SyncState.key(kind, id)) {
                res.waiting += 1                             // still downloading: a local edit must not overwrite it
                continue
            }
            let k = known(kind, id)
            let l = localItems[id]
            let c = cloudItems[id]
            let localChanged = l != nil && (k == nil || k!.localSig != l!.sig)
            var cloudChanged = c != nil && (k == nil || k!.cloudSig != c!.1)
            var stamp: String?
            var data: [String: Any]?
            if cloudChanged, let (url, csig) = c {
                if disk.size(url) == 0 {                     // still being written or downloaded: a later round
                    disk.requestDownload(url)
                    res.waiting += 1
                    continue
                }
                do {
                    (stamp, data) = try readItem(kind, id, at: url, allowPlain: allowPlain)
                } catch let error where Self.isUnreadableNow(error) {
                    // Could not read it now (still downloading, coordination failed): never treated as "changed
                    // only here", which would write this device's version over the other device's edit.
                    disk.requestDownload(url)
                    res.waiting += 1
                    continue
                } catch {
                    rejected.append("\(kind == .note ? "documento" : "pasta") \(id.prefix(40)) da nuvem")
                    cloudChanged = false; stamp = nil
                }
                if let stamp, let k, stamp == k.stamp {
                    cloudChanged = false                         // the same content; only the file's date changed
                    remember(kind, id, localSig: k.localSig, stamp: k.stamp, cloudSig: csig)
                }
            }
            if !localChanged && !cloudChanged { continue }
            if localChanged && !cloudChanged {
                try await upload(kind, id, stamp: localStamp(kind, l, k), &res)
                continue
            }
            let csig = c!.1
            guard let stamp else { continue }
            if !localChanged || l == nil {
                try await takeCloud(kind, id, stamp: stamp, data: data, cloudSig: csig, &res, &parents)
                continue
            }
            // Changed on both sides (or on both and never synced).
            let mine = localStamp(kind, l, k)
            if kind == .note, let data, k == nil, try await sameNote(id, data) {
                remember(kind, id, localSig: l!.sig, stamp: stamp, cloudSig: csig)
                continue
            }
            if stamp > mine {
                if kind == .note, let data, try await contentDiffers(id, data) { try await conflictCopy(try await library.cloudNoteData(id), &res) }
                try await takeCloud(kind, id, stamp: stamp, data: data, cloudSig: csig, &res, &parents)
            } else {
                if kind == .note, let data, try await contentDiffers(id, data) { try await conflictCopy(data, &res) }
                try await upload(kind, id, stamp: max(mine, Self.after(stamp)), &res)
            }
        }
        if kind == .folder {
            for (id, parent) in parents { try await library.setCloudFolderParent(id, parent: parent) }
            let after = try await local(.folder)
            for id in parents.keys {
                if let k = known(.folder, id), let l = after[id] { remember(.folder, id, localSig: l.sig, stamp: k.stamp, cloudSig: k.cloudSig) }
            }
        }
    }

    func takeCloud(_ kind: Kind, _ id: String, stamp: String, data: [String: Any]?, cloudSig: String,
                   _ res: inout Result, _ parents: inout [String: String?]) async throws {
        guard let data else {
            switch kind {
            case .note: if try await library.trashCloudNote(id) { res.removed += 1 }
            case .folder: if try await library.removeCloudFolder(id) { res.removed += 1 }
            }
            remember(kind, id, localSig: try await localSig(kind, id) ?? "gone", stamp: stamp, cloudSig: cloudSig)
            return
        }
        switch kind {
        case .note:
            guard let needed = try? await library.applyCloudNote(id, data: data) else {
                rejected.append("documento \(id.prefix(40))")
                return
            }
            for digest in needed where !library.hasMedia(digest) { missing.insert(digest) }
            res.receivedIDs.insert(id)
        case .folder:
            guard let name = (data["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
                  let created = data["created"] as? String else {
                rejected.append("pasta \(id.prefix(40))")
                return
            }
            try await library.applyCloudFolder(CloudFolder(id: id, name: String(name.prefix(120)), parentID: nil, created: String(created.prefix(40))))
            let parent = data["parent_id"] as? String
            parents[id] = parent.flatMap { Self.validID($0) ? $0 : nil }
        }
        res.received += 1
        remember(kind, id, localSig: try await localSig(kind, id) ?? "gone", stamp: stamp, cloudSig: cloudSig)
    }

    func sameNote(_ id: String, _ theirs: [String: Any]) async throws -> Bool {
        let mine = try await library.cloudNoteData(id)
        for key in ["updated", "revision", "folder_id", "trashed_at"] {
            var a = "", b = ""
            CanonicalJSON.write(mine[key], into: &a); CanonicalJSON.write(theirs[key], into: &b)
            if a != b { return false }
        }
        return true
    }

    func contentDiffers(_ id: String, _ theirs: [String: Any]) async throws -> Bool {
        guard await library.cloudNoteExists(id) else { return false }
        func canonical(_ doc: Any?) -> String {
            var d = (doc as? [String: Any]) ?? [:]
            d.removeValue(forKey: "source"); d.removeValue(forKey: WindowsNote.nativeKey)
            var out = ""; CanonicalJSON.write(d, into: &out); return out
        }
        return canonical(try await library.cloudNoteData(id)["doc"]) != canonical(theirs["doc"])
    }

    /// The version that lost (edited on both sides) becomes a new note in the same folder.
    func conflictCopy(_ data: [String: Any], _ res: inout Result) async throws {
        let f = DateFormatter()
        f.locale = Locale(identifier: "pt_BR"); f.dateFormat = "dd/MM HH:mm"
        let doc = data["doc"] as? [String: Any]
        let simple = ((doc?["canvas"] as? [String: Any])?["simpleNote"] as? Bool) == true
        let base = (data["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (simple ? "Nota" : "Documento")
        let title = String("\(base) (conflito \(f.string(from: Date())))".prefix(200))
        guard (try? await library.addCloudConflictCopy(data, title: title)) != nil else { rejected.append("cópia de conflito"); return }
        res.conflicts += 1
    }

    // MARK: - Vault in the cloud

    /// The cloud was in the clear and this device has the vault: everything is written again sealed
    /// and the media in the clear leave the folder.
    func sealCloud(_ res: inout Result) async throws {
        for kind in [Kind.folder, .note] {
            for (id, l) in try await local(kind) {
                let stamp = known(kind, id)?.stamp ?? Self.now()
                let csig = try writeItem(kind, id, stamp: stamp, data: try await itemData(kind, id))
                remember(kind, id, localSig: l.sig, stamp: stamp, cloudSig: csig)
            }
            for (id, (url, _)) in try cloud(kind) {
                guard let item = (try? disk.read(url)).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] else { continue }
                if item["data"] != nil {
                    try? disk.remove(url)                // in the clear and not here (refused): it does not stay
                } else if item["gone"] as? Bool == true, item["sealed"] == nil, let stamp = item["stamp"] as? String, !stamp.isEmpty, stamp.count <= 40 {
                    try writeItem(kind, id, stamp: stamp, data: nil)
                }
            }
        }
        // Launch review: before the media in the clear leave the folder, the ones still missing here (sent by a
        // device without the vault) are received. Before, they were deleted without reaching anywhere.
        try await mediaRound(&res, allowPlain: true)
        fullDone = false
        let used = try await library.cloudMediaUsed()
        let media = root.appendingPathComponent(Self.media)
        for sub in (try? disk.list(media)) ?? [] {
            let dir = media.appendingPathComponent(sub)
            guard disk.isPlainDirectory(dir) else { continue }
            for name in (try? disk.list(dir)) ?? [] {
                guard let plain = CloudMedia.plainName(name) else { continue }
                if library.hasMedia(plain.digest) || !used.contains(plain.digest) { try? disk.remove(dir.appendingPathComponent(name)) }
            }
        }
    }

    /// Password or recovery key changed here: the cloud takes the new keyfile (same vault).
    func pushKeyfile() {
        guard let vault, let mine = try? vault.keyfileData() else { return }
        let cloudURL = cloudKeyfile
        if !disk.exists(cloudURL), disk.exists(CloudDisks.placeholder(for: cloudURL)) {
            disk.requestDownload(cloudURL)                   // the cloud's keyfile is arriving: compare it first
            return
        }
        if disk.exists(cloudURL) {
            guard let theirs = try? disk.read(cloudURL) else { return }
            if theirs == mine { return }
            guard let other = try? GotItVault.load(theirs, keyfile: cloudURL), other.vaultID == vault.vaultID else { return }
            // Changed on another device after the change here: theirs stays.
            if let cloudDate = disk.modified(cloudURL), let localDate = library.keyfileModified, cloudDate > localDate { return }
        }
        try? disk.write(mine, to: cloudURL)
    }

    // MARK: - Media

    func sendMedia(_ digest: String, _ res: inout Result) async throws {
        guard isDigest(digest) else { return }
        guard budget > 0 else { fullDone = false; return }
        guard let file = library.mediaFile(digest) else { return }
        if sealed && !file.sealed { return }                // still in the clear (vault being turned on): never goes so
        let dest: URL
        if file.sealed {
            let name = file.url.deletingPathExtension().lastPathComponent
            dest = root.appendingPathComponent(Self.media).appendingPathComponent(String(name.prefix(2))).appendingPathComponent(file.url.lastPathComponent)
        } else {
            dest = root.appendingPathComponent(Self.media).appendingPathComponent(String(digest.prefix(2))).appendingPathComponent(digest + file.ext)
        }
        if disk.exists(dest) || disk.exists(CloudDisks.placeholder(for: dest)) { return }
        if !file.sealed, plainMediaInCloud(digest) { return }   // Windows' copy, under its own extension (.jpg etc.)
        do {
            let disk = self.disk, source = file.url
            try await Task.detached { try disk.copy(source, to: dest) }.value
            budget -= Int64(disk.size(dest) ?? 0)
            res.mediaSent += 1
        } catch {
            fullDone = false
        }
    }

    func mediaRound(_ res: inout Result, allowPlain: Bool = false) async throws {
        budget = Self.mediaPerRun
        if !fullDone {
            let used = try await library.cloudMediaUsed()
            for digest in used.sorted() { try await sendMedia(digest, &res) }
            missing.formUnion(used.filter { isDigest($0) && !library.hasMedia($0) })
        }
        missing = missing.filter { !library.hasMedia($0) }
        let before = missing
        for digest in before.sorted() {
            guard let (url, ext, isSealed) = findMedia(digest, allowPlain: allowPlain) else { continue }
            guard CloudMedia.allowedExtensions.contains(ext) || isSealed else { rejected.append("mídia \(url.lastPathComponent)"); continue }
            do {
                try await library.receiveMedia(digest, from: url, sealed: isSealed, ext: ext)
                if library.hasMedia(digest) { missing.remove(digest) }
            } catch {
                rejected.append("mídia \(url.lastPathComponent)")
            }
        }
        res.mediaReceived += before.count - missing.count
        res.mediaWaiting = missing.count
    }

    /// The same media in the clear already in the cloud, under any extension (or still a placeholder).
    func plainMediaInCloud(_ digest: String) -> Bool {
        let dir = root.appendingPathComponent(Self.media).appendingPathComponent(String(digest.prefix(2)))
        for name in (try? disk.list(dir)) ?? [] {
            let real = CloudDisks.placeholderTarget(name) ?? name
            if CloudMedia.plainName(real)?.digest == digest { return true }
        }
        return false
    }

    /// The cloud's file for a media: by the vault's name (sealed) or by the SHA-256 (in the clear).
    /// `allowPlain`: also in the clear with the vault on (only while the folder is being sealed, for the media a
    /// device without the vault sent; the SHA-256 is still checked against the note on receiving).
    func findMedia(_ digest: String, allowPlain: Bool = false) -> (URL, String, Bool)? {
        let media = root.appendingPathComponent(Self.media)
        if let vault, let name = try? vault.assetName(digest) {
            let url = media.appendingPathComponent(String(name.prefix(2))).appendingPathComponent(name + "." + GotItVault.mediaExtension)
            if disk.isPlainFile(url) { return (url, "", true) }
            if disk.exists(CloudDisks.placeholder(for: url)) { disk.requestDownload(url) }
            if !allowPlain { return nil }
        }
        let dir = media.appendingPathComponent(String(digest.prefix(2)))
        guard disk.isPlainDirectory(dir), let names = try? disk.list(dir) else { return nil }
        for name in names {
            if let real = CloudDisks.placeholderTarget(name), CloudMedia.plainName(real)?.digest == digest {
                disk.requestDownload(dir.appendingPathComponent(real)); continue
            }
            if let parsed = CloudMedia.plainName(name), parsed.digest == digest { return (dir.appendingPathComponent(name), parsed.ext, false) }
        }
        return nil
    }
}

// MARK: - State kept between rounds

struct SyncState: Codable, Equatable {
    struct Known: Codable, Equatable { var localSig: String; var stamp: String; var cloudSig: String }
    struct Sealed: Codable, Equatable { var root: String; var vault: String }
    var root: String?
    var items: [String: Known] = [:]
    var sealed: Sealed?
    static func key(_ kind: CloudSync.Kind, _ id: String) -> String { "\(kind.rawValue)/\(id)" }
}

// MARK: - What the library offers

public struct CloudNote: Equatable, Sendable {
    public var id: String
    public var kind: String
    /// ISO dates as Windows writes them.
    public var updated: String
    public var revision: Int64
    public var folderID: String?
    public var trashedAt: String?
    public init(id: String, kind: String, updated: String, revision: Int64, folderID: String?, trashedAt: String?) {
        self.id = id; self.kind = kind; self.updated = updated; self.revision = revision; self.folderID = folderID; self.trashedAt = trashedAt
    }
}

public struct CloudFolder: Equatable, Sendable {
    public var id: String
    public var name: String
    public var parentID: String?
    public var created: String
    public init(id: String, name: String, parentID: String?, created: String) {
        self.id = id; self.name = name; self.parentID = parentID; self.created = created
    }
}

public struct CloudMediaFile: Sendable {
    public var url: URL
    public var sealed: Bool
    /// ".png" (in the clear: the cloud file's name ends with it).
    public var ext: String
    public init(url: URL, sealed: Bool, ext: String) { self.url = url; self.sealed = sealed; self.ext = ext }
}

/// The library as the cloud sees it (implemented by the app over its database and media files).
/// Ids are written as Windows writes them: lower-case UUIDs.
@MainActor
public protocol CloudLibrary: AnyObject {
    /// The open vault; nil without one. Never called while it is locked.
    var vault: GotItVault? { get }
    /// When the local keyfile last changed (to keep the newer one in the cloud).
    var keyfileModified: Date? { get }
    func cloudNotes() async throws -> [CloudNote]
    func cloudNoteExists(_ id: String) async -> Bool
    /// {kind, title, created, updated, revision, folder_id, trashed_at, doc}; doc in Windows' format.
    func cloudNoteData(_ id: String) async throws -> [String: Any]
    /// Saves a note from the cloud (new or replacing). Returns the media it uses; throws when refused.
    func applyCloudNote(_ id: String, data: [String: Any]) async throws -> [String]
    /// A copy of the note under a new id and this title.
    func addCloudConflictCopy(_ data: [String: Any], title: String) async throws
    /// Deleted elsewhere: to the Lixeira. Returns whether it was moved.
    func trashCloudNote(_ id: String) async throws -> Bool
    func cloudFolders() async throws -> [CloudFolder]
    /// Creates or renames (the parent is set after the whole pass).
    func applyCloudFolder(_ folder: CloudFolder) async throws
    /// Sets the parent, or the top level when it is missing here or would make a loop.
    func setCloudFolderParent(_ id: String, parent: String?) async throws
    /// Deleted elsewhere: the folder goes, its content moves up one level.
    func removeCloudFolder(_ id: String) async throws -> Bool
    /// Media of one note, and of every note (Lixeira included) plus header and footer pictures.
    func cloudMedia(of id: String) async throws -> [String]
    func cloudMediaUsed() async throws -> Set<String>
    func mediaFile(_ digest: String) -> CloudMediaFile?
    func hasMedia(_ digest: String) -> Bool
    /// Checks the content against the digest and keeps it (sealed with the vault, when there is one).
    func receiveMedia(_ digest: String, from url: URL, sealed: Bool, ext: String) async throws
    func loadSyncState() -> Data?
    func saveSyncState(_ data: Data) throws
}

public enum CloudMedia {
    /// Extensions Windows accepts for a media file (store.ASSET_EXTENSIONS).
    public static let allowedExtensions: Set<String> = ["", ".png", ".jpg", ".jpeg", ".bmp", ".gif", ".webp", ".tif", ".tiff", ".heic", ".heif", ".avif",
        ".pdf", ".mp4", ".mov", ".m4v", ".avi", ".wmv", ".mkv", ".webm", ".m4a", ".mp3", ".wav", ".aac", ".wma", ".ogg", ".flac", ".opus"]

    /// "<sha256>" or "<sha256>.ext" (1–5 letters or digits).
    public static func plainName(_ name: String) -> (digest: String, ext: String)? {
        let digest = String(name.prefix(64))
        guard isDigest(digest) else { return nil }
        let rest = name.dropFirst(64)
        if rest.isEmpty { return (digest, "") }
        guard rest.first == ".", (2...6).contains(rest.count), rest.dropFirst().allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return (digest, rest.lowercased())
    }
}

// MARK: - Files

/// How the folder is read and written: plain files here and in the tests; the app reads and
/// writes iCloud Drive through file coordination and asks for files still in the cloud.
public protocol CloudDisk: Sendable {
    func exists(_ url: URL) -> Bool
    func isPlainFile(_ url: URL) -> Bool
    func isPlainDirectory(_ url: URL) -> Bool
    func size(_ url: URL) -> Int?
    func modified(_ url: URL) -> Date?
    /// Changes when the file changes (date and size).
    func signature(_ url: URL) -> String?
    func list(_ url: URL) throws -> [String]
    func read(_ url: URL) throws -> Data
    /// Atomic: a half-written file never has the final name.
    func write(_ data: Data, to url: URL) throws
    func copy(_ source: URL, to dest: URL) throws
    func remove(_ url: URL) throws
    func makeDirectory(_ url: URL) throws
    /// A file still in the cloud only: download it for a later round.
    func requestDownload(_ url: URL)
}

public enum CloudDisks {
    /// iCloud Drive shows a file not downloaded yet as ".<name>.icloud".
    public static func placeholderTarget(_ name: String) -> String? {
        guard name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > 8 else { return nil }
        return String(name.dropFirst().dropLast(7))
    }
    public static func placeholder(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".icloud")
    }
}

open class LocalDisk: CloudDisk, @unchecked Sendable {
    public init() {}
    let fm = FileManager.default

    func values(_ url: URL) -> URLResourceValues? {
        try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
    }
    open func exists(_ url: URL) -> Bool { (try? url.checkResourceIsReachable()) ?? false || fm.fileExists(atPath: url.path) }
    open func isPlainFile(_ url: URL) -> Bool {
        guard let v = values(url) else { return false }
        return v.isRegularFile == true && v.isSymbolicLink != true
    }
    open func isPlainDirectory(_ url: URL) -> Bool {
        guard let v = values(url) else { return false }
        return v.isDirectory == true && v.isSymbolicLink != true
    }
    open func size(_ url: URL) -> Int? { values(url)?.fileSize }
    open func modified(_ url: URL) -> Date? { values(url)?.contentModificationDate }
    open func signature(_ url: URL) -> String? {
        guard let v = try? fm.attributesOfItem(atPath: url.path) else { return nil }
        let date = (v[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (v[.size] as? NSNumber)?.intValue ?? 0
        return "\(Int64((date * 1_000_000).rounded())):\(size)"
    }
    open func list(_ url: URL) throws -> [String] { try fm.contentsOfDirectory(atPath: url.path) }
    open func read(_ url: URL) throws -> Data { try Data(contentsOf: url) }
    open func write(_ data: Data, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp")
        defer { try? fm.removeItem(at: tmp) }
        try data.write(to: tmp)
        try Self.replace(url, with: tmp)
    }
    open func copy(_ source: URL, to dest: URL) throws {
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = dest.deletingLastPathComponent().appendingPathComponent(".\(dest.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp")
        defer { try? fm.removeItem(at: tmp) }
        try fm.copyItem(at: source, to: tmp)
        try Self.replace(dest, with: tmp)
    }

    /// rename(2): puts the new file in place of the old one in one step.
    static func replace(_ url: URL, with tmp: URL) throws {
        guard rename(tmp.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
    open func remove(_ url: URL) throws { try fm.removeItem(at: url) }
    open func makeDirectory(_ url: URL) throws { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
    open func requestDownload(_ url: URL) {}
}
