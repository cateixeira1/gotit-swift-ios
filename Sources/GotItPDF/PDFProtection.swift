import Foundation

/// PDF with a password: the standard security handler of PDF, revision 6 (AES-256, ISO 32000-2, the same
/// encryption as "Proteger com senha" in Prumo PDF for Windows and "Exportar como PDF com senha" in Got It!
/// for Windows). Any PDF reader opens it with the password (Arquivos, Adobe, Edge, Chrome).
///
/// PDFKit and Core Graphics only write 40/128-bit encryption (RC4 or AES-128, depending on the iOS version,
/// with no public option for AES-256), so the encryption is done here: the PDF Core Graphics wrote is read
/// object by object and written again with every string and stream encrypted (AES-256-CBC, a random IV for
/// each one), plus the /Encrypt dictionary. All of it in memory: the PDF without the password never goes to
/// disk.
///
/// The same password opens the document and gives every permission (as in Prumo): there is no second
/// "owner" password to forget.
public enum PDFProtection {
    public static func encrypt(_ pdf: Data, password: String) throws -> Data {
        if let reason = PDFPassword.problem(password) { throw PDFProtectionError.weakPassword(reason) }
        var random = SystemRandomNumberGenerator()
        return Data(try encrypt(Array(pdf), password: password, random: &random))
    }

    /// With a chosen source of randomness, for the tests (the file key, salts and IVs come from it).
    static func encrypt<R: RandomNumberGenerator>(_ pdf: [UInt8], password: String, random: inout R) throws -> [UInt8] {
        var file = try ParsedPDF(pdf)
        let keys = SecurityHandlerR6.make(password: password, random: &random)
        func encryptBytes(_ plain: [UInt8]) -> [UInt8] {
            let iv = (0..<16).map { _ in UInt8.random(in: 0...255, using: &random) }
            return iv + AESCBC.encrypt(AESCBC.pad(plain), key: keys.fileKey, iv: iv)
        }

        // PDF 1.7 with Adobe's extension level 8 is how AES-256 (revision 6) is announced outside PDF 2.0.
        if let rootNumber = file.rootNumber, var root = file.objects[rootNumber], case var .dictionary(entries) = root.value,
           root.value["Extensions"] == nil {
            entries.append(("Extensions", .dictionary([("ADBE", .dictionary([("BaseVersion", .name("1.7")), ("ExtensionLevel", .integer(8))]))])))
            root.value = .dictionary(entries)
            file.objects[rootNumber] = root
        }

        let encryptNumber = (file.objects.keys.max() ?? 0) + 1
        var out: [UInt8] = Array("%PDF-1.7\n%".utf8) + [0xE2, 0xE3, 0xCF, 0xD3, 10]
        var offsets: [Int: (offset: Int, gen: Int)] = [:]
        for number in file.objects.keys.sorted() {
            guard let object = file.objects[number] else { continue }
            offsets[number] = (out.count, object.generation)
            out += Array("\(number) \(object.generation) obj\n".utf8)
            if let data = object.stream {
                let sealed = encryptBytes(data)
                guard case var .dictionary(entries) = object.value else { throw PDFProtectionError.malformed("stream sem dicionário") }
                entries.removeAll { $0.key == "Length" }
                entries.append(("Length", .integer(sealed.count)))
                PDFWriter.write(.dictionary(entries), into: &out, string: encryptBytes)
                out += Array("\nstream\n".utf8) + sealed + Array("\nendstream".utf8)
            } else {
                PDFWriter.write(object.value, into: &out, string: encryptBytes)
            }
            out += Array("\nendobj\n".utf8)
        }
        offsets[encryptNumber] = (out.count, 0)
        out += Array("\(encryptNumber) 0 obj\n".utf8)
        PDFWriter.write(keys.dictionary, into: &out)                      // its own strings stay as they are
        out += Array("\nendobj\n".utf8)

        let size = encryptNumber + 1
        let xref = out.count
        out += Array("xref\n0 \(size)\n0000000000 65535 f \n".utf8)
        for number in 1..<size {
            if let entry = offsets[number] {
                out += Array(String(format: "%010d %05d n \n", entry.offset, entry.gen).utf8)
            } else {
                out += Array("0000000000 65535 f \n".utf8)
            }
        }
        let id = file.id ?? (0..<16).map { _ in UInt8.random(in: 0...255, using: &random) }
        var trailer: [(key: String, value: PDFValue)] = [("Size", .integer(size))]
        if let root = file.trailer["Root"] { trailer.append(("Root", root)) }
        if let info = file.trailer["Info"] { trailer.append(("Info", info)) }
        trailer.append(("ID", .array([.string(id), .string(file.secondID ?? id)])))
        trailer.append(("Encrypt", .reference(encryptNumber, 0)))
        out += Array("trailer\n".utf8)
        PDFWriter.write(.dictionary(trailer), into: &out)                // the trailer is never encrypted
        out += Array("\nstartxref\n\(xref)\n%%EOF\n".utf8)
        return out
    }
}

