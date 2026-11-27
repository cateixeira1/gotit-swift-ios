import Foundation

/// Typing shortcuts at the start of a line, as in Word and in Got It! for Windows: "- ", "* ",
/// "• " start a bulleted list; "1. " or "1) " a numbered one (from that number); "a) " a list with
/// letters; "[] " (or "[x] ") a to-do list.
public enum AutoList {
    public enum Match: Equatable, Sendable {
        case bullet
        case numbered(start: Int)
        case lettered(start: Int)
        case task(checked: Bool)
    }

    /// What the start of a paragraph (its text up to the caret, right after a space was typed) turns into.
    public static func match(_ head: String) -> Match? {
        guard head.hasSuffix(" ") else { return nil }
        let body = head.dropLast().drop { $0 == " " || $0 == "\t" }
        guard !body.isEmpty, !body.contains(" ") || body.hasPrefix("[") else { return nil }
        if body.count == 1, let c = body.first, "-*•–".contains(c) { return .bullet }
        if body.hasPrefix("["), body.hasSuffix("]") {
            let inside = body.dropFirst().dropLast().filter { $0 != " " }
            if inside.isEmpty { return .task(checked: false) }
            if inside == "x" || inside == "X" { return .task(checked: true) }
            return nil
        }
        guard let mark = body.last, ".)".contains(mark) else { return nil }
        let value = body.dropLast()
        if (1...3).contains(value.count), value.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(value) {
            return .numbered(start: max(1, number))
        }
        if mark == ")", value.count == 1, let letter = value.first, letter.isASCII, letter.isLowercase,
           let scalar = letter.unicodeScalars.first?.value {
            return .lettered(start: Int(scalar) - 96)
        }
        return nil
    }
}

/// A signature line: (place and date), room to sign, the line, the name and an optional second
/// line (position, OAB, CPF), each its own centred paragraph kept with the next.
public enum SignatureLine {
    public static func lines(name: String, second: String = "", placeDate: String = "", underscores: Int = 34) -> [String] {
        var rows: [String] = []
        if !placeDate.isEmpty { rows += [placeDate, ""] }
        rows += ["", String(repeating: "_", count: max(20, underscores)), name.isEmpty ? "Nome" : name]
        if !second.isEmpty { rows.append(second) }
        return rows
    }

    /// "São Paulo, 27 de novembro de 2026."
    public static func placeDate(city: String, date: Date = Date()) -> String {
        let city = city.trimmingCharacters(in: .whitespaces)
        return (city.isEmpty ? "" : city + ", ") + ABNT.longDate(date) + "."
    }
}
