import Foundation
import Testing
@testable import GotItPDF
#if canImport(PDFKit)
import PDFKit
import CoreText
#endif

private func hex(_ s: String) -> [UInt8] {
    var out: [UInt8] = []
    var it = s.makeIterator()
    while let a = it.next(), let b = it.next() { out.append(UInt8(String([a, b]), radix: 16)!) }
    return out
}

private func hexString(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

/// A predictable "random" source, so a test can be repeated byte for byte.
private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

private let password = "Contrato-Ana-2026!"

/// A small PDF like the ones Core Graphics writes: a stream whose /Length is another object, an /Info
/// dictionary with text, a literal string with escapes and the trailer /ID.
private func samplePDF() -> [UInt8] {
    let content = "BT /F1 24 Tf 72 700 Td (Clausula sigilosa XYZZY-42) Tj ET"
    var objects: [String] = [
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595.28 841.89] /Contents 4 0 R /Resources << /Font << /F1 6 0 R >> >> >>",
        "<< /Length 5 0 R >>\nstream\n\(content)\nendstream",
        "\(content.utf8.count)",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        "<< /Title (Contrato \\(sigiloso\\) XYZZY) /Producer (macOS Vers\\343o 15) /CreationDate (D:20261214120000Z00'00') >>"
    ]
    var out = Array("%PDF-1.3\n%\u{C4}\u{E5}\n".utf8)
    var offsets: [Int] = []
    for (i, body) in objects.enumerated() {
        offsets.append(out.count)
        out += Array("\(i + 1) 0 obj\n\(body)\nendobj\n".utf8)
    }
    let xref = out.count
    out += Array("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n".utf8)
    for o in offsets { out += Array(String(format: "%010d 00000 n \n", o).utf8) }
    out += Array("trailer\n<< /Size \(objects.count + 1) /Root 1 0 R /Info 7 0 R /ID [<0011223344556677> <8899AABBCCDDEEFF>] >>\nstartxref\n\(xref)\n%%EOF\n".utf8)
    objects.removeAll()
    return out
}

@Test func sha2MatchesTheStandardVectors() {
    let abc = Array("abc".utf8)
    #expect(hexString(SHA2.sha256(abc)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    #expect(hexString(SHA2.sha384(abc)) == "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7")
    #expect(hexString(SHA2.sha512(abc)) == "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f")
    #expect(hexString(SHA2.sha256([])) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    // Several blocks (the hash of revision 6 works on kilobytes).
    let long = [UInt8](repeating: UInt8(ascii: "a"), count: 1_000)
    #expect(hexString(SHA2.sha256(long)) == "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
}

@Test func aesMatchesFips197() {
    let plain = hex("00112233445566778899aabbccddeeff")
    let k128 = hex("000102030405060708090a0b0c0d0e0f")
    let k256 = hex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")
    #expect(hexString(AESEncryptor(key: k128).encryptBlock(plain[...])) == "69c4e0d86a7b0430d8cdb78070b4c55a")
    #expect(hexString(AESEncryptor(key: k256).encryptBlock(plain[...])) == "8ea2b7ca516745bfeafc49904b496089")
    // NIST SP 800-38A, F.2.5 (CBC-AES256, first two blocks).
    let key = hex("603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4")
    let iv = hex("000102030405060708090a0b0c0d0e0f")
    let data = hex("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51")
    #expect(hexString(AESCBC.swift(data, key: key, iv: iv)) == "f58c4c04d6e5f1ba779eabfb5f7bfbd69cfc4e967edb808d679f777bc6702c7d")
    #if canImport(CommonCrypto)
    #expect(AESCBC.system(data, key: key, iv: iv) == AESCBC.swift(data, key: key, iv: iv))
    #endif
}

/// Algorithm 2.B checked against a file written by qpdf (pikepdf, as in Prumo PDF for Windows) with the
/// same password: the user and owner validation hashes come out the same.
@Test func revision6HashMatchesQpdf() {
    let u = hex("d865be3ba064c81e747d3178d90e8eb4d93d9914c75006621a8c0bbe04f138cd179847b4c1767bc1af060440baa30e10")
    let o = hex("0906528a8ec59d55955901696922646695dae17e2edbad7f016a35685179f75db86964e9f0bdedbeca936fb02c0ac52e")
    let pw = SecurityHandlerR6.prepared(password)
    #expect(SecurityHandlerR6.hash(pw, salt: Array(u[32..<40]), udata: []) == Array(u[0..<32]))
    #expect(SecurityHandlerR6.hash(pw, salt: Array(o[32..<40]), udata: u) == Array(o[0..<32]))
    #expect(SecurityHandlerR6.hash(SecurityHandlerR6.prepared("contrato-ana-2026!"), salt: Array(u[32..<40]), udata: []) != Array(u[0..<32]))
}

