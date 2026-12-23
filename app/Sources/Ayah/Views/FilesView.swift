import SwiftUI

struct FilesView: View {
    @Bindable var model: FilesModel
    @State private var naming: Naming?
    @State private var name = ""
    @State private var deleting: [FileItem] = []
    @State private var isSyncing = false
    @Environment(\.chrome) private var chrome

    private enum Naming { case folder, rename(FileItem), mode(FileItem) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                FolderPane(title: "Ce Mac", folder: model.local, open: model.openLocal, reload: model.loadLocal) { items in
                    Button("Envoyer vers le serveur") { model.upload(items.map(\.path)) }.disabled(items.isEmpty)
                    Button("Afficher dans le Finder") { NSWorkspace.shared.activateFileViewerSelecting(items.map { URL(fileURLWithPath: $0.path) }) }.disabled(items.isEmpty)
                } row: { item in
                    TableRow(item).draggable(URL(fileURLWithPath: item.path))
                }
                .dropDestination(for: RemoteDrag.self) { drags, _ in
                    model.download(drags.filter { $0.hostID == model.hostID }.map(\.path))
                    return true
                }
                transferButtons
                FolderPane(title: "Serveur", folder: model.remote, open: model.openRemote, reload: model.reloadRemote, openFile: { model.session.edits.open($0.path) }) { items in
                    if let item = items.first, items.count == 1, !item.isDirectory {
                        Button("Modifier dans l'éditeur") { model.session.edits.open(item.path) }
                    }
                    Button("Télécharger sur ce Mac") { model.download(items.map(\.path)) }.disabled(items.isEmpty)
                    Divider()
                    Button("Nouveau dossier…") { (name, naming) = ("", .folder) }
                    if let item = items.first, items.count == 1 {
                        Button("Renommer…") { (name, naming) = (item.name, .rename(item)) }
                        Button("Droits…") { (name, naming) = (String(item.permissions ?? 0o644, radix: 8), .mode(item)) }
                    }
                    Button("Copier le chemin") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(items.isEmpty ? model.remote.path : items.map(\.path).joined(separator: "\n"), forType: .string)
                    }
                    Divider()
                    Button("Supprimer…", role: .destructive) { deleting = items }.disabled(items.isEmpty)
                } row: { item in
                    TableRow(item).draggable(RemoteDrag(hostID: model.hostID, path: item.path, isDirectory: item.isDirectory))
                }
                .dropDestination(for: URL.self) { urls, _ in
                    model.upload(urls.filter(\.isFileURL).map(\.path))
                    return true
                }
            }
            if !model.session.edits.items.isEmpty { edits }
            if !model.transfers.isEmpty { transfers }
        }
        .alert(namingTitle, isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("", text: $name)
            Button("Annuler", role: .cancel) {}
            Button("Valider", action: applyName)
        }
        .confirmationDialog(deleting.count == 1 ? "Supprimer « \(deleting[0].name) » du serveur ?" : "Supprimer \(deleting.count) éléments du serveur ?",
                            isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } })) {
            Button("Supprimer définitivement", role: .destructive) { model.delete(deleting) }
        } message: { Text("Un dossier part avec tout son contenu. Le serveur n'a pas de corbeille.") }
        .confirmationDialog("Remplacer les fichiers existants ?", isPresented: Binding(get: { model.conflict != nil }, set: { if !$0 { model.conflict = nil } })) {
            Button("Remplacer", role: .destructive) { [proceed = model.conflict?.proceed] in proceed?() }
        } message: {
            let names = model.conflict?.names ?? []
            Text("Déjà présents : " + names.prefix(6).joined(separator: ", ") + (names.count > 6 ? " et \(names.count - 6) autres." : "."))
        }
        .sheet(isPresented: $isSyncing) { SyncSheet(model: model).environment(\.chrome, chrome) }
        .overlay {
            if let question = model.session.question { QuestionCard(question: question) }
        }
    }

    private var transferButtons: some View {
        VStack(spacing: 8) {
            IconButton(symbol: "arrow.right", help: "Envoyer la sélection vers le serveur") { model.upload(model.local.selected.map(\.path)) }
                .disabled(model.local.selection.isEmpty)
            IconButton(symbol: "arrow.left", help: "Télécharger la sélection sur ce Mac") { model.download(model.remote.selected.map(\.path)) }
                .disabled(model.remote.selection.isEmpty)
        }
        .overlay(alignment: .bottom) {
            IconButton(symbol: "arrow.triangle.2.circlepath", help: "Synchroniser les deux dossiers…") { isSyncing = true }
                .disabled(model.remote.path.isEmpty).offset(y: 44)
        }
        .frame(width: 38).frame(maxHeight: .infinity)
        .background(chrome.sidebar)
        .overlay(alignment: .leading) { Rectangle().fill(chrome.line).frame(width: 1) }
        .overlay(alignment: .trailing) { Rectangle().fill(chrome.line).frame(width: 1) }
    }

    private var namingTitle: String {
        switch naming {
        case .folder: "Nom du nouveau dossier"
        case .rename(let item): "Nouveau nom de « \(item.name) »"
        case .mode(let item): "Droits de « \(item.name) » en octal"
        case nil: ""
        }
    }

    private func applyName() {
        let text = name.trimmingCharacters(in: .whitespaces)
        switch naming {
        case .mode(let item):
            guard let mode = UInt32(text, radix: 8), mode <= 0o7777 else { model.remote.error = "« \(text) » n'est pas un mode octal, par exemple 644."; return }
            model.chmod(item, mode)
        case .folder where !text.isEmpty && !text.contains("/"): model.makeFolder(text)
        case .rename(let item) where !text.isEmpty && !text.contains("/") && text != item.name: model.rename(item, to: text)
        default: break
        }
    }

    private var edits: some View {
        VStack(spacing: 0) {
            Rectangle().fill(chrome.line).frame(height: 1)
            Text("Ouverts dans l'éditeur").font(.system(size: 11, weight: .semibold)).foregroundStyle(chrome.dim)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 4)
            ForEach(model.session.edits.items) { EditRow(edit: $0, edits: model.session.edits) }
        }
        .padding(.bottom, 6)
        .background(chrome.sidebar)
    }

    private var transfers: some View {
        VStack(spacing: 0) {
            Rectangle().fill(chrome.line).frame(height: 1)
            HStack {
                Text("Transferts").font(.system(size: 11, weight: .semibold)).foregroundStyle(chrome.dim)
                Spacer()
                Button("Effacer les terminés") { model.clearFinished() }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(chrome.dim)
            }
            .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 4)
            ScrollView {
                VStack(spacing: 0) { ForEach(model.transfers) { TransferRow(item: $0) } }
            }
            .frame(maxHeight: 130).fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 6)
        }
        .background(chrome.sidebar)
    }
}

