import Foundation

/// What the assistant (Gemma 4 E2B, on the device) is asked: the instructions, the note's text
/// cut to what fits the model's window, and passages from other notes numbered as sources.
public enum AssistantPrompts {
    /// Text of one note handed to the model, in characters (about 3 000 tokens of Portuguese),
    /// leaving room in a 4 096-token window for the instructions and the answer.
    public static let noteLimit = 9_000
    /// Text of all the sources of a question together, in characters.
    public static let sourcesLimit = 6_000
    /// Sources given for one question.
    public static let maxSources = 6

    public static let system = """
        Você é o assistente do Got It!, um app de notas. Responda sempre em português do Brasil, \
        de forma clara e direta. Use apenas o que está no texto fornecido; não invente fatos, \
        datas, nomes ou números. Se a informação pedida não estiver no texto, diga isso.
        """

    /// A passage of a note given to the model as a numbered source.
    public struct Source: Equatable, Sendable, Identifiable {
        public var documentID: UUID
        public var blockID: UUID
        public var title: String
        public var text: String
        public var id: String { documentID.uuidString + blockID.uuidString + String(text.count) }
        public init(documentID: UUID, blockID: UUID, title: String, text: String) {
            self.documentID = documentID; self.blockID = blockID; self.title = title; self.text = text
        }
    }

    /// The note's text in reading order (title, texts, post-its, transcripts, tables, captions),
    /// cut at `limit` characters on a paragraph or sentence when possible.
    public static func noteText(_ document: CanvasDocument, limit: Int = noteLimit) -> (text: String, truncated: Bool) {
        let parts = SearchText.entries(document).filter { $0.kind != .title }
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let whole = parts.joined(separator: "\n\n")
        guard whole.count > limit else { return (whole, false) }
        let head = String(whole.prefix(limit))
        for mark in ["\n\n", ". ", "\n", " "] {
            if let cut = head.range(of: mark, options: .backwards), head.distance(from: head.startIndex, to: cut.lowerBound) > limit / 2 {
                return (String(head[..<cut.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines) + (mark == ". " ? "." : ""), true)
            }
        }
        return (head, true)
    }

    private static func heading(_ title: String) -> String {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Nota sem título" : "Nota: \(name)"
    }

    /// Words of `text` (runs of letters or digits).
    public static func wordCount(_ text: String) -> Int {
        text.split { !$0.isLetter && !$0.isNumber }.count
    }

    /// How long a summary may be: about a fifth of the note (20 to 120 words), in 1 to 6 topics.
    /// The model is asked for that, given only the tokens it needs, and what runs over is cut.
    public struct SummaryPlan: Equatable, Sendable {
        public var noteWords: Int
        public var maxWords: Int
        public var topics: Int
        /// Output tokens: Portuguese takes about 2 tokens a word, plus room for the to-do list.
        public var maxTokens: Int { min(700, maxWords * 2 + 160) }
        /// Notes this short are not summarized: the summary would be as long as the note.
        public static let minimumWords = 40
        public var worthSummarizing: Bool { noteWords >= Self.minimumWords }
        public init(noteWords: Int) {
            self.noteWords = noteWords
            maxWords = min(120, max(20, noteWords / 5))
            topics = min(6, max(1, maxWords / 18))
        }
    }

    public static func summary(title: String, text: String, truncated: Bool) -> String {
        let plan = SummaryPlan(noteWords: wordCount(text))
        let shape = plan.topics == 1
            ? "em UMA frase curta"
            : "em no máximo \(plan.topics) tópicos (cada um com até 12 palavras)"
        return """
            Faça um RESUMO da nota abaixo \(shape). O resumo inteiro deve ter no máximo \(plan.maxWords) \
            palavras; a nota tem \(plan.noteWords). Resumir é condensar: junte as ideias, fique só com o \
            essencial (decisões, datas, nomes, valores) e deixe de fora exemplos, explicações e \
            detalhes. Não reescreva a nota trecho por trecho, não copie frases inteiras dela e não \
            acrescente nada que não esteja nela. Não escreva introdução nem conclusão.
            Depois do resumo, só se a nota tiver tarefas ou prazos, escreva "Pendências:" e liste \
            cada uma em poucas palavras (com o prazo, se houver). Se não houver, não escreva essa parte.
            \(truncated ? "A nota foi cortada por ser longa; resuma só o trecho fornecido.\n" : "")
            \(heading(title))
            ---
            \(text)
            ---
            """
    }

    /// The model's summary held to `plan`: at most `plan.topics` topics before "Pendências:"
    /// (the to-do list is kept whole), and an introduction line before the topics dropped.
    public static func trimmedSummary(_ answer: String, plan: SummaryPlan) -> String {
        let lines = answer.components(separatedBy: "\n")
        let todo = lines.firstIndex { $0.lowercased().replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespaces).hasPrefix("pendências") }
        let head = Array(lines[..<(todo ?? lines.count)]), tail = todo.map { Array(lines[$0...]) } ?? []
        func isTopic(_ line: String) -> Bool {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if ["* ", "- ", "• "].contains(where: trimmed.hasPrefix) { return true }
            let digits = trimmed.prefix { $0.isNumber }
            return !digits.isEmpty && (trimmed.dropFirst(digits.count).hasPrefix(". ") || trimmed.dropFirst(digits.count).hasPrefix(") "))
        }
        guard head.contains(where: isTopic) else { return answer.trimmingCharacters(in: .whitespacesAndNewlines) }
        var kept: [String] = [], topics = 0
        for line in head {
            if isTopic(line) {
                topics += 1
                if topics <= max(plan.topics, 1) { kept.append(line) }
            } else if topics > 0 && !line.trimmingCharacters(in: .whitespaces).isEmpty && topics <= plan.topics {
                kept.append(line)   // A topic that runs over two lines.
            }
        }
        let summary = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let list = tail.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return list.isEmpty ? summary : summary + "\n\n" + list
    }

