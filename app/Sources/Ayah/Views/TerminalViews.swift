import AyahCore
import GhosttyTerminal
import SwiftUI

struct SplitView: View {
    let node: SplitNode
    let tab: Tab
    let workspace: Workspace

    var body: some View {
        switch node {
        case .leaf(let pane):
            PaneView(pane: pane, isFocused: tab.panes.count > 1 && tab.focused === pane, isDimmed: tab.panes.count > 1 && tab.focused !== pane, workspace: workspace)
                .id(pane.id)
        case .split(let id, let axis, let first, let second):
            Divided(axis: axis) {
                SplitView(node: first, tab: tab, workspace: workspace)
            } second: {
                SplitView(node: second, tab: tab, workspace: workspace)
            }
            .id(id)
        }
    }
}

private struct Divided<A: View, B: View>: View {
    let axis: Axis
    @ViewBuilder let first: A
    @ViewBuilder let second: B
    @State private var fraction = 0.5
    @Environment(\.chrome) private var chrome

    var body: some View {
        GeometryReader { geometry in
            let horizontal = axis == .horizontal
            let total = (horizontal ? geometry.size.width : geometry.size.height) - 1
            let size = max(total * fraction, 0)
            let layout = horizontal ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                first.frame(width: horizontal ? size : nil, height: horizontal ? nil : size)
                Rectangle().fill(chrome.line)
                    .frame(width: horizontal ? 1 : nil, height: horizontal ? nil : 1)
                    .overlay {
                        Color.clear
                            .frame(width: horizontal ? 9 : nil, height: horizontal ? nil : 9)
                            .contentShape(.rect)
                            .onHover { $0 ? (horizontal ? NSCursor.resizeLeftRight : .resizeUpDown).push() : NSCursor.pop() }
                            .gesture(DragGesture(coordinateSpace: .named("split")).onChanged {
                                let position = horizontal ? $0.location.x : $0.location.y
                                fraction = min(max(position / total, 0.12), 0.88)
                            })
                            .onTapGesture(count: 2) { fraction = 0.5 }
                    }
                    .zIndex(1)
                second
            }
        }
        .coordinateSpace(.named("split"))
    }
}

/// Pose la vue du terminal, qui appartient au panneau : changer d'onglet ou
/// diviser l'écran ne recrée donc jamais le terminal ni son historique.
private struct TerminalHost: NSViewRepresentable {
    let pane: TerminalPane

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ container: NSView, context: Context) {
        guard pane.container.superview !== container else { return }
        pane.container.frame = container.bounds
        pane.container.autoresizingMask = [.width, .height]
        container.addSubview(pane.container)
        if context.environment.isFocusedPane { pane.focus() }
    }
}

private extension EnvironmentValues {
    @Entry var isFocusedPane = true
}

private struct PaneView: View {
    @Bindable var pane: TerminalPane
    let isFocused: Bool
    let isDimmed: Bool
    let workspace: Workspace
    @Environment(\.chrome) private var chrome

    var body: some View {
        TerminalHost(pane: pane)
            .environment(\.isFocusedPane, !isDimmed)
            .overlay { if isDimmed { chrome.background.opacity(0.35).allowsHitTesting(false) } }
            .overlay(alignment: .topTrailing) { if pane.isSearching { SearchBar(pane: pane) } }
            .overlay { overlay }
    }

    @ViewBuilder private var overlay: some View {
        if let question = pane.session.question {
            QuestionCard(question: question)
        } else {
            switch pane.state {
            case .running: EmptyView()
            case .starting: progress
            case .failed(let message): failure(message)
            case .ended(let code):
                Card {
                    Text(code < 0 ? "Le serveur a fermé ce terminal" : "Terminal terminé (code \(code))").font(.headline)
                    buttons("Relancer") { pane.start() }
                }
            }
        }
    }

