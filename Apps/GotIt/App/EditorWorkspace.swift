import SwiftUI
import PhotosUI
import AVKit
import UniformTypeIdentifiers
import GotItDomain
import GotItCloud
import GotItCanvasUI

struct EditorWorkspace: View {
    @Bindable var model: AppModel
    let document: CanvasDocument
    @Environment(\.scenePhase) private var scenePhase
    @State private var session = EditorSession()
    @State private var tool = CanvasTool.select
    @State private var inkColor = Color.primary
    @State private var inkWidth = 3.0
    @State private var vectorEraser = false
    @State private var showPages = false
    @State private var showTools = false
    @State private var showPhotos = false
    @State private var showPDF = false
    /// What the file picker is choosing: a PDF (as a block, or as pages to write on) or an audio file.
    @State private var fileKind = FileKind.pdf
    private enum FileKind { case pdf, pdfPages, audio }
    @State private var showRecorder = false
    /// Audio whose transcription is being placed (asks where the text goes).
    @State private var transcribing: UUID?
    @State private var pickingVideo = false
    @State private var playing: PlayingVideo?
    private struct PlayingVideo: Identifiable { let id: UUID; let player: AVPlayer }
    @State private var showStickers = false
    @State private var showAssistant = false
    @State private var assistantPassage: String?
    /// Video whose "Reduzir tamanho…" was chosen (asks for the quality).
    @State private var reducing: UUID?
    @State private var savingMedia: ShareFile?
    @State private var lastSavedMedia: URL?
    @AppStorage(VideoReduction.importKey) private var videoImport = "original"
    /// "Ligar a outra nota…": the note chosen goes back to the text through `answer`.
    @State private var linking: NoteLinkRequest?
    private struct NoteLinkRequest: Identifiable { let id = UUID(); let answer: @MainActor (UUID, String) -> Void }
    @State private var pageScrollRequest = 0
    @State private var pageSetup: PageSetupView.Focus?
    @State private var showPaper = false
    @State private var afterTools: (() -> Void)?
    @AppStorage("handwritingToText") private var handwritingToText = false
    @AppStorage("handwritingFont") private var handwritingFont = HandwritingFonts.defaultFont
    @State private var importingFont = false
    @State private var reader: PDFTarget?
    private struct PDFTarget: Identifiable { var id: UUID; var documentID: UUID; var source: PDFReaderSource }
    @State private var photo: PhotosPickerItem?
    @AppStorage("lastTextColor") private var lastTextColor = "#111827"
    /// The highlighter's colour (also for dragging with the right button), neon yellow at first.
    @AppStorage("lastHighlight") private var lastHighlight = "#FFF200"
    /// A selection waiting for "Citação ABNT" or "Linha de assinatura".
    @State private var citing: CitationTarget?
    @State private var signing: CitationTarget?
    @State private var reviewing: Proofreader?
    struct CitationTarget: Identifiable { let id = UUID(); let selection: CapturedSelection }
    @State private var importTarget: ImportTarget?

