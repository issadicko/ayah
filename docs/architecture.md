# Architecture

## Vue d'ensemble

```
Interface SwiftUI ── libghostty (affichage, clavier)
       │                     │
       │ UniFFI              │ fonctions C
       ▼                     ▼
        Moteur Rust (russh, Tokio)
                  │
                  ▼
               serveur
```

| Dossier | Rôle |
|---|---|
| `core/src/conn.rs` | Connexion, rebonds, clé du serveur, authentification |
| `core/src/shell.rs` | Terminal distant et fonctions C |
| `core/src/sftp.rs` | Fichiers et transferts |
| `core/src/forward.rs` | Tunnels |
| `core/src/hostkeys.rs` | Lecture et écriture de `known_hosts` |
| `core/src/keys.rs` | Création et installation de clés |
| `core/src/sshconfig.rs` | Import de `~/.ssh/config` |
| `app/Sources/AyahCore` | Liaisons Swift générées par UniFFI, à ne pas modifier |
| `app/Sources/CAyah` | En-têtes C du moteur |
| `app/Sources/Ayah/Model` | Hôtes, sessions, onglets, transferts |
| `app/Sources/Ayah/Views` | Interface |

## Trajet d'une frappe

1. libghostty traduit la touche en octets.
2. `ShellPort` passe ces octets à `ayah_shell_write`, sur le thread principal.
3. Une tâche Tokio les envoie au serveur.
4. L'écho revient sur un thread réseau, qui appelle `on_data`.
5. libghostty analyse l'écho et le dessine.

Les octets du terminal passent par des fonctions C, car UniFFI les copierait plusieurs fois. Les autres appels passent par UniFFI, plus simple à maintenir.

`TCP_NODELAY` est actif. Sans lui, macOS retiendrait certaines frappes pour les grouper.

## Choix techniques

**Une connexion par hôte.** `HostSession` partage une connexion entre les terminaux, les fichiers et les tunnels d'un hôte. Un deuxième onglet s'ouvre sans nouvelle authentification. En contrepartie, `sshd` limite le nombre de sessions par connexion (`MaxSessions`, 10 par défaut).

**Contrôle du débit.** Quand 4 Mo attendent l'affichage, `ayah_shell_pause` suspend la lecture. SSH freine alors le serveur, et la mémoire du Mac reste stable. La lecture reprend sous 1 Mo.

**Vue du terminal conservée.** Chaque `TerminalPane` garde sa vue AppKit. SwiftUI la déplace sans la recréer, donc l'historique survit aux changements d'onglet et aux divisions.

**Reconnexion.** `HostSession` réessaie après 0, 1, 2, 4, 8, 15 puis 30 s. Il s'arrête si l'erreur ne vient pas du réseau. Un shell tué par un signal est aussi rouvert, car un serveur qui redémarre tue les shells avant de couper. Après une veille, il teste la connexion et la remplace si le serveur ne répond pas en 4 s.

**Import par `ssh -G`.** Le moteur lit seulement les noms d'hôtes. OpenSSH calcule leurs réglages, donc `Match` et `Include` gardent leur vrai sens.

**Téléchargements.** Un fichier est écrit sous le nom `.ayah-part`, puis renommé. Une coupure n'abîme pas le fichier existant. Le moteur refuse aussi les noms comme `../x`, qu'un serveur malveillant pourrait annoncer. Un envoi écrit directement dans le fichier distant pour garder ses droits : une coupure peut donc laisser un fichier incomplet sur le serveur.

**SQLite avec une ligne JSON par objet.** L'app garde tout en mémoire. Un nouveau réglage doit être facultatif pour que les anciennes lignes restent lisibles.

**Version figée de libghostty-spm.** Ce paquet tiers modifie Ghostty et change souvent. `app/Package.swift` fixe sa version. Relancez tous les tests avant de la changer.

## Fonctions de la version 0.2

**Écho prédictif** (`PredictiveEcho.swift`). Un calque dessine les prédictions par-dessus le terminal. Le flux du serveur reste intact, donc une erreur s'efface en vidant le calque. libghostty ne publie pas la position du curseur : Ayah la déduit du rectangle donné aux méthodes de saisie. Une prédiction est confirmée quand le curseur a dépassé sa case et que la case contient le bon caractère.

**Enregistrement** (`Recording.swift`). `OutputTap` copie la sortie sur le thread réseau et une file à part écrit le fichier. Le format est asciicast v2. Un caractère UTF-8 coupé entre deux paquets attend sa suite.

**Synchronisation** (`Vault.swift`, `SyncEngine.swift`). Chaque Mac écrit un seul fichier et lit ceux des autres : le service de partage n'a pas de conflit à résoudre. CloudKit demanderait un compte Apple Developer payant. La table `marks` garde les suppressions, sinon un ancien fichier recréerait un hôte supprimé. Une connexion ne change pas la date d'un hôte.

