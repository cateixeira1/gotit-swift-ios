import Foundation

/// A PDF value as the encryptor needs it: enough to find every string and stream and write them back.
/// Names and real numbers keep their exact text.
indirect enum PDFValue: Equatable {
    case null
    case bool(Bool)
    case integer(Int)
    case real(String)
    case name(String)          // without the slash, escapes (#xx) kept as written
    case string([UInt8])       // decoded bytes
    case array([PDFValue])
    case dictionary([(key: String, value: PDFValue)])
    case reference(Int, Int)

    static func == (a: PDFValue, b: PDFValue) -> Bool {
        switch (a, b) {
        case (.null, .null): return true
        case let (.bool(x), .bool(y)): return x == y
        case let (.integer(x), .integer(y)): return x == y
        case let (.real(x), .real(y)): return x == y
        case let (.name(x), .name(y)): return x == y
        case let (.string(x), .string(y)): return x == y
        case let (.array(x), .array(y)): return x == y
        case let (.dictionary(x), .dictionary(y)):
            return x.count == y.count && zip(x, y).allSatisfy { $0.key == $1.key && $0.value == $1.value }
        case let (.reference(x1, x2), .reference(y1, y2)): return x1 == y1 && x2 == y2
        default: return false
        }
    }

    subscript(key: String) -> PDFValue? {
        guard case let .dictionary(entries) = self else { return nil }
        return entries.last { $0.key == key }?.value
    }
}

public enum PDFProtectionError: Error, Equatable, CustomStringConvertible {
    case malformed(String)
    case unsupported(String)
    case weakPassword(String)

    public var description: String {
        switch self {
        case let .malformed(what): return "PDF ilegível: \(what)"
        case let .unsupported(what): return "PDF num formato que o Got It! não cifra: \(what)"
        case let .weakPassword(reason): return reason
        }
    }
}

/// Reads the objects of a PDF with a classic cross-reference table (the PDFs Core Graphics writes).
struct PDFReader {
    let bytes: [UInt8]
    var pos = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    static func isWhite(_ c: UInt8) -> Bool { c == 0 || c == 9 || c == 10 || c == 12 || c == 13 || c == 32 }
    static func isDelimiter(_ c: UInt8) -> Bool { "()<>[]{}/%".utf8.contains(c) }

    var atEnd: Bool { pos >= bytes.count }

    mutating func skipWhite() {
        while pos < bytes.count {
            let c = bytes[pos]
            if Self.isWhite(c) { pos += 1 }
            else if c == UInt8(ascii: "%") {
                while pos < bytes.count && bytes[pos] != 10 && bytes[pos] != 13 { pos += 1 }
            } else { break }
        }
    }

    /// A run of regular characters (keyword or number).
    mutating func word() -> String {
        skipWhite()
        let start = pos
        while pos < bytes.count && !Self.isWhite(bytes[pos]) && !Self.isDelimiter(bytes[pos]) { pos += 1 }
        return String(decoding: bytes[start..<pos], as: UTF8.self)
    }

    mutating func expect(_ keyword: String) throws {
        let w = word()
        guard w == keyword else { throw PDFProtectionError.malformed("esperava \(keyword), achou \(w.prefix(20))") }
    }

    mutating func value(depth: Int = 0) throws -> PDFValue {
        guard depth < 64 else { throw PDFProtectionError.malformed("objetos aninhados demais") }
        skipWhite()
        guard pos < bytes.count else { throw PDFProtectionError.malformed("fim inesperado") }
        let c = bytes[pos]
        switch c {
        case UInt8(ascii: "/"):
            pos += 1
            let start = pos
            while pos < bytes.count && !Self.isWhite(bytes[pos]) && !Self.isDelimiter(bytes[pos]) { pos += 1 }
            return .name(Latin1.string(bytes[start..<pos]))
        case UInt8(ascii: "("):
            return .string(try literalString())
        case UInt8(ascii: "<"):
            if pos + 1 < bytes.count && bytes[pos + 1] == UInt8(ascii: "<") {
                pos += 2
                var entries: [(key: String, value: PDFValue)] = []
                while true {
                    skipWhite()
                    guard pos < bytes.count else { throw PDFProtectionError.malformed("dicionário sem fim") }
                    if bytes[pos] == UInt8(ascii: ">") {
                        guard pos + 1 < bytes.count, bytes[pos + 1] == UInt8(ascii: ">") else { throw PDFProtectionError.malformed("dicionário") }
                        pos += 2
                        return .dictionary(entries)
                    }
                    guard case let .name(key) = try value(depth: depth + 1) else { throw PDFProtectionError.malformed("chave de dicionário") }
                    entries.append((key, try value(depth: depth + 1)))
                }
            }
            return .string(try hexString())
        case UInt8(ascii: "["):
            pos += 1
            var items: [PDFValue] = []
            while true {
                skipWhite()
                guard pos < bytes.count else { throw PDFProtectionError.malformed("lista sem fim") }
                if bytes[pos] == UInt8(ascii: "]") { pos += 1; return .array(items) }
                items.append(try value(depth: depth + 1))
            }
        default:
            let w = word()
            switch w {
            case "": throw PDFProtectionError.malformed("caractere inesperado \(c)")
            case "null": return .null
            case "true": return .bool(true)
            case "false": return .bool(false)
            default:
                guard let n = Int(w) else {
                    guard Double(w) != nil else { throw PDFProtectionError.malformed("palavra \(w.prefix(20))") }
                    return .real(w)
                }
                // "n g R": a reference.
                let save = pos
                let g = word()
                if let gen = Int(g), word() == "R" { return .reference(n, gen) }
                pos = save
                return .integer(n)
            }
        }
    }

