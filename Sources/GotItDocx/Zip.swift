import Foundation

/// The ZIP container of a .docx, read and written in Swift alone (no system library), so the same
/// code runs and is tested on Linux, iPhone, iPad and Mac. Reading refuses what a Word document
/// never needs and what could exhaust the device: too many entries, entries that unpack far beyond
/// the limits (zip bombs), encryption, ZIP64 and compression methods other than store and deflate.
public enum DocxError: Error, Equatable, Sendable {
    /// The file is not a Word document (or is damaged).
    case notDocx(String)
    /// The file is a Word document this version cannot read safely (too large, encrypted...).
    case refused(String)
}

public struct ZipLimits: Sendable {
    public var maxEntries = 10_000
    /// Unpacked size of one entry and of all entries together.
    public var maxEntryBytes = 200 << 20
    public var maxTotalBytes = 600 << 20
    /// Unpacked bytes per packed byte beyond which an entry is treated as a bomb.
    public var maxRatio = 200
    public init() {}
}

public struct ZipReader {
    public struct Entry: Sendable {
        public var name: String
        var method: UInt16
        var flags: UInt16
        var crc: UInt32
        var packed: Int
        var size: Int
        var headerOffset: Int
    }
    public let entries: [String: Entry]
    private let data: Data
    private let limits: ZipLimits
    private var unpackedSoFar = 0

    public init(_ data: Data, limits: ZipLimits = .init()) throws {
        self.data = data; self.limits = limits
        let bytes = [UInt8](data)
        func u16(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i + 1]) << 8 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
        guard bytes.count >= 22, bytes.starts(with: [0x50, 0x4B]) else { throw DocxError.notDocx("Não é um arquivo .docx.") }
        // End of central directory: the last 22 bytes, or earlier when the archive has a comment.
        var eocd = -1
        var i = bytes.count - 22
        let stop = max(0, bytes.count - 22 - 65_535)
        while i >= stop {
            if bytes[i] == 0x50, bytes[i + 1] == 0x4B, bytes[i + 2] == 5, bytes[i + 3] == 6 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw DocxError.notDocx("O arquivo .docx está danificado.") }
        let count = u16(eocd + 10), size = u32(eocd + 12), offset = u32(eocd + 16)
        guard count != 0xFFFF, offset != 0xFFFF_FFFF else { throw DocxError.refused("Arquivo grande demais (ZIP64).") }
        guard count <= limits.maxEntries else { throw DocxError.refused("O arquivo tem partes demais.") }
        guard offset + size <= eocd else { throw DocxError.notDocx("O arquivo .docx está danificado.") }
        var result: [String: Entry] = [:]
        var p = offset
        var total = 0
        for _ in 0..<count {
            guard p + 46 <= eocd, u32(p) == 0x0201_4B50 else { throw DocxError.notDocx("O arquivo .docx está danificado.") }
            let flags = UInt16(u16(p + 8)), method = UInt16(u16(p + 10))
            let crc = UInt32(u32(p + 16)), packed = u32(p + 20), unpacked = u32(p + 24)
            let nameLength = u16(p + 28), extraLength = u16(p + 30), commentLength = u16(p + 32)
            let header = u32(p + 42)
            guard p + 46 + nameLength <= eocd else { throw DocxError.notDocx("O arquivo .docx está danificado.") }
            let name = String(decoding: bytes[(p + 46)..<(p + 46 + nameLength)], as: UTF8.self)
            if packed == 0xFFFF_FFFF || unpacked == 0xFFFF_FFFF || header == 0xFFFF_FFFF { throw DocxError.refused("Arquivo grande demais (ZIP64).") }
            if flags & 1 != 0 { throw DocxError.refused("O documento está protegido por senha.") }
            guard unpacked <= limits.maxEntryBytes else { throw DocxError.refused("Uma parte do documento é grande demais.") }
            total += unpacked
            guard total <= limits.maxTotalBytes else { throw DocxError.refused("O documento descompactado é grande demais.") }
            // Names compare without case and with "/" (as Word itself does).
            result[name.lowercased()] = Entry(name: name, method: method, flags: flags, crc: crc, packed: packed, size: unpacked, headerOffset: header)
            p += 46 + nameLength + extraLength + commentLength
        }
        entries = result
    }

    public func contains(_ name: String) -> Bool { entries[Self.key(name)] != nil }

    static func key(_ name: String) -> String {
        var n = name
        while n.hasPrefix("/") { n.removeFirst() }
        return n.lowercased()
    }

    /// The unpacked bytes of one entry, checked against its CRC.
    public mutating func read(_ name: String) throws -> Data {
        guard let entry = entries[Self.key(name)] else { throw DocxError.notDocx("Falta a parte \(name) no documento.") }
        let bytes = data
        func u16(_ i: Int) -> Int { Int(bytes[bytes.startIndex + i]) | Int(bytes[bytes.startIndex + i + 1]) << 8 }
        let h = entry.headerOffset
        guard h + 30 <= bytes.count, u16(h) == 0x4B50, u16(h + 2) == 0x0403 else { throw DocxError.notDocx("O arquivo .docx está danificado.") }
        let start = h + 30 + u16(h + 26) + u16(h + 28)
        guard start + entry.packed <= bytes.count else { throw DocxError.notDocx("O arquivo .docx está danificado.") }
        let packed = bytes.subdata(in: (bytes.startIndex + start)..<(bytes.startIndex + start + entry.packed))
        unpackedSoFar += entry.size
        guard unpackedSoFar <= limits.maxTotalBytes else { throw DocxError.refused("O documento descompactado é grande demais.") }
        let output: [UInt8]
        switch entry.method {
        case 0: output = [UInt8](packed)
        case 8:
            guard entry.size <= max(1 << 20, entry.packed * limits.maxRatio) else { throw DocxError.refused("Uma parte do documento se expande demais.") }
            output = try Inflate.inflate([UInt8](packed), expected: entry.size)
        default: throw DocxError.refused("Compressão não suportada no documento.")
        }
        guard output.count == entry.size, CRC32.checksum(output) == entry.crc else { throw DocxError.notDocx("O arquivo .docx está danificado.") }
        return Data(output)
    }
}

