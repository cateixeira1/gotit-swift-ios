import Foundation

/// Citations and references in the ABNT standard, ported from Got It! for Windows (abnt.py).
///
/// - Citations (NBR 10520:2023): author-date call with the surname in upper and lower case —
///   (Silva, 2020, p. 12) —, "et al." from four authors on, acronyms in capitals; a direct quotation
///   of up to three lines goes in double quotes inside the paragraph; longer, in a paragraph of its
///   own, without quotes, indented 4 cm, in smaller type (10 pt) and single spacing.
/// - References (NBR 6023:2018): SOBRENOME, Prenome. **Título**: subtítulo. Edição. Local: Editora,
///   ano. — with the models for a chapter (*In*:), article, web page (Disponível em: / Acesso em:),
///   legislation and case law; listed at the end of the text, left-aligned, single-spaced,
///   separated by a blank line, in alphabetical order.
///
/// The formatting is done by rules (not by the AI model); the assistant only helps fill the fields
/// from a pasted text.
public enum ABNT {
    public static let heading = "REFERÊNCIAS"
    /// 4 cm in points, the indent of a long quotation.
    public static let longIndent = 4 / 2.54 * 72
    public static let longSize = 10.0

    public enum Kind: String, Codable, CaseIterable, Sendable, Identifiable {
        case livro, capitulo, artigo, site, lei, jurisprudencia
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .livro: "Livro"
            case .capitulo: "Capítulo de livro"
            case .artigo: "Artigo de revista ou periódico"
            case .site: "Página da internet"
            case .lei: "Lei, decreto ou Constituição"
            case .jurisprudencia: "Jurisprudência"
            }
        }
    }

    public enum Quotation: String, Sendable, CaseIterable { case direct = "direta", indirect = "indireta" }

    public struct Field: Equatable, Sendable, Identifiable {
        public var key: String; public var label: String; public var required: Bool
        public var id: String { key }
    }

    /// The fields of each kind: (key, label, required). Keys are those of the Windows version.
    public static func fields(_ kind: Kind) -> [Field] {
        func f(_ key: String, _ label: String, _ required: Bool) -> Field { Field(key: key, label: label, required: required) }
        switch kind {
        case .livro:
            return [f("autores", "Autor(es)", true), f("titulo", "Título", true), f("subtitulo", "Subtítulo", false),
                    f("edicao", "Edição (nº)", false), f("local", "Cidade", true), f("editora", "Editora", true),
                    f("ano", "Ano", true), f("volume", "Volume", false), f("url", "Endereço (se on-line)", false)]
        case .capitulo:
            return [f("autores", "Autor(es) do capítulo", true), f("capitulo", "Título do capítulo", true),
                    f("organizadores", "Organizador(es) do livro", false), f("titulo", "Título do livro", true),
                    f("subtitulo", "Subtítulo do livro", false), f("edicao", "Edição (nº)", false), f("local", "Cidade", true),
                    f("editora", "Editora", true), f("ano", "Ano", true), f("paginas", "Páginas do capítulo (ex.: 91-95)", true)]
        case .artigo:
            return [f("autores", "Autor(es)", true), f("titulo", "Título do artigo", true), f("subtitulo", "Subtítulo", false),
                    f("periodico", "Nome da revista", true), f("local", "Cidade", false), f("volume", "Volume", false),
                    f("numero", "Número", false), f("paginas", "Páginas (ex.: 71-81)", false), f("mes", "Mês", false),
                    f("ano", "Ano", true), f("doi", "DOI", false), f("url", "Endereço (se on-line)", false)]
        case .site:
            return [f("autores", "Autor(es) ou instituição", false), f("titulo", "Título da página", true),
                    f("local", "Cidade", false), f("ano", "Ano", true), f("url", "Endereço", true)]
        case .lei:
            return [f("jurisdicao", "Jurisdição (ex.: BRASIL, SÃO PAULO (Estado))", true),
                    f("especie", "Tipo (Lei, Decreto, Lei Complementar…)", true), f("numero", "Número", true),
                    f("data", "Data (ex.: 10 de janeiro de 2002)", true), f("ementa", "Ementa (ex.: Institui o Código Civil)", false),
                    f("publicacao", "Publicado em", true), f("data_pub", "Data da publicação (ex.: 11 jan. 2002)", true),
                    f("url", "Endereço (se on-line)", false)]
        case .jurisprudencia:
            return [f("jurisdicao", "Jurisdição (ex.: BRASIL)", true), f("tribunal", "Tribunal", true),
                    f("turma", "Turma ou câmara (ex.: 3. Turma)", false),
                    f("processo", "Tipo e número (ex.: Recurso Especial 1.858.576/SP)", true),
                    f("relator", "Relator(a) (ex.: Min. Fulano de Tal)", true),
                    f("julgamento", "Data do julgamento (ex.: 9 de março de 2021)", true),
                    f("publicacao", "Publicado em (ex.: Diário da Justiça Eletrônico)", true),
                    f("data_pub", "Data da publicação (ex.: 12 mar. 2021)", true), f("ano", "Ano", true),
                    f("url", "Endereço (se on-line)", false)]
        }
    }

    /// A source: its kind, its authors and the other fields by key. Stored in the note
    /// (`CanvasSettings.abntSources`) as a flat object, like the Windows version's `abntRefs`.
    public struct Source: Codable, Equatable, Hashable, Sendable {
        public var kind: Kind
        public var authors: [String]
        public var values: [String: String]
        public init(kind: Kind = .livro, authors: [String] = [], values: [String: String] = [:]) {
            self.kind = kind; self.authors = authors; self.values = values
        }
        public subscript(_ key: String) -> String {
            get { (values[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            set { values[key] = newValue }
        }

        private struct Key: CodingKey {
            var stringValue: String; var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Key.self)
            kind = (try? c.decode(String.self, forKey: Key(stringValue: "tipo"))).flatMap(Kind.init(rawValue:)) ?? .livro
            if let list = try? c.decode([String].self, forKey: Key(stringValue: "autores")) { authors = list }
            else { authors = ABNT.splitAuthors((try? c.decode(String.self, forKey: Key(stringValue: "autores"))) ?? "") }
            var values: [String: String] = [:]
            for key in c.allKeys where key.stringValue != "tipo" && key.stringValue != "autores" {
                if let value = try? c.decode(String.self, forKey: key) { values[key.stringValue] = value }
            }
            self.values = values
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Key.self)
            try c.encode(kind.rawValue, forKey: Key(stringValue: "tipo"))
            try c.encode(authors, forKey: Key(stringValue: "autores"))
            for (key, value) in values.sorted(by: { $0.key < $1.key }) where key != "tipo" && key != "autores" && !value.isEmpty {
                try c.encode(value, forKey: Key(stringValue: key))
            }
        }
    }

    /// A piece of a reference: text, bold, italic.
    public struct Run: Equatable, Sendable {
        public var text: String; public var bold: Bool; public var italic: Bool
        public init(_ text: String, bold: Bool = false, italic: Bool = false) { self.text = text; self.bold = bold; self.italic = italic }
    }

    static let shortMonths = ["jan.", "fev.", "mar.", "abr.", "maio", "jun.", "jul.", "ago.", "set.", "out.", "nov.", "dez."]
    static let months = ["janeiro", "fevereiro", "março", "abril", "maio", "junho", "julho", "agosto", "setembro", "outubro", "novembro", "dezembro"]
    static let suffixes: Set<String> = ["filho", "filha", "junior", "jr.", "neto", "neta", "sobrinho", "sobrinha", "segundo", "terceiro"]

    private static func calendar() -> Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = .current; return c }

    /// "27 nov. 2026" (access date of on-line sources).
    public static func today(_ date: Date = Date()) -> String {
        let parts = calendar().dateComponents([.day, .month, .year], from: date)
        return "\(parts.day ?? 1) \(shortMonths[(parts.month ?? 1) - 1]) \(parts.year ?? 2026)"
    }

    /// "27 de novembro de 2026" (place and date of a signature).
    public static func longDate(_ date: Date = Date()) -> String {
        let parts = calendar().dateComponents([.day, .month, .year], from: date)
        return "\(parts.day ?? 1) de \(months[(parts.month ?? 1) - 1]) de \(parts.year ?? 2026)"
    }

    static func fold(_ text: String) -> String { Proofreading.fold(text) }

    /// Upper case letters only (and at least one letter), like Python's `str.isupper`.
    static func isUpper(_ text: String) -> Bool {
        let letters = text.filter { $0.isLetter && ($0.isUppercase || $0.isLowercase) }
        return !letters.isEmpty && letters.allSatisfy { $0.isUppercase }
    }

    /// Each word with its first letter capitalized and the rest in lower case ("BRASIL" → "Brasil").
    static func titleCase(_ text: String) -> String {
        var out = "", start = true
        for c in text {
            if c.isLetter { out += start ? String(c).uppercased() : String(c).lowercased(); start = false }
            else { out.append(c); start = true }
        }
        return out
    }

    // MARK: Names

    /// Authors written as "Ana Lima; Rui Costa", one per line or "Ana Lima e Rui Costa".
    public static func splitAuthors(_ text: String) -> [String] {
        var out: [String] = []
        for piece in text.components(separatedBy: CharacterSet(charactersIn: ";\n")) {
            let chars = Array(piece)
            var current = "", i = 0
            while i < chars.count {
                if chars[i] == " " {
                    var k = i
                    while k < chars.count, chars[k] == " " { k += 1 }
                    if k + 1 < chars.count, chars[k] == "e", chars[k + 1] == " " {
                        var m = k + 1
                        while m < chars.count, chars[m] == " " { m += 1 }
                        if m < chars.count, chars[m].isUppercase { out.append(current); current = ""; i = m; continue }
                    }
                }
                current.append(chars[i]); i += 1
            }
            out.append(current)
        }
        return out.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static let entityWords = ["Ministério", "Secretaria", "Universidade", "Instituto", "Associação", "Organização", "Conselho",
                              "Tribunal", "Supremo", "Superior", "Fundação", "Agência", "Banco", "Câmara", "Senado", "Prefeitura", "Governo"]

    /// An institution (cited by its whole name): an acronym in capitals or a name with words of an organ.
    public static func isEntity(_ name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespaces)
        if isUpper(n) && n.count <= 12 { return true }
        let words = Set(n.split(whereSeparator: { !$0.isLetter }).map(String.init))
        return entityWords.contains { words.contains($0) }
    }

    /// ("Gonçalves Filho", "Carlos") for "Carlos Gonçalves Filho"; "Gonçalves, Carlos" is accepted.
    public static func surnameParts(_ name: String) -> (last: String, first: String) {
        let clean = name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if let comma = clean.firstIndex(of: ",") {
            return (clean[..<comma].trimmingCharacters(in: .whitespaces), clean[clean.index(after: comma)...].trimmingCharacters(in: .whitespaces))
        }
        var tokens = clean.split(separator: " ").map(String.init)
        guard tokens.count > 1 else { return (tokens.first ?? "", "") }
        var last = [tokens.removeLast()]
        if suffixes.contains(fold(last[0])) || last[0].lowercased() == "júnior", !tokens.isEmpty { last.insert(tokens.removeLast(), at: 0) }
        return (last.joined(separator: " "), tokens.joined(separator: " "))
    }

    private static func trimmedDots(_ text: String) -> String {
        var t = text.trimmingCharacters(in: .whitespaces)
        while t.hasSuffix(".") { t.removeLast() }
        return t
    }

    public static func referenceName(_ name: String) -> String {
        if trimmedDots(name).contains(". "), let dot = name.range(of: ". ") {
            // "Brasil. Ministério da Saúde": the jurisdiction, then the organ.
            return "\(name[..<dot.lowerBound].uppercased()). \(name[dot.upperBound...].trimmingCharacters(in: .whitespaces))"
        }
        if isEntity(name) { return name.uppercased() }
        let (last, first) = surnameParts(name)
        return first.isEmpty ? last.uppercased() : "\(last.uppercased()), \(first)"
    }

    public static func callName(_ name: String) -> String {
        if trimmedDots(name).contains(". "), let dot = name.range(of: ". ") {
            let head = name[..<dot.lowerBound].trimmingCharacters(in: .whitespaces)
            return isUpper(head) ? titleCase(head) : head
        }
        if isEntity(name) { return !isUpper(name) || name.count <= 12 ? name : titleCase(name) }
        let last = surnameParts(name).last
        return isUpper(last) ? titleCase(last) : last
    }

    // MARK: Reference

    /// Ends with a full stop, not doubled after ? or !.
    static func ended(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespaces)
        return t.hasSuffix(".") || t.hasSuffix("?") || t.hasSuffix("!") ? t : t + "."
    }

    static func authorRuns(_ names: [String]) -> [Run] {
        names.isEmpty ? [] : [Run(names.map(referenceName).joined(separator: "; ") + ". ")]
    }

    static func edition(_ value: String) -> String {
        var ed = trimmedDots(value).replacingOccurrences(of: "ª", with: "").replacingOccurrences(of: "a ed", with: "")
        ed = ed.trimmingCharacters(in: .whitespaces)
        if ed.isEmpty || ed == "1" { return "" }
        return ed.allSatisfy(\.isNumber) ? "\(ed). ed. " : "\(ed). "
    }

    static func online(_ source: Source) -> String {
        let url = source["url"]
        guard !url.isEmpty else { return "" }
        let access = source["acesso"]
        return " Disponível em: \(url). Acesso em: \(access.isEmpty ? today() : access)."
    }

    static func titleRuns(_ source: Source, key: String = "titulo", sub: String = "subtitulo") -> [Run] {
        var t = trimmedDots(source[key]), s = trimmedDots(source[sub])
        if s.isEmpty, let colon = t.firstIndex(of: ":") {
            s = t[t.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            t = t[..<colon].trimmingCharacters(in: .whitespaces)
        }
        var runs = [Run(t, bold: true)]
        if !s.isEmpty {
            let firstUpper = s.first.map { $0.isUppercase } ?? false
            let acronym = isUpper(String(s.prefix(2)))
            runs.append(Run(": " + (firstUpper && !acronym ? s.prefix(1).lowercased() + s.dropFirst() : s)))
        }
        let last = s.isEmpty ? t : s
        runs.append(Run(last.hasSuffix("?") || last.hasSuffix("!") ? " " : ". "))
        return runs
    }

    public static func referenceRuns(_ source: Source) -> [Run] {
        let g: (String) -> String = { source[$0] }
        let names = source.authors
        var runs: [Run] = []
        func place() -> String { "\(g("local").isEmpty ? "[s. l.]" : g("local")): \(g("editora").isEmpty ? "[s. n.]" : g("editora")), \(g("ano").isEmpty ? "[s. d.]" : g("ano"))." }
        switch source.kind {
        case .livro:
            runs += authorRuns(names) + titleRuns(source)
            var tail = edition(g("edicao")) + place()
            if !g("volume").isEmpty { tail += " v. \(g("volume"))." }
            runs.append(Run(tail + online(source)))
        case .capitulo:
            runs += authorRuns(names)
            runs.append(Run(ended(g("capitulo")) + " "))
            runs.append(Run("In", italic: true))
            runs.append(Run(": "))
            let organizers = splitAuthors(g("organizadores"))
            if !organizers.isEmpty { runs.append(Run(organizers.map(referenceName).joined(separator: "; ") + " (org.). ")) }
            runs += titleRuns(source)
            var tail = edition(g("edicao")) + place()
            if !g("paginas").isEmpty { tail += " p. \(g("paginas"))." }
            runs.append(Run(tail + online(source)))
        case .artigo:
            runs += authorRuns(names)
            let t = trimmedDots(g("titulo")), s = trimmedDots(g("subtitulo"))
            runs.append(Run(ended(t + (s.isEmpty ? "" : ": " + s)) + " "))
            runs.append(Run(g("periodico"), bold: true))
            var bits: [String] = g("local").isEmpty ? [] : [g("local")]
            if !g("volume").isEmpty { bits.append("v. \(g("volume"))") }
            if !g("numero").isEmpty { bits.append("n. \(g("numero"))") }
            if !g("paginas").isEmpty { bits.append("p. \(g("paginas"))") }
            let when = [g("mes"), g("ano")].filter { !$0.isEmpty }.joined(separator: " ")
            if !when.isEmpty { bits.append(when) }
            var tail = (bits.isEmpty ? "" : ", " + bits.joined(separator: ", ")) + "."
            if !g("doi").isEmpty {
                let doi = g("doi")
                tail += " DOI: \(doi.hasPrefix("http") ? doi : "https://doi.org/" + doi)."
            }
            runs.append(Run(tail + online(source)))
        case .site:
            if !names.isEmpty { runs += authorRuns(names) + titleRuns(source) }
            else {
                // No author: the entry starts with the title, its first word in capitals.
                let t = g("titulo")
                if let space = t.firstIndex(of: " ") { runs.append(Run(t[..<space].uppercased() + " " + t[t.index(after: space)...] + ". ")) }
                else { runs.append(Run(t.uppercased() + ". ")) }
            }
            let tail = [g("local"), g("ano")].filter { !$0.isEmpty }.joined(separator: ", ")
            runs.append(Run((tail.isEmpty ? "" : tail + ".") + online(source)))
        case .lei:
            let jurisdiction = g("jurisdicao").isEmpty ? "BRASIL" : g("jurisdicao").uppercased()
            let kind = g("especie").isEmpty ? "Lei" : g("especie")
            var head = "\(jurisdiction). "
            if fold(kind).hasPrefix("constitui") {
                let year = g("ano").isEmpty ? String(g("data").suffix(4)) : g("ano")
                head += "[Constituição (\(year))]. \(kind). "
            } else {
                head += "\(kind) nº \(g("numero")), de \(g("data")). "
            }
            if !g("ementa").isEmpty { head += ended(g("ementa")) + " " }
            runs.append(Run(head))
            runs.append(Run(g("publicacao").isEmpty ? "Diário Oficial da União" : g("publicacao"), bold: true))
            let union = fold(g("publicacao").isEmpty ? "união" : g("publicacao")).contains("uniao")
            runs.append(Run(": \(union ? "seção 1, Brasília, DF, " : "")\(g("data_pub"))." + online(source)))
        case .jurisprudencia:
            let jurisdiction = g("jurisdicao").isEmpty ? "BRASIL" : g("jurisdicao").uppercased()
            var head = "\(jurisdiction). \(g("tribunal"))"
            if !g("turma").isEmpty { head += " (\(g("turma")))" }
            head += ". \(ended(g("processo"))) Relator: \(g("relator")), \(g("julgamento")). "
            runs.append(Run(head))
            runs.append(Run(g("publicacao"), bold: true))
            runs.append(Run(", \(g("data_pub"))." + online(source)))
        }
        return runs.filter { !$0.text.isEmpty }
    }

    public static func referenceText(_ source: Source) -> String {
        referenceRuns(source).map(\.text).joined().trimmingCharacters(in: .whitespaces)
    }

    /// Sorting and duplicate key of a reference.
    public static func key(_ source: Source) -> String { fold(referenceText(source)) }

    /// Sources without repeats, in alphabetical order (the order of the reference list).
    public static func ordered(_ sources: [Source]) -> [Source] {
        var seen: Set<String> = [], unique: [Source] = []
        for source in sources where seen.insert(key(source)).inserted { unique.append(source) }
        return unique.sorted { key($0) < key($1) }
    }

    // MARK: Call in the text

    public static func callAuthors(_ source: Source) -> String {
        if source.kind == .lei || source.kind == .jurisprudencia {
            let jurisdiction = (source["jurisdicao"].isEmpty ? "BRASIL" : source["jurisdicao"])
                .components(separatedBy: "(")[0].trimmingCharacters(in: .whitespaces)
            return isUpper(jurisdiction) ? titleCase(jurisdiction) : jurisdiction
        }
        guard !source.authors.isEmpty else {
            let word = source["titulo"].components(separatedBy: " ")[0]
            return word.isEmpty ? "[S. a.]" : word.uppercased() + " ..."
        }
        let calls = source.authors.map(callName)
        return calls.count >= 4 ? calls[0] + " et al." : calls.joined(separator: "; ")
    }

    /// The year: "ano", or the last four digits of the publication date (or the date).
    public static func year(_ source: Source) -> String {
        if !source["ano"].isEmpty { return source["ano"] }
        let date = source["data_pub"].isEmpty ? source["data"] : source["data_pub"]
        let chars = Array(date)
        var found: String?
        if chars.count >= 4 {
            for start in 0...(chars.count - 4) where chars[start..<(start + 4)].allSatisfy({ $0.isASCII && $0.isNumber }) {
                found = String(chars[start..<(start + 4)])
            }
        }
        let value = found ?? date
        return value.isEmpty ? "[s. d.]" : value
    }

    /// "(Gonçalves, 2020, p. 12)".
    public static func call(_ source: Source, page: String = "") -> String {
        var out = "(\(callAuthors(source)), \(year(source))"
        let p = page.trimmingCharacters(in: .whitespaces)
        if !p.isEmpty { out += ", " + (p.first!.isNumber ? "p. " + p : p) }
        return out + ")"
    }

    /// Labels of the required fields left blank (what the app asks before citing).
    public static func missing(_ source: Source) -> [String] {
        fields(source.kind).filter { field in
            field.required && (field.key == "autores" ? source.authors.isEmpty : source[field.key].isEmpty)
        }.map { $0.label.components(separatedBy: " (")[0] }
    }

    /// More than three lines in the text (counting the quotes and the call): `width` measures a
    /// text in the paragraph's font.
    public static func isLong(_ text: String, columnWidth: Double, width: (String) -> Double) -> Bool {
        width(text) + width(" “” (Sobrenome, 2000, p. 00)") > 3 * max(50, columnWidth)
    }

    /// The source is still cited somewhere in `text` (otherwise it leaves the reference list).
    public static func isCited(_ source: Source, in text: String) -> Bool {
        let who = callAuthors(source).replacingOccurrences(of: " et al.", with: "").components(separatedBy: ";")[0]
            .trimmingCharacters(in: .whitespaces)
        let when = year(source)
        var search = text.startIndex..<text.endIndex
        while let found = text.range(of: who, range: search) {
            let after = text[found.upperBound...].prefix(80 + when.count)
            if let y = after.range(of: when), !after[..<y.lowerBound].contains("("), !after[..<y.lowerBound].contains(")") { return true }
            search = found.upperBound..<text.endIndex
        }
        return false
    }

    // MARK: Filling with the assistant

    public static func extractionPrompt(_ text: String) -> String {
        "Extraia os dados da fonte abaixo para uma referência bibliográfica. Devolva um objeto JSON com as "
            + "chaves: \"tipo\" (livro, capitulo, artigo, site, lei ou jurisprudencia), \"autores\" (lista de nomes "
            + "completos, na ordem), \"titulo\", \"subtitulo\", \"capitulo\", \"organizadores\", \"edicao\" (só o número), "
            + "\"local\", \"editora\", \"ano\", \"volume\", \"numero\", \"paginas\", \"periodico\", \"mes\", \"doi\", \"url\", "
            + "\"jurisdicao\", \"especie\", \"data\", \"ementa\", \"publicacao\", \"data_pub\", \"tribunal\", \"turma\", "
            + "\"processo\", \"relator\", \"julgamento\". Use \"\" para o que não estiver na fonte; não invente nada.\n\n"
            + "Fonte:\n" + String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2_500))
    }

    /// The fields the model found, merged over `base` (fields it left blank stay as they were).
    public static func parseExtraction(_ answer: String, into base: Source) -> Source {
        guard let open = answer.firstIndex(of: "{"), let close = answer.lastIndex(of: "}"), open < close,
              let data = String(answer[open...close]).data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return base }
        var source = base
        for (key, value) in object {
            if key == "tipo" {
                if let raw = value as? String, let kind = Kind(rawValue: raw) { source.kind = kind }
            } else if key == "autores" {
                let names = (value as? [Any])?.map { "\($0)".trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    ?? splitAuthors((value as? String) ?? "")
                if !names.isEmpty { source.authors = names }
            } else if let list = value as? [Any] {
                let joined = list.map { "\($0)" }.joined(separator: "; ")
                if !joined.isEmpty { source.values[key] = joined }
            } else if let text = value as? String, !text.trimmingCharacters(in: .whitespaces).isEmpty {
                source.values[key] = text.trimmingCharacters(in: .whitespaces)
            } else if let number = value as? NSNumber {
                source.values[key] = number.stringValue
            }
        }
        return source
    }

    // MARK: The quotation itself

    /// What replaces the selected passage: `text` is the passage, `long` whether it takes more
    /// than three lines. A short direct quotation goes in quotes with the call (a final full stop
    /// moves after the call); an indirect one keeps the text and the call goes before its final
    /// full stop; a long direct one is its own paragraph (`ownParagraph`), without quotes.
    public struct Quote: Equatable, Sendable {
        public var text: String
        public var ownParagraph: Bool
    }

    public static func quote(_ passage: String, source: Source, kind: Quotation, page: String, long: Bool) -> Quote {
        var text = passage.replacingOccurrences(of: "\u{2029}", with: " ").replacingOccurrences(of: "\u{2028}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"“”«»'"))
        if kind == .indirect {
            let callText = call(source)
            if let last = text.last, ".;".contains(last) {
                return Quote(text: String(text.dropLast()) + " " + callText + String(last), ownParagraph: false)
            }
            return Quote(text: text + " " + callText, ownParagraph: false)
        }
        var tail = ""
        if let last = text.last, ".;".contains(last) { tail = String(last); text = String(text.dropLast()).trimmingCharacters(in: .whitespaces) }
        let callText = call(source, page: page)
        if long { return Quote(text: "\(text) \(callText).", ownParagraph: true) }
        return Quote(text: "“\(text)” \(callText)\(tail)", ownParagraph: false)
    }
}
