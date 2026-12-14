import SwiftUI
import UIKit
import ImageIO
import UniformTypeIdentifiers
import GotItDomain
import GotItCanvasUI
import GotItDocx

// Word documents (.docx): opened as new notes, and notes exported as .docx. The file is read in
// Swift alone (GotItDocx), its pictures are decoded and encoded again before they are kept, and
// nothing goes to the network.

extension UTType {
    static let wordDocument = UTType("org.openxmlformats.wordprocessingml.document") ?? .data
}

extension AppModel {
    /// Opens a Word document as a new note in the current folder.
    func openWord(_ url: URL) async {
        guard !isSaving, let store else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if url.pathExtension.lowercased() == "doc" {
            error = "Arquivos .doc (Word 97–2003) não podem ser abertos. No Word, salve o documento como .docx e abra de novo."
            return
        }
        do {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= DocxReader.maxFileBytes else { error = "O documento tem mais de 200 MB."; return }
            let data = try Data(contentsOf: url)
            let content = try await Task.detached(priority: .userInitiated) { try DocxReader.read(data) }.value
            // Pictures: decoded and encoded again (only the picture survives, never other data).
            var pictures: [Int: Asset] = [:]
            for (index, object) in content.objects.enumerated() {
                guard case .image(let image) = object.kind else { continue }
                let bytes = image.data
                guard let clean = await Task.detached(priority: .userInitiated, operation: { Self.cleanPicture(bytes) }).value else { continue }
                pictures[index] = try storeAsset(clean.data, mediaType: clean.type)
            }
            var bandAssets: [Asset] = []
            func band(_ band: DocxBand?) async throws -> PageBand? {
                guard let band else { return nil }
                var hash: String?
                if let picture = band.image {
                    let bytes = picture.data
                    if let clean = await Task.detached(priority: .userInitiated, operation: { Self.cleanPicture(bytes) }).value {
                        let asset = try storeAsset(clean.data, mediaType: clean.type)
                        bandAssets.append(asset); hash = asset.hash
                    }
                }
                return PageBand(height: band.height, text: band.text, image: hash, alignment: band.alignment)
            }
            let name = url.deletingPathExtension().lastPathComponent
            var note = CanvasDocument(title: String((content.title ?? name).prefix(200)), defaultStyle: .init(fontSize: 18))
            note.canvas.size = content.page.size
            note.canvas.margins = content.page.margins
            note.canvas.pageNumbers = content.page.pageNumbers
            var canvas = note.canvas
            canvas.header = try await band(content.page.header)
            canvas.footer = try await band(content.page.footer)
            // The bands' pictures are registered with the rest of the document, in one step.
            var withoutPictures = canvas
            withoutPictures.header?.image = nil; withoutPictures.footer?.image = nil
            note.canvas = withoutPictures
            note = try await store.create(note)
            var prefix: [DocumentCommand] = bandAssets.reduce(into: []) { list, asset in
                if !list.contains(.registerAsset(asset)) { list.append(.registerAsset(asset)) }
            }
            if canvas != withoutPictures { prefix.append(.setCanvasSettings(canvas)) }
            let base = try CommandEngine.applying(prefix, to: note)
            let commands = prefix + (try WordDocuments.commands(for: content, into: base, pictures: pictures))
            _ = try await store.execute(commands, documentID: note.id, expectedRevision: note.revision)
            try await file(note)
            try await refresh()
            await open(note.id)
            WordLinks.link(note.id, to: url, losses: content.losses.sorted().map(\.text))
            if !content.losses.isEmpty {
                error = "“\(note.title)” foi aberto como documento. O que o Got It! não tem ficou de fora ou mudou:\n"
                    + content.losses.sorted().map { "• " + $0.text }.joined(separator: "\n")
            }
        } catch DocxError.notDocx(let reason) { error = reason }
        catch DocxError.refused(let reason) { error = "O documento não pode ser aberto: " + reason }
        catch { self.error = "Não foi possível abrir o documento do Word: \(error.localizedDescription)" }
    }