private struct EditRow: View {
    let edit: RemoteEdits.Edit
    let edits: RemoteEdits
    @State private var isClosing = false
    @Environment(\.chrome) private var chrome

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "pencil").foregroundStyle(chrome.dim)
            Text(edit.name).lineLimit(1).truncationMode(.middle).frame(width: 200, alignment: .leading).help(edit.path)
            switch edit.state {
            case .opening: Text("Ouverture…").foregroundStyle(chrome.dim)
            case .sending: Text("Envoi…").foregroundStyle(chrome.dim)
            case .synced: Text(edit.savedAt.map { "Envoyé à \($0.formatted(date: .omitted, time: .standard))" } ?? "Chaque enregistrement part sur le serveur").foregroundStyle(chrome.dim)
            case .conflict:
                Text("Le fichier a changé sur le serveur.").foregroundStyle(chrome.yellow)
                Button("Garder ma version") { edits.overwrite(edit) }
                Button("Prendre celle du serveur") { edits.reload(edit) }
            case .failed(let message):
                Text(message).foregroundStyle(chrome.red).lineLimit(1).help(message)
                Button("Réessayer") { edits.retry(edit) }
            }
            Spacer()
            IconButton(symbol: "xmark", help: "Ne plus suivre ce fichier", size: 20) {
                if edit.state == .synced { edits.close(edit) } else { isClosing = true }
            }
        }
        .controlSize(.small).padding(.horizontal, 14).frame(height: 28)
        .confirmationDialog("Abandonner les modifications non envoyées de « \(edit.name) » ?", isPresented: $isClosing) {
            Button("Abandonner", role: .destructive) { edits.close(edit) }
        }
    }
}

