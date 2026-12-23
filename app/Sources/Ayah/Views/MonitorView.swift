import SwiftUI

struct MonitorView: View {
    let model: MonitorModel
    let workspace: Workspace
    @State private var filter = ""
    @State private var confirming: Action?
    @Environment(\.chrome) private var chrome

    private struct Action { let title: String, button: String, run: () -> Void }

    private var host: Host? { workspace.store.host(model.hostID) }

    var body: some View {
        ScrollView {
            if let stats = model.stats {
                VStack(alignment: .leading, spacing: 26) {
                    header(stats)
                    gauges(stats)
                    HStack(alignment: .top, spacing: 36) { disks(stats); processes(stats) }
                    if let shells = stats.shells, !shells.isEmpty { sessions(shells) }
                    if let containers = stats.containers { self.containers(containers, stats.containerError) }
                    if let services = stats.services { self.services(services) }
                }
                .padding(24).frame(maxWidth: 1100, alignment: .leading).frame(maxWidth: .infinity)
            }
        }
        .overlay {
            if let question = model.session.question { QuestionCard(question: question) } else if model.stats == nil {
                if let error = model.error { Text(error).foregroundStyle(chrome.red).textSelection(.enabled).padding(40) } else { ProgressView() }
            }
        }
        .confirmationDialog(confirming?.title ?? "", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } })) {
            Button(confirming?.button ?? "", role: .destructive) { [run = confirming?.run] in run?() }
        }
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }

    private func header(_ stats: ServerStats) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(host?.name ?? stats.hostname).font(.title2.weight(.semibold))
            Text("\(stats.system), allumé depuis \(Self.duration(stats.uptime))").foregroundStyle(chrome.dim)
            if let error = model.error { Text("Mesures figées. \(error)").foregroundStyle(chrome.red).textSelection(.enabled) }
            if let notice = model.notice { Text(notice).foregroundStyle(chrome.yellow).textSelection(.enabled) }
        }
    }

    private static func decimal(_ value: Double, _ digits: Int = 1) -> String { value.formatted(.number.precision(.fractionLength(digits))) }

    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds) / 60
        if minutes >= 2880 { return "\(minutes / 1440) jours" }
        if minutes >= 120 { return "\(minutes / 60) h" }
        return "\(minutes) min"
    }

    // MARK: Mesures

    private func level(_ value: Double) -> Color { value > 0.9 ? chrome.red : value > 0.75 ? chrome.yellow : chrome.accent }

    private func gauges(_ stats: ServerStats) -> some View {
        let last = model.history.last
        let peak = max(model.history.map { max($0.down, $0.up) }.max() ?? 0, 10_000)
        let memory = stats.memoryTotal == 0 ? 0 : Double(stats.memoryUsed) / Double(stats.memoryTotal)
        return HStack(alignment: .top, spacing: 36) {
            gauge("Processeur", stats.cpu.map { "\(Int(($0 * 100).rounded())) %" } ?? "…",
                  "Charge \(stats.load.map { Self.decimal($0, 2) }.joined(separator: "  ")) sur \(stats.cores) cœurs") {
                Sparkline(values: model.history.map(\.cpu), color: level(stats.cpu ?? 0))
            }
            gauge("Mémoire", "\(Int((memory * 100).rounded())) %",
                  "\(fileSize(stats.memoryUsed)) sur \(fileSize(stats.memoryTotal))" + (stats.swapUsed > 0 ? ", échange \(fileSize(stats.swapUsed))" : "")) {
                Sparkline(values: model.history.map(\.memory), color: level(memory))
            }
            gauge("Réseau", "↓ \(fileSize(UInt64(last?.down ?? 0)))/s", "↑ \(fileSize(UInt64(last?.up ?? 0)))/s") {
                ZStack {
                    Sparkline(values: model.history.map { $0.down / peak }, color: chrome.accent)
                    Sparkline(values: model.history.map { $0.up / peak }, color: chrome.palette[5], isFilled: false)
                }
            }
        }
    }

    private func gauge(_ title: String, _ value: String, _ detail: String, @ViewBuilder chart: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).foregroundStyle(chrome.dim)
            Text(value).font(.system(size: 24, weight: .medium).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.6)
            chart().frame(height: 44).accessibilityHidden(true)
            Text(detail).font(.system(size: 11).monospacedDigit()).foregroundStyle(chrome.dim).lineLimit(1).help(detail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func disks(_ stats: ServerStats) -> some View {
        section("Disques") {
            ForEach(stats.disks) { disk in
                VStack(spacing: 5) {
                    HStack {
                        Text(disk.mount).lineLimit(1).truncationMode(.middle).help(disk.mount)
                        Spacer()
                        Text("\(fileSize(disk.used)) sur \(fileSize(disk.total))").font(.system(size: 11).monospacedDigit()).foregroundStyle(chrome.dim)
                    }
                    ProgressView(value: min(disk.fraction, 1)).tint(level(disk.fraction)).accessibilityLabel("\(disk.mount) rempli à \(Int(disk.fraction * 100)) %")
                }
                .padding(.vertical, 5)
            }
        }
    }

    private func processes(_ stats: ServerStats) -> some View {
        section("Processus les plus actifs") {
            ForEach(stats.processes) { process in
                HStack(spacing: 10) {
                    Text(process.name).lineLimit(1).truncationMode(.middle).help("PID \(process.id), utilisateur \(process.user)")
                    Spacer()
                    Text(Self.decimal(process.cpu) + " %").frame(width: 62, alignment: .trailing)
                    Text(Self.decimal(process.memory) + " % mém.").foregroundStyle(chrome.dim).frame(width: 82, alignment: .trailing)
                }
                .font(.system(size: 12).monospacedDigit()).padding(.vertical, 3)
            }
        }
    }

    // MARK: Listes

    private func sessions(_ shells: [ServerStats.Shell]) -> some View {
        section("Sessions gardées par Ayah") {
            ForEach(shells) { shell in
                row(shell.isAttached ? chrome.green : chrome.dim, shell.command, "ouverte \(shell.created.formatted(.relative(presentation: .named)))\(shell.isAttached ? ", affichée" : "")", busy: model.busy.contains(shell.id)) {
                    if !shell.isAttached, let host { Button("Reprendre") { workspace.openTerminal(host, shell: shell.id) } }
                    Button("Terminer") { confirming = Action(title: "Terminer la session « \(shell.command) » et ses programmes ?", button: "Terminer") { model.endShell(shell) } }
                }
            }
        }
    }

    private func containers(_ containers: [ServerStats.Container], _ error: String?) -> some View {
        section("Conteneurs") {
            if let error { Text(error).foregroundStyle(chrome.dim).textSelection(.enabled) } else if containers.isEmpty { Text("Aucun conteneur.").foregroundStyle(chrome.dim) }
            ForEach(containers) { container in
                row(container.isRunning ? chrome.green : container.state == "restarting" ? chrome.yellow : chrome.dim, container.name, "\(container.image), \(container.status)", busy: model.busy.contains(container.id)) {
                    Button("Journal") { openLog("docker logs --tail 200 -f \(MonitorModel.quote(container.id))") }
                    if container.isRunning {
                        Button("Redémarrer") { confirming = Action(title: "Redémarrer le conteneur « \(container.name) » ?", button: "Redémarrer") { model.container("restart", container) } }
                        Button("Arrêter") { confirming = Action(title: "Arrêter le conteneur « \(container.name) » ?", button: "Arrêter") { model.container("stop", container) } }
                    } else {
                        Button("Démarrer") { model.container("start", container) }
                    }
                }
            }
        }
    }

    private func services(_ services: [ServerStats.Service]) -> some View {
        let shown = services.filter { filter.isEmpty ? $0.isActive || $0.isFailed : ($0.id + $0.about).localizedStandardContains(filter) }
        return section("Services") {
            TextField("Filtrer les \(services.count) services", text: $filter).textFieldStyle(.roundedBorder).frame(maxWidth: 260).padding(.bottom, 4)
            LazyVStack(spacing: 0) {
                ForEach(shown) { service in
                    row(service.isFailed ? chrome.red : service.isActive ? chrome.green : chrome.dim, service.id.replacingOccurrences(of: ".service", with: ""), "\(service.about), \(service.detail)", busy: model.busy.contains(service.id)) {
                        Button("Journal") { openLog("journalctl -n 200 -f -u \(MonitorModel.quote(service.id))") }
                        Button("Redémarrer") { confirming = Action(title: "Redémarrer le service « \(service.id) » ?", button: "Redémarrer") { model.restart(service) } }
                    }
                }
            }
        }
    }

    /// Le journal s'ouvre dans un terminal : recherche et enregistrement y marchent déjà.
    private func openLog(_ command: String) {
        guard var host else { return }
        (host.startupCommand, host.persists) = (command, false)
        workspace.openTerminal(host)
    }

    private func row(_ color: Color, _ title: String, _ detail: String, busy: Bool, @ViewBuilder actions: () -> some View) -> some View {
        HStack(spacing: 10) {
            Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(title).lineLimit(1).layoutPriority(1)
            Text(detail).font(.system(size: 11)).foregroundStyle(chrome.dim).lineLimit(1).truncationMode(.tail).help(detail)
            Spacer(minLength: 12)
            if busy { ProgressView().controlSize(.mini) } else { actions().controlSize(.small).fixedSize() }
        }
        .padding(.vertical, 6)
        .overlay(alignment: .bottom) { Rectangle().fill(chrome.line).frame(height: 1) }
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.headline).padding(.bottom, 8)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

/// Courbe des dernières minutes, de 0 à 1.
private struct Sparkline: View {
    let values: [Double]
    let color: Color
    var isFilled = true

    var body: some View {
        Canvas { context, size in
            guard values.count > 1 else { return }
            let step = size.width / Double(MonitorModel.historyLength - 1)
            let start = size.width - step * Double(values.count - 1)
            var line = Path()
            for (index, value) in values.enumerated() {
                let point = CGPoint(x: start + step * Double(index), y: 1 + (size.height - 2) * (1 - min(max(value, 0), 1)))
                if index == 0 { line.move(to: point) } else { line.addLine(to: point) }
            }
            if isFilled {
                var area = line
                area.addLine(to: CGPoint(x: size.width, y: size.height))
                area.addLine(to: CGPoint(x: start, y: size.height))
                context.fill(area, with: .color(color.opacity(0.16)))
            }
            context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
        }
    }
}
