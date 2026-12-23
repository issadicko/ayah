import Foundation
import SQLite3

/// Base SQLite : une ligne JSON par objet.
///
/// L'app garde tout en mémoire et n'interroge jamais la base par champ. Des
/// colonnes ajouteraient une migration à chaque nouveau réglage, sans rien offrir.
final class Database {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { "Base de données : \(message)" }
    }

    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(path: String) throws {
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw failure() }
        try run("PRAGMA journal_mode = WAL")
        try run("CREATE TABLE IF NOT EXISTS items (kind TEXT, id TEXT, json BLOB NOT NULL, updated REAL NOT NULL, PRIMARY KEY (kind, id))")
        // Éléments supprimés et dates des mots de passe, pour la synchronisation.
        try run("CREATE TABLE IF NOT EXISTS marks (kind TEXT, id TEXT, updated REAL NOT NULL, deleted INTEGER NOT NULL, PRIMARY KEY (kind, id))")
    }

    deinit { sqlite3_close(db) }

    static func defaultPath() throws -> String {
        let dir = URL.applicationSupportDirectory.appending(path: "Ayah")
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        return dir.appending(path: "ayah.sqlite").path
    }

    func load<T: Decodable>(_ type: T.Type, kind: String) throws -> [T] {
        try query("SELECT json FROM items WHERE kind = ?", [kind]) { statement in
            let count = Int(sqlite3_column_bytes(statement, 0))
            guard let bytes = sqlite3_column_blob(statement, 0) else { return nil }
            return try JSONDecoder().decode(T.self, from: Data(bytes: bytes, count: count))
        }
    }

    /// `updated` nil : la ligne garde sa date (dernière utilisation, par exemple).
    func save<T: Encodable>(_ item: T, kind: String, id: UUID, updated: Double? = Date().timeIntervalSince1970) throws {
        let json = try JSONEncoder().encode(item)
        if let updated {
            try execute("INSERT OR REPLACE INTO items (kind, id, json, updated) VALUES (?, ?, ?, ?)", [kind, id.uuidString, json, updated])
            try execute("DELETE FROM marks WHERE kind = ? AND id = ?", [kind, id.uuidString])
        } else {
            try execute("UPDATE items SET json = ? WHERE kind = ? AND id = ?", [json, kind, id.uuidString])
        }
    }

    func delete(kind: String, id: UUID, updated: Double = Date().timeIntervalSince1970) throws {
        try execute("DELETE FROM items WHERE kind = ? AND id = ?", [kind, id.uuidString])
        try mark(kind: kind, id: id.uuidString, updated: updated, deleted: true)
    }

    /// Supprime sans laisser de trace : pour les données propres à ce Mac.
    func remove(kind: String, id: UUID) throws {
        try execute("DELETE FROM items WHERE kind = ? AND id = ?", [kind, id.uuidString])
    }

    struct Mark { let kind: String, id: String, updated: Double, deleted: Bool }

    func mark(kind: String, id: String, updated: Double, deleted: Bool) throws {
        try execute("INSERT OR REPLACE INTO marks (kind, id, updated, deleted) VALUES (?, ?, ?, ?)", [kind, id, updated, deleted ? 1.0 : 0.0])
    }

    func marks() throws -> [Mark] {
        try query("SELECT kind, id, updated, deleted FROM marks ORDER BY kind, id", []) {
            Mark(kind: Self.text($0, 0), id: Self.text($0, 1), updated: sqlite3_column_double($0, 2), deleted: sqlite3_column_int($0, 3) != 0)
        }
    }

    func dates() throws -> [String: Double] {
        let rows = try query("SELECT kind, id, updated FROM items", []) { (Self.text($0, 0) + "/" + Self.text($0, 1), sqlite3_column_double($0, 2)) }
        return Dictionary(uniqueKeysWithValues: rows)
    }

    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }

    private func execute(_ sql: String, _ values: [Any]) throws {
        let _: [Never] = try query(sql, values) { _ in nil }
    }

    private func run(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    private func query<T>(_ sql: String, _ values: [Any], row: (OpaquePointer) throws -> T?) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case let text as String: sqlite3_bind_text(statement, position, text, -1, Self.transient)
            case let data as Data:
                _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, position, $0.baseAddress, Int32($0.count), Self.transient) }
            case let number as Double: sqlite3_bind_double(statement, position, number)
            default: preconditionFailure("type SQLite non géré")
            }
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: if let item = try row(statement) { rows.append(item) }
            case SQLITE_DONE: return rows
            default: throw failure()
            }
        }
    }

    private func failure() -> Failure {
        Failure(message: db.map { String(cString: sqlite3_errmsg($0)) } ?? "ouverture impossible")
    }
}
