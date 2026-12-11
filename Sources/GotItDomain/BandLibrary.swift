import Foundation

/// Pictures kept in the app for headers and footers (like Word's), and the header and footer every
/// new document opens with. Stored beside the notes (`band-gallery.json`), outside any note: a
/// picture stays here after the notes that used it are gone, and choosing it again registers it in
/// the note like any other picture.
public struct BandLibrary: Codable, Equatable, Sendable {
    public struct Item: Codable, Equatable, Sendable, Identifiable {
        public var id: UUID
        public var name: String
        public var asset: Asset
        public init(id: UUID = UUID(), name: String, asset: Asset) {
            self.id = id; self.name = name; self.asset = asset
        }
    }

    public static let fileName = "band-gallery.json"
    public static let maxItems = 200
    public static let maxName = 80

    public var gallery: [Item]
    /// Header of every new document (nil: none).
    public var header: PageBand?
    /// Footer of every new document (nil: none).
    public var footer: PageBand?

    public init(gallery: [Item] = [], header: PageBand? = nil, footer: PageBand? = nil) {
        self.gallery = gallery; self.header = header; self.footer = footer
    }

    /// The file as read from disk, checked: pictures with a well-formed hash only (once each), names
    /// cut to size, defaults whose picture is not known dropped to their text.
    public func sanitized() -> BandLibrary {
        var seen = Set<String>(), items: [Item] = []
        for item in gallery where items.count < Self.maxItems && Self.isHash(item.asset.hash) && !seen.contains(item.asset.hash)
            && item.asset.mediaType.hasPrefix("image/") && item.asset.byteCount >= 0 {
            seen.insert(item.asset.hash)
            var clean = item
            clean.name = Self.cleanName(item.name)
            items.append(clean)
        }
        func band(_ band: PageBand?) -> PageBand? {
            guard var band else { return nil }
            if let image = band.image, !Self.isHash(image) { band.image = nil }
            band.text = String(band.text.prefix(500))
            guard band.height.isFinite else { return nil }
            band.height = min(PageMargins.centimeters(8), max(PageMargins.centimeters(1), band.height))
            return band
        }
        return BandLibrary(gallery: items, header: band(header), footer: band(footer))
    }

    /// Kept in the gallery (newest first); the same picture is not kept twice.
    @discardableResult
    public mutating func add(_ asset: Asset, name: String) -> Item {
        if let existing = gallery.first(where: { $0.asset.hash == asset.hash }) { return existing }
        let item = Item(name: Self.cleanName(name), asset: asset)
        gallery.insert(item, at: 0)
        if gallery.count > Self.maxItems { gallery.removeLast(gallery.count - Self.maxItems) }
        return item
    }

    public mutating func rename(_ id: UUID, to name: String) {
        guard let index = gallery.firstIndex(where: { $0.id == id }) else { return }
        gallery[index].name = Self.cleanName(name)
    }

    /// Out of the gallery; notes that use the picture keep it.
    public mutating func remove(_ id: UUID) { gallery.removeAll { $0.id == id } }

    public func item(hash: String?) -> Item? { hash.flatMap { h in gallery.first { $0.asset.hash == h } } }

    /// Pictures the app must keep on disk for the gallery and the defaults.
    public var retainedHashes: Set<String> {
        Set(gallery.map(\.asset.hash)).union([header?.image, footer?.image].compactMap { $0 })
    }

    /// Assets a default picture needs registered in a new note (found in the gallery).
    public func defaultAssets() -> [Asset] {
        [header?.image, footer?.image].compactMap { hash in item(hash: hash)?.asset }
            .reduce(into: [Asset]()) { list, asset in if !list.contains(where: { $0.hash == asset.hash }) { list.append(asset) } }
    }

    /// A new document (not a simple note, not a Teia) with the default header and footer. A default
    /// whose picture is no longer known keeps its text only.
    public func applyDefaults(to document: inout CanvasDocument) {
        guard document.kind == .note, !document.canvas.isSimpleNote, header != nil || footer != nil else { return }
        let known = defaultAssets()
        func usable(_ band: PageBand?) -> PageBand? {
            guard var band else { return nil }
            if let image = band.image, !known.contains(where: { $0.hash == image }) { band.image = nil }
            return band.image == nil && band.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : band
        }
        document.canvas.header = usable(header) ?? document.canvas.header
        document.canvas.footer = usable(footer) ?? document.canvas.footer
        for asset in known where document.canvas.bandAssetHashes.contains(asset.hash)
            && !document.assets.contains(where: { $0.hash == asset.hash }) {
            document.assets.append(asset)
        }
    }

    static func isHash(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    static func cleanName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Imagem" : String(trimmed.prefix(maxName))
    }
}
