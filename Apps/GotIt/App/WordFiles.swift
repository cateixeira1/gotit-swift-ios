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
            if !content.losses.isEmpty {
                error = "“\(note.title)” foi aberto como nota. O que o Got It! não tem ficou de fora ou mudou:\n"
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
        let url = folder.appendingPathComponent((name.isEmpty ? "Nota" : name) + ".docx")
        try data.write(to: url, options: .atomic)
        return url
    }
}
