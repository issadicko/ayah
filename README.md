# Ayah

Ayah est un client SSH natif pour Mac. Il réunit les terminaux, les fichiers, les tunnels et les snippets de vos serveurs dans une seule fenêtre.

Le moteur SSH est écrit en Rust. L'interface est en SwiftUI. Le terminal utilise [libghostty](https://github.com/Lakr233/libghostty-spm), le moteur de Ghostty, qui dessine le texte avec le GPU.

Site : [issadicko.github.io/ayah](https://issadicko.github.io/ayah/)

**État : version 0.3.** Les tests passent contre un `sshd` local et un Linux dans Docker. L'app a encore peu servi sur de vrais serveurs.

## Fonctions

- **Terminal** : onglets, écrans divisés, recherche dans l'historique, 485 thèmes.
- **Connexion** : clés, certificats OpenSSH, agent SSH, mots de passe, codes 2FA, rebonds et `ProxyCommand`.
- **Reprise** : vos programmes continuent sur le serveur pendant une coupure, une veille ou après avoir quitté l'app. Ayah les retrouve avec leur historique.
- **Tableau de bord** : processeur, mémoire, réseau, disques, processus, services et conteneurs Docker, sans rien installer.
- **Fichiers** : SFTP à deux panneaux, édition dans votre éditeur, dossiers synchronisés, glisser-déposer avec le Finder.
- **Tunnels** : local (`-L`), distant (`-R`) et proxy SOCKS5 (`-D`).
- **Snippets** : une commande enregistrée, lancée sur un ou plusieurs serveurs.
- **Clés** : clés Ed25519, ou clés gardées dans la Secure Enclave avec Touch ID.
- **Certificats** : autorités de certification de serveurs (`@cert-authority`).
- **Écho prédictif** : sur un serveur lent, vos frappes s'affichent avant sa réponse.
- **Enregistrement** : une session se rejoue dans Ayah ou dans [asciinema](https://asciinema.org).
- **Synchronisation** : vos hôtes et snippets, chiffrés, entre vos Mac.
- **Assistant** : Claude répond à vos questions et propose des commandes.
- **Import** : lecture de `~/.ssh/config`, `Include` compris.

## Installer

Il faut macOS 14 ou plus récent, sur un Mac à puce Apple.

1. Téléchargez le fichier `.dmg` de la [dernière version](https://github.com/issadicko/ayah/releases/latest).
2. Ouvrez-le et glissez Ayah dans Applications.
3. Lancez Ayah. macOS le bloque la première fois, car Apple n'a pas validé cette app.
4. Ouvrez **Réglages Système › Confidentialité et sécurité**, descendez jusqu'à « Ayah », puis cliquez sur **Ouvrir quand même**.

Le fichier `.sha256` fourni à côté vérifie votre téléchargement :

```bash
shasum -a 256 -c Ayah-*.dmg.sha256
```

### Construire soi-même

Une app construite sur votre Mac s'ouvre sans blocage.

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

Il n'y a rien à régler, mais le serveur doit avoir tmux 3.0 ou plus. Sans tmux, Ayah ouvre un shell simple et affiche l'icône ⚡︎ barrée à côté de la latence.

- `⌘W` ferme le panneau et arrête ses programmes.
- `⌘⇧W` ferme le panneau et laisse les programmes tourner. Ayah les reprend au prochain terminal ouvert sur cet hôte.
- Quitter l'app laisse aussi les programmes tourner.

Le tableau de bord liste ces sessions. Pour désactiver la fonction, ouvrez la fiche de l'hôte. Un hôte dont la commande de départ lance déjà `tmux` ou `screen` garde sa commande.

### Surveiller un serveur

Appuyez sur `⌘I` dans un terminal. Les mesures changent toutes les 3 secondes tant que l'onglet est visible. Le bouton **Journal** ouvre un terminal sur le journal d'un service ou d'un conteneur. Redémarrer un service demande d'être root ou d'avoir `sudo` sans mot de passe.

### Modifier un fichier distant

Double-cliquez sur le fichier. Ayah l'ouvre dans votre éditeur, puis envoie chaque enregistrement au serveur. Si le fichier a changé sur le serveur entre-temps, Ayah vous demande quelle version garder. L'éditeur se choisit dans **Réglages › Général**.

### Synchroniser un dossier

Affichez les deux dossiers, puis cliquez sur les flèches en cercle entre les panneaux. Ayah compare les fichiers par taille et par date, et montre la liste avant de copier. Les suppressions sont désactivées par défaut. Sur le Mac, les fichiers supprimés vont à la corbeille. Sur le serveur, leur suppression est définitive.

### Utiliser une clé de la Secure Enclave

Ouvrez **Clés SSH**, créez une clé, puis cliquez sur **Installer sur**. La clé reste dans la puce du Mac et ne se copie pas. Un accord Touch ID vaut 10 minutes. Si le Mac tombe en panne, la clé est perdue : gardez un autre accès à vos serveurs.

### Utiliser une YubiKey

Ayah passe par un agent SSH. L'agent de macOS ne gère pas les clés `sk-`. Avec celui de Homebrew (`brew install openssh`) :

```bash
/opt/homebrew/bin/ssh-agent -a ~/.ssh/yubikey.sock
```

```bash
SSH_AUTH_SOCK=~/.ssh/yubikey.sock /opt/homebrew/bin/ssh-add ~/.ssh/id_ed25519_sk
```

Indiquez ensuite le chemin complet de `yubikey.sock` dans le champ **Agent SSH** de la fiche de l'hôte.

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
| `⌘⇧W` | Fermer sans arrêter les programmes |
| `⌘D` / `⌘⇧D` | Diviser à droite / en bas |
| `⌘]` / `⌘[` | Panneau suivant / précédent |
| `⌘⇧]` / `⌘⇧[` | Onglet suivant / précédent |
| `⌘1` à `⌘8`, `⌘9` | Onglet 1 à 8, dernier onglet |
| `⌘F` | Rechercher dans le terminal |
| `⌘⇧F` | Ouvrir les fichiers du serveur |
| `⌘I` | Ouvrir le tableau de bord du serveur |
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
- Un certificat de serveur doit être signé par une autorité de confiance, nommer le serveur et ne pas avoir expiré. Sinon, Ayah vous montre l'empreinte et la raison.
- Un fichier distant s'ouvre toujours dans votre éditeur. Son type ne peut donc pas lancer un programme.
- Le transfert d'agent est désactivé par défaut. Un administrateur du serveur peut utiliser vos clés pendant qu'il est actif.

## Limites connues

- Les clés matérielles sont testées avec une clé simulée, pas avec une vraie YubiKey.
- Touch ID n'est pas couvert par les tests : ils utilisent une clé de la Secure Enclave sans Touch ID.
- Une session gardée ne survit pas au redémarrage du serveur.
- Le tableau de bord demande un serveur Linux ou macOS.
- La synchronisation de dossiers va dans un seul sens et laisse les liens symboliques en place.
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

Les tests des sessions gardées et du tableau de bord demandent un Linux. Ce script le lance dans Docker, puis le supprime :

```bash
scripts/test-linux.sh
```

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
