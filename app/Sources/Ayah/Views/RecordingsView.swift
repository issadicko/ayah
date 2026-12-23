import GhosttyTerminal
import SwiftUI

struct RecordingsView: View {
    @State private var recordings: [Recording] = []
    @State private var player: Player?
    @State private var error: String?
    @Environment(\.chrome) private var chrome

    var body: some View {
        if let player {
            PlayerView(player: player) { player.stop(); self.player = nil }
        } else {
            VStack(spacing: 0) {
                PageHeader(title: "Enregistrements", subtitle: "Ils gardent ce que le serveur affiche, jamais vos frappes. asciinema sait aussi les lire.") {}
                if let error { Text(error).foregroundStyle(chrome.red).padding(.bottom, 10) }
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(recordings) { recording in
                            HStack(spacing: 12) {
                                Image(systemName: "play.rectangle").foregroundStyle(chrome.dim).frame(width: 26)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(recording.title)
                                    Text("\(recording.date.formatted(date: .abbreviated, time: .shortened)), \(fileSize(recording.size))").font(.caption).foregroundStyle(chrome.dim)
                                }
                                Spacer()
                                Button("Lire") { play(recording) }
                                Menu {
                                    Button("Afficher dans le Finder") { NSWorkspace.shared.activateFileViewerSelecting([recording.url]) }
                                    Button("Mettre à la corbeille", role: .destructive) {
                                        do { try FileManager.default.trashItem(at: recording.url, resultingItemURL: nil) } catch { self.error = error.localizedDescription }
                                        recordings = Recording.all()
                                    }
                                } label: { Image(systemName: "ellipsis") }
                                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                            }
                            .padding(.vertical, 11)
                            Rectangle().fill(chrome.line).frame(height: 1)
                        }
                    }
                    .padding(.horizontal, 24)
                }
                .overlay { if recordings.isEmpty { Text("Aucun enregistrement. Dans un terminal, cliquez sur le bouton ●.").foregroundStyle(chrome.dim) } }
            }
            .onAppear { recordings = Recording.all() }
        }
    }

    private func play(_ recording: Recording) {
        do { player = try Player(recording); error = nil } catch { self.error = error.localizedDescription }
    }
}

@MainActor @Observable
final class Player {
    let recording: Recording
    let duration: Double
    private(set) var position = 0.0
    private(set) var isPlaying = false
    var speed = 1.0 { didSet { if isPlaying { play() } } }

    @ObservationIgnored let view = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
    /// Taille d'une case en points, connue après le premier affichage.
    private(set) var cell = CGSize(width: 8, height: 17)
    @ObservationIgnored private let terminal = InMemoryTerminalSession(write: { _ in }, resize: { _ in })
    @ObservationIgnored private let events: [Recording.Event]
    @ObservationIgnored private let grid: (columns: Int, rows: Int)
    @ObservationIgnored private var next = 0
    @ObservationIgnored private var task: Task<Void, Never>?

    init(_ recording: Recording) throws {
        self.recording = recording
        events = try recording.events()
        grid = try recording.largestGrid()
        duration = events.last?.time ?? 0
        view.controller = Preferences.shared.controller
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(terminal))
        view.delegate = self
        play()
    }

    /// Taille exacte de la grille enregistrée : sinon les programmes plein écran se déforment.
    var size: CGSize {
        CGSize(width: Double(grid.columns) * cell.width + Preferences.terminalPadding.x * 2 + 1,
               height: Double(grid.rows) * cell.height + Preferences.terminalPadding.y * 2 + 1)
    }

    func play() {
        task?.cancel()
        if position >= duration { seek(0) }
        isPlaying = true
        let (from, started, speed) = (position, Date.now, speed)
        task = Task {
            while !Task.isCancelled {
                position = min(from + Date.now.timeIntervalSince(started) * speed, duration)
                feed()
                if position >= duration { isPlaying = false; return }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    var screenText: String { terminal.readViewportText() ?? "" }

    func pause() { task?.cancel(); isPlaying = false }
    func stop() { pause(); view.removeFromSuperview() }

    func seek(_ time: Double) {
        let resume = isPlaying
        pause()
        if time < position {
            // Retour en arrière : on vide le terminal et on rejoue depuis le début.
            terminal.receiveReplay(Data("\u{1b}c\u{1b}[3J".utf8))
            next = 0
        }
        position = min(max(time, 0), duration)
        feed()
        if resume { play() }
    }

    private func feed() {
        var text = ""
        while next < events.count, events[next].time <= position { text += events[next].text; next += 1 }
        // `receiveReplay` ne répond pas aux questions que le programme posait au terminal.
        if !text.isEmpty { terminal.receiveReplay(Data(text.utf8)) }
    }
}

extension Player: TerminalSurfaceGridResizeDelegate {
    func terminalDidResize(_ size: TerminalGridMetrics) {
        let scale = view.window?.backingScaleFactor ?? 2
        let measured = CGSize(width: Double(size.cellWidthPixels) / scale, height: Double(size.cellHeightPixels) / scale)
        if measured.width > 0, measured != cell { cell = measured }
    }
}

private struct PlayerHost: NSViewRepresentable {
    let player: Player
    func makeNSView(context: Context) -> NSView { player.view }
    func updateNSView(_: NSView, context: Context) {}
}

private struct PlayerView: View {
    @Bindable var player: Player
    let close: () -> Void
    @Environment(\.chrome) private var chrome

    private func clock(_ t: Double) -> String { String(format: "%d:%02d", Int(t) / 60, Int(t) % 60) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Retour", systemImage: "chevron.left", action: close).buttonStyle(.plain).foregroundStyle(chrome.dim)
                Text(player.recording.title).font(.headline).padding(.leading, 6)
                Spacer()
            }
            .padding(.horizontal, 16).frame(height: 40)
            GeometryReader { geometry in
                let size = player.size
                let scale = min(1, geometry.size.width / size.width, geometry.size.height / size.height)
                PlayerHost(player: player)
                    .frame(width: size.width, height: size.height)
                    .scaleEffect(scale, anchor: .center)
                    .frame(width: geometry.size.width, height: geometry.size.height)
            }
            .clipped()
            HStack(spacing: 12) {
                IconButton(symbol: player.isPlaying ? "pause.fill" : "play.fill", help: player.isPlaying ? "Pause" : "Lecture") { player.isPlaying ? player.pause() : player.play() }
                Slider(value: Binding(get: { player.position }, set: { player.seek($0) }), in: 0...max(player.duration, 0.1)).accessibilityLabel("Position")
                Text("\(clock(player.position)) / \(clock(player.duration))").font(.system(size: 11).monospacedDigit()).foregroundStyle(chrome.dim)
                Picker("Vitesse", selection: $player.speed) { ForEach([0.5, 1, 2, 4], id: \.self) { Text("×\($0, format: .number)").tag($0) } }.labelsHidden().frame(width: 70)
            }
            .padding(.horizontal, 16).frame(height: 44)
            .overlay(alignment: .top) { Rectangle().fill(chrome.line).frame(height: 1) }
        }
    }
}