/// The objects of a PDF with a classic cross-reference table, read whole.
struct ParsedPDF {
    struct Object { var generation: Int; var value: PDFValue; var stream: [UInt8]? }
    var objects: [Int: Object] = [:]
    var trailer: PDFValue = .dictionary([])

    var rootNumber: Int? { if case let .reference(n, _)? = trailer["Root"] { return n } else { return nil } }
    var id: [UInt8]? { if case let .array(ids)? = trailer["ID"], case let .string(s)? = ids.first { return s } else { return nil } }
    var secondID: [UInt8]? { if case let .array(ids)? = trailer["ID"], ids.count > 1, case let .string(s) = ids[1] { return s } else { return nil } }

    /// `encrypted`: also read a PDF that already has a password (the tests read back what was written).
    init(_ bytes: [UInt8], encrypted: Bool = false) throws {
        guard bytes.starts(with: Array("%PDF-".utf8)) else { throw PDFProtectionError.malformed("não começa com %PDF-") }
        var reader = PDFReader(bytes)
        guard let marker = Self.lastIndex(of: Array("startxref".utf8), in: bytes) else { throw PDFProtectionError.malformed("sem startxref") }
        reader.pos = marker + 9
        guard let first = Int(reader.word()) else { throw PDFProtectionError.malformed("startxref") }

        // Cross-reference sections, newest first; an entry already seen wins over older ones.
        var table: [Int: (offset: Int, gen: Int)] = [:]
        var free: Set<Int> = []
        var next: Int? = first
        var seen: Set<Int> = []
        var newestTrailer: PDFValue?
        while let at = next {
            guard at >= 0, at < bytes.count, seen.insert(at).inserted else { throw PDFProtectionError.malformed("tabela de referências") }
            reader.pos = at
            let w = reader.word()
            guard w == "xref" else {
                throw w.isEmpty || Int(w) == nil ? PDFProtectionError.malformed("tabela de referências")
                                                 : PDFProtectionError.unsupported("tabela de referências comprimida")
            }
            while true {
                let save = reader.pos
                let head = reader.word()
                if head == "trailer" { break }
                guard let start = Int(head), let count = Int(reader.word()), count >= 0, count < 10_000_000 else {
                    reader.pos = save
                    throw PDFProtectionError.malformed("seção da tabela de referências")
                }
                for i in 0..<count {
                    guard let offset = Int(reader.word()), let gen = Int(reader.word()) else { throw PDFProtectionError.malformed("entrada da tabela") }
                    let kind = reader.word()
                    let number = start + i
                    if table[number] != nil || free.contains(number) { continue }
                    if kind == "n" { table[number] = (offset, gen) } else { free.insert(number) }
                }
            }
            let section = try reader.value()
            if newestTrailer == nil { newestTrailer = section }
            if section["XRefStm"] != nil { throw PDFProtectionError.unsupported("tabela de referências comprimida") }
            if case let .integer(prev)? = section["Prev"] { next = prev } else { next = nil }
        }
        trailer = newestTrailer ?? .dictionary([])
        if trailer["Encrypt"] != nil && !encrypted { throw PDFProtectionError.unsupported("o PDF já tem senha") }

        for (number, entry) in table where number > 0 {
            objects[number] = try Self.object(number, at: entry.offset, in: bytes, table: table)
        }
        guard rootNumber.map({ objects[$0] != nil }) == true else { throw PDFProtectionError.malformed("sem catálogo") }
    }

    static func object(_ number: Int, at offset: Int, in bytes: [UInt8], table: [Int: (offset: Int, gen: Int)]) throws -> Object {
        guard offset >= 0, offset < bytes.count else { throw PDFProtectionError.malformed("objeto \(number) fora do arquivo") }
        var reader = PDFReader(bytes)
        reader.pos = offset
        guard Int(reader.word()) == number, let gen = Int(reader.word()) else { throw PDFProtectionError.malformed("objeto \(number)") }
        try reader.expect("obj")
        let value = try reader.value()
        if case let .name(type)? = value["Type"], type == "XRef" || type == "ObjStm" {
            throw PDFProtectionError.unsupported("objetos comprimidos")
        }
        let afterValue = reader.pos
        guard reader.word() == "stream" else {
            reader.pos = afterValue
            return Object(generation: gen, value: value, stream: nil)
        }
        if reader.pos < bytes.count, bytes[reader.pos] == 13 { reader.pos += 1 }
        if reader.pos < bytes.count, bytes[reader.pos] == 10 { reader.pos += 1 }
        let start = reader.pos
        var length: Int?
        switch value["Length"] {
        case let .integer(n)?: length = n
        case let .reference(n, _)?:
            if let entry = table[n], n != number, case let .integer(v) = try Self.object(n, at: entry.offset, in: bytes, table: [:]).value { length = v }
        default: break
        }
        // The declared length, if "endstream" follows it; otherwise up to "endstream" (a wrong /Length).
        if let n = length, n >= 0, start + n <= bytes.count {
            var check = PDFReader(bytes)
            check.pos = start + n
            if check.word() == "endstream" { return Object(generation: gen, value: value, stream: Array(bytes[start..<start + n])) }
        }
        guard let end = Self.firstIndex(of: Array("endstream".utf8), in: bytes, from: start) else {
            throw PDFProtectionError.malformed("stream \(number) sem fim")
        }
        var stop = end
        if stop > start, bytes[stop - 1] == 10 { stop -= 1 }
        if stop > start, bytes[stop - 1] == 13 { stop -= 1 }
        return Object(generation: gen, value: value, stream: Array(bytes[start..<stop]))
    }

