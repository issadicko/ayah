import AppKit
import AyahCore
import UniformTypeIdentifiers

/// Fichiers distants ouverts dans l'éditeur de l'utilisateur.
///
/// Ils appartiennent à la connexion, pas à l'onglet : fermer l'onglet Fichiers
/// ne doit pas faire perdre un enregistrement fait ensuite dans l'éditeur.
@MainActor @Observable
final class RemoteEdits {
    @MainActor @Observable
    final class Edit: Identifiable {
        enum State: Equatable { case opening, synced, sending, conflict, failed(String) }

        let id = UUID()
        let path: String
        let local: URL
        fileprivate(set) var state = State.opening
        fileprivate(set) var savedAt: Date?
        /// Version du serveur que l'éditeur a reçue.
        @ObservationIgnored fileprivate var remoteStamp: Stamp?
        @ObservationIgnored fileprivate var localStamp: Stamp?

        var name: String { local.lastPathComponent }
        fileprivate init(path: String, local: URL) { (self.path, self.local) = (path, local) }
    }

    struct Stamp: Equatable { let size: UInt64, modified: Double }

    /// Un éditeur ouvre mal un fichier plus gros.
    static let maximumSize: UInt64 = 20 << 20

    private(set) var items: [Edit] = []
    @ObservationIgnored private unowned let session: HostSession
    @ObservationIgnored private var sftp: (connection: Connection, client: Sftp)?
    @ObservationIgnored private var watcher: Task<Void, Never>?
    /// Remplacé dans les tests, qui n'ouvrent aucun éditeur.
    @ObservationIgnored var openEditor: (URL) -> Void = RemoteEdits.openInEditor

    init(session: HostSession) { self.session = session }

    func open(_ path: String) {
        if let known = items.first(where: { $0.path == path }) { return openEditor(known.local) }
        let folder = Self.temporaryFolder(for: "Éditions")
        let edit = Edit(path: path, local: folder.appending(path: (path as NSString).lastPathComponent))
        items.append(edit)
        Task {
            do {
                try await fetch(edit)
                openEditor(edit.local)
                watch()
            } catch { edit.state = .failed(error.text) }
        }
    }

    /// Cesse de suivre le fichier et retire sa copie locale.
    func close(_ edit: Edit) {
        items.removeAll { $0.id == edit.id }
        try? FileManager.default.removeItem(at: edit.local.deletingLastPathComponent())
        if items.isEmpty { watcher?.cancel(); watcher = nil; sftp = nil }
    }

    /// Envoie la version locale, même si le serveur a changé entre-temps.
    func overwrite(_ edit: Edit) { Task { await send(edit, force: true) } }

    /// Abandonne la version locale. L'éditeur recharge le fichier.
    func reload(_ edit: Edit) {
        Task { do { try await fetch(edit) } catch { edit.state = .failed(error.text) } }
    }

    func retry(_ edit: Edit) { Task { if edit.remoteStamp == nil { reload(edit) } else { await send(edit, force: false) } } }

    // MARK: Échanges

    private func client() async throws -> Sftp {
        let connection = try await session.connect()
        if let sftp, sftp.connection === connection { return sftp.client }
        let client = try await connection.openSftp()
        sftp = (connection, client)
        return client
    }

    private func stamp(_ client: Sftp, _ path: String) async throws -> Stamp? {
        try await client.stat(path: path).map { Stamp(size: $0.size, modified: Double($0.modified ?? 0)) }
    }

    private static func stamp(_ url: URL) -> Stamp? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path), let date = a[.modificationDate] as? Date else { return nil }
        return Stamp(size: a[.size] as? UInt64 ?? 0, modified: date.timeIntervalSince1970)
    }

    private func fetch(_ edit: Edit) async throws {
        edit.state = .opening
        let client = try await client()
        guard let remote = try await stamp(client, edit.path) else { throw SshError.Other(message: "Le fichier n'existe plus sur le serveur.") }
        guard remote.size <= Self.maximumSize else { throw SshError.Other(message: "Ce fichier dépasse 20 Mo. Téléchargez-le pour l'ouvrir.") }
        let folder = edit.local.deletingLastPathComponent().path
        try await Self.transfer { client.download(remotePaths: [edit.path], localDir: folder, observer: $0) }
        (edit.remoteStamp, edit.localStamp) = (remote, Self.stamp(edit.local))
        edit.state = .synced
    }

    private func send(_ edit: Edit, force: Bool) async {
        guard edit.state != .sending else { return }
        edit.state = .sending
        // Relevé avant l'envoi : un enregistrement fait pendant l'envoi repartira ensuite.
        let local = Self.stamp(edit.local)
        do {
            let client = try await client()
            if !force, try await stamp(client, edit.path) != edit.remoteStamp { edit.state = .conflict; return }
            try await Self.transfer { client.upload(localPaths: [edit.local.path], remoteDir: (edit.path as NSString).deletingLastPathComponent, observer: $0) }
            edit.remoteStamp = try await stamp(client, edit.path)
            (edit.localStamp, edit.savedAt, edit.state) = (local, .now, .synced)
        } catch { edit.state = .failed(error.text) }
    }

    /// Une lecture par seconde : certains éditeurs remplacent le fichier, ce qui perd une surveillance classique.
    private func watch() {
        guard watcher == nil else { return }
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                for edit in items where edit.state == .synced || (edit.isFailed && session.isConnected) {
                    if let stamp = Self.stamp(edit.local), stamp != edit.localStamp, edit.remoteStamp != nil { await send(edit, force: false) }
                }
            }
        }
    }

    static func transfer(_ start: (TransferObserver) -> Transfer) async throws {
        final class Waiter: TransferObserver, @unchecked Sendable {
            var continuation: CheckedContinuation<Void, Error>?
            var transfer: Transfer?
            func progress(done _: UInt64, total _: UInt64, current _: String) {}
            func finished(error: String?) {
                let continuation = continuation
                self.continuation = nil
                if let error { continuation?.resume(throwing: SshError.Other(message: error)) } else { continuation?.resume() }
            }
        }
        let waiter = Waiter()
        try await withCheckedThrowingContinuation { continuation in
            waiter.continuation = continuation
            waiter.transfer = start(waiter)
        }
    }

    // MARK: Éditeur et fichiers temporaires

    /// L'éditeur est toujours choisi par l'utilisateur ou macOS, jamais par le type du
    /// fichier : un `.command` venu d'un serveur s'exécuterait dans le Terminal.
    static func openInEditor(_ url: URL) {
        let chosen = Preferences.shared.editorPath
        let editor = chosen.isEmpty ? defaultEditor : URL(fileURLWithPath: chosen)
        guard let editor else { return NSWorkspace.shared.activateFileViewerSelecting([url]) }
        NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
    }

    static var defaultEditor: URL? { NSWorkspace.shared.urlForApplication(toOpen: .plainText) }

    private static var cache: URL { URL.cachesDirectory.appending(path: "Ayah") }

    static func temporaryFolder(for kind: String) -> URL {
        let folder = cache.appending(path: "\(kind)/\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }

    /// Au lancement : retire les copies de plus d'une semaine.
    static func cleanTemporaryFolders() {
        for kind in ["Éditions", "Glisser"] {
            let folders = (try? FileManager.default.contentsOfDirectory(at: cache.appending(path: kind), includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for folder in folders {
                let date = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                if let date, date < .now.addingTimeInterval(-7 * 86400) { try? FileManager.default.removeItem(at: folder) }
            }
        }
    }
}

extension RemoteEdits.Edit {
    var isFailed: Bool { if case .failed = state { true } else { false } }
}
