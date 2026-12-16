import Foundation
import GotItDomain
import GotItPersistence

extension AppModel {
    /// "Duplicar o documento" (as on Windows): a copy with everything in it, in the same folder,
    /// named "… (cópia)", opened at once. Its own history starts empty.
    func duplicate(_ original: CanvasDocument) async {
        guard let store else { return }
        await flushSaves()
        do {
            let current = try await store.load(original.id)
            let fresh = UUID()
            // The note's id also names its first page: every mention of it changes.
            let encoded = String(decoding: try JSONEncoder().encode(current), as: UTF8.self)
            var copy = try JSONDecoder().decode(CanvasDocument.self, from: Data(encoded.replacingOccurrences(of: current.id.uuidString, with: fresh.uuidString).utf8))
            copy.title = String((current.title + " (cópia)").prefix(200))
            copy.createdAt = Date(); copy.updatedAt = copy.createdAt
            copy.revision = 0
            let folder = summaries.first { $0.id == original.id }?.folderID
            try await store.put(copy, folder: folder, trashedAt: nil)
            try await refresh()
            await open(fresh)
        } catch { self.error = "Não foi possível duplicar: \(error.localizedDescription)" }
    }
}
