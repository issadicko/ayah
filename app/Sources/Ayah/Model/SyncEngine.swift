import CryptoKit
import Foundation

/// Synchronise les hôtes et les snippets par un dossier partagé (iCloud Drive, Dropbox…).
///
/// Chaque Mac écrit son propre fichier et lit celui des autres. Deux Macs
/// n'écrivent donc jamais le même fichier, et le service de partage n'a aucun
/// conflit à résoudre. Pour un même élément, la modification la plus récente gagne.
@MainActor @Observable
final class SyncEngine {
    enum State: Equatable { case off, working, done(Date), failed(String) }

    static let account = "sync"
    static let minimumPassphrase = 12

    private(set) var state = State.off
    private(set) var otherMacs = 0
    var folder: URL? { didSet { defaults.set(folder?.path, forKey: "syncFolder") } }
    var includesPasswords: Bool { didSet { defaults.set(includesPasswords, forKey: "syncPasswords"); schedule() } }

    @ObservationIgnored private let store: Store
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var passphrase: String?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var lastWritten: Data?
    @ObservationIgnored private var isRunning = false
    /// Faux dans les tests : ils ne doivent pas toucher à la vraie phrase du Trousseau.
    @ObservationIgnored private var isRemembered = true

    static var iCloudFolder: URL? {
        let drive = URL.homeDirectory.appending(path: "Library/Mobile Documents/com~apple~CloudDocs")
        return FileManager.default.fileExists(atPath: drive.path) ? drive.appending(path: "Ayah") : nil
    }

    static func displayName(_ folder: URL) -> String {
        if let cloud = iCloudFolder?.deletingLastPathComponent().path, folder.path.hasPrefix(cloud + "/") {
            return "iCloud Drive" + folder.path.dropFirst(cloud.count)
        }
        return (folder.path as NSString).abbreviatingWithTildeInPath
    }

    init(store: Store, defaults: UserDefaults = .standard) {
        (self.store, self.defaults) = (store, defaults)
        folder = defaults.string(forKey: "syncFolder").map { URL(fileURLWithPath: $0) }
        includesPasswords = defaults.bool(forKey: "syncPasswords")
    }

    var isEnabled: Bool { folder != nil && passphrase != nil }

    /// Reprend la synchronisation au lancement si elle était active.
    func resume() {
        guard folder != nil, let saved = Secrets.readWithoutPrompt(Self.account) else { return }
        passphrase = saved
        start()
    }

    func enable(folder: URL, passphrase: String, remember: Bool = true) {
        self.folder = folder
        self.passphrase = passphrase
        lastWritten = nil
        isRemembered = remember
        if remember { Secrets.write(Self.account, passphrase) }
        start()
    }

    /// Arrête la synchronisation et retire le fichier de ce Mac. Les autres Macs gardent leurs données.
    func disable() {
        pending?.cancel()
        timer?.cancel()
        store.onChange = nil
        if let folder { try? FileManager.default.removeItem(at: ownFile(in: folder)) }
        if isRemembered { Secrets.delete(Self.account) }
        (folder, passphrase, lastWritten, otherMacs) = (nil, nil, nil, 0)
        state = .off
    }

    private func start() {
        store.onChange = { [weak self] in self?.schedule() }
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sync()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    /// Regroupe les modifications rapprochées.
    func schedule() {
        guard isEnabled else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { await self?.sync() }
        }
    }

    private var deviceID: String {
        if let id = defaults.string(forKey: "syncDevice") { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: "syncDevice")
        return id
    }

    private func ownFile(in folder: URL) -> URL { folder.appending(path: "\(deviceID).ayah") }

    func sync() async {
        guard let folder, let passphrase, !isRunning else { return }
        isRunning = true
        if state == .off { state = .working }
        defer { isRunning = false }
        do {
            let own = ownFile(in: folder)
            let result = try await Task.detached { try Self.readOthers(folder, except: own, passphrase) }.value
            otherMacs = result.vaults
            store.apply(result.items, includingPasswords: includesPasswords)

            let items = store.exportItems(includingPasswords: includesPasswords)
            let plain = try JSONEncoder().encode(items)
            let digest = Data(SHA256.hash(data: plain))
            if digest != lastWritten || !FileManager.default.fileExists(atPath: own.path) {
                try await Task.detached {
                    let salt = (try? JSONDecoder().decode(Vault.self, from: Data(contentsOf: own)))?.salt ?? Vault.newSalt()
                    let data = try JSONEncoder().encode(Vault.seal(items, passphrase: passphrase, salt: salt))
                    try data.write(to: own, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: own.path)
                }.value
                lastWritten = digest
            }
            // `disable` a pu passer pendant l'écriture.
            guard self.folder == folder else { try? FileManager.default.removeItem(at: own); return }
            state = result.errors.isEmpty ? .done(.now) : .failed(result.errors[0])
        } catch {
            if self.folder == folder { state = .failed(error.localizedDescription) }
        }
    }

    private nonisolated static func readOthers(_ folder: URL, except own: URL, _ passphrase: String) throws -> (items: [SyncItem], vaults: Int, errors: [String]) {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        var (items, vaults, errors) = ([SyncItem](), 0, [String]())
        for file in try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            // iCloud laisse un marqueur `.nom.ayah.icloud` tant que le fichier n'est pas téléchargé.
            if file.lastPathComponent.hasSuffix(".ayah.icloud") {
                try? manager.startDownloadingUbiquitousItem(at: file)
                continue
            }
            guard file.pathExtension == "ayah", file.lastPathComponent != own.lastPathComponent else { continue }
            do {
                items += try JSONDecoder().decode(Vault.self, from: Data(contentsOf: file)).open(passphrase: passphrase)
                vaults += 1
            } catch { errors.append("Fichier d'un autre Mac illisible. \(error.localizedDescription)") }
        }
        return (items, vaults, errors)
    }
}
