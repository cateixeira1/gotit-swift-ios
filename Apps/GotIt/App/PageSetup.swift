import SwiftUI
import UniformTypeIdentifiers
import GotItDomain

/// Header, footer and page numbers of a note (the same on every page).
struct PageSetupView: View {
    enum Focus: Hashable, Identifiable { case bands, numbers; var id: Self { self } }
    @Bindable var model: AppModel
    @State var settings: CanvasSettings
    /// The settings as the sheet opened (to know whether a strip was the default one).
    private let settingsAtOpen: CanvasSettings
    let focus: Focus
    @Environment(\.dismiss) private var dismiss
    @State private var assets: [Asset] = []
    @State private var picking: Band?
    @State private var browsing: Band?
    /// "Usar em todo documento novo", per strip: on when the note's strip is the default one.
    @State private var makeDefault: [Band: Bool] = [:]
    private enum Band: Identifiable { case header, footer; var id: Self { self } }

    init(model: AppModel, settings: CanvasSettings, focus: Focus) {
        self._model = Bindable(model)
        self._settings = State(initialValue: settings)
        self.settingsAtOpen = settings
        self.focus = focus
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
                Form {
                    bandSection("Cabeçalho", band: $settings.header, which: .header)
                    bandSection("Rodapé", band: $settings.footer, which: .footer)
                    Section {
                        Toggle("Numerar páginas", isOn: Binding(get: { settings.pageNumbers != nil },
                                                                set: { settings.pageNumbers = $0 ? (settings.pageNumbers ?? PageNumbering()) : nil }))
                            .accessibilityIdentifier("numberPagesToggle")
                        if settings.pageNumbers != nil {
                            Picker("Onde", selection: numbers(\.place)) { Text("Rodapé").tag(PageNumbering.Place.footer); Text("Cabeçalho").tag(PageNumbering.Place.header) }
                            Picker("Alinhamento", selection: numbers(\.alignment)) { alignmentOptions }
                                .pickerStyle(.segmented)
                            Picker("Formato", selection: numbers(\.format)) {
                                Text("1").tag(PageNumbering.Format.number)
                                Text("Página 1 de N").tag(PageNumbering.Format.pageOfTotal)
                                Text("– 1 –").tag(PageNumbering.Format.dashes)
                            }
                            // Smaller or larger number (the same on every page), one point at a time.
                            Stepper(value: Binding(get: { settings.pageNumbers?.fontSize ?? PageNumbering.defaultSize },
                                                   set: { size in var n = settings.pageNumbers ?? PageNumbering(); n.size = size; settings.pageNumbers = n }),
                                    in: PageNumbering.sizes, step: 1) {
                                HStack {
                                    Text("Tamanho do número")
                                    Spacer()
                                    Text("\(Int(settings.pageNumbers?.fontSize ?? PageNumbering.defaultSize)) pt").monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("pageNumberSize")
                            Stepper("Começar em \(settings.pageNumbers?.startAt ?? 1)", value: numbers(\.startAt), in: 0...9999)
                            Toggle("Sem número na primeira página", isOn: numbers(\.skipFirstPage))
                        }
                    } header: { Text("Números de página") }
                    .id(Focus.numbers)
                }
                .onAppear { if focus == .numbers { reader.scrollTo(Focus.numbers, anchor: .top) } }
            }
            .navigationTitle("Cabeçalho e rodapé")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Aplicar") {
                        model.applyPageLayout(settings, assets: assets)
                        applyDefaults()
                        dismiss()
                    }.accessibilityIdentifier("applyPageSetup")
                }
            }
            .fileImporter(isPresented: Binding(get: { picking != nil }, set: { if !$0 { picking = nil } }), allowedContentTypes: [.image, .pdf]) { result in
                guard let which = picking else { return }
                picking = nil
                do {
                    let url = try result.get()
                    let asset = try model.bandAsset(from: url)
                    assets.append(asset)
                    // Kept in the gallery, to be chosen again in other documents.
                    model.keepInBandGallery(asset, name: url.deletingPathExtension().lastPathComponent)
                    switch which {
                    case .header: settings.header?.image = asset.hash
                    case .footer: settings.footer?.image = asset.hash
                    }
                } catch DocumentError.invalid(let reason) { model.error = reason }
                catch { model.error = error.localizedDescription }
            }
            .sheet(item: $browsing) { which in
                BandGalleryView(model: model) { item in
                    assets.append(item.asset)
                    switch which {
                    case .header: settings.header?.image = item.asset.hash
                    case .footer: settings.footer?.image = item.asset.hash
                    }
                }
            }
            .onAppear {
                if makeDefault.isEmpty {
                    makeDefault = [.header: isDefault(settings.header, model.bandLibrary.header),
                                   .footer: isDefault(settings.footer, model.bandLibrary.footer)]
                }
            }
        }
    }

    private func isDefault(_ band: PageBand?, _ standard: PageBand?) -> Bool { band != nil && band == standard }

    /// Marked: the strip as it is now becomes the default. Unmarked where it was the default: no default.
    private func applyDefaults() {
        let library = model.bandLibrary
        var header = library.header, footer = library.footer
        let wasHeader = isDefault(settingsAtOpen.header, library.header)
        let wasFooter = isDefault(settingsAtOpen.footer, library.footer)
        if makeDefault[.header] == true { header = settings.header } else if wasHeader { header = nil }
        if makeDefault[.footer] == true { footer = settings.footer } else if wasFooter { footer = nil }
        guard header != library.header || footer != library.footer else { return }
        model.setDefaultBands(header: header, footer: footer)
    }

    @ViewBuilder private var alignmentOptions: some View {
        Image(systemName: "text.alignleft").tag(BandAlignment.leading)
        Image(systemName: "text.aligncenter").tag(BandAlignment.center)
        Image(systemName: "text.alignright").tag(BandAlignment.trailing)
    }

    private func numbers<T>(_ path: WritableKeyPath<PageNumbering, T>) -> Binding<T> {
        Binding(get: { (settings.pageNumbers ?? PageNumbering())[keyPath: path] },
                set: { var n = settings.pageNumbers ?? PageNumbering(); n[keyPath: path] = $0; settings.pageNumbers = n })
    }

    private func bandSection(_ title: String, band: Binding<PageBand?>, which: Band) -> some View {
        Section {
            Toggle("Usar \(title.lowercased())", isOn: Binding(get: { band.wrappedValue != nil }, set: { band.wrappedValue = $0 ? (band.wrappedValue ?? PageBand()) : nil }))
                .accessibilityIdentifier(which == .header ? "headerToggle" : "footerToggle")
            if let current = band.wrappedValue {
                VStack(alignment: .leading) {
                    Text("Altura: \((current.height * 2.54 / 72).formatted(.number.precision(.fractionLength(1)))) cm")
                    Slider(value: Binding(get: { current.height }, set: { band.wrappedValue?.height = $0 }),
                           in: PageMargins.centimeters(1)...PageMargins.centimeters(8), step: PageMargins.centimeters(0.1))
                }
                TextField("Texto (opcional)", text: Binding(get: { current.text }, set: { band.wrappedValue?.text = $0 }))
                Picker("Alinhamento", selection: Binding(get: { current.alignment }, set: { band.wrappedValue?.alignment = $0 })) { alignmentOptions }
                    .pickerStyle(.segmented)
                if let hash = current.image, let image = model.image(hash) {
                    Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 80).frame(maxWidth: .infinity)
                    Button("Escolher da galeria…") { browsing = which }
                    Button("Trocar arquivo…") { picking = which }
                    Button("Remover imagem", role: .destructive) { band.wrappedValue?.image = nil }
                } else {
                    Button("Escolher da galeria…") { browsing = which }
                        .accessibilityIdentifier(which == .header ? "headerGallery" : "footerGallery")
                    Button("Carregar imagem ou PDF…") { picking = which }
                }
                Toggle("Usar em todo documento novo", isOn: Binding(get: { makeDefault[which] ?? false }, set: { makeDefault[which] = $0 }))
                    .accessibilityIdentifier(which == .header ? "headerDefault" : "footerDefault")
            }
        } header: { Text(title) } footer: {
            if which == .footer { Text("O texto \(ItemWords(model.document).ofThe) fica fora do cabeçalho e do rodapé. Objetos podem entrar neles: uma linha tracejada mostra o limite enquanto você os move. A imagem carregada fica guardada na galeria; com “Usar em todo documento novo”, cada documento novo já abre com este cabeçalho ou rodapé.") }
        }
    }
}

