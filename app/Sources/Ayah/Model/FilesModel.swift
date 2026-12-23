import AppKit
import AyahCore
import CoreTransferable
import UniformTypeIdentifiers

struct FileItem: Identifiable, Hashable {
    let name: String
    let path: String
    let isDirectory: Bool
    let isLink: Bool
    let size: UInt64
    let modified: Date?
    let permissions: UInt32?
    var id: String { path }

    var sortSize: UInt64 { isDirectory ? 0 : size }
    var sortDate: Date { modified ?? .distantPast }
}

extension FileItem {
    init(_ e: RemoteEntry) {
        self.init(
            name: e.name, path: e.path, isDirectory: e.isDir, isLink: e.kind == .symlink, size: e.size,
            modified: e.modified.map { Date(timeIntervalSince1970: Double($0)) }, permissions: e.permissions
        )
    }
}

/// Élément distant déplacé à la souris dans l'app.
struct RemoteDrag: Codable, Transferable {
    let hostID: UUID
    let path: String
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "app.ayah.remote-file"))
    }
}

@MainActor @Observable
final class FolderModel {
    var path = ""
    var items: [FileItem] = []
    var selection: Set<String> = []
    var error: String?
    var isLoading = false
    var order = [KeyPathComparator(\FileItem.name, comparator: .localizedStandard)]
    var showsHidden = false

    var visible: [FileItem] {
        let items = showsHidden ? items : items.filter { !$0.name.hasPrefix(".") }
        let sorted = items.sorted(using: order)
        return sorted.filter(\.isDirectory) + sorted.filter { !$0.isDirectory }
    }

    var selected: [FileItem] { items.filter { selection.contains($0.path) } }
    var parent: String { (path as NSString).deletingLastPathComponent }
}

@MainActor @Observable
final class TransferItem: Identifiable {
    let id = UUID()
    let title: String
    let isUpload: Bool
    fileprivate(set) var done: UInt64 = 0
    fileprivate(set) var total: UInt64 = 0
    fileprivate(set) var current = ""
    fileprivate(set) var isFinished = false
    fileprivate(set) var error: String?
    fileprivate let startedAt = Date.now
    fileprivate(set) var duration: TimeInterval = 0
    @ObservationIgnored fileprivate var transfer: Transfer?

    init(title: String, isUpload: Bool) { (self.title, self.isUpload) = (title, isUpload) }

    var fraction: Double { total == 0 ? (isFinished ? 1 : 0) : Double(done) / Double(total) }
    var speed: Double { duration > 0.2 ? Double(done) / duration : 0 }
    func cancel() { transfer?.cancel() }
}

@MainActor @Observable
final class FilesModel {
    let hostID: UUID
    let session: HostSession
    let local = FolderModel()
    let remote = FolderModel()
    private(set) var transfers: [TransferItem] = []
    /// Transfert en attente : des fichiers du même nom existent déjà.
    var conflict: (names: [String], proceed: () -> Void)?
    @ObservationIgnored private var sftp: Sftp?

    init(host: Host, session: HostSession) {
        hostID = host.id
        self.session = session
        local.path = NSHomeDirectory()
        loadLocal()
        session.onReconnect(self) { [weak self] in
            self?.sftp = nil
            self?.reloadRemote()
        }
        reloadRemote()
    }

    func close() {
        session.removeListener(self)
        for transfer in transfers where !transfer.isFinished { transfer.cancel() }
        sftp = nil
    }

    // MARK: Navigation

    func openLocal(_ path: String) {
        local.path = path
        local.selection = []
        loadLocal()
    }

