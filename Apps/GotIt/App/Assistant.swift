import Foundation
import SwiftUI
import UIKit
import GotItDomain
import GotItPersistence
#if canImport(LiteRTLM)
@preconcurrency import LiteRTLM
#endif

/// The assistant's model: Google's Gemma 4 E2B (instruction-tuned, Apache 2.0) in LiteRT-LM
/// format, downloaded once on request (2.6 GB) and run on the device.
enum AssistantModel {
    static let model = ModelFile(repository: "litert-community/gemma-4-E2B-it-litert-lm",
                                 revision: "2d74ac41a33d7da82f39f7d5720a04c68514a103",
                                 fileName: "gemma-4-E2B-it.litertlm", byteCount: 2_588_147_712,
                                 sha256: "181938105e0eefd105961417e8da75903eacda102c4fce9ce90f50b97139a63c")
    /// Context window: instructions + note (or sources) + answer.
    static let contextTokens = 4096
    static let answerTokens = 700
}

/// Writes text from a prompt, a piece at a time.
protocol TextGenerator: Sendable {
    func generate(system: String, prompt: String, maxTokens: Int) -> AsyncThrowingStream<String, Error>
    /// The same, with a sampling temperature (the review asks for 0.1: corrections, not style).
    func generate(system: String, prompt: String, maxTokens: Int, temperature: Double) -> AsyncThrowingStream<String, Error>
    /// Frees the model's memory; the next `generate` loads it again.
    func close() async
    /// Where it runs once loaded ("GPU", "CPU"), nil before.
    func backend() async -> String?
}

extension TextGenerator {
    func generate(system: String, prompt: String, maxTokens: Int, temperature: Double) -> AsyncThrowingStream<String, Error> {
        generate(system: system, prompt: prompt, maxTokens: maxTokens)
    }
}

#if canImport(LiteRTLM)
/// Gemma through LiteRT-LM. Tries the GPU first (Google measured 56 tokens/s on an iPhone 17 Pro,
/// against 25 on the CPU); falls back to the CPU when the GPU fails to load, or when the app was
/// closed by the system while using it last time (most likely for lack of memory).
actor LiteRTGenerator: TextGenerator {
    private let path: String
    private let allowGPU: @Sendable () -> Bool
    private let cacheDirectory: URL?
    private let retry: Bool
    private var engine: Engine?
    private var running: String?
    /// The last conversation, kept until the next request. LiteRT-LM 0.19.1's Swift wrapper lets
    /// go of a conversation inside its final callback; destroyed there, the next conversation on
    /// the same engine can hang (fixed upstream after 0.19.1: "Allow waiting for task and session
    /// completion inside terminal callbacks"). Kept here, it is destroyed on this actor instead.
    private var previous: Conversation?
    /// Times the model was loaded again after a failure (for the diagnostics).
    private(set) var reloads = 0

    /// Set while the GPU is in use; still set at launch means the app died using it.
    static let gpuInUseKey = "assistantGPUInUse"
    static let gpuFailedKey = "assistantGPUFailed"

    init(path: String, allowGPU: @escaping @Sendable () -> Bool, cacheDirectory: URL?, retry: Bool = true) {
        self.path = path; self.allowGPU = allowGPU; self.cacheDirectory = cacheDirectory; self.retry = retry
    }

    func backend() -> String? { running }

    nonisolated func generate(system: String, prompt: String, maxTokens: Int) -> AsyncThrowingStream<String, Error> {
        generate(system: system, prompt: prompt, maxTokens: maxTokens, temperature: 0.3)
    }

    nonisolated func generate(system: String, prompt: String, maxTokens: Int, temperature: Double) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task { await self.run(system: system, prompt: prompt, maxTokens: maxTokens, temperature: temperature, into: continuation) }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Speculative decoding (MTP): Gemma 4 E2B proposes several tokens at once and checks them;
    /// the text is the same, about 1.3–1.9× faster (measured on Windows with the same model and
    /// runtime). Turned off for good if the runtime refuses it.
    private var speculative = true

    private func conversation(_ engine: Engine, system: String, temperature: Double) async throws -> Conversation {
        if speculative {
            let config = ConversationConfig(systemMessage: Message(system, role: .system),
                                            samplerConfig: try SamplerConfig(topK: 64, topP: 0.95, temperature: Float(temperature)),
                                            thinkingConfig: ThinkingConfig(enableThinking: false),
                                            speculativeDecodingConfig: SpeculativeDecodingConfig(mode: .on))
            do { return try await engine.createConversation(with: config) } catch { speculative = false }
        }
        let config = ConversationConfig(systemMessage: Message(system, role: .system),
                                        samplerConfig: try SamplerConfig(topK: 64, topP: 0.95, temperature: Float(temperature)),
                                        thinkingConfig: ThinkingConfig(enableThinking: false))
        return try await engine.createConversation(with: config)
    }

    private func run(system: String, prompt: String, maxTokens: Int, temperature: Double, into continuation: AsyncThrowingStream<String, Error>.Continuation) async {
        var attempt = 0
        while true {
            var wrote = false
            do {
                previous = nil
                let engine = try await ready()
                let conversation = try await self.conversation(engine, system: system, temperature: temperature)
                previous = conversation
                for try await chunk in conversation.sendMessageStream(Message(prompt), maxOutputTokens: maxTokens) {
                    if Task.isCancelled { try? conversation.cancel(); break }
                    wrote = true
                    continuation.yield(chunk.toString)
                }
                continuation.finish()
                return
            } catch {
                // Speculative decoding refused before any word: the same request without it.
                if speculative, !wrote, !Task.isCancelled { speculative = false; continue }
                // A failure before any word: load the model afresh once and try again.
                guard retry, attempt == 0, !wrote, !Task.isCancelled else { continuation.finish(throwing: error); return }
                attempt += 1
                reloads += 1
                close()
            }
        }
    }

    private func config(_ backend: Backend) throws -> EngineConfig {
        try EngineConfig(modelPath: path, backend: backend, maxNumTokens: AssistantModel.contextTokens, cacheDir: cacheDirectory?.path)
    }

    private func ready() async throws -> Engine {
        if let engine { return engine }
        if let cacheDirectory { try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true) }
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: Self.gpuInUseKey) { defaults.set(true, forKey: Self.gpuFailedKey) }
        if allowGPU() && !defaults.bool(forKey: Self.gpuFailedKey) {
            defaults.set(true, forKey: Self.gpuInUseKey)
            let gpu = try Engine(engineConfig: config(.gpu))
            do {
                try await gpu.initialize()
                engine = gpu; running = "GPU"
                return gpu
            } catch {
                defaults.set(false, forKey: Self.gpuInUseKey)
                defaults.set(true, forKey: Self.gpuFailedKey)
            }
        }
        let cpu = try Engine(engineConfig: config(.cpu()))
        try await cpu.initialize()
        engine = cpu; running = "CPU"
        return cpu
    }

    func close() {
        previous = nil
        engine = nil
        running = nil
        UserDefaults.standard.set(false, forKey: Self.gpuInUseKey)
    }
}
#endif

