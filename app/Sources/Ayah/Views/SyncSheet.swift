import AyahCore
import SwiftUI

/// Synchronise le dossier affiché à gauche et celui de droite, dans un seul sens.
struct SyncSheet: View {
    let model: FilesModel
    @State private var options: FilesModel.SyncOptions
    @State private var excludes: String
    @State private var plan: SyncPlan?
    @State private var error: String?
    @State private var isPlanning = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.chrome) private var chrome

    init(model: FilesModel) {
        self.model = model
        _options = State(initialValue: .init(local: model.local.path, remote: model.remote.path))
        _excludes = State(initialValue: Preferences.shared.syncExcludes)
    }

    private var deletions: Int { plan?.actions.filter { $0.kind == .delete }.count ?? 0 }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Picker("Sens", selection: $options.toServer) {
                    Text("Ce Mac → serveur").tag(true)
                    Text("Serveur → ce Mac").tag(false)
                }
                LabeledContent("Ce Mac") { Text((options.local as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle) }
                LabeledContent("Serveur") { Text(options.remote).lineLimit(1).truncationMode(.middle) }
                TextField("Ignorer", text: $excludes, prompt: Text(".git, node_modules, *.log"))
                Toggle("Supprimer ce qui n'existe plus dans la source", isOn: $options.deletesExtra)
            }
            .formStyle(.grouped).scrollDisabled(true).frame(height: 236)
            .onChange(of: options) { plan = nil }.onChange(of: excludes) { plan = nil }
            Divider()
            preview.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if let plan { Text(summary(plan)).foregroundStyle(.secondary).lineLimit(2) }
                Spacer()
                Button("Fermer") { dismiss() }.keyboardShortcut(.cancelAction)
                if let plan, !plan.actions.isEmpty {
                    Button(deletions > 0 ? "Synchroniser et supprimer \(deletions)" : "Synchroniser") { model.sync(options, plan); dismiss() }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Comparer", action: compare).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(isPlanning)
                }
            }
            .padding(14)
        }
        .frame(width: 560, height: 580)
    }

    @ViewBuilder private var preview: some View {
        if isPlanning { ProgressView("Comparaison des dossiers") } else if let error { Text(error).foregroundStyle(.red).textSelection(.enabled).padding() } else if let plan {
            if plan.actions.isEmpty && plan.skipped.isEmpty { Text("Les deux dossiers sont identiques.").foregroundStyle(.secondary) } else {
                List {
                    ForEach(Array(plan.actions.enumerated()), id: \.offset) { _, action in
                        HStack {
                            Image(systemName: action.kind.symbol).foregroundStyle(action.kind == .delete ? .red : .secondary).frame(width: 18)
                            Text(action.path + (action.isDir ? "/" : "")).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(action.kind.title).foregroundStyle(.secondary)
                        }
                    }
                    ForEach(plan.skipped, id: \.self) { path in
                        HStack {
                            Image(systemName: "minus").foregroundStyle(.secondary).frame(width: 18)
                            Text(path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            Spacer()
                            Text("laissé tel quel").foregroundStyle(.secondary).help("Lien symbolique, ou dossier face à un fichier du même nom")
                        }
                    }
                }
            }
        } else { Text("Comparez d'abord les dossiers. Rien n'est copié avant votre accord.").foregroundStyle(.secondary) }
    }

    private func summary(_ plan: SyncPlan) -> String {
        let copies = plan.actions.filter { $0.kind == .copy || $0.kind == .replace }
        return "\(copies.count) à copier (\(fileSize(copies.reduce(0) { $0 + $1.size }))), \(deletions) à supprimer, \(plan.same) identiques"
    }

    private func compare() {
        options.excludes = excludes.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        Preferences.shared.syncExcludes = excludes
        (isPlanning, error) = (true, nil)
        let options = options
        Task {
            do { plan = try await model.plan(options) } catch { self.error = error.text }
            isPlanning = false
        }
    }
}

private extension SyncKind {
    var title: String { switch self { case .makeDir: "nouveau dossier"; case .copy: "nouveau"; case .replace: "remplacé"; case .delete: "supprimé" } }
    var symbol: String { switch self { case .makeDir: "folder.badge.plus"; case .copy: "plus"; case .replace: "arrow.triangle.2.circlepath"; case .delete: "trash" } }
}
