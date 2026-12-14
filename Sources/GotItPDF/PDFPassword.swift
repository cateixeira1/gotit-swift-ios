import Foundation

/// Rules for the password of an exported PDF: the same as the vault of Got It! for Windows and Prumo PDF
/// (passwords.problem): at least 12 characters, with letters, at least 6 different characters and no long
/// sequence or repetition ("123456", "aaaaa", "qwert"). A PDF with a password can be attacked away from any
/// app, without waiting between attempts, so a short or common password does not hold.
public enum PDFPassword {
    public static let minLength = 12
    static let minDistinct = 6
    static let maxRun = 5
    private static let keyboardRows = ["qwertyuiop", "asdfghjkl", "zxcvbnm", "1234567890"]

    /// The reason to refuse the password (text for the screen), or nil when it can be used.
    public static func problem(_ password: String) -> String? {
        if password.count < minLength { return "Use pelo menos 12 caracteres." }
        if !password.contains(where: \.isLetter) { return "Use também letras: só números costuma ser data, telefone ou documento." }
        if Set(password.lowercased()).count < minDistinct { return "Senha repetitiva demais: use caracteres mais variados." }
        if longestRun(password) >= maxRun { return "Evite sequências como 12345, abcde ou qwert." }
        return nil
    }

    public enum Level: Sendable { case hint, weak, medium, strong }

    /// Text and level of the strength meter.
    public static func strength(_ password: String) -> (text: String, level: Level) {
        if password.isEmpty { return ("Dica: use 12 ou mais caracteres, com letras, números e símbolos.", .hint) }
        if problem(password) != nil { return ("Senha fraca.", .weak) }
        let kinds = [password.contains(where: \.isLowercase), password.contains(where: \.isUppercase),
                     password.contains(where: \.isNumber), password.contains { !$0.isLetter && !$0.isNumber }].filter { $0 }.count
        if password.count >= 16 || kinds >= 3 { return ("Senha forte.", .strong) }
        return ("Senha média. Fica mais forte com mais caracteres, números e símbolos.", .medium)
    }

    /// The longest stretch of repeated characters (aaaa), in sequence (abcd, 4321) or neighbours on the
    /// keyboard (qwer), as in Windows (casefolded, by Unicode scalar).
    static func longestRun(_ password: String) -> Int {
        let s = Array(password.lowercased().unicodeScalars)
        guard !s.isEmpty else { return 0 }
        let tests: [(Unicode.Scalar, Unicode.Scalar) -> Bool] = [
            { $0 == $1 },
            { Int($1.value) - Int($0.value) == 1 },
            { Int($0.value) - Int($1.value) == 1 },
            { a, b in keyboardRows.contains { $0.contains(String(a) + String(b)) || $0.contains(String(b) + String(a)) } }
        ]
        var best = 1
        for test in tests {
            var run = 1
            for i in 1..<max(1, s.count) where s.count > 1 {
                run = test(s[i - 1], s[i]) ? run + 1 : 1
                best = max(best, run)
            }
        }
        return best
    }
}
