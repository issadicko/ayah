import GhosttyTerminal
import GhosttyTheme
import SwiftUI

@MainActor @Observable
final class Preferences {
    static let shared = Preferences()

    nonisolated static let terminalPadding = (x: 12.0, y: 8.0)

    private let defaults = UserDefaults.standard

    var fontFamily: String { didSet { save("fontFamily", fontFamily) } }
    var fontSize: Double { didSet { save("fontSize", fontSize) } }
    var darkTheme: String { didSet { save("darkTheme", darkTheme) } }
    var lightTheme: String { didSet { save("lightTheme", lightTheme) } }
    var cursor: String { didSet { save("cursor", cursor) } }
    var cursorBlink: Bool { didSet { save("cursorBlink", cursorBlink) } }
    var optionAsMeta: Bool { didSet { save("optionAsMeta", optionAsMeta) } }
    var appearance: String { didSet { save("appearance", appearance); applyAppearance() } }
    var requireTouchID: Bool { didSet { save("requireTouchID", requireTouchID) } }
    /// Application qui ouvre les fichiers distants. Vide : l'éditeur de texte de macOS.
    var editorPath: String { didSet { save("editorPath", editorPath) } }
    var syncExcludes: String { didSet { save("syncExcludes", syncExcludes) } }
    var assistantModel: String { didSet { save("assistantModel", assistantModel) } }
    /// Joindre l'écran du terminal aux questions : à activer par l'utilisateur.
    var assistantSendsScreen: Bool { didSet { save("assistantSendsScreen", assistantSendsScreen) } }
    /// `auto`, `always` ou `never`.
    var predictiveEcho: String { didSet { save("predictiveEcho", predictiveEcho) } }
    var autoReconnect: Bool { didSet { save("autoReconnect", autoReconnect) } }

    /// Tous les terminaux partagent ce contrôleur : un réglage s'applique partout à la fois.
    @ObservationIgnored private(set) lazy var controller = TerminalController(
        configSource: .none, theme: terminalTheme, terminalConfiguration: configuration
    )

    private init() {
        let d = UserDefaults.standard
        fontFamily = d.string(forKey: "fontFamily") ?? ""
        fontSize = d.object(forKey: "fontSize") as? Double ?? 13
        darkTheme = d.string(forKey: "darkTheme") ?? "Flexoki Dark"
        lightTheme = d.string(forKey: "lightTheme") ?? "Flexoki Light"
        cursor = d.string(forKey: "cursor") ?? "bar"
        cursorBlink = d.object(forKey: "cursorBlink") as? Bool ?? false
        optionAsMeta = d.bool(forKey: "optionAsMeta")
        appearance = d.string(forKey: "appearance") ?? "system"
        requireTouchID = d.bool(forKey: "requireTouchID")
        editorPath = d.string(forKey: "editorPath") ?? ""
        syncExcludes = d.string(forKey: "syncExcludes") ?? ".git, node_modules, .DS_Store"
        assistantModel = d.string(forKey: "assistantModel") ?? "claude-opus-5-6"
        assistantSendsScreen = d.bool(forKey: "assistantSendsScreen")
        predictiveEcho = d.string(forKey: "predictiveEcho") ?? "auto"
        autoReconnect = d.object(forKey: "autoReconnect") as? Bool ?? true
    }

    private func save(_ key: String, _ value: Any) {
        defaults.set(value, forKey: key)
        controller.setTheme(terminalTheme)
        controller.setTerminalConfiguration(configuration)
    }

    func applyAppearance() {
        NSApp.appearance = switch appearance {
        case "dark": NSAppearance(named: .darkAqua)
        case "light": NSAppearance(named: .aqua)
        default: nil
        }
    }

    func theme(dark: Bool) -> GhosttyThemeDefinition {
        GhosttyThemeCatalog.theme(named: dark ? darkTheme : lightTheme)
            ?? GhosttyThemeCatalog.theme(named: dark ? "Flexoki Dark" : "Flexoki Light")!
    }

    private var terminalTheme: TerminalTheme {
        TerminalTheme(
            light: theme(dark: false).toTerminalConfiguration(),
            dark: theme(dark: true).toTerminalConfiguration()
        )
    }

    private var configuration: TerminalConfiguration {
        TerminalConfiguration { b in
            if !fontFamily.isEmpty { b.withFontFamily(fontFamily) }
            b.withFontSize(Float(fontSize))
            b.withCursorStyle(TerminalCursorStyle(rawValue: cursor) ?? .bar)
            b.withCursorStyleBlink(cursorBlink)
            // Marges fixes : l'écho prédictif en déduit la case du curseur.
            b.withWindowPaddingX(Int(Self.terminalPadding.x))
            b.withWindowPaddingY(Int(Self.terminalPadding.y))
            b.withCustom("scrollback-limit", "50000000")
            b.withCustom("macos-option-as-alt", optionAsMeta ? "true" : "false")
            b.withCustom("clipboard-read", "deny")
            b.withCustom("clipboard-write", "allow")
            b.withCustom("copy-on-select", "false")
            // Les raccourcis de Ghostty masqueraient ceux du menu (⌘T, ⌘D, ⌘K…).
            b.withCustom("keybind", "clear")
            for binding in Self.keybinds { b.withCustom("keybind", binding) }
        }
    }

    private static let keybinds = [
        "super+c=copy_to_clipboard", "super+v=paste_from_clipboard", "super+a=select_all",
        "super+equal=increase_font_size:1", "super+plus=increase_font_size:1",
        "super+minus=decrease_font_size:1", "super+zero=reset_font_size",
        "super+home=scroll_to_top", "super+end=scroll_to_bottom",
        "super+page_up=scroll_page_up", "super+page_down=scroll_page_down",
        // Déplacements habituels d'un champ de texte macOS.
        "super+left=text:\\x01", "super+right=text:\\x05", "super+backspace=text:\\x15",
        "alt+left=esc:b", "alt+right=esc:f",
    ]
}