    /// The picture decoded and written again as PNG (or JPEG when it was one), at most 4096 pixels
    /// on its longest side. Nil when it is not a picture ImageIO can read.
    nonisolated static func cleanPicture(_ data: Data) -> (data: Data, type: String)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                          kCGImageSourceThumbnailMaxPixelSize: 4096,
                                                                          kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil }
        let jpeg = (CGImageSourceGetType(source) as String?) == UTType.jpeg.identifier
        let type = jpeg ? UTType.jpeg : UTType.png
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (output as Data, jpeg ? "image/jpeg" : "image/png")
    }

    /// The note as a Word document in the temporary folder.
    func exportWord(of document: CanvasDocument) throws -> URL {
        let content = try WordDocuments.content(of: document, story: mainStory(of: document), image: image, data: assetData, drawingData: assetData)
        let options = DocxWriter.Options(defaultFont: WordDocuments.wordFontName(AppFonts.defaultName) ?? "Calibri",
                                         defaultSize: document.defaultStyle.fontSize ?? 18, namedStyles: document.effectiveNamedStyles)
        let data = DocxWriter.write(content, options: options)
        let name = document.title.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: "-")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Word-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent((name.isEmpty ? "Documento" : name) + ".docx")
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: Saving back into the Word document (chosen by Caio, 11/12/2026: yes, with a backup)

    /// Whether the note came from a Word document it can be saved back into.
    func isLinkedToWord(_ id: UUID) -> Bool { WordLinks.entry(id) != nil }

    /// What the person must confirm before the note replaces the Word document, or nil when
    /// nothing needs confirming (it was saved there before and nobody changed the file since).
    func wordSaveQuestion(for document: CanvasDocument) -> String? {
        guard let entry = WordLinks.entry(document.id), let url = WordLinks.resolve(entry) else {
            return "O arquivo do Word deste documento não foi encontrado. Use Exportar como Word (.docx)."
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if !entry.savedOnce {
            var text = "O documento vai substituir o conteúdo de “\(url.lastPathComponent)”.\n\nAntes, guardo uma cópia do arquivo como "
                + "“\(url.deletingPathExtension().lastPathComponent) (original).docx” em Arquivos › No meu iPhone › Got It! › Originais do Word."
            if !entry.losses.isEmpty {
                text += "\n\nO arquivo tinha coisas que o Got It! não traz do Word e que não vão voltar:\n"
                    + entry.losses.map { "• " + $0 }.joined(separator: "\n")
            }
            return text
        }
        if WordLinks.stamp(of: url) != entry.stamp {
            return "“\(url.lastPathComponent)” foi mudado fora do Got It! depois que o documento foi salvo nele. Substituir mesmo assim?"
        }
        return nil
    }

    /// Writes the note into the Word document it came from. The first time, the document as it
    /// was is copied to the app's "Originais do Word" folder first; nothing is written without it.
    func saveWord(_ document: CanvasDocument) {
        guard let entry = WordLinks.entry(document.id), let url = WordLinks.resolve(entry), url.pathExtension.lowercased() == "docx" else {
            error = "O arquivo do Word deste documento não foi encontrado. Use Exportar como Word (.docx)."
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            if !entry.savedOnce, FileManager.default.fileExists(atPath: url.path) {
                try WordLinks.keepOriginal(of: url)
            }
            let made = try exportWord(of: document)
            defer { try? FileManager.default.removeItem(at: made.deletingLastPathComponent()) }
            let data = try Data(contentsOf: made)
            var failure: Error?
            var coordination: NSError?
            NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordination) { target in
                do { try data.write(to: target, options: .atomic) } catch { failure = error }
            }
            if let problem = failure ?? coordination { throw problem }
            WordLinks.saved(document.id, stamp: WordLinks.stamp(of: url))
        } catch {
            self.error = "Não foi possível salvar no arquivo do Word: \(error.localizedDescription)"
        }
    }
}

/// Which notes came from which Word document. Kept by the app, outside the notes: a note that
/// comes back from elsewhere never brings a place to write to (audit finding GW-6 on Windows).
enum WordLinks {
    struct Entry: Codable, Equatable {
        var bookmark: Data
        var savedOnce = false
        var stamp: Stamp?
        var losses: [String] = []
    }
    struct Stamp: Codable, Equatable { var size: Int; var modified: Double }

    static var file: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("WordLinks.json")
    }

    static func all() -> [UUID: Entry] {
        // In the vault the links are sealed too (names and places of the Word files).
        guard let file, let data = LocalSeal.read(file, .wordLinks) else { return [:] }
        return (try? JSONDecoder().decode([UUID: Entry].self, from: data)) ?? [:]
    }

    static func store(_ links: [UUID: Entry]) {
        guard let file, let data = try? JSONEncoder().encode(links) else { return }
        try? LocalSeal.write(data, to: file, .wordLinks)
    }

    static func entry(_ id: UUID) -> Entry? { all()[id] }

    static func link(_ id: UUID, to url: URL, losses: [String]) {
        guard url.pathExtension.lowercased() == "docx", let bookmark = try? url.bookmarkData() else { return }
        var links = all()
        links[id] = Entry(bookmark: bookmark, stamp: stamp(of: url), losses: losses)
        store(links)
    }

    static func saved(_ id: UUID, stamp: Stamp?) {
        var links = all()
        links[id]?.savedOnce = true
        links[id]?.stamp = stamp
        store(links)
    }

    static func resolve(_ entry: Entry) -> URL? {
        var stale = false
        return try? URL(resolvingBookmarkData: entry.bookmark, bookmarkDataIsStale: &stale)
    }

    static func stamp(of url: URL) -> Stamp? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let date = values.contentModificationDate else { return nil }
        return Stamp(size: size, modified: date.timeIntervalSince1970.rounded())
    }

    /// "Arquivos › No meu iPhone › Got It! › Originais do Word" (the app's Documents folder).
    static var originals: URL? {
        try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Originais do Word", isDirectory: true)
    }

    /// Copies the document to "Originais do Word" as "name (original).docx", never over an older copy.
    @discardableResult
    static func keepOriginal(of url: URL) throws -> URL {
        guard let folder = originals else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stem = url.deletingPathExtension().lastPathComponent
        var copy = folder.appendingPathComponent("\(stem) (original).docx")
        var n = 2
        while FileManager.default.fileExists(atPath: copy.path) {
            copy = folder.appendingPathComponent("\(stem) (original \(n)).docx"); n += 1
        }
        var failure: Error?
        var coordination: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordination) { source in
            do { try FileManager.default.copyItem(at: source, to: copy) } catch { failure = error }
        }
        if let problem = failure ?? coordination { throw problem }
        return copy
    }
}
