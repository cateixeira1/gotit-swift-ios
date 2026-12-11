import Foundation
import Testing
@testable import GotItDomain

private let logoHash = String(repeating: "a", count: 64)
private let signHash = String(repeating: "b", count: 64)
private func png(_ hash: String) -> Asset { Asset(hash: hash, mediaType: "image/png", byteCount: 10) }

@Test func galleryKeepsEachPictureOnceNewestFirst() {
    var library = BandLibrary()
    library.add(png(logoHash), name: "  Logo  ")
    library.add(png(signHash), name: "")
    let again = library.add(png(logoHash), name: "Outro nome")
    #expect(library.gallery.map(\.name) == ["Imagem", "Logo"])
    #expect(again.name == "Logo")
    library.rename(again.id, to: String(repeating: "x", count: 200))
    #expect(library.item(hash: logoHash)?.name.count == BandLibrary.maxName)
    library.remove(again.id)
    #expect(library.item(hash: logoHash) == nil)
    #expect(library.retainedHashes == [signHash])
}

@Test func newDocumentOpensWithDefaults() throws {
    var library = BandLibrary()
    library.add(png(logoHash), name: "Logo")
    library.header = PageBand(height: PageMargins.centimeters(3), text: "Escritório", image: logoHash, alignment: .leading)
    library.footer = PageBand(text: "Rua X, 10")
    var note = CanvasDocument(title: "Nota 1")
    note.canvas.margins = .word
    library.applyDefaults(to: &note)
    #expect(note.canvas.header?.image == logoHash && note.canvas.footer?.text == "Rua X, 10")
    #expect(note.assets.map(\.hash) == [logoHash])
    try DocumentValidator.validate(note)
    // the text starts below a header taller than the top margin
    #expect(note.canvas.textArea.y > PageMargins.centimeters(3))
    #expect(library.retainedHashes == [logoHash])

    var simple = CanvasDocument(title: "Simples", canvas: .simpleNote())
    library.applyDefaults(to: &simple)
    #expect(simple.canvas.header == nil)
    var web = CanvasDocument(title: "Teia", kind: .web)
    library.applyDefaults(to: &web)
    #expect(web.canvas.header == nil)
}

@Test func defaultWithLostPictureKeepsItsText() throws {
    let library = BandLibrary(header: PageBand(text: "Só texto", image: signHash), footer: PageBand(image: signHash))
    var note = CanvasDocument(title: "Nota")
    library.applyDefaults(to: &note)
    #expect(note.canvas.header?.text == "Só texto" && note.canvas.header?.image == nil)
    #expect(note.canvas.footer == nil)
    try DocumentValidator.validate(note)
}

@Test func strangeFileIsCleaned() throws {
    let json = """
    {"gallery":[{"id":"\(UUID().uuidString)","name":"ok","asset":{"hash":"\(logoHash)","mediaType":"image/png","byteCount":3,"derivatives":[]}},
                {"id":"\(UUID().uuidString)","name":"dup","asset":{"hash":"\(logoHash)","mediaType":"image/png","byteCount":3,"derivatives":[]}},
                {"id":"\(UUID().uuidString)","name":"bad","asset":{"hash":"../x","mediaType":"image/png","byteCount":3,"derivatives":[]}},
                {"id":"\(UUID().uuidString)","name":"pdf","asset":{"hash":"\(signHash)","mediaType":"application/pdf","byteCount":3,"derivatives":[]}}],
     "header":{"height":99999,"text":"T","image":"nope","alignment":"center"}}
    """
    let library = try JSONDecoder().decode(BandLibrary.self, from: Data(json.utf8)).sanitized()
    #expect(library.gallery.map(\.name) == ["ok"])
    #expect(library.header?.image == nil && library.header?.height == PageMargins.centimeters(8))
    #expect(library.footer == nil)
}