/// A message of the conversation with the assistant (kept while the app is open).
struct AssistantMessage: Identifiable, Equatable {
    enum Role: Equatable { case user, assistant }
    let id = UUID()
    let role: Role
    var text: String
    /// What it is doing before the first words ("Procurando nas notas…").
    var status: String?
    var failure: String?
    /// "Organizar esta nota": what was proposed after checking (nil for other answers).
    var proposal: NoteProposals.Proposal?
    /// Waiting for the proposal (its raw text is not shown).
    var proposes = false
    var applied = false
    /// Passages the answer was written from, numbered as in the answer.
    var sources: [AssistantPrompts.Source] = []
    var noteWasCut = false
    /// The note a summary or questions are about (the answer can be inserted there).
    var documentID: UUID?

    /// Sources the answer cites, in the order cited (none when it cites none: an answer that says
    /// it found nothing lists no sources).
    var cited: [(number: Int, source: AssistantPrompts.Source)] {
        AssistantPrompts.citations(in: text, count: sources.count).map { ($0, sources[$0 - 1]) }
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.text == rhs.text && lhs.status == rhs.status && lhs.failure == rhs.failure && lhs.sources == rhs.sources
            && lhs.proposal == rhs.proposal && lhs.applied == rhs.applied
    }
}

/// The assistant: the model download, and the conversation (summaries and questions of the open
/// note, questions answered from the notes).
@Observable @MainActor
final class Assistant {
    enum Install: Equatable { case absent, downloading(Double), checking, installed, failed(String) }
    enum Action: String, CaseIterable, Identifiable {
        case summary, organize, questions
        var id: String { rawValue }
        var title: String { title(for: ItemWords(isNote: false)) }
        /// "Resumir este documento" / "Resumir esta nota".
        func title(for words: ItemWords) -> String {
            switch self {
            case .summary: "Resumir \(words.this)"
            case .organize: "Organizar \(words.this)"
            case .questions: "Perguntas para revisar"
            }
        }
        var symbol: String {
            switch self {
            case .summary: "text.badge.star"
            case .organize: "wand.and.stars"
            case .questions: "questionmark.bubble"
            }
        }
    }

