import SwiftUI
import UniformTypeIdentifiers
import GotItPDF
import GotItVault

/// What the window shows: the library, or the lock screen while the vault is locked; covered while the
/// app is not in front (the app switcher) and while the library goes into the vault or out of it.
struct RootView: View {
    @Bindable var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(ScreenCapture.settingKey) private var hideFromCapture = false
    @State private var captured = ScreenCapture.isCaptured

    var body: some View {
        ZStack {
            if model.isLocked { LockScreen(model: model) } else { AppScreen(model: model) }
            if let work = model.vaultWork {
                VaultCover { ProgressView(); Text(work).multilineTextAlignment(.center) }
            } else if model.vault != nil, !model.isLocked, scenePhase != .active || model.lockingSoon {
                VaultCover { Image(systemName: "lock.fill").font(.largeTitle); Text("Got It!").font(.title2.weight(.semibold)) }
            } else if hideFromCapture, captured {
                // The screen is being recorded, mirrored or shared (AirPlay, a video call, QuickTime).
                VaultCover {
                    Image(systemName: "eye.slash").font(.largeTitle)
                    Text("O Got It! fica escondido enquanto a tela é gravada ou espelhada.")
                }
            }
        }
        .task { await model.start() }
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)) { _ in captured = ScreenCapture.isCaptured }
        .onChange(of: scenePhase) { _, _ in captured = ScreenCapture.isCaptured }
    }
}

/// Covers everything: nothing of the notes shows in the app switcher or while the vault works.
struct VaultCover<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ZStack {
            Rectangle().fill(.background).ignoresSafeArea()
            VStack(spacing: 16) { content }.padding(32).foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("vaultCover")
    }
}

/// The vault is locked: the password (or Face ID, or the recovery key) before any note is read.
struct LockScreen: View {
    @Bindable var model: AppModel
    @State private var password = ""
    @State private var failure: String?
    @State private var working = false
    @State private var recovering = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "lock.shield").font(.system(size: 56)).foregroundStyle(.tint)
            Text("Got It!").font(.largeTitle.weight(.bold))
            Text("Os documentos e as notas estão no cofre. Digite a senha para abrir.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            VStack(spacing: 12) {
                SecureField("Senha do cofre", text: $password)
                    .textContentType(.password)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .submitLabel(.go)
                    .onSubmit(unlock)
                    .accessibilityIdentifier("vaultPassword")
                if let failure { Text(failure).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("vaultFailure") }
                Button(action: unlock) {
                    if working { ProgressView().frame(maxWidth: .infinity) } else { Text("Destrancar").frame(maxWidth: .infinity) }
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(password.isEmpty || working)
                .accessibilityIdentifier("vaultUnlock")
                if model.biometricsOn {
                    Button("Usar o \(BiometricKey.name)", systemImage: "faceid") { biometrics() }.disabled(working)
                }
                Button("Usar a chave de recuperação") { recovering = true }.font(.footnote).disabled(working)
            }
            .frame(maxWidth: 360)
            Spacer()
        }
        .padding(24)
        .onAppear { if model.biometricsOn { biometrics() } else { focused = true } }
        .sheet(isPresented: $recovering) { RecoveryUnlockSheet(model: model) }
    }

    private func unlock() {
        guard !password.isEmpty, !working else { return }
        working = true; failure = nil
        let typed = password
        Task {
            failure = await model.unlock(password: typed)
            working = false
            password = ""
            if failure != nil { focused = true }
        }
    }

    private func biometrics() {
        guard !working else { return }
        working = true; failure = nil
        Task {
            let result = await model.unlockWithBiometrics()
            working = false
            if let result, !result.isEmpty { failure = result }
            if result != nil { focused = true }
        }
    }
}

/// The password was forgotten: the recovery key opens the vault, then a new password is required.
struct RecoveryUnlockSheet: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var failure: String?
    @State private var working = false
    @State private var needsPassword = false

    var body: some View {
        NavigationStack {
            if needsPassword {
                VaultPasswordForm(title: "Senha nova", action: "Salvar e abrir",
                                  intro: "O cofre foi destrancado com a chave de recuperação. Crie uma senha nova.") { password in
                    let result = await model.openAfterRecovery(newPassword: password)
                    if result == nil { dismiss() }
                    return result
                }
                .interactiveDismissDisabled()
            } else {
                Form {
                    Section {
                        Text("Digite a chave de recuperação que o Got It! mostrou quando o cofre foi ligado (36 letras e números, em grupos de 4).")
                            .font(.footnote).foregroundStyle(.secondary)
                        TextField("XXXX-XXXX-…", text: $code, axis: .vertical)
                            .font(.body.monospaced())
                            .textInputAutocapitalization(.characters).autocorrectionDisabled()
                            .accessibilityIdentifier("recoveryCode")
                        if let failure { Text(failure).font(.footnote).foregroundStyle(.red) }
                    }
                }
                .navigationTitle("Chave de recuperação")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Destrancar") {
                            working = true
                            Task {
                                failure = await model.unlock(recovery: code)
                                working = false
                                if failure == nil { code = ""; needsPassword = true }
                            }
                        }.disabled(code.isEmpty || working)
                    }
                }
            }
        }
    }
}

