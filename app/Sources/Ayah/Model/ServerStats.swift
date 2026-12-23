import Foundation

/// Mesures d'un serveur, lues par une seule commande SSH. Rien n'est installé là-bas.
struct ServerStats {
    struct Disk: Identifiable { let mount: String, used: UInt64, total: UInt64; var id: String { mount }; var fraction: Double { total == 0 ? 0 : Double(used) / Double(total) } }
    struct Process: Identifiable { let id: Int, user: String, cpu: Double, memory: Double, name: String }
    struct Service: Identifiable { let id: String, state: String, detail: String, about: String; var isFailed: Bool { state == "failed" }; var isActive: Bool { state == "active" } }
    struct Container: Identifiable { let id: String, name: String, image: String, state: String, status: String; var isRunning: Bool { state == "running" } }
    struct Shell: Identifiable { let id: String, isAttached: Bool, created: Date, command: String }

    var system = "", hostname = "", isRoot = false
    var uptime: TimeInterval = 0
    var load: [Double] = []
    var cores = 1
    /// Compteurs du processeur depuis le démarrage (Linux).
    var busy: UInt64 = 0, ticks: UInt64 = 0
    /// Part du processeur utilisée, de 0 à 1. nil au premier relevé Linux.
    var cpu: Double?
    var memoryTotal: UInt64 = 0, memoryUsed: UInt64 = 0, swapTotal: UInt64 = 0, swapUsed: UInt64 = 0
    var received: UInt64 = 0, sent: UInt64 = 0
    var disks: [Disk] = [], processes: [Process] = []
    /// nil quand le serveur n'a pas systemd ou Docker, ou quand le relevé était léger.
    var services: [Service]?, containers: [Container]?, containerError: String?
    var shells: [Shell]?

    // MARK: Commande

