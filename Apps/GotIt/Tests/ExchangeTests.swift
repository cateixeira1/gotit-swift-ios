import XCTest
import UIKit
import GotItDomain
import GotItPersistence
import GotItVault
import GotItCloud
@testable import GotItApp

/// Encrypted sending with Prumo PDF (Envelope Color v1), as Got It! for Windows does: connecting through the
/// exchange folder, sending a note sealed for Prumo's vault and receiving Prumo's PDF as a new note.
@MainActor
final class ExchangeTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("troca-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: AppExchange.bookmarkKey)
        LocalSeal.vault = nil
        try? FileManager.default.removeItem(at: folder)
    }

    /// A library in its own vault (fast Argon2 parameters), apart from the app's own.
    private func vaultLibrary() async throws -> AppModel {
        let root = folder.appendingPathComponent("biblioteca", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let vault = try GotItVault.create(in: root, password: "senha do cofre 2026 teste", memoryKiB: 8192, iterations: 1).0
        let model = AppModel()
        model.directory = root
        model.vault = vault
        LocalSeal.vault = vault
        model.files = LibraryFiles(folder: root.appendingPathComponent("assets"), vault: vault)
        // A new library goes into the vault the way the app does it: converted, then opened sealed.
        let database = root.appendingPathComponent("notes.sqlite")
        try SQLiteStore.convert(url: database, from: nil, to: VaultSealer(vault: vault))
        model.store = try SQLiteStore(url: database, sealer: VaultSealer(vault: vault))
        model.exchange.app = model
        return model
    }

    func testConnectingSendingAndReceivingWithPrumo() async throws {
        let model = try await vaultLibrary()
        let exchange = model.exchange
        let swap = folder.appendingPathComponent("iCloud Drive", isDirectory: true)
        try FileManager.default.createDirectory(at: swap, withIntermediateDirectories: true)
        try exchange.choose(swap)
        let envios = swap.appendingPathComponent("Color Software/Envios cifrados", isDirectory: true)

        // Prumo has not published its card yet: Got It!'s is in the folder.
        guard case .waitingForPrumo = try exchange.prepareConnection() else { return XCTFail("esperava o Prumo") }
        let mine = try ColorEnvelope.Card(data: Data(contentsOf: envios.appendingPathComponent("cartao-gotit.json")))
        XCTAssertEqual(mine.vaultID, model.vault?.vaultID)

        // Prumo's side (its own vault and keys).
        let prumoVault = "00112233445566778899aabbccddeeff"
        var prumo = ColorEnvelope.Identity.new()
        let prumoCard = try prumo.card(app: "prumo", vaultID: prumoVault)
        try prumoCard.data.write(to: envios.appendingPathComponent("cartao-prumo.json"))
        try prumo.add(mine)
        guard case .confirm(let code, let card) = try exchange.prepareConnection() else { return XCTFail("esperava o código") }
        XCTAssertEqual(code, ColorEnvelope.pairingCode(mine, prumoCard))
        try exchange.connect(card)
        XCTAssertEqual(exchange.partner?.card, prumoCard)
        // The keys are kept sealed by the vault.
        let kept = try Data(contentsOf: try XCTUnwrap(model.directory).appendingPathComponent(AppExchange.fileName))
        XCTAssertNil(kept.range(of: Data(prumoVault.utf8)))
        XCTAssertNil(kept.range(of: Data("troca-color".utf8)))

        // Sending: the PDF sealed for Prumo, in the exchange folder.
        let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 400)).pdfData { context in
            for color in [UIColor.red, UIColor.blue] { context.beginPage(); color.setFill(); UIRectFill(CGRect(x: 20, y: 20, width: 100, height: 100)) }
        }
        let sent = try exchange.send(pdf: pdf, name: "Ata: final.pdf")
        XCTAssertEqual(sent.deletingLastPathComponent().standardizedFileURL, envios.standardizedFileURL)
        XCTAssertEqual(sent.lastPathComponent, "Ata- final.prumoenv")
        let atPrumo = try ColorEnvelope.open(Data(contentsOf: sent), as: prumo, vaultID: prumoVault)
        XCTAssertEqual(atPrumo.data, pdf)
        XCTAssertEqual(atPrumo.meta["from_app"] as? String, "gotit")

        // Receiving: Prumo's PDF waits in the folder and becomes a new note with its pages.
        let fromPrumo = try ColorEnvelope.seal(pdf, meta: ["name": "Contrato.pdf", "kind": "pdf", "from_app": "prumo"],
                                               from: prumo, senderCard: prumoCard, to: mine)
        let arriving = envios.appendingPathComponent("Contrato.gotitenv")
        try fromPrumo.write(to: arriving)
        exchange.refresh()
        XCTAssertEqual(exchange.waiting.map(\.lastPathComponent), ["Contrato.gotitenv"])
        let id = try await exchange.receive(arriving)
        XCTAssertFalse(FileManager.default.fileExists(atPath: arriving.path), "o envio é apagado depois de entrar no cofre")
        let note = try await XCTUnwrap(model.store).load(id)
        XCTAssertEqual(note.title, "Contrato")
        XCTAssertEqual(note.pages.count, 2)
        let background = try XCTUnwrap(note.pages[0].background)
        XCTAssertEqual(WindowsNote.pdfPage(of: note.assets.first { $0.hash == background })?.page, 0)
        XCTAssertNotNil(model.image(background))

        // An envelope from a vault that is not connected is refused.
        let stranger = ColorEnvelope.Identity.new()
        let strangerCard = try stranger.card(app: "prumo", vaultID: "ffeeddccbbaa99887766554433221100")
        let foreign = envios.appendingPathComponent("Outro.gotitenv")
        try ColorEnvelope.seal(pdf, meta: ["name": "Outro.pdf"], from: stranger, senderCard: strangerCard, to: mine).write(to: foreign)
        do { _ = try await exchange.receive(foreign); XCTFail("abriu envio de cofre não conectado") }
        catch let failure as ColorEnvelope.Failure { XCTAssertEqual(failure.kind, .unknownSender) }

        // The keys go to the sealed cloud folder, for the other devices of the same vault.
        let cloud = folder.appendingPathComponent("nuvem", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        exchange.syncWithCloud(root: cloud, disk: CoordinatedDisk())
        XCTAssertEqual(try Data(contentsOf: cloud.appendingPathComponent(AppExchange.fileName)), kept)

        // Disconnecting.
        try exchange.disconnect()
        XCTAssertNil(exchange.partner)
        try await model.store?.close()
    }
}