/// A new password for the vault, twice, with the same rules as Got It! for Windows and Prumo PDF
/// (12 or more characters, letters, no long sequences). No generator and no copy.
struct VaultPasswordForm: View {
    let title: String
    let action: String
    var intro: String? = nil
    /// Returns what to tell, or nil when done.
    let save: (String) async -> String?
    @State private var pw1 = ""
    @State private var pw2 = ""
    @State private var reveal = false
    @State private var failure: String?
    @State private var working = false

    private var problem: String? {
        if pw1.isEmpty { return nil }
        if let reason = PDFPassword.problem(pw1) { return reason }
        if !pw2.isEmpty && pw1 != pw2 { return "As senhas não são iguais." }
        return nil
    }
    private var ready: Bool { !pw1.isEmpty && pw1 == pw2 && PDFPassword.problem(pw1) == nil && !working }

    var body: some View {
        Form {
            Section {
                if let intro { Text(intro).font(.footnote).foregroundStyle(.secondary) }
                NoCopyPasswordField(placeholder: "Senha (12 ou mais caracteres)", text: $pw1, revealed: reveal, identifier: "vaultNew1")
                NoCopyPasswordField(placeholder: "Repita a senha", text: $pw2, revealed: reveal, identifier: "vaultNew2") { run() }
                Toggle("Mostrar a senha", isOn: $reveal)
                Text(PDFPassword.strength(pw1).text).font(.footnote.weight(.semibold))
                if let problem { Text(problem).font(.footnote).foregroundStyle(.red) }
                if let failure { Text(failure).font(.footnote).foregroundStyle(.red) }
            }
            Section {
                Text("Guarde a senha num gerenciador de senhas. Sem a senha e sem a chave de recuperação, ninguém abre os documentos e as notas, nem a Color Software.")
                    .font(.footnote).foregroundStyle(.orange)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if working { ProgressView() } else { Button(action) { run() }.disabled(!ready).accessibilityIdentifier("vaultSavePassword") }
            }
        }
    }

    private func run() {
        guard ready else { return }
        working = true; failure = nil
        let password = pw1
        Task {
            failure = await save(password)
            working = false
            if failure == nil { pw1 = ""; pw2 = "" }
        }
    }
}

/// Shows the recovery key once; closes only after "Guardei a chave…".
struct RecoveryKeySheet: View {
    let code: String
    let onDone: () -> Void
    @State private var kept = false
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Se você esquecer a senha, esta chave é o único jeito de abrir os documentos e as notas. Nem a Color Software consegue recuperá-los. Anote num papel ou guarde num lugar fora deste aparelho (o gerenciador de senhas, por exemplo).")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text(code)
                        .font(.title3.monospaced().weight(.bold))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .accessibilityIdentifier("recoveryKey")
                    Button(copied ? "Copiada (some da área de transferência em 1 minuto)" : "Copiar", systemImage: "doc.on.doc") {
                        // Only on this device (not to the Mac or iPad nearby) and for one minute.
                        UIPasteboard.general.setItems([[UTType.plainText.identifier: code]],
                                                      options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)])
                        copied = true
                    }
                    ShareLink(item: "Chave de recuperação do cofre do Got It!\n\n\(code)\n") {
                        Label("Salvar ou enviar para o gerenciador de senhas…", systemImage: "square.and.arrow.up")
                    }
                }
                Section {
                    Toggle("Guardei a chave de recuperação num lugar seguro", isOn: $kept).accessibilityIdentifier("recoveryKept")
                }
            }
            .navigationTitle("Chave de recuperação")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Continuar") { onDone() }.disabled(!kept).accessibilityIdentifier("recoveryContinue") }
            }
        }
        .interactiveDismissDisabled()
    }
}