    private struct ImportTarget {
        var documentID: UUID
        var pageID: UUID
        var sticker: Bool
    }
    private var pageID: UUID { model.activePageID ?? document.id }
    /// A simple note shows only its paper and text: no pages panel, tools or pen.
    private var simple: Bool { document.canvas.isSimpleNote }

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 700
            VStack(spacing: 0) {
                formattingBar
                Divider()
                HStack(spacing: 0) {
                    if wide && !simple { pagesPanel(sheet: false).frame(width: 142); Divider() }
                    canvas
                    if wide && !simple { Divider(); toolsPanel(sheet: false).frame(width: 136) }
                }
                if !wide && !simple { Divider(); compactBar }
            }
            .background(Color(uiColor: .systemBackground))
        }
        // The page view keeps the caret above the keyboard itself (scroll insets), so the layout does
        // not shrink and the bottom bar stays put behind the keyboard.
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .sheet(isPresented: $showPages) {
            NavigationStack { pagesPanel(sheet: true).navigationTitle("Páginas").navigationBarTitleDisplayMode(.inline).toolbar { Button("Concluir") { showPages = false } } }
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showTools, onDismiss: {
            // What a tool asked to open, once the tools sheet is really gone (two sheets at once:
            // the second is dropped, and a fixed delay was not always enough on iOS 26).
            let next = afterTools; afterTools = nil; next?()
        }) {
            NavigationStack { toolsPanel(sheet: true).navigationTitle("Ferramentas").navigationBarTitleDisplayMode(.inline).toolbar { Button("Concluir") { showTools = false } } }
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showAssistant, onDismiss: { assistantPassage = nil }) { AssistantChat(model: model, passage: assistantPassage) }
        .sheet(item: $citing) { target in
            ABNTCitationSheet(passage: target.selection.passage, known: document.canvas.abntSources ?? [], assistant: model.assistant) { source, kind, page in
                session.perform(.citation(source, kind, page: page, at: target.selection))
            }
        }
        .sheet(item: $signing) { target in
            SignatureSheet { name, second, placeDate in
                session.perform(.signature(name: name, second: second, placeDate: placeDate, at: target.selection))
            }.presentationDetents([.medium, .large])
        }
        .sheet(item: $reviewing) { reader in ProofreadSheet(model: model, reader: reader) }
        .sheet(isPresented: $showStickers) { stickerPicker.presentationDetents([.medium, .large]) }
        .sheet(item: $pageSetup) { focus in PageSetupView(model: model, settings: document.canvas, focus: focus) }
        .onAppear {
            session.handwritingToText = handwritingToText; session.handwritingFont = handwritingFont
            session.askAssistant = { passage in
                guard model.assistant.isAvailable else { model.error = "O assistente não está disponível neste aparelho."; return }
                session.perform(.finish)
                assistantPassage = passage; showAssistant = true
            }
        }
        .onChange(of: handwritingToText) { _, on in session.handwritingToText = on }
        .onChange(of: handwritingFont) { _, name in session.handwritingFont = name }
        .fileImporter(isPresented: $importingFont, allowedContentTypes: [.font], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                if let first = model.importFonts(urls).first { handwritingFont = first }
            case .failure(let error): model.error = error.localizedDescription
            }
        }
        .sheet(isPresented: $showPaper) {
            PaperPicker(model: model, pageID: pageID,
                        current: document.pages.first { $0.id == pageID }?.paper?.style ?? document.canvas.paper)
        }
        .sheet(item: $reader) { target in
            PDFReader(source: target.source) { data in try model.savePDF(data, blockID: target.id, documentID: target.documentID) }
        }
        .photosPicker(isPresented: $showPhotos, selection: $photo, matching: pickingVideo ? .videos : .images)
        .onChange(of: photo) { _, item in
            if let item, let target = importTarget {
                if pickingVideo {
                    Task {
                        do {
                            guard let movie = try await item.loadTransferable(type: PickedMovie.self) else { return }
                            await model.insertVideo(from: movie.url, pageID: target.pageID, documentID: target.documentID,
                                                    reduce: VideoReduction.Quality(rawValue: videoImport))
                            try? FileManager.default.removeItem(at: movie.url)
                        } catch { model.error = "Não foi possível abrir o vídeo: \(error.localizedDescription)" }
                    }
                } else {
                    Task { await model.importImage(item, sticker: target.sticker, pageID: target.pageID, documentID: target.documentID) }
                }
                photo = nil
            }
        }
        .fullScreenCover(item: $playing) { video in
            VideoPlayer(player: video.player)
                .ignoresSafeArea()
                .overlay(alignment: .topLeading) {
                    Button { video.player.pause(); playing = nil } label: {
                        Image(systemName: "xmark.circle.fill").font(.largeTitle).symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.5))
                    }.padding().accessibilityLabel("Fechar vídeo")
                }
                .onAppear { video.player.play() }
        }
        .fileImporter(isPresented: $showPDF, allowedContentTypes: fileKind == .audio ? [.audio] : [.pdf]) { result in
            guard let target = importTarget else { return }
            switch result {
            case .success(let url):
                switch fileKind {
                case .pdf: model.importPDF(url, pageID: target.pageID, documentID: target.documentID)
                case .pdfPages: Task { await model.importPDFPages(url, after: target.pageID, documentID: target.documentID) }
                case .audio: Task { await model.insertAudio(from: url, transcribe: nil, pageID: target.pageID, documentID: target.documentID) }
                }
            case .failure(let error): model.error = error.localizedDescription
            }
        }
        .sheet(isPresented: $showRecorder) {
            let target = (page: pageID, document: document.id)
            AudioRecorderView(words: ItemWords(model.document)) { url, placement in
                Task {
                    await model.insertAudio(from: url, transcribe: placement, pageID: target.page, documentID: target.document)
                    try? FileManager.default.removeItem(at: url)
                }
            }.presentationDetents([.medium, .large])
        }
        .confirmationDialog("Onde colocar a transcrição?", isPresented: Binding(get: { transcribing != nil }, set: { if !$0 { transcribing = nil } }),
                            titleVisibility: .visible, presenting: transcribing) { id in
            Button("Bloco próprio ao lado do áudio") { Task { await model.transcribe(id, placement: .card) } }
            Button("Texto \(ItemWords(model.document).inThe), abaixo do áudio") { Task { await model.transcribe(id, placement: .text) } }
        }
        .sheet(item: $savingMedia, onDismiss: { if let url = lastSavedMedia { TemporaryFiles.discard(url) } }) { file in
            ActivitySheet(url: file.url).onAppear { lastSavedMedia = file.url }
        }
        .sheet(item: $linking) { request in
            NotePicker(model: model, excluding: document.id) { summary in request.answer(summary.id, summary.title) }
        }
        .confirmationDialog("Reduzir o vídeo?", isPresented: Binding(get: { reducing != nil }, set: { if !$0 { reducing = nil } }),
                            titleVisibility: .visible, presenting: reducing) { id in
            ForEach(VideoReduction.Quality.allCases) { quality in
                Button(quality.title) { Task { await model.reduceVideo(id, quality: quality) } }
            }
        } message: { id in
            let size = document.blocks.first { $0.id == id }?.content.assetHash.map(model.assetBytes) ?? 0
            Text("Ocupa \(VideoReduction.megabytes(size)). Uma cópia menor substitui o vídeo neste documento, com alguma perda de qualidade; desfazer traz o original de volta.")
        }
        .overlay(alignment: .top) {
            if model.reducingVideos > 0 {
                Label("Reduzindo vídeo…", systemImage: "film").font(.footnote.weight(.medium))
                    .padding(.horizontal, 14).padding(.vertical, 8).background(.regularMaterial, in: Capsule())
                    .padding(.top, 54).accessibilityIdentifier("reducingVideo")
            }
        }
        .onChange(of: document.id) { _, _ in tool = .select; session.hasTextSelection = false }
        // Opening a note puts the caret in its text and brings up the keyboard, ready to type.
        .task(id: document.id) {
            guard document.kind == .note else { return }
            if model.revealPending {
                // Opened from the search results while no note was on screen.
                try? await Task.sleep(for: .milliseconds(450))
                if !Task.isCancelled, let focus = model.takeRevealFocus() { session.focusText(focus) }
                return
            }
            guard model.autofocusOnOpen else { return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, model.document?.id == document.id, !model.revealPending, let focus = model.caretOnOpen() else { return }
            try? await Task.sleep(for: .milliseconds(120))
            session.focusText(focus)
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { session.perform(.finish) } }
        // Opened from the search results: the page is already chosen; the found word is selected
        // once the page's text is on screen.
        .onChange(of: model.revealRequest) { _, _ in
            pageScrollRequest += 1
            Task {
                try? await Task.sleep(for: .milliseconds(450))
                if let focus = model.takeRevealFocus() { session.focusText(focus) }
            }
        }
    }

    private var canvas: some View {
        PagedCanvasEditor(pages: document.pages.map { pageEditor($0.id) }, tool: tool, session: session,
                          focusPageID: pageID, scrollRequest: pageScrollRequest,
                          onStoryEdit: { story, range, edit in model.editStory(story, range: range, edit: edit) },
                          onVisiblePage: { model.selectedPageID = $0 })
            .id(document.id)
            .accessibilityIdentifier("pageEditor")
            .overlay(alignment: .bottomTrailing) {
                // The assistant sits right above the pen, in the same column (never over it).
                if !simple {
                    VStack(spacing: 14) {
                        if model.assistant.isAvailable { AssistantButton { showAssistant = true } }
                        floatingPen
                    }
                    .padding(18)
                }
            }
    }

    /// One tap to draw, one tap to go back to the cursor; no need to open the tools panel.
    private var floatingPen: some View {
        Button {
            session.perform(.finish)
            tool = tool.isDrawing ? .select : .pen
        } label: {
            Image(systemName: tool.isDrawing ? "pencil.tip.crop.circle.fill" : "pencil.tip")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(tool.isDrawing ? Color.white : Color.accentColor)
                .frame(width: 58, height: 58)
                .background(tool.isDrawing ? Color.accentColor : Color(uiColor: .systemBackground), in: Circle())
                .shadow(color: .black.opacity(0.22), radius: 6, y: 3)
        }
        .accessibilityLabel(tool.isDrawing ? "Parar de desenhar" : "Desenhar com a caneta")
        .accessibilityIdentifier("floatingPen")
    }

    private func pageEditor(_ targetPage: UUID) -> CanvasEditor {
        // Capture identifiers, so delayed imports/drawing callbacks never land on another page.
        let targetDocument = document.id
        let page = (try? document.pageDocument(targetPage)) ?? document
        var editor = CanvasEditor(document: page, tool: tool, session: session,
            inkColor: UIColor(inkColor).resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)),
            inkWidth: inkWidth, vectorEraser: vectorEraser,
            drawingData: model.assetData,
            onDrawing: { save, commands in model.saveDrawing(save, extra: commands, pageID: targetPage, documentID: targetDocument) },
            image: model.image, note: { model.noteMetadata[$0] },
            onTextCommands: { block, group, selection in model.editText(block, group: group, selection: selection) },
            onBackspaceAtStart: { id, group in model.backspaceAcrossFragments(id, group: group) },
            onCommands: { model.enqueue($0, pageID: targetPage, documentID: targetDocument) },
            onOpenPDF: { id in
                if let block = document.blocks.first(where: { $0.id == id }), let hash = block.content.assetHash, let source = model.pdfSource(hash) {
                    reader = .init(id: id, documentID: targetDocument, source: source)
                }
            },
            // From a Teia card or a link in a note: "back" returns here.
            onOpenNote: { id in Task { await model.open(id, returningTo: document.id) } },
            onError: { error in
                if case .invalid(let text)? = error as? DocumentError { model.error = text } else { model.error = String(describing: error) }
            },
            onTranscribe: { id in transcribing = id },
            onPlayVideo: { id in
                if let block = document.blocks.first(where: { $0.id == id }), case .video(let reference) = block.content,
                   let media = model.mediaAsset(reference.hash) {
                    playing = PlayingVideo(id: id, player: AVPlayer(playerItem: AVPlayerItem(asset: media)))
                }
            },
            onReplaceImage: { id, png in model.replaceImage(id, png: png, pageID: targetPage, documentID: targetDocument) })
        editor.onReduceVideo = { id in reducing = id }
        editor.tableFromHTML = { html, width in PastedTable.table(fromHTML: html, width: width) }
        editor.onSaveMedia = { id in
            Task {
                do { savingMedia = ShareFile(url: try await model.exportMedia(blockID: id)) }
                catch { model.error = "Não foi possível preparar o arquivo: \(error.localizedDescription)" }
            }
        }
        editor.onPickNote = { answer in linking = NoteLinkRequest(answer: answer) }
        return editor
    }

    /// The bar above the page, in two rows with everything in sight (Windows 0.1.4): the first
    /// for words (style, font, size, bold…, colour and highlighter), the second for paragraphs
    /// (alignment, lists, indents, spacing, superscript…) and for inserting and reviewing. The most
    /// used come first; each row scrolls sideways when the screen is narrow.
    private var formattingBar: some View {
        let editing = session.hasTextSelection && !tool.isDrawing
        return VStack(spacing: 0) {
            barRow {
                Group {
                    Menu {
                        ForEach(document.effectiveNamedStyles) { named in
                            Button { session.perform(.namedStyle(named.id)) } label: { checked(named.name, format.namedStyle == named.id) }
                        }
                    } label: {
                        Text(document.effectiveNamedStyles.first { $0.id == format.namedStyle }?.name ?? "Estilo")
                            .font(.subheadline.weight(.medium)).lineLimit(1).frame(minWidth: 62)
                    }.accessibilityLabel("Estilo").accessibilityIdentifier("styleMenu")
                    Menu {
                        Button { session.perform(.font("Padrão")) } label: {
                            checked("Padrão (\(AppFonts.title(of: AppFonts.defaultName)))", format.usesDefaultFont)
                        }
                        Divider()
                        ForEach(AppFonts.choices, id: \.title) { choice in
                            Button { session.perform(.font(choice.name ?? "Sistema")) } label: { checked(choice.title, format.uses(font: choice.name)) }
                        }
                    } label: {
                        Text(format.usesDefaultFont ? "Fonte" : (format.fontFamily.isEmpty ? "Fonte" : format.fontFamily))
                            .font(.subheadline).lineLimit(1).frame(minWidth: 44, maxWidth: 120)
                    }.accessibilityLabel("Fonte")
                    // The size in use is ticked, and shown (also sizes not in the list).
                    Menu { ForEach(Self.fontSizes, id: \.self) { size in
                        Button { session.perform(.fontSize(CGFloat(size))) } label: { checked("\(size) pt", Int(format.fontSize.rounded()) == size) }
                    } } label: {
                        Text("\(Int(format.fontSize.rounded()))").font(.subheadline.monospacedDigit().weight(.semibold)).frame(minWidth: 26)
                    }.accessibilityLabel("Tamanho da fonte").accessibilityValue("\(Int(format.fontSize.rounded())) pontos")
                    formatButton("Aumentar fonte", "textformat.size.larger", .growFont(2), on: false)
                    formatButton("Diminuir fonte", "textformat.size.smaller", .growFont(-2), on: false)
                    gap
                    formatButton("Negrito", "bold", .bold, on: format.bold)
                    formatButton("Itálico", "italic", .italic, on: format.italic)
                    formatButton("Sublinhado", "underline", .underline, on: format.underline)
                    formatButton("Tachado", "strikethrough", .strike, on: format.strike)
                    gap
                    colorSplit
                    highlightSplit
                }.disabled(!editing)
                Spacer(minLength: 8)
            }
            Divider().opacity(0.5)
            barRow {
                Group {
                    ForEach(Self.alignments, id: \.title) { item in
                        formatButton(item.title, item.symbol, .alignment(item.value), on: session.textAlignment == item.value)
                    }
                    gap
                    formatButton("Lista com marcadores", "list.bullet", .bulletList, on: format.bulletList)
                    formatButton("Lista numerada", "list.number", .numberedList, on: format.numberedList)
                    formatButton("Lista de tarefas", "checklist", .taskList, on: format.taskList).accessibilityIdentifier("taskListButton")
                    formatButton("Diminuir recuo", "decrease.indent", .indent(-18), on: false)
                    formatButton("Aumentar recuo", "increase.indent", .indent(18), on: false)
                    Menu {
                        // On ruled paper the lines set the spacing.
                        if document.canvas.ruledLines == nil {
                            Section("Entre linhas") {
                                ForEach([0, 2, 4, 8, 12], id: \.self) { spacing in Button("\(spacing) pt") { session.perform(.lineSpacing(CGFloat(spacing))) } }
                            }
                        }
                        Section("Depois do parágrafo") {
                            ForEach([0, 4, 8, 12, 18], id: \.self) { spacing in Button("\(spacing) pt") { session.perform(.paragraphSpacing(CGFloat(spacing))) } }
                        }
                    } label: { barIcon("arrow.up.and.down.text.horizontal") }.accessibilityLabel("Espaçamento")
                    formatButton("Sobrescrito", "textformat.superscript", .superscript, on: format.superscript)
                    formatButton("Subscrito", "textformat.subscript", .subscript, on: format.subscript)
                    formatButton("Limpar formatação", "eraser", .clearFormatting, on: false)
                    gap
                    formatButton("Inserir link", "link", .link, on: false)
                    formatButton("Ligar a outro documento", "link.badge.plus", .linkNote, on: false)
                    formatButton("Localizar e substituir", "magnifyingglass", .find, on: false)
                    Button { beginCitation() } label: { barIcon("quote.opening") }
                        .accessibilityLabel("Citação ABNT").accessibilityIdentifier("abntButton")
                    Button { beginSignature() } label: { barIcon("signature") }
                        .accessibilityLabel("Linha de assinatura").accessibilityIdentifier("signatureButton")
                    formatButton("Manter com o parágrafo seguinte", "rectangle.compress.vertical", .keepWithNext, on: format.keepWithNext)
                }.disabled(!editing)
                Button { session.perform(.insertTable) } label: { barIcon("tablecells") }.accessibilityLabel("Inserir tabela").disabled(tool.isDrawing)
                if model.assistant.isAvailable && document.kind == .note {
                    Button { beginReview() } label: { barIcon("text.badge.checkmark") }
                        .accessibilityLabel("Revisar o texto").accessibilityIdentifier("reviewButton")
                }
                gap
                Menu {
                    Button("Ajustar à largura") { session.perform(.fitPage) }
                    Button("Ampliar") { session.perform(.zoom(1.25)) }
                    Button("Reduzir") { session.perform(.zoom(0.8)) }
                } label: { barIcon("plus.magnifyingglass") }.accessibilityLabel("Zoom")
                Button { session.perform(.finish) } label: { barIcon("keyboard.chevron.compact.down") }.accessibilityLabel("Fechar teclado")
                Spacer(minLength: 8)
            }
        }
        .background(.bar)
        .onAppear { session.lastHighlight = Self.highlightColor(lastHighlight) }
        .onChange(of: lastHighlight) { _, hex in session.lastHighlight = Self.highlightColor(hex) }
    }

    /// One row of the bar: thin icons without frames, groups apart; scrolls sideways if it must.
    private func barRow<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) { content() }.padding(.horizontal, 12)
        }
        .frame(height: 40)
        .font(.system(size: 16, weight: .regular))
    }
    private var gap: some View { Color.clear.frame(width: 10, height: 1) }
    private func barIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).symbolRenderingMode(.monochrome).frame(minWidth: 32, minHeight: 32)
    }

    static let textColors: [(name: String, hex: String)] = [("Preto", "#111827"), ("Azul", "#2563EB"), ("Vermelho", "#DC2626"),
                                                           ("Verde", "#16A34A"), ("Laranja", "#EA580C"), ("Roxo", "#7C3AED"), ("Cinza", "#6B7280")]
    static let highlightColors: [(name: String, hex: String)] = [("Amarelo neon", "#FFF200"), ("Verde", "#7CFF6B"), ("Rosa", "#FF7AC8"),
                                                                ("Azul", "#7FD7FF"), ("Laranja", "#FFB347")]
    static func highlightColor(_ hex: String) -> UIColor { UIColor(Color(hex: hex)).withAlphaComponent(0.55) }

    /// Text colour as a split button: the button applies the last colour, the arrow picks another.
    private var colorSplit: some View {
        HStack(spacing: 0) {
            Button { session.perform(.foreground(UIColor(Color(hex: lastTextColor)))) } label: {
                VStack(spacing: 1) {
                    Text("A").font(.system(size: 16, weight: .semibold))
                    Capsule().fill(Color(hex: lastTextColor)).frame(width: 18, height: 3)
                }.frame(minWidth: 30, minHeight: 32)
            }.accessibilityLabel("Cor do texto")
            Menu {
                ForEach(Self.textColors, id: \.hex) { item in
                    Button {
                        lastTextColor = item.hex; session.perform(.foreground(UIColor(Color(hex: item.hex))))
                    } label: { Label(item.name, systemImage: lastTextColor == item.hex ? "checkmark.circle.fill" : "circle.fill") }
                }
            } label: { Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).frame(width: 14, height: 32) }
                .accessibilityLabel("Escolher a cor do texto")
        }
    }

    /// Highlighter as a split button; the colour is also the one of dragging with the right button.
    private var highlightSplit: some View {
        HStack(spacing: 0) {
            Button { session.perform(.highlight(Self.highlightColor(lastHighlight))) } label: {
                VStack(spacing: 1) {
                    Image(systemName: "highlighter").font(.system(size: 15))
                    Capsule().fill(Color(hex: lastHighlight)).frame(width: 18, height: 3)
                }.frame(minWidth: 30, minHeight: 32)
            }.accessibilityLabel("Marca-texto").accessibilityIdentifier("highlightButton")
            Menu {
                ForEach(Self.highlightColors, id: \.hex) { item in
                    Button {
                        lastHighlight = item.hex; session.perform(.highlight(Self.highlightColor(item.hex)))
                    } label: { Label(item.name, systemImage: lastHighlight == item.hex ? "checkmark.circle.fill" : "circle.fill") }
                }
                Divider()
                Button("Sem marca-texto", systemImage: "xmark") { session.perform(.highlight(nil)) }
            } label: { Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).frame(width: 14, height: 32) }
                .accessibilityLabel("Escolher a cor do marca-texto")
        }
    }

    private func beginCitation() {
        guard let target = session.captureSelection(), !target.passage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            model.error = "Selecione o trecho que quer citar."
            return
        }
        citing = CitationTarget(selection: target)
    }
    private func beginSignature() {
        guard let target = session.captureSelection() else { return }
        signing = CitationTarget(selection: target)
    }
    private func beginReview() {
        session.perform(.finish)
        guard let story = model.mainStory(of: document), let text = model.storyText(story),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            model.error = "\(ItemWords(model.document).This) ainda não tem texto para revisar."
            return
        }
        guard model.assistant.install == .installed else {
            model.error = "Baixe o modelo do assistente em Ajustes › Assistente para revisar o texto."
            return
        }
        reviewing = Proofreader(story: story, text: text)
    }
    private var separator: some View { Divider().frame(height: 20) }
    static let alignments: [(title: String, value: NSTextAlignment, symbol: String)] = [
        ("Esquerda", .left, "text.alignleft"), ("Centro", .center, "text.aligncenter"),
        ("Direita", .right, "text.alignright"), ("Justificado", .justified, "text.justify"),
    ]
    /// The toolbar shows the alignment in use where the caret is.
    static func alignmentSymbol(_ value: NSTextAlignment) -> String { alignments.first { $0.value == value }?.symbol ?? "text.alignleft" }
    static let fontSizes = [10, 12, 14, 16, 18, 20, 24, 28, 36, 48, 72]
    private var format: TextFormatState { session.textFormat }
    /// A menu item with a checkmark when it is the one in use.
    private func checked(_ title: String, _ on: Bool) -> some View {
        Group { if on { Label(title, systemImage: "checkmark") } else { Text(title) } }
    }
    /// What is on looks like a pressed button: filled accent background, white icon.
    /// Off, the icon keeps the button's own color (and its dimmed look when disabled).
    @ViewBuilder private func pressed(_ icon: Image, _ on: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        if on {
            icon.frame(minWidth: 32, minHeight: 32).foregroundStyle(.white).background(Color.accentColor, in: shape)
        } else {
            icon.frame(minWidth: 32, minHeight: 32)
        }
    }
    private func formatButton(_ title: String, _ symbol: String, _ action: TextEditingAction, on: Bool) -> some View {
        Button { session.perform(action) } label: { pressed(Image(systemName: symbol), on).frame(minHeight: 40) }
            .accessibilityLabel(title).accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Page thumbnails: a column beside the canvas on iPad, a grid (several per row) in the sheet.
    private func pagesPanel(sheet: Bool) -> some View {
        ScrollView {
            VStack(spacing: 14) {
                HStack {
                    if !sheet { Text("Páginas").font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
                    Spacer()
                    Button { session.perform(.finish); model.addPage(); pageScrollRequest += 1 } label: {
                        Label("Nova página", systemImage: "plus").labelStyle(.iconOnly).font(.title3)
                    }
                    .accessibilityLabel("Adicionar página").accessibilityIdentifier("addPage")
                    .frame(minWidth: 36, minHeight: 36)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: sheet ? 96 : 100, maximum: sheet ? 130 : 120), spacing: 14)], spacing: 16) {
                    ForEach(Array(document.pages.enumerated()), id: \.element.id) { index, item in
                        if let previewPage = try? document.pageDocument(item.id) {
                            Button {
                                session.perform(.finish)
                                model.selectedPageID = item.id
                                pageScrollRequest += 1
                                showPages = false
                            } label: {
                                VStack(spacing: 6) {
                                    PageThumbnail(model: model, document: previewPage)
                                        .aspectRatio(document.canvas.size.width / document.canvas.size.height, contentMode: .fit)
                                        .background(.white, in: RoundedRectangle(cornerRadius: 4))
                                        .clipShape(RoundedRectangle(cornerRadius: 4))
                                        .shadow(color: .black.opacity(0.09), radius: 3, y: 2)
                                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(pageID == item.id ? Color.accentColor : Color.secondary.opacity(0.2), lineWidth: pageID == item.id ? 3 : 1))
                                    Text("\(index + 1)").font(.caption.monospacedDigit()).foregroundStyle(pageID == item.id ? Color.accentColor : .secondary)
                                }
                            }.buttonStyle(.plain).accessibilityLabel(item.title)
                                .accessibilityIdentifier("page-\(index + 1)")
                                .accessibilityAddTraits(pageID == item.id ? .isSelected : [])
                        }
                    }
                }
            }.padding(14)
        }.background(Color(uiColor: .secondarySystemBackground))
    }

    private static let stickerEmoji = [
        "⭐️", "✅", "❗️", "❓", "⚠️", "📌", "📎", "💡", "🔥", "🎯", "🚩", "🛑",
        "❤️", "👍", "👏", "🎉", "😀", "😂", "😍", "🤔", "🙏", "💪", "👀", "✨",
        "⏰", "📝", "📚", "⚖️", "🏥", "💊", "🩺", "📞", "✉️", "💰", "📈",
        "🏠", "🚗", "✈️", "☕️", "🍰", "🐱", "☀️", "🌧️", "🔒", "🔑", "➡️", "⬇️",
    ]

    private var stickerPicker: some View {
        NavigationStack {
            ScrollView {
                HStack(spacing: 18) {
                    Button {
                        showStickers = false; model.insertStickyNote(pageID: pageID, documentID: document.id)
                    } label: {
                        VStack(spacing: 6) {
                            ZStack(alignment: .topLeading) {
                                Rectangle().fill(Color(red: 1, green: 0.95, blue: 0.48))
                                    .frame(width: 74, height: 74).shadow(color: .black.opacity(0.22), radius: 3, y: 3)
                                Text("Escreva…").font(.custom("Noteworthy-Bold", size: 12)).foregroundStyle(.black.opacity(0.6)).padding(8).padding(.top, 6)
                            }
                            Text("Post-it").font(.caption)
                        }
                    }.buttonStyle(.plain).accessibilityLabel("Post-it").accessibilityIdentifier("stickyNoteSticker")
                    Button {
                        showStickers = false; model.insertCalendar(pageID: pageID, documentID: document.id)
                    } label: {
                        VStack(spacing: 6) {
                            VStack(spacing: 0) {
                                Text(Date().formatted(.dateTime.month(.abbreviated).locale(Locale(identifier: "pt_BR"))).replacingOccurrences(of: ".", with: "").uppercased())
                                    .font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                                    .frame(maxWidth: .infinity, minHeight: 22).background(Color(red: 0.9, green: 0.27, blue: 0.23))
                                Text(Date().formatted(.dateTime.day()))
                                    .font(.system(size: 32, weight: .semibold)).foregroundStyle(.black.opacity(0.85))
                                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(.white)
                            }
                            .frame(width: 66, height: 74).clipShape(RoundedRectangle(cornerRadius: 9))
                            .overlay(RoundedRectangle(cornerRadius: 9).stroke(.black.opacity(0.12)))
                            .shadow(color: .black.opacity(0.2), radius: 3, y: 3)
                            Text("Calendário").font(.caption)
                        }
                    }.buttonStyle(.plain).accessibilityLabel("Calendário").accessibilityIdentifier("calendarSticker")
                }.padding(.top, 12)
                Button { showStickers = false; beginImport(sticker: true, pdf: false) } label: {
                    Label("Usar uma imagem da galeria", systemImage: "photo.on.rectangle").frame(maxWidth: .infinity)
                }.buttonStyle(.bordered).padding(.horizontal).padding(.top, 8)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 56))], spacing: 12) {
                    ForEach(Self.stickerEmoji, id: \.self) { emoji in
                        Button {
                            showStickers = false
                            if let png = AppModel.emojiPNG(emoji) { model.insertSticker(png: png, emoji: emoji, pageID: pageID, documentID: document.id) }
                        } label: { Text(emoji).font(.system(size: 40)).frame(width: 56, height: 56) }
                        .accessibilityLabel("Sticker \(emoji)")
                    }
                }.padding()
            }
            .navigationTitle("Stickers")
            .toolbar { Button("Fechar") { showStickers = false } }
        }
    }

    /// Tools in groups, side by side in a grid of tiles with large icons: two per row beside the
    /// canvas on iPad, as many as fit in the sheet on iPhone.
    private func toolsPanel(sheet: Bool) -> some View {
        // Not lazy: every tool exists (and is reachable by VoiceOver and tests) even when scrolled away.
        let columns = sheet ? 4 : 2
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                toolSection("Desenhar") {
                    TileGrid(columns: columns, spacing: 8) {
                        ForEach(CanvasTool.allCases) { item in toolButton(item, sheet: sheet) }
                    }
                    HStack(spacing: 12) {
                        ColorPicker("Cor do traço", selection: $inkColor, supportsOpacity: false).labelsHidden()
                        Slider(value: $inkWidth, in: 1...20, step: 0.5).accessibilityLabel("Largura do traçado")
                        Text("\(inkWidth.formatted(.number.precision(.fractionLength(1))))").font(.caption2.monospacedDigit()).frame(width: 26)
                    }.disabled(tool == .eraser)
                    if tool == .eraser { Toggle("Apagar o traço inteiro", isOn: $vectorEraser).font(.caption) }
                }
                toolSection("Escrita vira texto") {
                    Toggle("Converter o que escrevo com a caneta", isOn: $handwritingToText).font(.caption)
                        .accessibilityIdentifier("handwritingToggle")
                    if handwritingToText {
                        Picker("Fonte", selection: $handwritingFont) {
                            ForEach(model.handwritingFonts, id: \.self) { name in
                                Text(HandwritingFonts.displayName(name)).font(.custom(name, size: 17)).tag(name)
                            }
                        }.pickerStyle(.menu).accessibilityIdentifier("handwritingFont")
                        Button("Importar fonte (.ttf, .otf)…") { importingFont = true }.font(.caption)
                    }
                }
                toolSection("Inserir") {
                    TileGrid(columns: columns, spacing: 8) {
                        tile("Texto", "text.badge.plus", sheet: sheet) { showTools = false; session.perform(.insertText) }
                        tile("Tabela", "tablecells", sheet: sheet) { showTools = false; session.perform(.insertTable) }
                        tile("Imagem", "photo", sheet: sheet) { beginImport(sticker: false, pdf: false) }
                        tile("PDF", "doc.richtext", sheet: sheet) { beginImport(sticker: false, pdf: true) }
                        if document.kind == .note {
                            tile("PDF para anotar", "doc.text.image", sheet: sheet) { beginImport(sticker: false, pdf: true, pages: true) }
                                .accessibilityIdentifier("pdfPages")
                        }
                        tile("Vídeo", "video", sheet: sheet) { beginImport(sticker: false, pdf: false, video: true) }
                        tile("Gravar áudio", "mic", sheet: sheet) {
                            session.perform(.finish)
                            afterToolsClose { showRecorder = true }
                        }.accessibilityIdentifier("recordAudio")
                        tile("Arquivo de áudio", "waveform", sheet: sheet) { beginImport(sticker: false, pdf: true, audio: true) }
                        tile("Sticker", "face.smiling", sheet: sheet) {
                            session.perform(.finish)
                            afterToolsClose { showStickers = true }
                        }
                    }
                }
                toolSection("Vídeos ao inserir") {
                    // Off by default: the original is kept unless the user prefers to save space.
                    Picker("Vídeos ao inserir", selection: $videoImport) {
                        Text("Original").tag("original")
                        ForEach(VideoReduction.Quality.allCases) { Text("Reduzir — \($0.title)").tag($0.rawValue) }
                    }.pickerStyle(.menu).font(.caption).accessibilityIdentifier("videoImportReduction")
                }
                toolSection("Destacar") {
                    HStack(spacing: 10) {
                        highlight("Amarelo", .systemYellow)
                        highlight("Verde", .systemGreen)
                        highlight("Rosa", .systemPink)
                        Button { session.perform(.highlight(nil)) } label: { Image(systemName: "xmark.circle").font(.title2) }
                            .accessibilityLabel("Limpar destaque")
                    }.disabled(!session.hasTextSelection || tool.isDrawing)
                }
                if document.kind == .note {
                    toolSection("Página") {
                        TileGrid(columns: columns, spacing: 8) {
                            tile("Cabeçalho e rodapé", "rectangle.topthird.inset.filled", sheet: sheet) {
                                session.perform(.finish); openPageSetup(.bands)
                            }.accessibilityIdentifier("headerFooter")
                            tile("Numerar páginas", "number", sheet: sheet) {
                                session.perform(.finish); openPageSetup(.numbers)
                            }.accessibilityIdentifier("pageNumbers")
                            tile("Papel", "squareshape.split.3x3", sheet: sheet) {
                                session.perform(.finish)
                                afterToolsClose { showPaper = true }
                            }.accessibilityIdentifier("paperStyle")
                        }
                    }
                }
                if !sheet { Text("Dois dedos para mover ao desenhar").font(.system(size: 10)).foregroundStyle(.secondary) }
            }.padding(.horizontal, sheet ? 18 : 10).padding(.vertical, 14)
        }.background(.bar)
    }
    private func toolSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            content()
        }
    }
    private func toolButton(_ item: CanvasTool, sheet: Bool) -> some View {
        tile(item.title, item.symbol, sheet: sheet, selected: tool == item) {
            session.perform(.finish); tool = item
            if item.isDrawing { showTools = false }
        }.accessibilityIdentifier("tool-\(item.rawValue)")
    }
    private func tile(_ title: String, _ symbol: String, sheet: Bool, selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: sheet ? 28 : 24, weight: .regular)).frame(height: sheet ? 32 : 28)
                if sheet { Text(title).font(.system(size: 10, weight: .medium)).lineLimit(2).multilineTextAlignment(.center).minimumScaleFactor(0.8) }
            }
            .frame(maxWidth: .infinity, minHeight: sheet ? 66 : 50)
            // The tool in use looks pressed: filled with the accent color, white icon.
            .foregroundStyle(selected ? Color.white : Color.primary)
            .background(selected ? Color.accentColor : Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
            .shadow(color: selected ? Color.accentColor.opacity(0.35) : .clear, radius: 3, y: 1)
        }.buttonStyle(.plain).accessibilityLabel(title).accessibilityAddTraits(selected ? .isSelected : [])
    }
    private func highlight(_ title: String, _ color: UIColor) -> some View {
        Button { session.perform(.highlight(color.withAlphaComponent(0.35))) } label: {
            Circle().fill(Color(uiColor: color)).frame(width: 28, height: 28)
                .overlay(Circle().stroke(.primary.opacity(0.12), lineWidth: 1))
        }.accessibilityLabel("Destacar em \(title)")
    }
    private func openPageSetup(_ focus: PageSetupView.Focus) { afterToolsClose { pageSetup = focus } }

    /// Runs `open` once the tools sheet has closed (iPhone), or right away beside the canvas (iPad).
    private func afterToolsClose(_ open: @escaping () -> Void) {
        if showTools { afterTools = open; showTools = false } else { open() }
    }
    private func beginImport(sticker: Bool, pdf: Bool, audio: Bool = false, video: Bool = false, pages: Bool = false) {
        session.perform(.finish)
        fileKind = audio ? .audio : pages ? .pdfPages : .pdf
        pickingVideo = video
        importTarget = .init(documentID: document.id, pageID: pageID, sticker: sticker)
        afterToolsClose { if pdf { showPDF = true } else { showPhotos = true } }
    }
    private var compactBar: some View {
        HStack {
            Button { showPages = true } label: { Label("Páginas", systemImage: "rectangle.stack") }.accessibilityIdentifier("showPages")
            Spacer()
            Button { session.perform(.finish); tool = tool.isDrawing ? .select : .pen } label: {
                pressed(Image(systemName: tool.symbol), tool.isDrawing).font(.title3).frame(minWidth: 44, minHeight: 38)
            }.accessibilityLabel(tool.isDrawing ? "Voltar à seleção" : "Desenhar").accessibilityAddTraits(tool.isDrawing ? .isSelected : [])
            Spacer()
            Button { showTools = true } label: { Label("Ferramentas", systemImage: "slider.horizontal.3") }.accessibilityIdentifier("showTools")
        }.font(.subheadline).padding(.horizontal, 16).frame(height: 50).background(.bar)
    }
}