private struct TransferRow: View {
    let item: TransferItem
    @Environment(\.chrome) private var chrome

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.error != nil ? "exclamationmark.circle.fill" : item.isFinished ? "checkmark.circle.fill" : item.isUpload ? "arrow.up.circle" : "arrow.down.circle")
                .foregroundStyle(item.error != nil ? chrome.red : item.isFinished ? chrome.green : chrome.dim)
            Text(item.title).lineLimit(1).truncationMode(.middle).frame(width: 200, alignment: .leading)
            if let error = item.error {
                Text(error).foregroundStyle(chrome.red).lineLimit(1).help(error)
                Spacer()
            } else if item.isFinished {
                Text(fileSize(item.done)).foregroundStyle(chrome.dim)
                Spacer()
            } else {
                ProgressView(value: item.fraction)
                Text("\(fileSize(item.done)) sur \(fileSize(item.total)), \(fileSize(UInt64(item.speed)))/s")
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(chrome.dim).fixedSize()
                IconButton(symbol: "xmark", help: "Annuler", size: 20) { item.cancel() }
            }
        }
        .padding(.horizontal, 14).frame(height: 26)
    }
}

private struct FolderPane<Menu: View, Row: TableRowContent>: View where Row.TableRowValue == FileItem {
    let title: String
    @Bindable var folder: FolderModel
    let open: (String) -> Void
    let reload: () -> Void
    var openFile: ((FileItem) -> Void)?
    @ViewBuilder let menu: ([FileItem]) -> Menu
    @TableRowBuilder<FileItem> let row: (FileItem) -> Row
    @State private var typedPath = ""
    @Environment(\.chrome) private var chrome

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 12, weight: .semibold)).padding(.trailing, 4)
                TextField("Chemin", text: $typedPath)
                    .textFieldStyle(.plain).font(.system(size: 12)).foregroundStyle(chrome.dim)
                    .onSubmit { open((typedPath as NSString).expandingTildeInPath) }
                    .onChange(of: folder.path, initial: true) { typedPath = folder.path }
                if folder.isLoading { ProgressView().controlSize(.mini) }
                IconButton(symbol: "arrow.up", help: "Dossier parent", size: 22) { open(folder.parent) }.disabled(folder.path == "/")
                IconButton(symbol: folder.showsHidden ? "eye" : "eye.slash", help: "Fichiers cachés", size: 22) { folder.showsHidden.toggle() }
                IconButton(symbol: "arrow.clockwise", help: "Recharger", size: 22, action: reload)
            }
            .padding(.leading, 14).padding(.trailing, 6).frame(height: 36)
            if let error = folder.error {
                Text(error).foregroundStyle(chrome.red).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.bottom, 8)
            }
            Table(of: FileItem.self, selection: $folder.selection, sortOrder: $folder.order) {
                TableColumn("Nom", value: \.name) { item in
                    Label {
                        Text(item.name).lineLimit(1).truncationMode(.middle)
                    } icon: {
                        Image(systemName: item.isDirectory ? "folder.fill" : item.isLink ? "arrow.up.right.square" : "doc")
                            .foregroundStyle(item.isDirectory ? chrome.accent : chrome.dim)
                    }
                }
                TableColumn("Taille", value: \.sortSize) { item in
                    Text(item.isDirectory ? "" : fileSize(item.size))
                        .foregroundStyle(chrome.dim).monospacedDigit()
                }
                .width(min: 60, ideal: 76, max: 110)
                TableColumn("Modifié", value: \.sortDate) { item in
                    Text(item.modified?.formatted(date: .numeric, time: .shortened) ?? "").foregroundStyle(chrome.dim).monospacedDigit()
                }
                .width(min: 80, ideal: 126, max: 170)
            } rows: {
                ForEach(folder.visible) { row($0) }
            }
            .scrollContentBackground(.hidden)
            .alternatingRowBackgrounds(.disabled)
            .contextMenu(forSelectionType: String.self) { paths in
                menu(folder.items.filter { paths.contains($0.path) })
            } primaryAction: { paths in
                if let item = folder.items.first(where: { paths.contains($0.path) }), item.isDirectory { open(item.path) } else if let item = folder.items.first(where: { paths.contains($0.path) }) { openFile?(item) }
            }
        }
        .frame(maxWidth: .infinity)
    }
}