    /// Review questions: 3 to 8, about one per 120 words of the note.
    public static func questionCount(_ text: String) -> Int { min(8, max(3, wordCount(text) / 120)) }

    /// Questions for the person to test whether they understood the note: its main points from
    /// start to end, in order, with the why and the consequences (not loose details); all the
    /// answers at the end (Windows 0.1.4).
    public static func studyQuestions(title: String, text: String, truncated: Bool) -> String {
        let n = questionCount(text)
        return """
            Leia a nota inteira abaixo e escreva \(n) perguntas para a pessoa testar se entendeu e lembra do \
            conteúdo. Cubra os pontos principais da nota do começo ao fim, na ordem em que aparecem, uma pergunta \
            por ponto. Prefira perguntas que exijam entender o contexto: por que algo aconteceu ou importa, o que \
            foi decidido, quais as consequências, prazos, valores e próximos passos. Evite perguntas sobre \
            detalhes soltos e perguntas cuja resposta está escrita na própria pergunta. Cada pergunta deve poder \
            ser respondida só com a nota.
            Formato: primeiro todas as perguntas, numeradas de 1 a \(n), sem as respostas. Depois, uma linha só \
            com "Respostas:" e as respostas curtas (até 2 frases), com os mesmos números.
            \(truncated ? "A nota foi cortada por ser longa; use só o trecho fornecido.\n" : "")\
            \(heading(title))
            ---
            \(text)
            ---
            """
    }

    /// Questions first and all the answers at the end (for the person to test themselves), even
    /// when the model wrote each answer right after its question.
    public static func quizLayout(_ answer: String) -> String {
        var questions: [Int: String] = [:], answers: [Int: String] = [:]
        var inAnswers = false, current: Int?
        func numbered(_ line: String) -> (Int, String)? {
            let digits = line.prefix { $0.isASCII && $0.isNumber }
            guard (1...2).contains(digits.count), let number = Int(digits) else { return nil }
            var rest = line.dropFirst(digits.count).drop { $0 == " " }
            guard let mark = rest.first, ".)-:".contains(mark) else { return nil }
            rest = rest.dropFirst()
            var body = rest.trimmingCharacters(in: .whitespaces)
            for prefix in ["pergunta:", "resposta:", "Pergunta:", "Resposta:", "PERGUNTA:", "RESPOSTA:"] where body.hasPrefix(prefix) {
                body = String(body.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            }
            return (number, body)
        }
        func answerLine(_ line: String) -> String? {
            let lower = line.lowercased()
            for prefix in ["resposta", "r"] where lower.hasPrefix(prefix) {
                let rest = line.dropFirst(prefix.count).drop { $0 == " " }
                if let mark = rest.first, ":.-".contains(mark) { return rest.dropFirst().trimmingCharacters(in: .whitespaces) }
            }
            return nil
        }
        for raw in answer.replacingOccurrences(of: "**", with: "").components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            var low = line.lowercased()
            while low.hasSuffix(":") { low.removeLast() }
            if low == "respostas" || low == "gabarito" { inAnswers = true; current = nil; continue }
            if low == "perguntas" || low == "perguntas para revisar" { continue }
            if let (number, body) = numbered(line) {
                if inAnswers { answers[number] = body } else { questions[number] = body }
                current = number
            } else if let current, let body = answerLine(line) {
                answers[current] = ((answers[current] ?? "") + " " + body).trimmingCharacters(in: .whitespaces)
            } else if let current {
                if inAnswers || answers[current] != nil { answers[current] = ((answers[current] ?? "") + " " + line).trimmingCharacters(in: .whitespaces) }
                else { questions[current] = ((questions[current] ?? "") + " " + line).trimmingCharacters(in: .whitespaces) }
            }
        }
        guard !questions.isEmpty else { return answer.trimmingCharacters(in: .whitespacesAndNewlines) }
        var out = ["Perguntas"] + questions.sorted { $0.key < $1.key }.map { "\($0.key). \($0.value)" }
        if !answers.isEmpty {
            out += ["", "Respostas"] + questions.keys.sorted().compactMap { n in answers[n].map { "\(n). \($0)" } }
        }
        return out.joined(separator: "\n")
    }