/// Writes entries stored (uncompressed) or deflated with fixed codes would add little: Word
/// documents are mostly small XML and already-compressed pictures, so entries are stored.
public struct ZipWriter {
    private var body = [UInt8]()
    private var directory = [UInt8]()
    private var count = 0
    public init() {}

    public mutating func add(_ name: String, _ data: Data) {
        let bytes = [UInt8](data), nameBytes = [UInt8](name.utf8)
        let crc = CRC32.checksum(bytes)
        let offset = body.count
        func le16(_ v: Int, _ out: inout [UInt8]) { out += [UInt8(v & 255), UInt8(v >> 8 & 255)] }
        func le32(_ v: Int, _ out: inout [UInt8]) { le16(v & 0xFFFF, &out); le16(v >> 16 & 0xFFFF, &out) }
        // Local header: version 2.0, flag 0x800 (UTF-8 names), stored, fixed date 1980-01-01.
        le32(0x0403_4B50, &body); le16(20, &body); le16(0x800, &body); le16(0, &body); le16(0, &body); le16(0x21, &body)
        le32(Int(crc), &body); le32(bytes.count, &body); le32(bytes.count, &body); le16(nameBytes.count, &body); le16(0, &body)
        body += nameBytes; body += bytes
        le32(0x0201_4B50, &directory); le16(20, &directory); le16(20, &directory); le16(0x800, &directory); le16(0, &directory)
        le16(0, &directory); le16(0x21, &directory); le32(Int(crc), &directory); le32(bytes.count, &directory); le32(bytes.count, &directory)
        le16(nameBytes.count, &directory); le16(0, &directory); le16(0, &directory); le16(0, &directory); le16(0, &directory)
        le32(0, &directory); le32(offset, &directory); directory += nameBytes
        count += 1
    }

    public func finish() -> Data {
        var out = body
        let start = out.count
        out += directory
        func le16(_ v: Int) { out += [UInt8(v & 255), UInt8(v >> 8 & 255)] }
        func le32(_ v: Int) { le16(v & 0xFFFF); le16(v >> 16 & 0xFFFF) }
        le32(0x0605_4B50); le16(0); le16(0); le16(count); le16(count); le32(directory.count); le32(start); le16(0)
        return Data(out)
    }
}

enum CRC32 {
    static let table: [UInt32] = (0..<256).map { n in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }
    static func checksum(_ bytes: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in bytes { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }
}

/// DEFLATE decoder (RFC 1951). Output never grows past `expected` bytes.
enum Inflate {
    private struct Huffman {
        var counts = [Int](repeating: 0, count: 16)
        var symbols: [Int]
        init(_ lengths: [Int]) throws {
            symbols = [Int](repeating: 0, count: lengths.count)
            for l in lengths { counts[l] += 1 }
            counts[0] = 0
            var left = 1
            for len in 1..<16 { left <<= 1; left -= counts[len]; if left < 0 { throw DocxError.notDocx("O arquivo .docx está danificado.") } }
            var offsets = [Int](repeating: 0, count: 16)
            for len in 1..<15 { offsets[len + 1] = offsets[len] + counts[len] }
            for (symbol, l) in lengths.enumerated() where l != 0 { symbols[offsets[l]] = symbol; offsets[l] += 1 }
        }
    }