    static func lastIndex(of needle: [UInt8], in hay: [UInt8]) -> Int? {
        guard hay.count >= needle.count else { return nil }
        var i = hay.count - needle.count
        while i >= 0 {
            if hay[i] == needle[0] && Array(hay[i..<i + needle.count]) == needle { return i }
            i -= 1
        }
        return nil
    }

    static func firstIndex(of needle: [UInt8], in hay: [UInt8], from: Int) -> Int? {
        guard hay.count >= needle.count, from <= hay.count - needle.count else { return nil }
        for i in from...(hay.count - needle.count) where hay[i] == needle[0] && Array(hay[i..<i + needle.count]) == needle { return i }
        return nil
    }
}

/// Keys and the /Encrypt dictionary of revision 6 (ISO 32000-2, 7.6.4.4, algorithms 8, 9, 10 and 2.B).
struct SecurityHandlerR6 {
    let fileKey: [UInt8]
    let dictionary: PDFValue

    /// Every permission (printing, copying, editing): the password is what protects the document.
    static let permissions: Int32 = -4

    static func make<R: RandomNumberGenerator>(password: String, random: inout R) -> SecurityHandlerR6 {
        func bytes(_ n: Int) -> [UInt8] { (0..<n).map { _ in UInt8.random(in: 0...255, using: &random) } }
        let pw = prepared(password)
        let fileKey = bytes(32)
        let zeroIV = [UInt8](repeating: 0, count: 16)

        let userValidation = bytes(8), userKeySalt = bytes(8)
        let u = hash(pw, salt: userValidation, udata: []) + userValidation + userKeySalt
        let ue = AESCBC.encrypt(fileKey, key: hash(pw, salt: userKeySalt, udata: []), iv: zeroIV)

        let ownerValidation = bytes(8), ownerKeySalt = bytes(8)
        let o = hash(pw, salt: ownerValidation, udata: u) + ownerValidation + ownerKeySalt
        let oe = AESCBC.encrypt(fileKey, key: hash(pw, salt: ownerKeySalt, udata: u), iv: zeroIV)

        let p = UInt32(bitPattern: permissions)
        var perms: [UInt8] = (0..<4).map { UInt8(truncatingIfNeeded: p >> (8 * UInt32($0))) }
        perms += [0xFF, 0xFF, 0xFF, 0xFF, UInt8(ascii: "T"), UInt8(ascii: "a"), UInt8(ascii: "d"), UInt8(ascii: "b")] + bytes(4)
        let permsSealed = AESCBC.encrypt(perms, key: fileKey, iv: zeroIV)      // one block: the same as ECB

        let dictionary = PDFValue.dictionary([
            ("Filter", .name("Standard")), ("V", .integer(5)), ("R", .integer(6)), ("Length", .integer(256)),
            ("CF", .dictionary([("StdCF", .dictionary([("AuthEvent", .name("DocOpen")), ("CFM", .name("AESV3")), ("Length", .integer(32))]))])),
            ("StmF", .name("StdCF")), ("StrF", .name("StdCF")),
            ("O", .string(o)), ("U", .string(u)), ("OE", .string(oe)), ("UE", .string(ue)),
            ("P", .integer(Int(permissions))), ("Perms", .string(permsSealed)), ("EncryptMetadata", .bool(true))
        ])
        return SecurityHandlerR6(fileKey: fileKey, dictionary: dictionary)
    }

    /// The password as revision 6 reads it: Unicode normalized (NFKC, the normalization of SASLprep),
    /// in UTF-8, at most 127 bytes.
    static func prepared(_ password: String) -> [UInt8] {
        Array(Array(password.precomposedStringWithCompatibilityMapping.utf8).prefix(127))
    }

    /// Algorithm 2.B: the hash of revision 6.
    static func hash(_ password: [UInt8], salt: [UInt8], udata: [UInt8]) -> [UInt8] {
        var k = SHA2.sha256(password + salt + udata)
        var round = 0
        while true {
            let block = password + k + udata
            var k1 = [UInt8]()
            k1.reserveCapacity(block.count * 64)
            for _ in 0..<64 { k1 += block }
            let e = AESCBC.encrypt(k1, key: Array(k[0..<16]), iv: Array(k[16..<32]))
            // The first 16 bytes of E as a 128-bit big-endian number, modulo 3 (256 ≡ 1 mod 3: the sum of the bytes).
            switch e.prefix(16).reduce(0, { $0 + Int($1) }) % 3 {
            case 0: k = SHA2.sha256(e)
            case 1: k = SHA2.sha384(e)
            default: k = SHA2.sha512(e)
            }
            round += 1
            if round >= 64 && Int(e[e.count - 1]) <= round - 32 { break }
        }
        return Array(k.prefix(32))
    }
}