    @ViewBuilder private var progress: some View {
        switch pane.session.state {
        case .connecting(let message):
            Card(width: 320) {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(message).lineLimit(2)
                    Spacer()
                    Button("Annuler") { workspace.close(pane) }
                }
            }
        case .waiting(let attempt, let until):
            Card {
                Text("Connexion perdue").font(.headline)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let seconds = Int(until.timeIntervalSince(context.date).rounded(.up))
                    Text(seconds > 0 ? "Essai \(attempt) dans \(seconds) s. Votre historique reste affiché." : "Essai \(attempt) en cours. Votre historique reste affiché.")
                        .foregroundStyle(chrome.dim)
                }
                HStack {
                    Spacer()
                    Button("Arrêter") { pane.session.stopReconnecting() }
                    Button("Réessayer maintenant") { pane.session.reconnectNow() }.buttonStyle(.borderedProminent)
                }
            }
        case .failed(let error): failure(error.text)
        case .idle where pane.session.connection == nil && !pane.session.isConnecting:
            Card {
                Text("Déconnecté").font(.headline)
                buttons("Reconnecter") { pane.start() }
            }
        default: EmptyView()
        }
    }

    @ViewBuilder private func failure(_ message: String) -> some View {
        if case .failed(.HostKeyChanged(let host, let port, let line, let fingerprint)) = pane.session.state {
            ChangedKeyCard(host: host, port: port, line: line, fingerprint: fingerprint, pane: pane, workspace: workspace)
        } else {
            Card {
                Text("Connexion impossible").font(.headline)
                Text(message).foregroundStyle(chrome.dim).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Modifier l'hôte") { workspace.editedHost = workspace.store.host(pane.hostID) }
                    Spacer()
                    Button("Fermer") { workspace.close(pane) }
                    Button("Réessayer") { pane.start() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    private func buttons(_ title: String, _ action: @escaping () -> Void) -> some View {
        HStack {
            Spacer()
            Button("Fermer") { workspace.close(pane) }
            Button(title, action: action).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
    }
}

private struct Card<Content: View>: View {
    var width: CGFloat = 430
    @ViewBuilder let content: Content
    @Environment(\.chrome) private var chrome

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(18)
            .frame(maxWidth: width, alignment: .leading)
            .background(chrome.raised, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(chrome.line))
            .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
            .padding(16)
    }
}

/// Clé modifiée : soit le serveur a été réinstallé, soit quelqu'un intercepte la connexion.
private struct ChangedKeyCard: View {
    let host: String
    let port: UInt16
    let line: UInt32
    let fingerprint: String
    let pane: TerminalPane
    let workspace: Workspace
    @State private var error: String?
    @State private var confirming = false
    @Environment(\.chrome) private var chrome

    var body: some View {
        Card(width: 480) {
            Label("La clé de \(host) a changé", systemImage: "exclamationmark.shield.fill").font(.headline).foregroundStyle(chrome.red)
            Text("Le serveur a peut-être été réinstallé. Quelqu'un peut aussi intercepter la connexion. Ayah a bloqué l'accès et n'a envoyé aucun mot de passe.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Empreinte reçue").foregroundStyle(chrome.dim)
                Text(fingerprint).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                Text("Ancienne clé : ligne \(line) de ~/.ssh/known_hosts").foregroundStyle(chrome.dim)
            }
            if let error { Text(error).foregroundStyle(chrome.red) }
            HStack {
                Button("Oublier l'ancienne clé…", role: .destructive) { confirming = true }
                Spacer()
                Button("Fermer") { workspace.close(pane) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .confirmationDialog("Oublier l'ancienne clé de \(host) ?", isPresented: $confirming) {
            Button("Oublier et reconnecter", role: .destructive) {
                do {
                    try forgetHostKey(host: host, port: port)
                    pane.start()
                } catch { self.error = error.text }
            }
        } message: {
            Text("Faites-le seulement si l'administrateur confirme le changement. Ayah vous montrera la nouvelle empreinte avant de se connecter.")
        }
    }
}

private struct QuestionView: View {
    let question: Question
    @State private var answers: [String] = []
    @State private var save = false
    @FocusState private var focus: Int?
    @Environment(\.chrome) private var chrome

    var body: some View {
        switch question {
        case .hostKey(let info, let reply):
            Text("Première connexion à \(info.host)").font(.headline)
            Text(info.knownWithOtherType
                ? "Ce serveur est connu, mais il présente une clé d'un autre type. Comparez l'empreinte avec celle de l'administrateur."
                : "Comparez l'empreinte avec celle donnée par l'administrateur ou l'hébergeur.")
                .foregroundStyle(info.knownWithOtherType ? chrome.yellow : chrome.dim)
                .fixedSize(horizontal: false, vertical: true)
            if let problem = info.certificateProblem {
                Text("Le certificat du serveur n'est pas valable : \(problem).").foregroundStyle(chrome.yellow).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(info.algorithm).foregroundStyle(chrome.dim)
                Text(info.fingerprint).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Refuser") { reply(false) }.keyboardShortcut(.cancelAction)
                Button("Faire confiance") { reply(true) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        case .prompt(let prompt, let reply):
            let submit = { reply(padded(prompt), save) }
            Text(title(prompt)).font(.headline)
            if !prompt.instructions.isEmpty { Text(prompt.instructions).foregroundStyle(chrome.dim) }
            if prompt.retry { Text("Réponse refusée. Réessayez.").foregroundStyle(chrome.red) }
            ForEach(Array(prompt.fields.enumerated()), id: \.offset) { index, field in
                let binding = Binding(get: { answers.indices.contains(index) ? answers[index] : "" }, set: { value in
                    while answers.count <= index { answers.append("") }
                    answers[index] = value
                })
                Group {
                    if field.echo { TextField(field.label, text: binding) } else { SecureField(field.label, text: binding) }
                }
                .textFieldStyle(.roundedBorder)
                .focused($focus, equals: index)
                .onSubmit { index + 1 < prompt.fields.count ? (focus = index + 1) : submit() }
            }
            .onAppear { focus = 0 }
            HStack {
                if prompt.kind != .challenge { Toggle("Enregistrer dans le Trousseau", isOn: $save) }
                Spacer()
                Button("Annuler") { reply(nil, false) }.keyboardShortcut(.cancelAction)
                Button("Continuer", action: submit).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
            .id(prompt.retry)
        }
    }

    private func padded(_ prompt: AuthPrompt) -> [String] {
        prompt.fields.indices.map { answers.indices.contains($0) ? answers[$0] : "" }
    }

    private func title(_ prompt: AuthPrompt) -> String {
        switch prompt.kind {
        case .password: "Mot de passe de \(prompt.user)@\(prompt.host)"
        case .passphrase: "Phrase secrète de \((prompt.keyPath as NSString?)?.lastPathComponent ?? "la clé")"
        case .challenge: prompt.title.isEmpty ? "\(prompt.host) demande une vérification" : prompt.title
        }
    }
}

private struct SearchBar: View {
    @Bindable var pane: TerminalPane
    @State private var text = ""
    @FocusState private var focused: Bool
    @Environment(\.chrome) private var chrome

    var body: some View {
        HStack(spacing: 4) {
            TextField("Rechercher", text: $text)
                .textFieldStyle(.plain).frame(width: 170).focused($focused)
                .onChange(of: text) { pane.search(text) }
                .onSubmit { pane.perform("navigate_search:next") }
                .onExitCommand { pane.endSearch() }
            if let total = pane.searchTotal, !text.isEmpty {
                Text(total == 0 ? "Aucun" : "\(pane.searchIndex.map { "\($0 + 1)/" } ?? "")\(total)")
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(chrome.dim)
            }
            IconButton(symbol: "chevron.up", help: "Résultat suivant, plus ancien (Entrée)", size: 22) { pane.perform("navigate_search:next") }
            IconButton(symbol: "chevron.down", help: "Résultat précédent, plus récent", size: 22) { pane.perform("navigate_search:previous") }
            IconButton(symbol: "xmark", help: "Fermer (Échap)", size: 22) { pane.endSearch() }
        }
        .padding(.leading, 10).padding(.trailing, 5).frame(height: 32)
        .background(chrome.raised, in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(chrome.line))
        .padding(10)
        .onAppear { focused = true }
    }
}

struct QuestionCard: View {
    let question: Question
    var body: some View { Card { QuestionView(question: question) } }
}