    private struct Bits {
        let input: [UInt8]
        var position = 0, buffer = 0, count = 0
        mutating func need(_ n: Int) throws -> Int {
            while count < n {
                guard position < input.count else { throw DocxError.notDocx("O arquivo .docx está danificado.") }
                buffer |= Int(input[position]) << count; position += 1; count += 8
            }
            let value = buffer & ((1 << n) - 1)
            buffer >>= n; count -= n
            return value
        }
        mutating func decode(_ h: Huffman) throws -> Int {
            var code = 0, first = 0, index = 0
            for len in 1..<16 {
                code |= try need(1)
                let count = h.counts[len]
                if code - count < first { return h.symbols[index + (code - first)] }
                index += count; first += count; first <<= 1; code <<= 1
            }
            throw DocxError.notDocx("O arquivo .docx está danificado.")
        }
    }

    private static let lengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    private static let lengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    private static let distanceBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577]
    private static let distanceExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]
    private static let order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

    static func inflate(_ input: [UInt8], expected: Int) throws -> [UInt8] {
        var bits = Bits(input: input)
        var out = [UInt8](); out.reserveCapacity(expected)
        let damaged = DocxError.notDocx("O arquivo .docx está danificado.")
        var last = 0
        repeat {
            last = try bits.need(1)
            let type = try bits.need(2)
            switch type {
            case 0:
                bits.buffer = 0; bits.count = 0
                guard bits.position + 4 <= input.count else { throw damaged }
                let len = Int(input[bits.position]) | Int(input[bits.position + 1]) << 8
                let nlen = Int(input[bits.position + 2]) | Int(input[bits.position + 3]) << 8
                guard len == (~nlen & 0xFFFF), bits.position + 4 + len <= input.count, out.count + len <= expected else { throw damaged }
                out += input[(bits.position + 4)..<(bits.position + 4 + len)]
                bits.position += 4 + len
            case 1, 2:
                let lit: Huffman, dist: Huffman
                if type == 1 {
                    lit = try Huffman(Array(repeating: 8, count: 144) + Array(repeating: 9, count: 112) + Array(repeating: 7, count: 24) + Array(repeating: 8, count: 8))
                    dist = try Huffman(Array(repeating: 5, count: 30))
                } else {
                    let nlen = try bits.need(5) + 257, ndist = try bits.need(5) + 1, ncode = try bits.need(4) + 4
                    guard nlen <= 286, ndist <= 30 else { throw damaged }
                    var lengths = [Int](repeating: 0, count: 19)
                    for i in 0..<ncode { lengths[order[i]] = try bits.need(3) }
                    let codes = try Huffman(lengths)
                    var all = [Int]()
                    while all.count < nlen + ndist {
                        let symbol = try bits.decode(codes)
                        switch symbol {
                        case 0..<16: all.append(symbol)
                        case 16:
                            guard let previous = all.last else { throw damaged }
                            all += Array(repeating: previous, count: 3 + (try bits.need(2)))
                        case 17: all += Array(repeating: 0, count: 3 + (try bits.need(3)))
                        default: all += Array(repeating: 0, count: 11 + (try bits.need(7)))
                        }
                    }
                    guard all.count == nlen + ndist, all[256] != 0 else { throw damaged }
                    lit = try Huffman(Array(all[0..<nlen]))
                    dist = try Huffman(Array(all[nlen...]))
                }
                while true {
                    let symbol = try bits.decode(lit)
                    if symbol < 256 {
                        guard out.count < expected else { throw damaged }
                        out.append(UInt8(symbol))
                    } else if symbol == 256 {
                        break
                    } else {
                        let s = symbol - 257
                        guard s < 29 else { throw damaged }
                        let length = lengthBase[s] + (try bits.need(lengthExtra[s]))
                        let d = try bits.decode(dist)
                        guard d < 30 else { throw damaged }
                        let distance = distanceBase[d] + (try bits.need(distanceExtra[d]))
                        guard distance <= out.count, out.count + length <= expected else { throw damaged }
                        let from = out.count - distance
                        for k in 0..<length { out.append(out[from + k]) }
                    }
                }
            default: throw damaged
            }
        } while last == 0
        return out
    }
}
