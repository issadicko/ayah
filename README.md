# Ayah

Ayah est un client SSH natif pour Mac. Il réunit les terminaux, les fichiers, les tunnels et les snippets de vos serveurs dans une seule fenêtre.

Le moteur SSH est écrit en Rust. L'interface est en SwiftUI. Le terminal utilise [libghostty](https://github.com/Lakr233/libghostty-spm), le moteur de Ghostty, qui dessine le texte avec le GPU.

**État : version 0.2.** Les tests passent contre un `sshd` local. L'app a encore peu servi sur de vrais serveurs.

## Fonctions

- **Terminal** : onglets, écrans divisés, recherche dans l'historique, 485 thèmes.
- **Connexion** : clés, certificats OpenSSH, agent SSH, mots de passe, codes 2FA, rebonds et `ProxyCommand`.
- **Reprise** : après une coupure, Ayah se reconnecte, garde l'historique affiché et relance les tunnels.
- **Fichiers** : SFTP à deux panneaux, avec glisser-déposer et suivi des transferts.
- **Tunnels** : local (`-L`), distant (`-R`) et proxy SOCKS5 (`-D`).
- **Snippets** : une commande enregistrée, lancée sur un ou plusieurs serveurs.
- **Clés** : création de clés Ed25519 et installation sur un serveur.
- **Écho prédictif** : sur un serveur lent, vos frappes s'affichent avant sa réponse.
- **Enregistrement** : une session se rejoue dans Ayah ou dans [asciinema](https://asciinema.org).
- **Synchronisation** : vos hôtes et snippets, chiffrés, entre vos Mac.
- **Assistant** : Claude répond à vos questions et propose des commandes.
- **Import** : lecture de `~/.ssh/config`, `Include` compris.

## Installer

Aucune version compilée n'est publiée. Il faut construire l'app.

Prérequis :

- macOS 14 ou plus récent (testé sur macOS 26, puce Apple) ;
- Xcode 26 ou plus récent ;
- [Rust](https://rustup.rs) 1.89 ou plus récent.

```bash
git clone https://github.com/issadicko/ayah.git
cd ayah
scripts/build.sh
ditto build/Ayah.app /Applications/Ayah.app
open /Applications/Ayah.app
```

La première construction télécharge libghostty (83 Mo).

## Utiliser

### Ajouter un serveur

Appuyez sur `⌘N`, puis remplissez l'adresse et l'utilisateur. Si vos serveurs sont déjà dans `~/.ssh/config`, choisissez **Fichier › Importer ~/.ssh/config…**. Une nouvelle importation met à jour les hôtes existants et garde leur groupe et leurs tags.

Pour une connexion rapide, tapez `user@hôte:port` dans la palette (`⌘K`).

### Première connexion

Ayah affiche l'empreinte de la clé du serveur. Comparez-la avec celle de votre hébergeur avant d'accepter. Ayah l'enregistre ensuite dans `~/.ssh/known_hosts`, le fichier que `ssh` utilise aussi.

### Garder ses programmes après une coupure

Une coupure ferme le shell distant, comme avec `ssh`. Pour garder vos programmes, installez tmux sur le serveur. Dans la fiche de l'hôte, cliquez ensuite sur **Garder la session avec tmux**.

### Taper sur un serveur lent

L'écho prédictif démarre quand la latence atteint 30 ms. Après `Entrée` ou une touche de contrôle, Ayah attend que le serveur confirme un premier caractère. Un mot de passe, que le serveur n'affiche pas, n'apparaît donc pas. L'écho s'arrête dans vim, less et les autres programmes plein écran. Le réglage se trouve dans **Réglages › Général**.

### Enregistrer une session

Appuyez sur `⌘⇧R` pour démarrer, puis encore pour arrêter. Le bouton ● en bas à gauche ouvre la liste des enregistrements. Le fichier contient tout ce que le serveur affiche, secrets compris. Il ne contient pas vos frappes.

### Synchroniser plusieurs Mac

1. Ouvrez **Réglages › Synchronisation** sur le premier Mac.
2. Gardez iCloud Drive ou choisissez un autre dossier partagé (Dropbox, Syncthing).
3. Tapez une phrase secrète d'au moins 12 caractères.
4. Répétez avec la même phrase et le même dossier sur l'autre Mac.

Si deux Mac modifient le même hôte, la modification la plus récente gagne. L'heure des deux Mac doit donc être juste. Les mots de passe ne partent que si vous cochez l'option. Les fichiers de clés SSH ne partent jamais.

### Demander à l'assistant

Appuyez sur `⌘J`. L'assistant utilise l'API Claude avec votre clé : Anthropic vous facture l'usage. Le bouton **Insérer** place une commande dans le terminal, et vous la lancez vous-même. Cochez **Joindre l'écran** pour envoyer aussi le texte visible du terminal.

### Raccourcis

| Raccourci | Action |
|---|---|
| `⌘K` | Palette : hôtes, snippets et actions |
| `⌘T` | Nouvel onglet |
| `⌘N` | Nouvel hôte |
| `⌘W` | Fermer le panneau ou l'onglet |
| `⌘D` / `⌘⇧D` | Diviser à droite / en bas |
| `⌘]` / `⌘[` | Panneau suivant / précédent |
| `⌘⇧]` / `⌘⇧[` | Onglet suivant / précédent |
| `⌘1` à `⌘8`, `⌘9` | Onglet 1 à 8, dernier onglet |
| `⌘F` | Rechercher dans le terminal |
| `⌘⇧F` | Ouvrir les fichiers du serveur |
| `⌘J` | Ouvrir ou fermer l'assistant |
| `⌘⇧R` | Démarrer ou arrêter l'enregistrement |
| `⌘⇧K` | Effacer le terminal |
| `⌘⌥S` | Afficher ou masquer les hôtes |
| `⌘+` / `⌘-` / `⌘0` | Taille du texte |

Dans la palette, `Entrée` ouvre un terminal et `⌥Entrée` ouvre les fichiers.

## Sécurité

- Les mots de passe et les phrases secrètes restent dans le Trousseau macOS.
- Si la clé d'un serveur change, Ayah bloque la connexion. Vous devez oublier l'ancienne clé vous-même.
- Ayah refuse les clés marquées `@revoked` dans `known_hosts`.
- L'option Touch ID est un contrôle fait par l'app. Elle n'ajoute pas de chiffrement à celui du Trousseau.
- Un serveur ne peut pas lire votre presse-papiers. Il peut y écrire (OSC 52), par exemple quand vous copiez dans vim.
- La synchronisation chiffre avec AES-256-GCM. La clé vient de votre phrase, avec PBKDF2-SHA256 et 600 000 itérations. Une phrase courte ou connue reste devinable.
- L'assistant envoie à Anthropic vos questions et, si vous cochez l'option, le texte visible. Vérifiez que l'écran ne montre pas de secret. Avec Claude Opus 5.6, Anthropic conserve les échanges 30 jours.
- Les enregistrements ne sont pas chiffrés. Seul votre compte macOS peut les lire.
- Le transfert d'agent est désactivé par défaut. Un administrateur du serveur peut utiliser vos clés pendant qu'il est actif.

## Limites connues

- Les clés matérielles (YubiKey, `sk-ssh`) ne sont pas testées.
- Les autorités de certification de serveurs (`@cert-authority`) ne sont pas prises en charge.
- Un fichier du serveur ne se glisse pas vers le Finder. Utilisez le panneau « Ce Mac ».
- Le proxy SOCKS5 accepte seulement `CONNECT`, sans mot de passe.
- L'import ne reprend que les hôtes nommés. Un bloc `Host *` n'est pas un serveur.
- L'écho prédictif ne couvre ni les emojis ni la dernière colonne.
- La synchronisation n'a pas été testée entre deux vrais Mac, ni l'assistant avec la vraie API.
- L'app est en français seulement.
- La signature est locale : macOS peut redemander l'accès au Trousseau après une reconstruction.

## Développer

```bash
scripts/test.sh
```

Les tests démarrent un `sshd` local, sans droits root. Ils ne modifient ni `~/.ssh` ni vos hôtes. Un test écrit puis supprime une entrée dans le Trousseau.

[docs/architecture.md](docs/architecture.md) décrit le code, les choix techniques et les mesures.

## Données

| Donnée | Emplacement |
|---|---|
| Hôtes et snippets | `~/Library/Application Support/Ayah/ayah.sqlite` |
| Enregistrements | `~/Library/Application Support/Ayah/Enregistrements` |
| Synchronisation | un fichier `.ayah` chiffré par Mac, dans le dossier choisi |
| Mots de passe, clé API, phrase de synchronisation | Trousseau, service `app.ayah.ssh` |
| Clés des serveurs | `~/.ssh/known_hosts` |

## Licence

Ayah est sous [licence MIT](LICENSE). Les bibliothèques utilisées gardent leur propre licence.
