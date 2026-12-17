import Foundation
import AVFoundation
import LocalAuthentication
import Security
import UniformTypeIdentifiers
import GotItPersistence
import GotItVault

/// The vault seals the database's rows (`SQLiteStore`), with the same format as Got It! for Windows.
struct VaultSealer: RecordSealer {
    let vault: GotItVault
    var vaultID: String { vault.vaultID }
    func seal(_ data: Data, aad: String) throws -> Data { try vault.seal(blob: data, aad: aad) }
    func open(_ data: Data, aad: String) throws -> Data { try vault.open(blob: data, aad: aad) }
    /// A-5: the database keeps the media's vault name (HMAC), never its SHA-256.
    func assetKey(_ hash: String) throws -> String { try vault.assetName(hash) }
}

/// Files the app keeps beside the notes or in Caches (thumbnails, smaller copies of pictures, the
/// gallery of headers and footers, the links to Word files): sealed with the vault's local keys while
/// the library is in the vault ("GIL1", one key per purpose), as they are otherwise.
enum LocalSeal {
    enum Purpose: String {
        case thumbnails = "miniaturas", pictures = "imagens", bands = "cabecalhos", wordLinks = "word", journal = "fila", cloud = "nuvem"
    }

    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var vault: GotItVault?
    }
    private static let box = Box()

    /// The unlocked vault (nil: outside the vault, or locked).
    static var vault: GotItVault? {
        get { box.lock.lock(); defer { box.lock.unlock() }; return box.vault }
        set { box.lock.lock(); box.vault = newValue; box.lock.unlock() }
    }

    static var isOn: Bool { vault != nil }

    /// What the file holds; nil when it is missing or cannot be read (a cache is made again). In the vault a
    /// file written outside it is not read (it would be a copy left from before), except by `readMigrating`.
    static func read(_ url: URL, _ purpose: Purpose) -> Data? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let vault else { return GotItVault.isSealedLocal(data) ? nil : data }
        return try? vault.open(local: data, purpose: purpose.rawValue)
    }

    /// Like `read`, but a file from before the vault is read as it is (and written sealed by the caller).
    static func readMigrating(_ url: URL, _ purpose: Purpose) -> (data: Data, sealed: Bool)? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if GotItVault.isSealedLocal(data) {
            guard let vault, let open = try? vault.open(local: data, purpose: purpose.rawValue) else { return nil }
            return (open, true)
        }
        return (data, false)
    }

    static func write(_ data: Data, to url: URL, _ purpose: Purpose) throws {
        let bytes = try vault.map { try $0.seal(local: data, purpose: purpose.rawValue) } ?? data
        try bytes.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
    }

    /// The journal of edits in progress, one sealed line each.
    static func journalSealer(_ vault: GotItVault) -> LineSealer {
        LineSealer(seal: { try vault.seal(local: $0, purpose: Purpose.journal.rawValue) },
                   open: { try vault.open(local: $0, purpose: Purpose.journal.rawValue) })
    }
}

extension GotItVault {
    static func isSealedLocal(_ data: Data) -> Bool { data.prefix(4) == Data("GIL1".utf8) }
}

/// Face ID / Touch ID: a copy of the vault's master key in the Keychain, on this device only, given back
/// only after the face or finger enrolled now (a new one enrolled later makes it unusable) and only while
/// the device has a passcode. Never synced to iCloud.
enum BiometricKey {
    private static let service = "com.gotit.cofre"