private struct PageThumbnail: View {
    let model: AppModel
    let document: CanvasDocument
    @State private var preview: UIImage?
    var body: some View {
        Group {
            if let preview { Image(uiImage: preview).resizable().scaledToFit() }
            else { Color.white }
        }.task(id: document.revision) {
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            preview = model.pagePreview(document)
        }
    }
}

/// A video picked from the gallery, copied to a temporary file (videos can be large: no Data).
struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in SentTransferredFile(movie.url) } importing: { received in
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedMovie(url: copy)
        }
    }
}

/// Tiles in rows of equal width, as many per row as `columns`; each row as tall as its tallest tile.
struct TileGrid: Layout {
    var columns: Int
    var spacing: CGFloat

    private func width(_ proposal: ProposedViewSize) -> CGFloat {
        let total = proposal.width ?? CGFloat(columns) * 72
        return max(1, (total - spacing * CGFloat(columns - 1)) / CGFloat(columns))
    }
    private func rows(_ subviews: Subviews, width: CGFloat) -> [CGFloat] {
        stride(from: 0, to: subviews.count, by: columns).map { start in
            subviews[start..<min(subviews.count, start + columns)].map { $0.sizeThatFits(.init(width: width, height: nil)).height }.max() ?? 0
        }
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = width(proposal), heights = rows(subviews, width: w)
        return CGSize(width: proposal.width ?? w * CGFloat(columns) + spacing * CGFloat(columns - 1),
                      height: heights.reduce(0, +) + spacing * CGFloat(max(0, heights.count - 1)))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let w = width(ProposedViewSize(width: bounds.width, height: nil)), heights = rows(subviews, width: w)
        var y = bounds.minY
        for (row, height) in heights.enumerated() {
            for column in 0..<columns {
                let index = row * columns + column
                guard index < subviews.count else { break }
                subviews[index].place(at: CGPoint(x: bounds.minX + CGFloat(column) * (w + spacing), y: y), proposal: .init(width: w, height: height))
            }
            y += height + spacing
        }
    }
}

