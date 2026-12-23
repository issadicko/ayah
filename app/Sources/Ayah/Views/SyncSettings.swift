import SwiftUI

struct SyncSettings: View {
    @Bindable var engine: SyncEngine
    @State private var passphrase = ""
    @State private var again = ""
    @State private var folder = SyncEngine.iCloudFolder

    var body: some View {
        Form {
            if engine.isEnabled { active } else { setup }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var active: some View {
        Section {
            LabeledContent("État") {
                switch engine.state {
                case .off, .working: ProgressView().controlSize(.small)
                case .done(let date): Text("À jour à \(date.formatted(date: .omitted, time: .standard))")
                case .failed(let message): Text(message).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            LabeledContent("Autres Macs", value: "\(engine.otherMacs)")
            LabeledContent("Dossier") { Text(engine.folder.map(SyncEngine.displayName) ?? "").textSelection(.enabled) }
            Toggle("Inclure les mots de passe des hôtes", isOn: $engine.includesPasswords)
        } footer: {
            Text("Activez aussi les mots de passe sur l'autre Mac pour les recevoir. Les fichiers de clés SSH ne sont jamais synchronisés.").footnote()
        }
        Section {
            Button("Synchroniser maintenant") { Task { await engine.sync() } }
            Button("Arrêter sur ce Mac", role: .destructive) { engine.disable() }
        } footer: { Text("Vos hôtes restent sur ce Mac et sur les autres.").footnote() }
    }

    @ViewBuilder private var setup: some View {
        Section {
            LabeledContent("Dossier") {
                HStack {
                    Text(folder.map(SyncEngine.displayName) ?? "Aucun").lineLimit(1).truncationMode(.middle)
                    Button("Choisir…", action: choose)
                }
            }
            SecureField("Phrase secrète", text: $passphrase, prompt: Text("12 caractères ou plus"))
            SecureField("Confirmation", text: $again, prompt: Text("La même phrase"))
            Button("Activer") {
                if let folder { engine.enable(folder: folder, passphrase: passphrase) }
                (passphrase, again) = ("", "")
            }
            .disabled(folder == nil || passphrase.count < SyncEngine.minimumPassphrase || passphrase != again)
        } footer: {
            Text(!again.isEmpty && passphrase != again
                ? "Les deux phrases diffèrent."
                : "Vos hôtes et snippets sont chiffrés sur ce Mac avant d'arriver dans le dossier. Tapez la même phrase, d'au moins \(SyncEngine.minimumPassphrase) caractères, sur chaque Mac. Ayah ne peut pas la retrouver.")
                .footnote()
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        (panel.canChooseDirectories, panel.canChooseFiles, panel.canCreateDirectories) = (true, false, true)
        if panel.runModal() == .OK { folder = panel.url }
    }
}

struct AssistantSettings: View {
    @Bindable private var preferences = Preferences.shared
    @State private var hasKey = Secrets.exists(ClaudeClient.account)

    var body: some View {
        Form {
            Section {
                if hasKey {
                    LabeledContent("Clé API") {
                        HStack {
                            Text("Enregistrée dans le Trousseau")
                            Button("Oublier") { Secrets.delete(ClaudeClient.account); hasKey = false }
                        }
                    }
                } else { ClaudeKeyForm { hasKey = true } }
                Picker("Modèle", selection: $preferences.assistantModel) {
                    Text("Claude Opus 5.6").tag("claude-opus-5-6")
                    Text("Claude Sonnet 5.6, moins cher").tag("claude-sonnet-5-6")
                }
            } footer: {
                Text("L'app envoie à Anthropic vos questions et, si vous le demandez, le texte visible du terminal. Elle n'envoie rien d'autre et ne lance aucune commande. Avec Claude Opus 5.6, Anthropic conserve les échanges 30 jours.").footnote()
            }
        }
        .formStyle(.grouped)
    }
}
