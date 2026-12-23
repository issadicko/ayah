# Ayah

Client SSH natif pour Mac : terminaux, fichiers, tunnels et snippets.

## Construire

Il faut Xcode 26 ou plus récent et Rust. Le premier lancement télécharge libghostty (83 Mo).

```bash
scripts/build.sh
```

Le script crée `build/Ayah.app`. Il signe l'app pour ce Mac seulement. Pour la distribuer, passez un certificat Developer ID dans `AYAH_SIGN_ID`, puis faites notariser l'app par Apple.

## Tester

```bash
scripts/test.sh
```

Les tests démarrent un vrai `sshd` sur un port local. Ils ne touchent ni à `~/.ssh` ni à vos hôtes.

## Organisation

| Dossier | Rôle |
|---|---|
| `core/` | Moteur SSH en Rust (`russh`) : connexion, terminal, SFTP, tunnels, clés, import |
| `app/Sources/AyahCore` | Liaisons Swift, générées par UniFFI. Ne pas les modifier |
| `app/Sources/CAyah` | Fonctions C du terminal (`ayah_shell.h`) |
| `app/Sources/Ayah/Model` | Hôtes, sessions, onglets, transferts |
| `app/Sources/Ayah/Views` | Interface SwiftUI |

## Choix à connaître

- **Octets du terminal.** Ils passent par des fonctions C. UniFFI les copierait plusieurs fois.
- **Une connexion par hôte.** Terminaux, fichiers et tunnels la partagent. Un deuxième onglet s'ouvre sans nouvelle authentification.
- **Débit.** Quand l'affichage a 4 Mo de retard, le moteur cesse de lire et SSH freine le serveur.
- **Clé de serveur modifiée.** L'app bloque la connexion. L'utilisateur doit oublier l'ancienne clé lui-même.
- **libghostty-spm.** Ce paquet tiers corrige Ghostty et change souvent : sa version est figée dans `app/Package.swift`. Seuls `TerminalPane.swift`, `TerminalViews.swift` et `Preferences.swift` en dépendent, plus les couleurs de `Chrome.swift` et `SettingsView.swift`.

## Données

- Hôtes et snippets : `~/Library/Application Support/Ayah/ayah.sqlite`
- Mots de passe et phrases secrètes : Trousseau macOS, service `app.ayah.ssh`
- Clés de serveur : `~/.ssh/known_hosts`, partagé avec `ssh`

Pour essayer l'app sans vos données, définissez `AYAH_DB` et `AYAH_KNOWN_HOSTS`.