/// Pictures kept for headers and footers (like Word's): choose one, keep another, rename or take
/// one out. Taking one out does not change the documents that already use it.
struct BandGalleryView: View {
    @Bindable var model: AppModel
    let onPick: (BandLibrary.Item) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    @State private var renaming: BandLibrary.Item?
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            Group {
                if model.bandLibrary.gallery.isEmpty {
                    ContentUnavailableView("Nenhuma imagem guardada", systemImage: "photo.on.rectangle",
                                           description: Text("Toque em + para guardar um PNG ou outra imagem de cabeçalho ou rodapé."))
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                            ForEach(model.bandLibrary.gallery) { item in
                                Button { onPick(item); dismiss() } label: {
                                    VStack(spacing: 6) {
                                        Group {
                                            if let image = model.image(item.asset.hash) {
                                                Image(uiImage: image).resizable().scaledToFit()
                                            } else { Image(systemName: "photo").foregroundStyle(.secondary) }
                                        }
                                        .frame(height: 70).frame(maxWidth: .infinity)
                                        .padding(6).background(.background, in: RoundedRectangle(cornerRadius: 8))
                                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
                                        Text(item.name).font(.caption).lineLimit(2).foregroundStyle(.primary)
                                    }
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("Renomear", systemImage: "pencil") { newName = item.name; renaming = item }
                                    Button("Tirar da galeria", systemImage: "trash", role: .destructive) { model.removeBandPicture(item.id) }
                                }
                            }
                        }
                        .padding()
                    }
                }
            }
            .navigationTitle("Galeria")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Fechar") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Guardar imagem", systemImage: "plus") { importing = true }.accessibilityIdentifier("bandGalleryAdd")
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.image, .pdf]) { result in
                do {
                    let url = try result.get()
                    let asset = try model.bandAsset(from: url)
                    model.keepInBandGallery(asset, name: url.deletingPathExtension().lastPathComponent)
                } catch DocumentError.invalid(let reason) { model.error = reason }
                catch { model.error = error.localizedDescription }
            }
            .alert("Renomear", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Nome", text: $newName)
                Button("Cancelar", role: .cancel) { renaming = nil }
                Button("Salvar") { if let item = renaming { model.renameBandPicture(item.id, to: newName) }; renaming = nil }
            }
        }
    }
}
