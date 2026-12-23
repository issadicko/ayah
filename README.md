# Ayah

Ayah est un client SSH natif pour Mac. Il réunit les terminaux, les fichiers, les tunnels et les snippets de vos serveurs dans une seule fenêtre.

Le moteur SSH est écrit en Rust. L'interface est en SwiftUI. Le terminal utilise [libghostty](https://github.com/Lakr233/libghostty-spm), le moteur de Ghostty, qui dessine le texte avec le GPU.

**État : version 0.1.** Les tests passent contre un `sshd` local. L'app a encore peu servi sur de vrais serveurs.

## Fonctions

- **Terminal** : onglets, écrans divisés, recherche dans l'historique, 485 thèmes.
- **Connexion** : clés, certificats OpenSSH, agent SSH, mots de passe, codes 2FA, rebonds et `ProxyCommand`.
- **Reprise** : après une coupure, Ayah se reconnecte, garde l'historique affiché et relance les tunnels.
- **Fichiers** : SFTP à deux panneaux, avec glisser-déposer et suivi des transferts.
- **Tunnels** : local (`-L`), distant (`-R`) et proxy SOCKS5 (`-D`).
- **Snippets** : une commande enregistrée, lancée sur un ou plusieurs serveurs.
- **Clés** : création de clés Ed25519 et installation sur un serveur.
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
- Le transfert d'agent est désactivé par défaut. Un administrateur du serveur peut utiliser vos clés pendant qu'il est actif.

## Limites connues

- Les clés matérielles (YubiKey, `sk-ssh`) ne sont pas testées.
- Les autorités de certification de serveurs (`@cert-authority`) ne sont pas prises en charge.
- Un fichier du serveur ne se glisse pas vers le Finder. Utilisez le panneau « Ce Mac ».
- Le proxy SOCKS5 accepte seulement `CONNECT`, sans mot de passe.
- L'import ne reprend que les hôtes nommés. Un bloc `Host *` n'est pas un serveur.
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
| Mots de passe | Trousseau, service `app.ayah.ssh` |
| Clés des serveurs | `~/.ssh/known_hosts` |

## Licence

Aucune licence n'est encore choisie. Vous pouvez lire le code, mais sa réutilisation n'est pas autorisée par défaut.
