import AppKit
import GhosttyTerminal

/// Affiche les caractères tapés sans attendre l'écho du serveur (idée de Mosh).
///
/// Une prédiction est un calque dessiné par-dessus le terminal : elle ne change
/// jamais son contenu. Après chaque retour à la ligne ou touche de contrôle, le
/// premier caractère reste caché tant que le serveur ne l'a pas confirmé. Un mot
/// de passe, que le serveur n'affiche pas, n'apparaît donc jamais.
@MainActor
final class PredictiveEcho {
    struct Cell: Equatable { var row: Int, column: Int }

    struct Prediction {
        let cell: Cell
        let character: Character
        let sentAt = Date.now
    }

    /// Ce que le terminal montre maintenant.
    protocol Screen: AnyObject {
        var cursor: Cell? { get }
        var columns: Int { get }
        func character(at cell: Cell) -> Character
    }

    private weak var screen: Screen?
    private(set) var pending: [Prediction] = []
    /// Vrai quand le serveur a confirmé un caractère depuis la dernière touche de contrôle.
    private(set) var isConfident = false
    private var timeout: Task<Void, Never>?
    var latency: Double = 0
    var onChange: (([Prediction]) -> Void)?

    init(screen: Screen) { self.screen = screen }

    var visible: [Prediction] { isConfident ? pending : [] }

    func typed(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8), text.count == 1, let character = text.first else { return reset() }
        if character == "\u{7f}", !pending.isEmpty {
            pending.removeLast()
            return changed()
        }
        guard Self.isPredictable(character), let screen, let cursor = screen.cursor else { return reset() }
        var cell = pending.last?.cell ?? cursor
        if !pending.isEmpty { cell.column += 1 }
        // En bout de ligne, le retour automatique dépend du programme distant.
        guard cell.column < screen.columns - 1 else { return reset() }
        pending.append(Prediction(cell: cell, character: character))
        changed()
        startTimeout()
    }

    /// Compare les prédictions à l'écran après une sortie du serveur.
    func verify() {
        guard !pending.isEmpty else { return }
        guard let screen, let cursor = screen.cursor else { return reset() }
        var confirmed = 0
        for prediction in pending {
            guard cursor.row == prediction.cell.row else { return reset() }
            // Le curseur n'a pas encore dépassé cette case : l'écho est en route.
            guard cursor.column > prediction.cell.column else { break }
            guard screen.character(at: prediction.cell) == prediction.character else { return reset() }
            confirmed += 1
        }
        guard confirmed > 0 else { return }
        pending.removeFirst(confirmed)
        isConfident = true
        changed()
    }

    func reset() {
        timeout?.cancel()
        let wasVisible = !visible.isEmpty
        pending = []
        isConfident = false
        if wasVisible { onChange?([]) }
    }

    private func changed() { onChange?(visible) }

    /// Sans écho après 4 allers-retours, le programme distant n'affiche pas la frappe.
    private func startTimeout() {
        timeout?.cancel()
        let limit = max(0.6, latency * 4 / 1000)
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(limit))
            if !Task.isCancelled { self?.reset() }
        }
    }

    /// Lettres, chiffres et signes d'une seule case. Un emoji en occupe deux.
    private static func isPredictable(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1, let value = character.unicodeScalars.first?.value else { return false }
        return (0x20...0x7e).contains(value) || (0xa1...0x24f).contains(value) && value != 0xad
    }
}

/// Dessine les prédictions. Laisse passer la souris.
final class PredictionOverlay: NSView {
    var predictions: [PredictiveEcho.Prediction] = [] { didSet { needsDisplay = true } }
    var cellSize = CGSize.zero
    var fontSize: CGFloat = 13
    private static let padding = CGPoint(x: Preferences.terminalPadding.x, y: Preferences.terminalPadding.y)

    override var isFlipped: Bool { true }
    override func hitTest(_: NSPoint) -> NSView? { nil }

    override func draw(_: NSRect) {
        guard let last = predictions.last, cellSize.width > 0 else { return }
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let chrome = Chrome(Preferences.shared.theme(dark: dark))
        let family = Preferences.shared.fontFamily.isEmpty ? "JetBrains Mono" : Preferences.shared.fontFamily
        let font = NSFont(name: family, size: fontSize) ?? .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(chrome.text)]
        for prediction in predictions {
            let rect = frame(of: prediction.cell)
            NSColor(chrome.background).setFill()
            rect.fill()
            let text = String(prediction.character) as NSString
            let size = text.size(withAttributes: attributes)
            text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
        }
        NSColor(chrome.text).setFill()
        let next = frame(of: .init(row: last.cell.row, column: last.cell.column + 1))
        NSRect(x: next.minX, y: next.minY, width: 1.5, height: next.height).fill()
    }

    private func frame(of cell: PredictiveEcho.Cell) -> NSRect {
        NSRect(
            x: Self.padding.x + CGFloat(cell.column) * cellSize.width, y: Self.padding.y + CGFloat(cell.row) * cellSize.height,
            width: cellSize.width, height: cellSize.height
        )
    }
}
