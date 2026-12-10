import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// A small element tree with namespaces resolved by this code (not by the parser), so element
/// and attribute names compare the same way on every platform. Documents with a DOCTYPE are
/// refused: Word never writes one, and entities declared there are how XML bombs and external
/// file reads work.
final class XNode {
    let ns: String
    let name: String
    /// Attributes by "namespace|local" (no namespace: just the local name).
    let attributes: [String: String]
    var children: [XNode] = []
    var text = ""
    init(ns: String, name: String, attributes: [String: String]) { self.ns = ns; self.name = name; self.attributes = attributes }

    func `is`(_ ns: String, _ name: String) -> Bool { self.ns == ns && self.name == name }
    func child(_ ns: String, _ name: String) -> XNode? { children.first { $0.is(ns, name) } }
    func all(_ ns: String, _ name: String) -> [XNode] { children.filter { $0.is(ns, name) } }
    func attr(_ ns: String, _ name: String) -> String? { attributes[ns.isEmpty ? name : ns + "|" + name] }
    /// Every descendant (depth first) with this name.
    func descendants(_ ns: String, _ name: String) -> [XNode] {
        var found: [XNode] = []
        var stack = Array(children.reversed())
        while let node = stack.popLast() {
            if node.is(ns, name) { found.append(node) }
            stack.append(contentsOf: node.children.reversed())
        }
        return found
    }
}

enum NS {
    static let w = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
    static let r = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    static let wp = "http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"
    static let a = "http://schemas.openxmlformats.org/drawingml/2006/main"
    static let pic = "http://schemas.openxmlformats.org/drawingml/2006/picture"
    static let rel = "http://schemas.openxmlformats.org/package/2006/relationships"
    static let mc = "http://schemas.openxmlformats.org/markup-compatibility/2006"
    static let w14 = "http://schemas.microsoft.com/office/word/2010/wordml"
    static let m = "http://schemas.openxmlformats.org/officeDocument/2006/math"
    static let v = "urn:schemas-microsoft-com:vml"
    static let dc = "http://purl.org/dc/elements/1.1/"
    static let wps = "http://schemas.microsoft.com/office/word/2010/wordprocessingShape"
    /// ISO "strict" documents use other addresses for the same vocabularies.
    static let strict: [String: String] = [
        "http://purl.oclc.org/ooxml/wordprocessingml/main": w,
        "http://purl.oclc.org/ooxml/officeDocument/relationships": r,
        "http://purl.oclc.org/ooxml/drawingml/wordprocessingDrawing": wp,
        "http://purl.oclc.org/ooxml/drawingml/main": a,
        "http://purl.oclc.org/ooxml/drawingml/picture": pic,
        "http://purl.oclc.org/ooxml/officeDocument/math": m,
    ]
}

enum XML {
    static let maxDepth = 256
    static let maxNodes = 2_000_000

    static func parse(_ data: Data) throws -> XNode {
        // Look for a DOCTYPE in the prolog (before the first element), in UTF-8 or UTF-16.
        let head = data.prefix(4096)
        let ascii = String(decoding: head.filter { $0 != 0 }, as: UTF8.self).uppercased()
        if let doctype = ascii.range(of: "<!DOCTYPE") {
            _ = doctype
            throw DocxError.refused("O documento contém declarações não permitidas.")
        }
        let builder = Builder()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = builder
        let ok = parser.parse()
        if let error = builder.error { throw error }
        guard ok, let root = builder.root else { throw DocxError.notDocx("O arquivo .docx está danificado.") }
        return root
    }

    private final class Builder: NSObject, XMLParserDelegate {
        var root: XNode?
        var stack: [XNode] = []
        var scopes: [[String: String]] = [["xml": "http://www.w3.org/XML/1998/namespace"]]
        var nodes = 0
        var error: DocxError?

        func resolve(_ prefix: String) -> String {
            for scope in scopes.reversed() { if let uri = scope[prefix] { return NS.strict[uri] ?? uri } }
            return ""
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
                    attributes attributeDict: [String: String] = [:]) {
            nodes += 1
            if nodes > XML.maxNodes || stack.count >= XML.maxDepth {
                error = .refused("O documento é complexo demais."); parser.abortParsing(); return
            }
            var scope: [String: String] = [:]
            for (key, value) in attributeDict {
                if key == "xmlns" { scope[""] = value } else if key.hasPrefix("xmlns:") { scope[String(key.dropFirst(6))] = value }
            }
            scopes.append(scope)
            func split(_ q: String) -> (String, String) {
                if let colon = q.firstIndex(of: ":") { return (String(q[..<colon]), String(q[q.index(after: colon)...])) }
                return ("", q)
            }
            let (prefix, local) = split(elementName)
            var attributes: [String: String] = [:]
            for (key, value) in attributeDict where key != "xmlns" && !key.hasPrefix("xmlns:") {
                let (p, l) = split(key)
                // Unprefixed attributes have no namespace.
                if p.isEmpty { attributes[l] = value } else { attributes[resolve(p) + "|" + l] = value }
            }
            let node = XNode(ns: resolve(prefix), name: local, attributes: attributes)
            if let parent = stack.last { parent.children.append(node) } else if root == nil { root = node }
            stack.append(node)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            _ = stack.popLast(); _ = scopes.popLast()
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            stack.last?.text += string
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            stack.last?.text += String(decoding: CDATABlock, as: UTF8.self)
        }

        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
            error = .refused("O documento contém declarações não permitidas."); parser.abortParsing()
        }

        func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
            error = .refused("O documento contém declarações não permitidas."); parser.abortParsing()
        }
    }
}

/// Text escaped for XML content and attribute values; characters XML 1.0 forbids are dropped.
func xmlEscape(_ text: String) -> String {
    var out = ""
    out.reserveCapacity(text.utf8.count)
    for scalar in text.unicodeScalars {
        switch scalar {
        case "&": out += "&amp;"
        case "<": out += "&lt;"
        case ">": out += "&gt;"
        case "\"": out += "&quot;"
        case "\t", "\n", "\r": out.unicodeScalars.append(scalar)
        default:
            let v = scalar.value
            if v < 0x20 || (0xFFFE...0xFFFF).contains(v) { continue }
            out.unicodeScalars.append(scalar)
        }
    }
    return out
}