    func loadLocal() {
        do {
            let url = URL(fileURLWithPath: local.path)
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
            local.items = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys)).map { url in
                let v = try? url.resourceValues(forKeys: keys)
                var isDirectory: ObjCBool = false
                FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                return FileItem(
                    name: url.lastPathComponent, path: url.path, isDirectory: isDirectory.boolValue,
                    isLink: v?.isSymbolicLink ?? false, size: UInt64(v?.fileSize ?? 0),
                    modified: v?.contentModificationDate, permissions: nil
                )
            }
            local.error = nil
        } catch {
            local.items = []
            local.error = error.localizedDescription
        }
    }

    func openRemote(_ path: String) {
        Task { await loadRemote(path) }
    }

    func reloadRemote() { openRemote(remote.path) }

    private func client() async throws -> Sftp {
        let connection = try await session.connect()
        if let sftp { return sftp }
        let sftp = try await connection.openSftp()
        self.sftp = sftp
        return sftp
    }

    private func loadRemote(_ target: String) async {
        remote.isLoading = true
        defer { remote.isLoading = false }
        do {
            let sftp = try await client()
            let path = target.isEmpty ? try await sftp.home() : target
            let items = try await sftp.list(path: path).map(FileItem.init)
            if path != remote.path { remote.selection = [] }
            remote.path = path
            remote.items = items
            remote.error = nil
        } catch {
            remote.error = error.text
        }
    }

    // MARK: Modifications distantes

    func perform(_ action: @escaping (Sftp) async throws -> Void) {
        Task {
            do {
                try await action(client())
                await loadRemote(remote.path)
            } catch {
                let message = error.text
                await loadRemote(remote.path)
                remote.error = message
            }
        }
    }

    func makeFolder(_ name: String) {
        let path = Self.join(remote.path, name)
        perform { try await $0.mkdir(path: path) }
    }

    func rename(_ item: FileItem, to name: String) {
        let path = Self.join(remote.path, name)
        perform { try await $0.rename(from: item.path, to: path) }
    }

    func delete(_ items: [FileItem]) {
        perform { for item in items { try await $0.remove(path: item.path) } }
    }

    func chmod(_ item: FileItem, _ mode: UInt32) {
        perform { try await $0.chmod(path: item.path, mode: mode) }
    }

    static func join(_ dir: String, _ name: String) -> String { dir.hasSuffix("/") ? dir + name : dir + "/" + name }

    // MARK: Transferts

    func upload(_ paths: [String]) {
        let names = paths.map { ($0 as NSString).lastPathComponent }
        let directory = remote.path
        guard !paths.isEmpty, !directory.isEmpty else { return }
        let existing = Set(remote.items.map(\.name))
        confirm(names.filter(existing.contains)) { [self] in
            run(title: Self.title(names), isUpload: true) { $0.upload(localPaths: paths, remoteDir: directory, observer: $1) }
        }
    }

    func download(_ paths: [String]) {
        let names = paths.map { ($0 as NSString).lastPathComponent }
        let directory = local.path
        guard !paths.isEmpty else { return }
        let conflicts = names.filter { FileManager.default.fileExists(atPath: Self.join(directory, $0)) }
        confirm(conflicts) { [self] in
            run(title: Self.title(names), isUpload: false) { $0.download(remotePaths: paths, localDir: directory, observer: $1) }
        }
    }

    private func confirm(_ names: [String], _ proceed: @escaping () -> Void) {
        if names.isEmpty { proceed() } else { conflict = (names, proceed) }
    }

    private static func title(_ names: [String]) -> String {
        names.count == 1 ? names[0] : "\(names.count) éléments"
    }

    private func run(title: String, isUpload: Bool, _ start: @escaping (Sftp, Observer) -> Transfer) {
        let item = TransferItem(title: title, isUpload: isUpload)
        transfers.insert(item, at: 0)
        Task {
            do {
                item.transfer = start(try await client(), Observer(item) { [weak self] in
                    if isUpload { self?.reloadRemote() } else { self?.loadLocal() }
                })
            } catch {
                (item.error, item.isFinished) = (error.text, true)
            }
        }
    }

    func clearFinished() { transfers.removeAll(where: \.isFinished) }

    private final class Observer: TransferObserver, @unchecked Sendable {
        private let item: TransferItem
        private let completion: @MainActor () -> Void
        init(_ item: TransferItem, completion: @escaping @MainActor () -> Void) { (self.item, self.completion) = (item, completion) }

        func progress(done: UInt64, total: UInt64, current: String) {
            DispatchQueue.main.async { [item] in MainActor.assumeIsolated {
                guard !item.isFinished else { return }
                (item.done, item.total, item.current) = (done, total, current)
                item.duration = Date.now.timeIntervalSince(item.startedAt)
            } }
        }

        func finished(error: String?) {
            DispatchQueue.main.async { [item, completion] in MainActor.assumeIsolated {
                guard !item.isFinished else { return }
                (item.isFinished, item.error) = (true, error)
                completion()
            } }
        }
    }
}