    static var isAvailable: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    /// "Face ID", "Touch ID" or "Optic ID".
    static var name: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch context.biometryType {
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return "Face ID"
        }
    }

    static func isStored(for vaultID: String) -> Bool {
        UserDefaults.standard.string(forKey: "cofreBiometria") == vaultID
    }

    static func store(_ master: Data, vaultID: String) throws {
        remove()
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryCurrentSet, &error) else {
            throw error!.takeRetainedValue() as Error
        }
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: vaultID, kSecValueData as String: master,
                                   kSecAttrAccessControl as String: access]
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        UserDefaults.standard.set(vaultID, forKey: "cofreBiometria")
    }

    /// Asks for the face or finger; nil when it was cancelled or failed.
    static func load(vaultID: String, reason: String) async -> Data? {
        await Task.detached {
            let context = LAContext()
            context.localizedReason = reason
            context.localizedFallbackTitle = "Usar a senha"
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                        kSecAttrAccount as String: vaultID, kSecReturnData as String: true,
                                        kSecUseAuthenticationContext as String: context]
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
            return result as? Data
        }.value
    }

    static func remove() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
        UserDefaults.standard.removeObject(forKey: "cofreBiometria")
    }
}

/// When the vault locks by itself, and the wait after wrong passwords (as on Windows: after 5 wrong
/// passwords in a row each try waits 5 s, 10 s, 20 s... up to 5 min, also across closing the app).
enum VaultLockSettings {
    static let delayKey = "cofreTrancarMinutos", failuresKey = "cofreErros", waitKey = "cofreEsperaAte"
    static let options: [(minutes: Int, title: String)] = [(0, "Ao sair do app"), (1, "1 minuto fora do app"),
                                                           (5, "5 minutos fora do app"), (15, "15 minutos fora do app"),
                                                           (60, "1 hora fora do app")]
    static var delayMinutes: Int {
        get { UserDefaults.standard.object(forKey: delayKey) as? Int ?? 1 }
        set { UserDefaults.standard.set(newValue, forKey: delayKey) }
    }

    static let freeTries = 5, firstWait = 5.0, maxWait = 300.0

    /// Until when the next try must wait (nil: now).
    static var waitUntil: Date? {
        let until = UserDefaults.standard.double(forKey: waitKey)
        return until > Date().timeIntervalSince1970 ? Date(timeIntervalSince1970: until) : nil
    }

    static func failed() {
        let failures = UserDefaults.standard.integer(forKey: failuresKey) + 1
        UserDefaults.standard.set(failures, forKey: failuresKey)
        guard failures >= freeTries else { return }
        let wait = min(maxWait, firstWait * pow(2, Double(failures - freeTries)))
        UserDefaults.standard.set(Date().timeIntervalSince1970 + wait, forKey: waitKey)
    }

    static func succeeded() {
        UserDefaults.standard.removeObject(forKey: failuresKey)
        UserDefaults.standard.removeObject(forKey: waitKey)
    }
}

/// Plays a sealed audio or video without writing it to disk decrypted: AVFoundation asks for ranges of
/// bytes of a made-up address, and they are decrypted from the .gotitc one block at a time.
final class SealedMediaLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "gotit-cofre"
    let reader: MediaReader
    let contentType: String
    let queue = DispatchQueue(label: "gotit.cofre.midia")

    init(reader: MediaReader, mediaType: String) {
        self.reader = reader
        contentType = UTType(mimeType: mediaType)?.identifier ?? UTType.movie.identifier
    }

    /// An asset that reads through this loader. Keep the loader for as long as the asset is used (the
    /// asset holds its delegate weakly).
    func asset(name: String) -> AVURLAsset {
        let asset = AVURLAsset(url: URL(string: "\(Self.scheme)://midia/\(name)")!)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = Int64(reader.size)
            info.isByteRangeAccessSupported = true
        }
        if let request = loadingRequest.dataRequest {
            var offset = Int(request.currentOffset != 0 ? request.currentOffset : request.requestedOffset)
            let end = request.requestsAllDataToEndOfResource ? reader.size : min(reader.size, Int(request.requestedOffset) + request.requestedLength)
            do {
                while offset < end {
                    guard !loadingRequest.isCancelled else { return true }
                    let piece = try reader.read(at: offset, count: min(GotItVault.chunk, end - offset))
                    if piece.isEmpty { break }
                    request.respond(with: piece)
                    offset += piece.count
                }
            } catch {
                loadingRequest.finishLoading(with: error)
                return true
            }
        }
        loadingRequest.finishLoading()
        return true
    }
}