/// Ajustes › Cofre.
struct VaultSettingsView: View {
    @Bindable var model: AppModel
    @State private var enabling = false
    @State private var changing = false
    @State private var disabling = false
    @State private var recoveryCode: String?
    @State private var askNewRecovery = false
    @State private var delay = VaultLockSettings.delayMinutes
    @State private var biometrics = false
    @State private var failure: String?

    var body: some View {
        Form {
            if model.vault == nil {
                Section {
                    Text("Com o cofre ligado, os documentos, as notas, as pastas, as mídias e as miniaturas ficam cifrados neste aparelho (AES-256), com a mesma senha e o mesmo formato do Got It! para Windows. Sem a senha (ou a chave de recuperação), ninguém os lê, nem com o aparelho em mãos.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Ligar o cofre…", systemImage: "lock.shield") { enabling = true }.accessibilityIdentifier("enableVault")
                }
            } else {
                Section {
                    LabeledContent("Cofre", value: "Ligado")
                    if BiometricKey.isAvailable || biometrics {
                        Toggle("Destrancar com \(BiometricKey.name)", isOn: $biometrics)
                            .onChange(of: biometrics) { _, on in
                                guard on != model.biometricsOn else { return }
                                do { try model.setBiometrics(on) } catch { failure = error.localizedDescription; biometrics = model.biometricsOn }
                            }
                    }
                    Picker("Trancar", selection: $delay) {
                        ForEach(VaultLockSettings.options, id: \.minutes) { option in Text(option.title).tag(option.minutes) }
                    }
                    .onChange(of: delay) { _, minutes in VaultLockSettings.delayMinutes = minutes }
                    Button("Trancar agora", systemImage: "lock") { Task { await model.lockVault() } }
                } footer: {
                    Text("Trancado, o Got It! fecha o documento e esquece as chaves, os títulos, as imagens e o índice de busca até a senha ser digitada de novo.")
                }
                PrumoExchangeSection(model: model)
                Section {
                    Button("Trocar a senha…") { changing = true }
                    Button("Nova chave de recuperação…") { askNewRecovery = true }
                }
                Section {
                    Button("Desligar o cofre…", role: .destructive) { disabling = true }
                } footer: {
                    Text("Os documentos e as notas voltam a ficar sem cifra neste aparelho (protegidos só pelo bloqueio do aparelho).")
                }
            }
            if let failure { Section { Text(failure).foregroundStyle(.red) } }
        }
        .navigationTitle("Cofre")
        .onAppear { biometrics = model.biometricsOn }
        .sheet(isPresented: $enabling) {
            NavigationStack {
                VaultPasswordForm(title: "Ligar o cofre", action: "Ligar",
                                  intro: "Escolha a senha do cofre. Ela será pedida ao abrir o Got It! e depois de ele ficar fora da tela pelo tempo escolhido.") { password in
                    do {
                        let code = try await model.enableVault(password: password)
                        enabling = false
                        recoveryCode = code
                        return nil
                    } catch { return error.localizedDescription }
                }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { enabling = false } } }
            }
        }
        .sheet(isPresented: $changing) {
            NavigationStack {
                VaultPasswordForm(title: "Trocar a senha", action: "Salvar") { password in
                    do { try await model.changeVaultPassword(password); changing = false; return nil }
                    catch { return error.localizedDescription }
                }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { changing = false } } }
            }
        }
        .sheet(isPresented: $disabling) { DisableVaultSheet(model: model) }
        .sheet(item: Binding(get: { recoveryCode.map(RecoveryCode.init) }, set: { recoveryCode = $0?.code })) { item in
            RecoveryKeySheet(code: item.code) { recoveryCode = nil }
        }
        .confirmationDialog("Gerar uma nova chave de recuperação? A chave anterior deixa de valer.", isPresented: $askNewRecovery, titleVisibility: .visible) {
            Button("Gerar nova chave") {
                do { recoveryCode = try model.newRecoveryKey() } catch { failure = error.localizedDescription }
            }
        }
    }

    private struct RecoveryCode: Identifiable { let code: String; var id: String { code } }
}

/// Turning the vault off asks for the password again.
struct DisableVaultSheet: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var failure: String?
    @State private var working = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Os documentos, as notas e as mídias saem do cofre e ficam sem cifra neste aparelho. O cofre é apagado: a senha e a chave de recuperação deixam de valer.")
                        .font(.footnote).foregroundStyle(.secondary)
                    SecureField("Senha do cofre", text: $password).textContentType(.password)
                    if let failure { Text(failure).font(.footnote).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Desligar o cofre")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Desligar", role: .destructive) {
                        working = true
                        let typed = password
                        Task {
                            do { try await model.disableVault(password: typed); dismiss() }
                            catch { failure = error.localizedDescription }
                            working = false; password = ""
                        }
                    }.disabled(password.isEmpty || working)
                }
            }
        }
    }
}