@Test func passwordRules() {
    #expect(PDFPassword.problem("curta1") == "Use pelo menos 12 caracteres.")
    #expect(PDFPassword.problem("123456789012345") != nil)
    #expect(PDFPassword.problem("abcdefgh1234!") != nil)
    #expect(PDFPassword.problem("aaaaaaaaaaaaab") != nil)
    #expect(PDFPassword.problem(password) == nil)
    #expect(PDFPassword.strength(password).level == .strong)
    #expect(throws: PDFProtectionError.self) { try PDFProtection.encrypt(Data(samplePDF()), password: "curta") }
}

@Test func encryptedFileHidesEverythingAndValidates() throws {
    var random = SplitMix(state: 42)
    let sealed = try PDFProtection.encrypt(samplePDF(), password: password, random: &random)
    let text = String(decoding: sealed, as: UTF8.self)
    #expect(text.hasPrefix("%PDF-1.7"))
    #expect(!text.contains("XYZZY"), "nem o texto da página nem o título ficam legíveis")
    #expect(!text.contains("Clausula"))
    #expect(text.contains("/V 5") && text.contains("/R 6") && text.contains("/AESV3"))
    #expect(text.contains("/ExtensionLevel 8"))

    // The written file reads again: same objects, each string and stream now IV + whole AES blocks.
    let again = try ParsedPDF(sealed, encrypted: true)
    guard case let .reference(encryptNumber, _)? = again.trailer["Encrypt"], let dict = again.objects[encryptNumber]?.value,
          case let .string(u)? = dict["U"] else { Issue.record("sem /Encrypt"); return }
    #expect(u.count == 48)
    #expect(SecurityHandlerR6.hash(SecurityHandlerR6.prepared(password), salt: Array(u[32..<40]), udata: []) == Array(u[0..<32]))
    let stream = try #require(again.objects[4]?.stream)
    #expect(stream.count % 16 == 0 && stream.count >= 16 + 64)
    #expect(again.objects[4]?.value["Length"] == .integer(stream.count))
    #expect(again.id == hex("0011223344556677"), "o /ID continua o mesmo e às claras")
    if case let .string(title)? = again.objects[7]?.value["Title"] { #expect(title.count % 16 == 0 && title.count >= 32) }
    else { Issue.record("título") }

    // The same random source gives the same file; another one, a different file.
    var same = SplitMix(state: 42), other = SplitMix(state: 43)
    #expect(try PDFProtection.encrypt(samplePDF(), password: password, random: &same) == sealed)
    #expect(try PDFProtection.encrypt(samplePDF(), password: password, random: &other) != sealed)
}

@Test func refusesWhatItCannotEncrypt() {
    var random = SplitMix(state: 1)
    #expect(throws: PDFProtectionError.self) { try PDFProtection.encrypt(Array("not a pdf".utf8), password: password, random: &random) }
    var withEncrypt = samplePDF()
    let marker = Array("/Root 1 0 R".utf8)
    let at = ParsedPDF.firstIndex(of: marker, in: withEncrypt, from: 0)!
    withEncrypt.replaceSubrange(at..<at + marker.count, with: Array("/Encrypt 7 0 R /Root 1 0 R".utf8))
    #expect(throws: PDFProtectionError.unsupported("o PDF já tem senha")) {
        try PDFProtection.encrypt(withEncrypt, password: password, random: &random)
    }
}

#if canImport(PDFKit)
/// On the Mac (the same Core Graphics as the iPhone): a PDF drawn by the system, encrypted here, opens in
/// PDFKit only with the password, with its pages and its text.
@Test func pdfKitOpensItWithThePassword() throws {
    let data = NSMutableData()
    var box = CGRect(x: 0, y: 0, width: 595, height: 842)
    let consumer = CGDataConsumer(data: data as CFMutableData)!
    let context = CGContext(consumer: consumer, mediaBox: &box, [kCGPDFContextTitle: "Contrato XYZZY"] as CFDictionary)!
    for page in 1...3 {
        context.beginPDFPage(nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Página \(page) MARCADOR-\(page)"))
        context.textPosition = CGPoint(x: 72, y: 700)
        CTLineDraw(line, context)
        context.fill(CGRect(x: 72, y: 600, width: 100, height: 50))
        context.endPDFPage()
    }
    context.closePDF()
    let sealed = try PDFProtection.encrypt(data as Data, password: password)
    let doc = try #require(PDFDocument(data: sealed))
    #expect(doc.isEncrypted)
    #expect(doc.isLocked)
    #expect(!doc.unlock(withPassword: "errada-errada-1"))
    #expect(doc.unlock(withPassword: password))
    #expect(doc.pageCount == 3)
    #expect((doc.page(at: 2)?.string ?? "").contains("MARCADOR-3"))
}
#endif