**Assistant** (`Assistant.swift`). Anthropic ne publie pas de SDK Swift, donc Ayah appelle l'API en HTTP. L'assistant n'a aucun outil : il ne peut rien exécuter. Le texte du terminal est présenté au modèle comme une donnée non fiable.

## Fonctions de la version 0.3

**Sessions gardées** (`tmux.rs`). Ayah lance le shell dans son propre serveur tmux (`-L ayah`) et lui parle en mode contrôle (`tmux -C`). Un premier essai affichait tmux normalement : quand un programme écrivait vite, tmux sautait des lignes et l'historique avait des trous. En mode contrôle, tmux transmet les octets bruts. À la reprise, Ayah redemande l'historique, l'écran, le curseur et les modes, puis les redessine.

Deux défauts de tmux 3.5a ont une parade dans le code :

- Une commande envoyée avant la fin de l'attachement fait planter tmux. Ayah attend `%session-changed`.
- Après une coupure brutale, un client orphelin bloque l'arrêt du serveur tmux, qui refuse alors toute nouvelle session. Chaque client laisse un fichier `~/.cache/ayah/client.<pid>` sur le serveur, et la connexion suivante arrête les orphelins.

tmux répond déjà aux questions des programmes (position du curseur, par exemple). Le terminal d'Ayah se tait donc dans ces sessions.

**Tableau de bord** (`ServerStats.swift`). Une seule commande `sh` lit `/proc` ou les outils de macOS. Swift analyse le texte. Les services, conteneurs et sessions sont lus une fois sur cinq, car `systemctl` et `docker` sont plus lents.

**Édition distante** (`RemoteEdits.swift`). Les fichiers ouverts appartiennent à la connexion, pas à l'onglet : fermer l'onglet ne perd pas un enregistrement. Ayah relit la date du fichier local chaque seconde, car beaucoup d'éditeurs remplacent le fichier au lieu de le modifier.

**Dossiers synchronisés** (`sync.rs`). `plan_sync` compare sans rien écrire, et `run_sync` exécute le plan accepté. La date du fichier suit la copie, donc un deuxième passage ne trouve rien à faire.

**Secure Enclave** (`EnclaveKey.swift`). La puce ne connaît que P-256, d'où des clés `ecdsa-sha2-nistp256`. Le moteur Rust demande chaque signature à l'app. Le bloc enregistré dans la base est chiffré par la puce.

**Certificats de serveurs** (`hostkeys.rs`). Ayah n'annonce les algorithmes de certificat que si une autorité correspond à l'hôte. Un certificat sans nom de serveur est refusé, car il vaudrait pour tous.

## Mesures

Mac M4 Pro, `sshd` local, décembre 2026 :

| Mesure | Résultat |
|---|---|
| Touche → grille du terminal, médiane | 0,25 à 0,67 ms selon la charge |
| Écho dans le moteur Rust seul, médiane | 0,08 à 0,13 ms |
| Envoi SFTP | 216 à 233 Mo/s |
| Taille de l'app | 21 Mo |

La première ligne s'arrête quand le caractère entre dans la grille. Elle ne compte ni le rafraîchissement de l'écran, ni le réseau. `scripts/test.sh` affiche ces valeurs (lignes `LATENCE` et `SFTP`).

## Modifier l'API Rust

1. Modifiez le code dans `core/src`.
2. Lancez `scripts/build.sh`. Le script régénère les liaisons Swift.
3. Si vous changez une fonction C de `shell.rs`, corrigez aussi `app/Sources/CAyah/include/ayah_shell.h` à la main.
4. Lancez `scripts/test.sh`.

## Essayer sans ses données

```bash
AYAH_DB=/tmp/ayah.sqlite AYAH_KNOWN_HOSTS=/tmp/ayah-known-hosts build/Ayah.app/Contents/MacOS/Ayah
```

Le Trousseau reste celui de l'utilisateur.

## Distribuer

`scripts/build.sh` signe l'app pour le Mac qui la construit. `scripts/make-dmg.sh` en fait un `.dmg` et son empreinte. Joignez les trois fichiers créés à la version GitHub : le site télécharge `Ayah.dmg`.

Sans certificat, macOS bloque la première ouverture chez les autres. Pour l'éviter, passez un certificat Developer ID dans `AYAH_SIGN_ID`, puis faites notariser l'app par Apple.

## Essayer l'assistant sans clé

`AYAH_CLAUDE_URL` remplace l'adresse de l'API par un serveur local. Ayah n'envoie alors pas la vraie clé.

## Le site

La page est dans `docs/`, sans étape de construction. `scripts/site/verre.html` calcule l'objet en verre et le fond. Les captures montrent la vraie app, reliée à un serveur de démonstration dont les services et les conteneurs sont fictifs.
