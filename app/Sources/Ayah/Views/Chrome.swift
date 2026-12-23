import GhosttyTheme
import SwiftUI

/// Couleurs de l'interface, tirées du thème du terminal : fenêtre et terminal ne font qu'un.
struct Chrome {
    let background: Color
    let sidebar: Color
    let raised: Color
    let hover: Color
    let line: Color
    let text: Color
    let dim: Color
    let palette: [Color]
    let selection: Color

    var green: Color { palette[2] }
    var red: Color { palette[1] }
    var yellow: Color { palette[3] }
    var accent: Color { palette[4] }

    init(_ theme: GhosttyThemeDefinition) {
        let bg = RGB(theme.background), fg = RGB(theme.foreground)
        background = bg.color
        sidebar = bg.mixed(fg, 0.045).color
        raised = bg.mixed(fg, 0.09).color
        hover = bg.mixed(fg, 0.06).color
        line = bg.mixed(fg, 0.13).color
        text = fg.color
        dim = bg.mixed(fg, 0.62).color
        palette = (0..<8).map { RGB(theme.palette[$0] ?? theme.foreground).color }
        selection = bg.mixed(RGB(theme.palette[4] ?? theme.foreground), 0.28).color
    }

    /// Teinte stable pour un hôte : la même à chaque lancement.
    func tint(_ name: String) -> Color {
        let hash = name.utf8.reduce(UInt32(5381)) { ($0 &* 33) ^ UInt32($1) }
        return palette[1 + Int(hash % 6)]
    }

    private struct RGB {
        var r, g, b: Double
        init(_ hex: String) {
            let value = UInt32(hex.trimmingCharacters(in: ["#"]), radix: 16) ?? 0
            (r, g, b) = (Double(value >> 16 & 255) / 255, Double(value >> 8 & 255) / 255, Double(value & 255) / 255)
        }
        func mixed(_ o: RGB, _ t: Double) -> RGB {
            var c = self
            (c.r, c.g, c.b) = (r + (o.r - r) * t, g + (o.g - g) * t, b + (o.b - b) * t)
            return c
        }
        var color: Color { Color(.sRGB, red: r, green: g, blue: b) }
    }
}

private struct ChromeKey: EnvironmentKey {
    static let defaultValue = Chrome(GhosttyThemeCatalog.theme(named: "Flexoki Dark")!)
}

extension EnvironmentValues {
    var chrome: Chrome {
        get { self[ChromeKey.self] }
        set { self[ChromeKey.self] = newValue }
    }
}

struct IconButton: View {
    let symbol: String
    let help: String
    var size: CGFloat = 26
    let action: () -> Void
    @Environment(\.chrome) private var chrome
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: size, height: size)
                .background(hovering ? chrome.raised : .clear, in: .rect(cornerRadius: 6))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(hovering ? chrome.text : chrome.dim)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

struct HostBadge: View {
    let host: Host
    var size: CGFloat = 26
    @Environment(\.chrome) private var chrome

    var body: some View {
        Text(host.name.prefix(1).uppercased())
            .font(.system(size: size * 0.46, weight: .semibold, design: .rounded))
            .foregroundStyle(chrome.tint(host.name))
            .frame(width: size, height: size)
            .background(chrome.tint(host.name).opacity(0.16), in: .rect(cornerRadius: size * 0.27))
            .accessibilityHidden(true)
    }
}

/// Zone vide de la barre d'onglets : elle déplace la fenêtre.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { window?.performZoom(nil) } else { window?.performDrag(with: event) }
        }
    }
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_: NSView, context: Context) {}
}

struct PageHeader<Actions: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let actions: Actions
    @Environment(\.chrome) private var chrome

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.title2.weight(.semibold))
                Text(subtitle).foregroundStyle(chrome.dim)
            }
            Spacer()
            actions
        }
        .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 14)
    }
}

func fileSize(_ bytes: UInt64) -> String {
    let formatter = ByteCountFormatter()
    formatter.allowsNonnumericFormatting = false
    return formatter.string(fromByteCount: Int64(clamping: bytes))
}
