import SwiftUI

struct AssistantPanel: View {
    let pane: TerminalPane
    let close: () -> Void
    @Bindable private var preferences = Preferences.shared
    @State private var question = ""
    @State private var hasKey = ClaudeClient.hasKey
    @FocusState private var focused: Bool
    @Environment(\.chrome) private var chrome

    private var assistant: Assistant { pane.assistant }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                Text("Assistant").font(.system(size: 12, weight: .semibold))
                Spacer()
                IconButton(symbol: "square.and.pencil", help: "Nouvelle conversation", size: 24) { assistant.clear() }.disabled(assistant.isAnswering)
                IconButton(symbol: "xmark", help: "Fermer (⌘J)", size: 24, action: close)
            }
            .padding(.leading, 14).padding(.trailing, 6).frame(height: 36)
            if hasKey {
                conversation
                composer
            } else {
                ClaudeKeyForm { hasKey = true; focused = true }.padding(16)
                Spacer()
            }
        }
        .background(chrome.sidebar)
        .onAppear { focused = true }
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if assistant.messages.isEmpty { suggestions }
                    ForEach(assistant.messages) { message in
                        if message.isUser {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(message.text).textSelection(.enabled)
                                if message.includesScreen { Label("Écran joint", systemImage: "text.viewfinder").font(.system(size: 10.5)).foregroundStyle(chrome.dim) }
                            }
                            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .background(chrome.raised, in: .rect(cornerRadius: 8))
                        } else if message.text.isEmpty {
                            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Claude réfléchit").foregroundStyle(chrome.dim) }
                        } else {
                            Answer(text: message.text) { pane.insertSuggestion($0) }
                        }
                    }
                    if let error = assistant.error { Text(error).foregroundStyle(chrome.red).textSelection(.enabled) }
                    Color.clear.frame(height: 1).id("fin")
                }
                .padding(14)
            }
            .onChange(of: assistant.messages.last?.text) { proxy.scrollTo("fin", anchor: .bottom) }
        }
    }

    private var suggestions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Posez une question sur ce terminal. Vous relisez et lancez vous-même chaque commande.").foregroundStyle(chrome.dim)
            Button("Expliquer l'écran") { assistant.ask("Explique ce que montre l'écran et, s'il y a une erreur, comment la corriger.", screen: pane.screenText) }
                .help("Envoie à Anthropic le texte visible dans le terminal")
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Votre question", text: $question, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(1...6).focused($focused)
                .onSubmit(send)
            HStack {
                Toggle("Joindre l'écran", isOn: $preferences.assistantSendsScreen)
                    .toggleStyle(.checkbox).font(.system(size: 11)).foregroundStyle(chrome.dim)
                    .help("Envoie à Anthropic le texte visible dans le terminal. Vérifiez qu'il ne contient pas de secret.")
                Spacer()
                if assistant.isAnswering { Button("Arrêter") { assistant.stop() } } else {
                    Button("Envoyer", action: send).buttonStyle(.borderedProminent).disabled(question.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .controlSize(.small)
        }
        .padding(12)
        .overlay(alignment: .top) { Rectangle().fill(chrome.line).frame(height: 1) }
    }

    private func send() {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !assistant.isAnswering else { return }
        assistant.ask(text, screen: preferences.assistantSendsScreen ? pane.screenText : nil)
        question = ""
    }
}

/// Réponse découpée en texte et en blocs de code, chacun avec son bouton Insérer.
struct Answer: View {
    enum Part: Equatable { case prose(String), code(String) }

    let text: String
    let insert: (String) -> Void
    @Environment(\.chrome) private var chrome

    static func parts(_ text: String) -> [Part] {
        var parts: [Part] = []
        var (lines, inCode) = ([Substring](), false)
        func flush() {
            let body = lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !body.isEmpty { parts.append(inCode ? .code(body) : .prose(body)) }
            lines = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                flush()
                inCode.toggle()
            } else { lines.append(line) }
        }
        flush()
        return parts
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(Self.parts(text).enumerated()), id: \.offset) { _, part in
                switch part {
                case .prose(let text):
                    Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text))
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                case .code(let code):
                    VStack(alignment: .leading, spacing: 8) {
                        Text(code).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button("Insérer") { insert(code) }.help("Place la commande dans le terminal sans la lancer")
                            Button("Copier") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(code, forType: .string) }
                        }
                        .controlSize(.small)
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(chrome.background, in: .rect(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(chrome.line))
                }
            }
        }
    }
}

struct ClaudeKeyForm: View {
    let saved: () -> Void
    @State private var key = ""
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("L'assistant utilise l'API Claude avec votre propre clé. Anthropic vous facture l'usage.")
            Link("Créer une clé dans la console Anthropic", destination: URL(string: "https://platform.claude.com/settings/keys")!)
            SecureField("Clé API", text: $key).textFieldStyle(.roundedBorder).onSubmit(save)
            Button("Enregistrer dans le Trousseau", action: save).disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
            if failed { Text("Le Trousseau a refusé la clé.").foregroundStyle(.red) }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func save() {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        failed = !Secrets.write(ClaudeClient.account, value)
        if !failed { key = ""; saved() }
    }
}
