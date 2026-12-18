import SwiftUI
import UniformTypeIdentifiers
import GotItCloud

/// Ajustes › Nuvem: the folder shared with Got It! for Windows and the other iPhones and iPads.
struct CloudSettingsView: View {
    @Bindable var model: AppModel
    @State private var picking = false
    @State private var adopting = false
    @State private var askStop = false

    private var cloud: AppCloud { model.cloud }

    var body: some View {
        Form {
            Section {
                Text("Os documentos, as notas, as pastas e as mídias ficam também numa pasta “Got It” na nuvem que você escolher. Escolha o iCloud Drive para usar com outros iPhones, iPads e Macs e, com o iCloud para Windows, com o Got It! no computador. Pode ser também a pasta de outra nuvem que apareça no app Arquivos (OneDrive, Google Drive, Dropbox).")
                    .font(.footnote).foregroundStyle(.secondary)
                if let name = cloud.folderName {
                    LabeledContent("Pasta", value: "\(name) › \(CloudSync.folderName)")
                    LabeledContent("Situação", value: cloud.statusText)
                    Button("Sincronizar agora", systemImage: "arrow.triangle.2.circlepath") { Task { await cloud.sync() } }
                        .disabled(cloud.busy)
                        .accessibilityIdentifier("cloudSyncNow")
                    Button("Escolher outra pasta…", systemImage: "folder") { picking = true }
                } else {
                    Button("Escolher a pasta na nuvem…", systemImage: "icloud") { picking = true }
                        .accessibilityIdentifier("cloudChoose")
                }
            } footer: {
                Text("No Windows, escolha em Ajustes › Nuvem a mesma pasta (no iCloud Drive: a pasta iCloud Drive do computador). O Got It! sincroniza ao abrir, a cada minuto com o app na tela e ao sair dele.")
            }

            if let result = cloud.lastResult, cloud.failure == nil {
                Section("Última sincronização") {
                    LabeledContent("Enviados", value: "\(result.sent)")
                    LabeledContent("Recebidos", value: "\(result.received)")
                    if result.conflicts > 0 { LabeledContent("Cópias em conflito", value: "\(result.conflicts)") }
                    if result.waiting > 0 {
                        LabeledContent("Documentos ainda baixando", value: "\(result.waiting)")
                    }
                    if result.mediaWaiting > 0 {
                        LabeledContent("Mídias ainda baixando", value: "\(result.mediaWaiting)")
                    }
                }
            }

            if let failure = cloud.failure {
                Section {
                    Text(failure).foregroundStyle(.red)
                    if cloud.needsVault {
                        Button("Ligar aqui o cofre da nuvem…", systemImage: "lock.shield") { adopting = true }
                            .accessibilityIdentifier("cloudAdoptVault")
                    }
                }
            }

            if model.vault != nil, cloud.isOn {
                Section {
                    Text("Com o cofre ligado, tudo vai para a nuvem cifrado (AES-256): o provedor da nuvem não lê os documentos, as notas, os nomes das pastas nem as mídias. O arquivo do cofre também vai para a pasta, protegido pela senha do cofre.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }

            if cloud.isOn {
                Section {
                    Button("Parar de sincronizar", role: .destructive) { askStop = true }
                } footer: {
                    Text("Nada é apagado: os documentos ficam neste aparelho e na nuvem.")
                }
            }
        }
        .navigationTitle("Nuvem")
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { Task { await cloud.choose(url) } }
        }
        .confirmationDialog("Parar de sincronizar com a nuvem?", isPresented: $askStop, titleVisibility: .visible) {
            Button("Parar", role: .destructive) { cloud.stop() }
        }
        .sheet(isPresented: $adopting) { AdoptCloudVaultSheet(cloud: cloud) }
    }
}

/// The cloud folder is sealed by the vault of another device: its password turns the same vault on here.
struct AdoptCloudVaultSheet: View {
    let cloud: AppCloud
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var failure: String?
    @State private var working = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Os documentos desta pasta estão no cofre de outro aparelho. Digite a senha desse cofre: o mesmo cofre é ligado aqui, e os documentos e as notas deste aparelho também passam para ele. A chave de recuperação é a mesma do outro aparelho.")
                        .font(.footnote).foregroundStyle(.secondary)
                    SecureField("Senha do cofre", text: $password).textContentType(.password)
                        .accessibilityIdentifier("cloudVaultPassword")
                    if let failure { Text(failure).font(.footnote).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Cofre da nuvem")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working { ProgressView() } else {
                        Button("Ligar") {
                            working = true
                            let typed = password
                            Task {
                                failure = await cloud.adoptVault(password: typed)
                                working = false; password = ""
                                if failure == nil { dismiss() }
                            }
                        }.disabled(password.isEmpty)
                    }
                }
            }
        }
    }
}
