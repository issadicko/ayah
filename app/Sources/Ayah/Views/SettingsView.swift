import GhosttyTheme
import SwiftUI

struct SettingsView: View {
    @Bindable var preferences = Preferences.shared

    private static let fonts: [String] = NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask)
        .map { names in Array(Set(names.compactMap { NSFont(name: $0, size: 12)?.familyName })).filter { !$0.hasPrefix(".") }.sorted() } ?? []

    var body: some View {
        Form {
            Section("Apparence") {
                Picker("Mode", selection: $preferences.appearance) {
                    Text("Comme macOS").tag("system"); Text("Clair").tag("light"); Text("Sombre").tag("dark")
                }
                ThemePicker(title: "Thème sombre", dark: true, selection: $preferences.darkTheme)
                ThemePicker(title: "Thème clair", dark: false, selection: $preferences.lightTheme)
            }
            Section("Terminal") {
                Picker("Police", selection: $preferences.fontFamily) {
                    Text("JetBrains Mono (incluse)").tag("")
                    ForEach(Self.fonts, id: \.self) { Text($0).tag($0) }
                }
                Stepper("Taille : \(Int(preferences.fontSize)) pt", value: $preferences.fontSize, in: 8...32)
                Picker("Curseur", selection: $preferences.cursor) {
                    Text("Barre").tag("bar"); Text("Bloc").tag("block"); Text("Souligné").tag("underline")
                }
                Toggle("Curseur clignotant", isOn: $preferences.cursorBlink)
                Toggle("Option sert de touche Meta", isOn: $preferences.optionAsMeta)
                    .help("Utile pour Emacs. Sur un clavier français, Option ne tapera plus { } [ ] | \\.")
            }
            Section("Connexions") {
                Toggle("Reconnecter après une coupure", isOn: $preferences.autoReconnect)
                Toggle("Demander Touch ID avant d'utiliser un mot de passe enregistré", isOn: $preferences.requireTouchID)
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 520)
    }
}

private struct ThemePicker: View {
    let title: String
    let dark: Bool
    @Binding var selection: String
    private var all: [GhosttyThemeDefinition] { GhosttyThemeCatalog.allThemes.filter { $0.isDark == dark } }

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                if let theme = GhosttyThemeCatalog.theme(named: selection) { Swatch(theme: theme) }
                Picker(title, selection: $selection) { ForEach(all) { Text($0.name).tag($0.name) } }.labelsHidden().frame(width: 200)
            }
        }
    }
}

private struct Swatch: View {
    let theme: GhosttyThemeDefinition
    var body: some View {
        let chrome = Chrome(theme)
        HStack(spacing: 3) { ForEach(1..<7) { Circle().fill(chrome.palette[$0]).frame(width: 7, height: 7) } }
            .padding(5).background(chrome.background, in: .rect(cornerRadius: 5)).accessibilityHidden(true)
    }
}