/// Ajustes › Cofre › Prumo PDF: connecting the two vaults for encrypted sending (Envelope Color v1).
struct PrumoExchangeSection: View {
    @Bindable var model: AppModel
    @State private var picking = false
    @State private var confirming: (code: String, card: ColorEnvelope.Card)?
    @State private var note: String?
    @State private var askDisconnect = false
    private var exchange: AppExchange { model.exchange }

    var body: some View {
        Section {
            LabeledContent("Pasta de troca", value: exchange.folderTitle ?? "Não escolhida")
            Button(exchange.folderTitle == nil ? "Escolher a pasta de troca…" : "Trocar a pasta de troca…", systemImage: "folder") { picking = true }
            if let partner = exchange.partner {
                LabeledContent("Prumo PDF", value: "Conectado (\(partner.card.vaultID.prefix(8)))")
                Button("Desconectar do Prumo PDF", role: .destructive) { askDisconnect = true }
            } else {
                Button("Conectar ao Prumo PDF…", systemImage: "link") { connect() }.accessibilityIdentifier("connectPrumo")
            }
            if !exchange.waiting.isEmpty {
                Button("Receber \(exchange.waiting.count == 1 ? "1 envio" : "\(exchange.waiting.count) envios") do Prumo PDF", systemImage: "tray.and.arrow.down") {
                    let urls = exchange.waiting
                    Task { for url in urls { await exchange.opened(url) } }
                }
            }
            if let note { Text(note).font(.footnote).foregroundStyle(.secondary) }
        } header: {
            Text("Envios cifrados com o Prumo PDF")
        } footer: {
            Text("Com os dois cofres conectados, os documentos mandados ao Prumo PDF saem cifrados para o cofre dele (.prumoenv), e os que ele manda (.gotitenv) entram direto no cofre do Got It!. A pasta de troca guarda só os cartões de conexão (chaves públicas) e os envios cifrados; use a mesma pasta nos dois apps (por exemplo, no iCloud Drive).")
        }
        .onAppear { exchange.refresh() }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            do { try exchange.choose(url); note = nil } catch { note = "Não foi possível guardar o acesso a esta pasta. \(error.localizedDescription)" }
        }
        .alert("Conectar ao Prumo PDF?", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } })) {
            Button("Cancelar", role: .cancel) { }
            Button("O código é igual") {
                guard let card = confirming?.card else { return }
                do { try exchange.connect(card); note = "Prumo PDF conectado: os documentos mandados a ele saem cifrados." }
                catch { note = error.localizedDescription }
            }
        } message: {
            Text("Confira se o Prumo PDF mostra exatamente este código:\n\n\(confirming?.code ?? "")\n\nSe o código for diferente, não conecte: alguém pode ter trocado o cartão de conexão.")
        }
        .confirmationDialog("Desconectar do Prumo PDF? Os documentos mandados a ele deixam de sair cifrados.", isPresented: $askDisconnect, titleVisibility: .visible) {
            Button("Desconectar", role: .destructive) {
                do { try exchange.disconnect() } catch { note = error.localizedDescription }
            }
        }
    }

    private func connect() {
        do {
            switch try exchange.prepareConnection() {
            case .needsVault: note = "Ligue o cofre do Got It! primeiro. Os envios cifrados usam o cofre dos dois apps."
            case .needsFolder: note = "Escolha a pasta de troca primeiro (a mesma que o Prumo PDF usa)."
            case .waitingForPrumo:
                note = "O cartão do Got It! está na pasta de troca. No Prumo PDF, ligue o cofre e escolha Conectar ao Got It! com a mesma pasta. Depois volte aqui e toque em Conectar ao Prumo PDF de novo."
            case .confirm(let code, let card): confirming = (code, card)
            }
        } catch { note = "Não foi possível gravar na pasta de troca: \(error.localizedDescription)" }
    }
}

/// "Esconder o Got It! em gravações e espelhamento de tela" (as "Esconder em capturas" on Windows).
/// iOS has no public way to keep a window out of screenshots (Apple, Developer Forums, thread 824922): what it
/// tells is whether the screen is being recorded, mirrored or shared, and then the app covers itself.
enum ScreenCapture {
    static let settingKey = "esconderEmCapturas"
    @MainActor static var isCaptured: Bool {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.contains { $0.screen.isCaptured }
    }
}