    /// Common words left out when a question is searched word by word.
    static let stopwords: Set<String> = Set("""
        a o as os um uma uns umas de do da dos das em no na nos nas por para pra com sem que qual quais \
        quando onde como e ou mas se meu minha meus minhas seu sua seus suas é foi ser estar tem ter há isso isto \
        esse essa este esta aquele aquela preciso precisa fazer faz sobre até ao aos à às the and of to in is
        """.split(separator: " ").map(String.init))

    /// The words of a question worth searching (3 letters or more, without the common ones), for
    /// finding passages by any of them when the search by meaning is off.
    public static func keywords(_ question: String) -> [String] {
        var seen: Set<String> = []
        return question.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init)
            .filter { $0.count >= 3 && !stopwords.contains($0) && seen.insert($0).inserted }
    }

    /// The question with the passages found in the notes, numbered [1], [2]…; the model is asked
    /// to cite them by number.
    public static func question(_ question: String, sources: [Source]) -> String {
        let numbered = sources.enumerated().map { index, source in
            "[\(index + 1)] \(heading(source.title))\n\(source.text)"
        }.joined(separator: "\n\n")
        return """
            Responda à pergunta usando somente os trechos das notas abaixo. Depois de cada \
            informação, indique de qual trecho ela veio, como [1] ou [2]. Se os trechos não \
            responderem à pergunta, diga que não encontrou isso nas notas.

            Trechos:
            \(numbered)

            Pergunta: \(question.trimmingCharacters(in: .whitespacesAndNewlines))
            """
    }

    /// Up to `maxSources` passages, best first, one per block, within `sourcesLimit` characters
    /// (a long passage is cut rather than dropping the next ones).
    public static func pick(_ candidates: [Source], limit: Int = sourcesLimit, count: Int = maxSources) -> [Source] {
        var seen: Set<String> = [], picked: [Source] = [], used = 0
        for candidate in candidates where picked.count < count {
            let key = candidate.documentID.uuidString + candidate.blockID.uuidString
            guard !seen.contains(key), used < limit else { continue }
            seen.insert(key)
            var source = candidate
            if source.text.count > limit - used { source.text = String(source.text.prefix(limit - used)) + "…" }
            used += source.text.count
            picked.append(source)
        }
        return picked
    }

    /// Source numbers cited in an answer ("[2]", "[1, 3]", "[1][2]"), in order of first citation,
    /// only those between 1 and `count`.
    public static func citations(in answer: String, count: Int) -> [Int] {
        var found: [Int] = []
        var rest = answer[...]
        while let open = rest.firstIndex(of: "["), let close = rest[open...].firstIndex(of: "]") {
            let inside = rest[rest.index(after: open)..<close]
            for piece in inside.split(whereSeparator: { $0 == "," || $0 == " " || $0 == ";" }) {
                if let number = Int(piece), (1...max(count, 1)).contains(number), count > 0, !found.contains(number) { found.append(number) }
            }
            rest = rest[rest.index(after: close)...]
        }
        return found
    }
}

public extension AssistantPrompts {
    /// The model's Markdown as plain text for a note: no ** or __, list marks as "•", headings
    /// without #.
    static func plainText(_ markdown: String) -> String {
        markdown.components(separatedBy: "\n").map { line -> String in
            var text = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
            let trimmed = text.drop { $0 == " " }
            let indent = String(repeating: " ", count: text.count - trimmed.count)
            if trimmed.hasPrefix("* ") || trimmed.hasPrefix("- ") { text = indent + "• " + trimmed.dropFirst(2) }
            else if trimmed.hasPrefix("#") { text = String(trimmed.drop { $0 == "#" }.drop { $0 == " " }) }
            return text
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