    private(set) var install: Install = .absent
    private(set) var messages: [AssistantMessage] = []
    private(set) var isWorking = false
    /// Notes chosen with "+" to look in (empty: all notes).
    var scope: Set<UUID> = []
    private(set) var backend: String?
    let isAvailable: Bool
    nonisolated static let gpuKey = "assistantUseGPU"
    /// Off by default: the processor gives the same text everywhere; on the GPU LiteRT-LM 0.19.1
    /// has an open report of Gemma 4 corrupting digits on iOS (issue 2814).
    var useGPU: Bool {
        get { _ = gpuVersion; return UserDefaults.standard.object(forKey: Self.gpuKey) as? Bool ?? false }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.gpuKey)
            if newValue { UserDefaults.standard.set(false, forKey: LiteRTGeneratorKeys.gpuFailed) }
            gpuVersion += 1
            let current = generator; generator = nil; backend = nil
            Task { await current?.close() }
        }
    }
    private var gpuVersion = 0
    /// The GPU could not be used (failed to load, or the app was closed while using it).
    var gpuFailed: Bool { _ = gpuVersion; return UserDefaults.standard.bool(forKey: LiteRTGeneratorKeys.gpuFailed) }

    private let modelFile: ModelFile
    private let installed: () -> Bool
    private let makeGenerator: () -> (any TextGenerator)?
    private var generator: (any TextGenerator)?
    private var download: Task<Void, Never>?
    private var work: Task<Void, Never>?

    init(modelFile: ModelFile = AssistantModel.model, installed: (() -> Bool)? = nil,
         makeGenerator: (() -> (any TextGenerator)?)? = nil) {
        self.modelFile = modelFile
        self.installed = installed ?? { modelFile.isInstalled }
        self.makeGenerator = makeGenerator ?? { Assistant.liteRT(path: modelFile.location.path) }
        isAvailable = self.makeGenerator() != nil
        install = self.installed() ? .installed : .absent
    }

    nonisolated static func liteRT(path: String,
                                   allowGPU: @escaping @Sendable () -> Bool = { UserDefaults.standard.object(forKey: Assistant.gpuKey) as? Bool ?? false },
                                   cacheDirectory: URL? = ModelFile.cacheDirectory, retry: Bool = true) -> (any TextGenerator)? {
        #if canImport(LiteRTLM)
        LiteRTGenerator(path: path, allowGPU: allowGPU, cacheDirectory: cacheDirectory, retry: retry)
        #else
        nil
        #endif
    }

    var sizeText: String { String(format: "%.1f GB", Double(modelFile.byteCount) / 1_000_000_000).replacingOccurrences(of: ".", with: ",") }
    var canResume: Bool { modelFile.canResume }
    var last: AssistantMessage? { messages.last }

    // MARK: Model

    func startDownload() {
        guard download == nil else { return }
        install = .downloading(0)
        // The screen stays on: iOS pauses downloads of apps that go to the background.
        UIApplication.shared.isIdleTimerDisabled = true
        let owner = self, file = modelFile
        download = Task {
            defer { UIApplication.shared.isIdleTimerDisabled = false }
            do {
                try await file.download { fraction in Task { @MainActor in owner.downloaded(fraction) } }
                owner.download = nil
                owner.install = .installed
            } catch {
                owner.download = nil
                owner.install = error is CancellationError || (error as? URLError)?.code == .cancelled ? .absent
                    : .failed("Não foi possível baixar o modelo. \(error.localizedDescription)")
            }
        }
    }

    private func downloaded(_ fraction: Double) {
        guard case .downloading = install else { return }
        install = fraction >= 1 ? .checking : .downloading(fraction)
    }

    func cancelDownload() { download?.cancel() }

    func removeModel() async {
        cancel()
        download?.cancel(); download = nil
        await generator?.close(); generator = nil
        modelFile.remove()
        try? FileManager.default.removeItem(at: ModelFile.cacheDirectory)
        install = .absent
        backend = nil
    }

    /// The app left the front: the model's memory is given back (an answer being written stops).
    func setActive(_ active: Bool) {
        guard !active else { return }
        cancel()
        let current = generator; generator = nil; backend = nil
        Task { await current?.close() }
    }

    // MARK: The conversation

    /// Summary, proposals or review questions of `document`. `folders` are the folder names the
    /// proposals may choose from; `folder`, the one the note is in.
    func run(_ action: Action, on document: CanvasDocument, folders: [String] = [], folder: String? = nil) {
        guard !isWorking else { return }
        let words = ItemWords(document)
        messages.append(AssistantMessage(role: .user, text: action.title(for: words)))
        let note = AssistantPrompts.noteText(document)
        guard !note.text.isEmpty else {
            messages.append(AssistantMessage(role: .assistant, text: "", failure: "\(words.This) ainda não tem texto para o assistente ler."))
            return
        }
        var answer = AssistantMessage(role: .assistant, text: "")
        answer.noteWasCut = note.truncated
        answer.documentID = document.id
        if action == .questions {
            // The questions first, all the answers at the end (for the person to test themselves).
            let prompt = AssistantPrompts.studyQuestions(title: document.title, text: note.text, truncated: note.truncated)
            start(answer, maxTokens: 900, finish: { $0.text = AssistantPrompts.quizLayout($0.text) }) { (prompt, []) }
            return
        }
        if action == .organize {
            let prompt = NoteProposals.prompt(title: document.title, text: note.text, truncated: note.truncated, folders: folders)
            answer.proposes = true; answer.status = "Lendo \(words.the)…"
            let title = document.title, text = note.text
            start(answer, maxTokens: 260, finish: { message in
                let proposal = NoteProposals.parse(message.text, note: text, currentTitle: title, currentFolder: folder, folders: folders)
                message.proposal = proposal
                if proposal.isEmpty { message.failure = "Não encontrei nada para propor \(words.inThis) (título, pasta ou tarefas)." }
            }) { (prompt, []) }
            return
        }
        // A summary is shorter than its note: a short note is not summarized at all.
        let plan = AssistantPrompts.SummaryPlan(noteWords: AssistantPrompts.wordCount(note.text))
        guard plan.worthSummarizing else {
            answer.failure = "\(words.This) é \(words.g("curto", "curta")) (\(plan.noteWords) palavras): um resumo ficaria do tamanho \(words.g("dele", "dela"))."
            messages.append(answer)
            return
        }
        let prompt = AssistantPrompts.summary(title: document.title, text: note.text, truncated: note.truncated)
        start(answer, maxTokens: plan.maxTokens, finish: { $0.text = AssistantPrompts.trimmedSummary($0.text, plan: plan) }) { (prompt, []) }
    }

    /// A question answered from passages of the notes, found by `find` (in the chosen notes, or
    /// in all of them by meaning).
    func ask(_ question: String, find: @escaping @MainActor () async -> [AssistantPrompts.Source]) {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isWorking, !text.isEmpty else { return }
        messages.append(AssistantMessage(role: .user, text: text))
        start(AssistantMessage(role: .assistant, text: "", status: "Procurando nos documentos…")) {
            let sources = await find()
            return sources.isEmpty ? nil : (AssistantPrompts.question(text, sources: sources), sources)
        }
    }

    func cancel() {
        work?.cancel(); work = nil
        guard isWorking else { return }
        isWorking = false
        update(messages.last?.id) { message in
            message.status = nil
            if message.text.isEmpty && message.failure == nil { message.failure = "Interrompido." }
        }
    }

    func markApplied(_ id: UUID) { update(id) { $0.applied = true } }

    /// The model measured on this device (Ajustes › Desempenho): the same short question twice,
    /// the first time loading the model. Stream pieces are about one token each.
    func benchmark() async -> [(title: String, value: String)] {
        guard install == .installed else { return [("Assistente", "modelo não baixado (Ajustes › Assistente)")] }
        guard !isWorking, let generator = generator ?? makeGenerator() else { return [("Assistente", "não disponível agora")] }
        self.generator = generator
        isWorking = true
        defer { isWorking = false }
        let prompt = AssistantPrompts.question("Quando vence o contrato do apartamento?", sources: [
            .init(documentID: UUID(), blockID: UUID(), title: "Domingo", text: "Bolo de laranja: forno a 180 graus por 40 minutos."),
            .init(documentID: UUID(), blockID: UUID(), title: "Apartamento",
                  text: "O contrato de locação do apartamento da Rua Augusta vence em 15 de março de 2027. Reajuste pelo IPCA."),
        ])
        func seconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        }
        func text(_ value: Double) -> String { String(format: "%.1f", value).replacingOccurrences(of: ".", with: ",") }
        var rows: [(title: String, value: String)] = []
        for round in 1...2 {
            let clock = ContinuousClock(), start = clock.now
            var first: Duration?, pieces = 0, answer = ""
            do {
                for try await piece in generator.generate(system: AssistantPrompts.system, prompt: prompt, maxTokens: 120) {
                    if first == nil { first = clock.now - start }
                    pieces += 1; answer += piece
                }
            } catch {
                rows.append(("Assistente · resposta \(round)", "falhou: \(error.localizedDescription)")); break
            }
            let total = seconds(clock.now - start), firstWord = first.map(seconds) ?? total
            let rate = Double(max(pieces - 1, 0)) / max(total - firstWord, 0.001)
            rows.append((round == 1 ? "Assistente · 1ª resposta (carrega o modelo)" : "Assistente · 2ª resposta (modelo carregado)",
                         "1ª palavra em \(text(firstWord)) s · total \(text(total)) s · \(text(rate)) tokens/s (aprox.) · \(pieces) tokens"))
            if round == 2 { rows.append(("Assistente · resposta", answer.trimmingCharacters(in: .whitespacesAndNewlines))) }
        }
        backend = await generator.backend()
        rows.append(("Assistente · onde roda", backend ?? "?"))
        return rows
    }

    /// Starts a new conversation.
    func clear() { cancel(); messages = [] }

    /// The model's text for `prompt`, outside the conversation (the review of the text, filling
    /// a citation's fields), a piece at a time; nil when the model is not on the device.
    func generate(_ prompt: String, system: String = AssistantPrompts.system, maxTokens: Int, temperature: Double = 0.3) -> AsyncThrowingStream<String, Error>? {
        guard install == .installed, let generator = generator ?? makeGenerator() else { return nil }
        self.generator = generator
        return generator.generate(system: system, prompt: prompt, maxTokens: maxTokens, temperature: temperature)
    }

    /// The whole answer for `prompt` (see `generate`).
    func complete(_ prompt: String, system: String = AssistantPrompts.system, maxTokens: Int, temperature: Double = 0.2) async throws -> String? {
        guard let stream = generate(prompt, system: system, maxTokens: maxTokens, temperature: temperature) else { return nil }
        var answer = ""
        for try await piece in stream { answer += piece }
        return answer
    }

    private func update(_ id: UUID?, _ change: (inout AssistantMessage) -> Void) {
        guard let id, let index = messages.firstIndex(where: { $0.id == id }) else { return }
        change(&messages[index])
    }

    /// Adds `answer` and writes it from the prompt `prepare` gives (nil: nothing found).
    private func start(_ answer: AssistantMessage, maxTokens: Int = AssistantModel.answerTokens,
                       finish: (@MainActor (inout AssistantMessage) -> Void)? = nil,
                       prepare: @escaping @MainActor () async -> (prompt: String, sources: [AssistantPrompts.Source])?) {
        messages.append(answer)
        let id = answer.id
        guard install == .installed, let generator = generator ?? makeGenerator() else {
            update(id) { $0.status = nil; $0.failure = "O modelo do assistente não está no aparelho. Baixe-o em Ajustes › Assistente." }
            return
        }
        self.generator = generator
        isWorking = true
        work = Task { [weak self] in
            guard let prepared = await prepare() else {
                guard let self, !Task.isCancelled else { return }
                self.isWorking = false
                self.update(id) {
                    $0.status = nil
                    $0.failure = "Não encontrei trechos dos documentos sobre isso. Ligue a busca por significado em Ajustes, ou toque em + e escolha os documentos onde procurar."
                }
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.update(id) { $0.sources = prepared.sources; $0.status = "Preparando o modelo…" }
            do {
                for try await piece in generator.generate(system: AssistantPrompts.system, prompt: prepared.prompt, maxTokens: maxTokens) {
                    guard !Task.isCancelled else { return }
                    if self.messages.last?.text.isEmpty == true { self.backend = await generator.backend() }
                    self.update(id) { $0.status = $0.proposes ? "Preparando as propostas…" : nil; $0.text += piece }
                }
                guard !Task.isCancelled else { return }
                self.isWorking = false
                self.update(id) {
                    $0.status = nil
                    $0.text = $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if $0.text.isEmpty { $0.failure = "O modelo não escreveu nada. Tente de novo." }
                    else if let finish { finish(&$0) }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.isWorking = false
                self.update(id) { $0.status = nil; $0.failure = "O assistente parou: \(error.localizedDescription)" }
            }
        }
    }
}

/// UserDefaults keys shared with the LiteRT generator (which exists only where LiteRT-LM does).
enum LiteRTGeneratorKeys {
    static let gpuFailed = "assistantGPUFailed"
}