    mutating func literalString() throws -> [UInt8] {
        pos += 1
        var out: [UInt8] = []
        var depth = 1
        while pos < bytes.count {
            let c = bytes[pos]
            pos += 1
            switch c {
            case UInt8(ascii: "("): depth += 1; out.append(c)
            case UInt8(ascii: ")"):
                depth -= 1
                if depth == 0 { return out }
                out.append(c)
            case UInt8(ascii: "\\"):
                guard pos < bytes.count else { break }
                let e = bytes[pos]
                pos += 1
                switch e {
                case UInt8(ascii: "n"): out.append(10)
                case UInt8(ascii: "r"): out.append(13)
                case UInt8(ascii: "t"): out.append(9)
                case UInt8(ascii: "b"): out.append(8)
                case UInt8(ascii: "f"): out.append(12)
                case 13: if pos < bytes.count && bytes[pos] == 10 { pos += 1 }      // line continuation
                case 10: break
                case UInt8(ascii: "0")...UInt8(ascii: "7"):
                    var v = Int(e - UInt8(ascii: "0"))
                    for _ in 0..<2 where pos < bytes.count && (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(bytes[pos]) {
                        v = v * 8 + Int(bytes[pos] - UInt8(ascii: "0"))
                        pos += 1
                    }
                    out.append(UInt8(truncatingIfNeeded: v))
                default: out.append(e)
                }
            case 13:                                    // an end of line inside a string reads as \n
                if pos < bytes.count && bytes[pos] == 10 { pos += 1 }
                out.append(10)
            default: out.append(c)
            }
        }
        throw PDFProtectionError.malformed("texto sem fim")
    }

    mutating func hexString() throws -> [UInt8] {
        pos += 1
        var digits: [UInt8] = []
        while pos < bytes.count && bytes[pos] != UInt8(ascii: ">") {
            let c = bytes[pos]
            pos += 1
            if Self.isWhite(c) { continue }
            guard let v = Self.hexValue(c) else { throw PDFProtectionError.malformed("texto hexadecimal") }
            digits.append(v)
        }
        guard pos < bytes.count else { throw PDFProtectionError.malformed("texto hexadecimal sem fim") }
        pos += 1
        if digits.count % 2 == 1 { digits.append(0) }
        return stride(from: 0, to: digits.count, by: 2).map { digits[$0] << 4 | digits[$0 + 1] }
    }

    static func hexValue(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}

/// Writes PDF values back as text.
enum PDFWriter {
    static func write(_ v: PDFValue, into out: inout [UInt8], string: ([UInt8]) -> [UInt8] = { $0 }) {
        switch v {
        case .null: out += Array("null".utf8)
        case let .bool(b): out += Array((b ? "true" : "false").utf8)
        case let .integer(n): out += Array(String(n).utf8)
        case let .real(r): out += Array(r.utf8)
        case let .name(n): out.append(UInt8(ascii: "/")); out += Latin1.bytes(n)
        case let .string(s): out += hex(string(s))
        case let .array(items):
            out.append(UInt8(ascii: "["))
            for (i, item) in items.enumerated() {
                if i > 0 { out.append(32) }
                write(item, into: &out, string: string)
            }
            out.append(UInt8(ascii: "]"))
        case let .dictionary(entries):
            out += Array("<<".utf8)
            for e in entries {
                out.append(UInt8(ascii: "/")); out += Latin1.bytes(e.key); out.append(32)
                write(e.value, into: &out, string: string)
                out.append(32)
            }
            out += Array(">>".utf8)
        case let .reference(n, g): out += Array("\(n) \(g) R".utf8)
        }
    }

    static func hex(_ bytes: [UInt8]) -> [UInt8] {
        let digits = Array("0123456789ABCDEF".utf8)
        var out: [UInt8] = [UInt8(ascii: "<")]
        out.reserveCapacity(bytes.count * 2 + 2)
        for b in bytes { out.append(digits[Int(b >> 4)]); out.append(digits[Int(b & 15)]) }
        out.append(UInt8(ascii: ">"))
        return out
    }
}

/// Names are bytes: kept one character per byte, so any byte comes back as it was.
enum Latin1 {
    static func string(_ bytes: ArraySlice<UInt8>) -> String {
        String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0) }))
    }

    static func bytes(_ s: String) -> [UInt8] { s.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) } }
}
