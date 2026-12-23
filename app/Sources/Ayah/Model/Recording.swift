import Foundation

/// Écrit la sortie d'un terminal au format asciicast v2, lisible par asciinema.
/// Les frappes ne sont pas enregistrées : un mot de passe tapé n'y figure pas.
final class Recorder: @unchecked Sendable {
    let url: URL
    private let queue = DispatchQueue(label: "ayah.recorder")
    private let handle: FileHandle
    private let start = DispatchTime.now().uptimeNanoseconds
    /// Fin d'un caractère UTF-8 coupé entre deux paquets.
    private var tail = Data()

    init(url: URL, title: String, columns: Int, rows: Int, screen: String) throws {
        self.url = url
        let header: [String: Any] = [
            "version": 2, "width": columns, "height": rows, "title": title,
            "timestamp": Int(Date.now.timeIntervalSince1970), "env": ["TERM": "xterm-256color"],
        ]
        var first = try JSONSerialization.data(withJSONObject: header, options: .sortedKeys)
        first.append(10)
        guard FileManager.default.createFile(atPath: url.path, contents: first, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        // L'écran déjà affiché sert de première image.
        let lines = screen.replacingOccurrences(of: "\n", with: "\r\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !lines.isEmpty { event("o", lines) }
    }

    func output(_ data: Data) {
        let time = elapsed
        queue.async { [self] in
            tail.append(data)
            let cut = Self.completeLength(tail)
            guard cut > 0 else { return }
            let text = String(decoding: tail.prefix(cut), as: UTF8.self)
            tail = Data(tail.dropFirst(cut))
            write("o", text, time)
        }
    }

    func resize(columns: Int, rows: Int) { event("r", "\(columns)x\(rows)") }

    func stop() { queue.sync { try? handle.close() } }

    private var elapsed: Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9 }

    private func event(_ kind: String, _ text: String) {
        let time = elapsed
        queue.async { [self] in write(kind, text, time) }
    }

    private func write(_ kind: String, _ text: String, _ time: Double) {
        guard var line = try? JSONSerialization.data(withJSONObject: [(time * 1e6).rounded() / 1e6, kind, text]) else { return }
        line.append(10)
        try? handle.write(contentsOf: line)
    }

    /// Nombre d'octets avant un éventuel caractère UTF-8 incomplet.
    static func completeLength(_ data: Data) -> Int {
        let bytes = [UInt8](data.suffix(4))
        for back in 1...4 where back <= bytes.count {
            let byte = bytes[bytes.count - back]
            if byte & 0xC0 == 0x80 { continue }
            let length = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
            return length > back ? data.count - back : data.count
        }
        return data.count
    }
}

struct Recording: Identifiable {
    struct Event { let time: Double, text: String }

    let url: URL
    let title: String
    let date: Date
    let columns: Int
    let rows: Int
    let size: UInt64
    var id: URL { url }

    /// À côté de la base : une base d'essai garde aussi ses enregistrements à part.
    static var folder: URL {
        let database = ProcessInfo.processInfo.environment["AYAH_DB"].map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
        return (database ?? URL.applicationSupportDirectory.appending(path: "Ayah")).appending(path: "Enregistrements")
    }

    static func newURL(for name: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let safe = name.map { $0.isLetter || $0.isNumber || "-_.".contains($0) ? $0 : "-" }
        let stamp = Date.now.formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)", timeZone: .current, calendar: .current))
        return folder.appending(path: "\(String(safe)) \(stamp).cast")
    }

    static func all() -> [Recording] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "cast" }.compactMap(Recording.init).sorted { $0.date > $1.date }
    }

    init?(url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url), let head = try? handle.read(upToCount: 4096) else { return nil }
        defer { try? handle.close() }
        guard let line = head.split(separator: 10).first,
              let header = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              header["version"] as? Int == 2, let width = header["width"] as? Int, let height = header["height"] as? Int,
              (1...1000).contains(width), (1...1000).contains(height) else { return nil }
        self.url = url
        title = header["title"] as? String ?? url.deletingPathExtension().lastPathComponent
        date = Date(timeIntervalSince1970: header["timestamp"] as? Double ?? 0)
        (columns, rows) = (width, height)
        size = (try? handle.seekToEnd()) ?? 0
    }

    /// Plus grande taille atteinte : la fenêtre a pu changer pendant l'enregistrement.
    func largestGrid() throws -> (columns: Int, rows: Int) {
        var grid = (columns: columns, rows: rows)
        for line in try Data(contentsOf: url).split(separator: 10).dropFirst() {
            guard let item = try? JSONSerialization.jsonObject(with: line) as? [Any], item.count == 3,
                  item[1] as? String == "r", let size = item[2] as? String else { continue }
            let numbers = size.split(separator: "x").compactMap { Int($0) }.filter { (1...1000).contains($0) }
            if numbers.count == 2 { grid = (max(grid.columns, numbers[0]), max(grid.rows, numbers[1])) }
        }
        return grid
    }

    /// Événements affichables. Un silence de plus de 2 s est ramené à 2 s.
    func events() throws -> [Event] {
        var events: [Event] = []
        var (last, shift) = (0.0, 0.0)
        for line in try Data(contentsOf: url).split(separator: 10).dropFirst() {
            // Une dernière ligne coupée (app arrêtée brutalement) est ignorée.
            guard let item = try? JSONSerialization.jsonObject(with: line) as? [Any], item.count == 3,
                  let time = item[0] as? Double, item[1] as? String == "o", let text = item[2] as? String else { continue }
            if time - last > 2 { shift += time - last - 2 }
            last = time
            events.append(Event(time: time - shift, text: text))
        }
        return events
    }
}