    /// `full` ajoute les services, les conteneurs et les sessions, plus lents à lire.
    static func command(full: Bool) -> String {
        var script = #"""
        PATH="$PATH:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"; export PATH LC_ALL=C;
        s() { echo "@@$1"; };
        s uname; uname -srm; s host; hostname; s uid; id -u;
        if [ -r /proc/stat ]; then
        s os; grep ^PRETTY_NAME= /etc/os-release;
        s uptime; cat /proc/uptime; s load; cat /proc/loadavg; s cores; grep -c ^processor /proc/cpuinfo;
        s stat; head -n 1 /proc/stat; s mem; cat /proc/meminfo; s net; cat /proc/net/dev;
        s ps; ps -eo pid=,user=,pcpu=,pmem=,comm= --sort=-pcpu 2>/dev/null | head -n 8;
        else
        s os; echo "PRETTY_NAME=\"macOS $(sw_vers -productVersion)\"";
        s boot; sysctl -n kern.boottime; date +%s; s load; sysctl -n vm.loadavg; s cores; sysctl -n hw.ncpu;
        s macmem; sysctl -n hw.memsize; vm_stat; s macnet; netstat -ibn;
        s cpusum; ps -Ao pcpu=; s ps; ps -Arco pid=,user=,pcpu=,pmem=,comm= | head -n 8;
        fi;
        s df; df -kP 2>/dev/null
        """#
        if full {
            script += #"""
            ; s units; command -v systemctl >/dev/null && systemctl list-units --type=service --all --no-legend --plain --no-pager 2>/dev/null;
            for d in docker podman; do if command -v $d >/dev/null; then s docker; echo $d;
            $d ps -a --format "{{.ID}}|{{.Names}}|{{.Image}}|{{.State}}|{{.Status}}" 2>&1; break; fi; done;
            """# + "\n" + ##"s tmux; tmux -L ayah list-sessions -F "#{session_name}|#{session_attached}|#{session_created}|#{pane_current_command}" 2>/dev/null"##
        }
        let line = script.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        return "exec /bin/sh -c '\(line); exit 0'"
    }

    // MARK: Lecture

    init(_ text: String, since previous: ServerStats? = nil) {
        var parts: [String: [Substring]] = [:]
        var section = ""
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if line.hasPrefix("@@") { section = String(line.dropFirst(2)); parts[section] = [] } else { parts[section, default: []].append(line) }
        }
        func first(_ key: String) -> String { String(parts[key]?.first ?? "").trimmingCharacters(in: .whitespaces) }
        func words(_ line: some StringProtocol) -> [String] { Substring(line).split { $0.isWhitespace }.map(String.init) }

        hostname = first("host")
        isRoot = first("uid") == "0"
        let name = first("os").replacingOccurrences(of: "PRETTY_NAME=", with: "").trimmingCharacters(in: ["\""])
        system = name.isEmpty ? first("uname") : name
        cores = max(1, Int(first("cores")) ?? 1)
        load = words(first("load").replacingOccurrences(of: "{", with: "")).prefix(3).compactMap(Double.init)
        uptime = words(first("uptime")).first.flatMap(Double.init) ?? 0
        if let boot = parts["boot"], boot.count > 1, let now = Double(boot[1]),
           let start = Double(boot[0].drop { !$0.isNumber }.prefix { $0.isNumber }) { uptime = now - start }

        let stat = words(first("stat")).dropFirst().prefix(8).compactMap(UInt64.init)
        if stat.count >= 5 {
            ticks = stat.reduce(0, +)
            busy = ticks - stat[3] - stat[4]
            if let previous, ticks > previous.ticks, busy >= previous.busy { cpu = Double(busy - previous.busy) / Double(ticks - previous.ticks) }
        } else if let values = parts["cpusum"] {
            cpu = min(1, values.compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }.reduce(0, +) / 100 / Double(cores))
        }
        readMemory(parts)
        readNetwork(parts)

        var seen: Set<String> = []
        disks = (parts["df"] ?? []).dropFirst().compactMap { line in
            let w = words(line)
            guard w.count >= 6, let total = UInt64(w[1]), let used = UInt64(w[2]), total > 0 else { return nil }
            let mount = w[5...].joined(separator: " ")
            // Un conteneur a sa racine sur « overlay ». Les autres systèmes virtuels ne disent rien du disque.
            guard w[0].hasPrefix("/dev/") || w[0].contains(":") || mount == "/" else { return nil }
            guard !mount.hasPrefix("/System/Volumes/") || mount == "/System/Volumes/Data", !mount.hasPrefix("/snap/"), !mount.hasPrefix("/etc/") else { return nil }
            guard mount == "/" || seen.insert(w[0]).inserted else { return nil }
            seen.insert(w[0])
            return Disk(mount: mount, used: used * 1024, total: total * 1024)
        }
        processes = (parts["ps"] ?? []).compactMap { line in
            let w = words(line)
            guard w.count >= 5, let pid = Int(w[0]), let cpu = Double(w[2]), let memory = Double(w[3]) else { return nil }
            return Process(id: pid, user: w[1], cpu: cpu, memory: memory, name: w[4...].joined(separator: " "))
        }
        if let units = parts["units"], !units.isEmpty {
            services = units.compactMap { line in
                // systemd met une puce devant un service en échec.
                let w = words(line).drop { $0.count == 1 && !$0.first!.isLetter }.map { $0 }
                guard w.count >= 4, w[0].hasSuffix(".service"), w[1] != "not-found" else { return nil }
                return Service(id: w[0], state: w[2], detail: w[3], about: w[4...].joined(separator: " "))
            }
            .sorted { ($0.isFailed ? 0 : $0.isActive ? 1 : 2, $0.id) < ($1.isFailed ? 0 : $1.isActive ? 1 : 2, $1.id) }
        }
        if let lines = parts["docker"], lines.count > 0 {
            let rows = lines.dropFirst().map { $0.split(separator: "|", omittingEmptySubsequences: false).map(String.init) }
            containers = rows.filter { $0.count >= 5 }.map { Container(id: $0[0], name: $0[1], image: $0[2], state: $0[3], status: $0[4]) }
            if containers!.isEmpty, lines.count > 1 { containerError = lines.dropFirst().joined(separator: " ") }
        }
        if let lines = parts["tmux"] {
            shells = lines.compactMap { line in
                let w = line.split(separator: "|", omittingEmptySubsequences: false)
                guard w.count == 4, w[0].hasPrefix("ayah-") else { return nil }
                return Shell(id: String(w[0]), isAttached: w[1] != "0", created: Date(timeIntervalSince1970: Double(w[2]) ?? 0), command: String(w[3]))
            }
        }
    }

    private mutating func readMemory(_ parts: [String: [Substring]]) {
        if let lines = parts["mem"] {
            var values: [Substring: UInt64] = [:]
            for line in lines {
                let w = line.split(whereSeparator: { $0 == ":" || $0.isWhitespace })
                if w.count >= 2, let value = UInt64(w[1]) { values[w[0]] = value * 1024 }
            }
            memoryTotal = values["MemTotal"] ?? 0
            // MemAvailable manque avant Linux 3.14.
            let free = values["MemAvailable"] ?? (values["MemFree"] ?? 0) + (values["Cached"] ?? 0)
            memoryUsed = memoryTotal - min(free, memoryTotal)
            swapTotal = values["SwapTotal"] ?? 0
            swapUsed = swapTotal - min(values["SwapFree"] ?? 0, swapTotal)
        } else if let lines = parts["macmem"], let first = lines.first {
            memoryTotal = UInt64(first) ?? 0
            var page: UInt64 = 4096, pages: UInt64 = 0
            for line in lines.dropFirst() {
                let number = UInt64(line.filter(\.isNumber)) ?? 0
                if line.contains("page size of") { page = number }
                if ["Pages active", "Pages wired down", "Pages occupied by compressor"].contains(where: line.hasPrefix) { pages += number }
            }
            memoryUsed = min(pages * page, memoryTotal)
        }
    }

    private mutating func readNetwork(_ parts: [String: [Substring]]) {
        for line in parts["net"] ?? [] {
            let pair = line.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let name = pair[0].trimmingCharacters(in: .whitespaces)
            let w = pair[1].split(whereSeparator: \.isWhitespace).compactMap { UInt64($0) }
            // Les ponts Docker comptent une deuxième fois le même trafic.
            guard w.count >= 9, name != "lo", !["docker", "br-", "veth"].contains(where: name.hasPrefix) else { continue }
            received += w[0]
            sent += w[8]
        }
        for line in parts["macnet"] ?? [] where line.contains("<Link#") && line.hasPrefix("en") {
            let w = line.split(whereSeparator: \.isWhitespace)
            guard w.count >= 10, let i = UInt64(w[w.count - 5]), let o = UInt64(w[w.count - 2]) else { continue }
            received += i
            sent += o
        }
    }
}
