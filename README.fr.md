<div align="center">

<sub>[English](README.md) · **Français**</sub>

<img src="docs/logo.svg" width="128" alt="Logo de NotchIsland"/>

# NotchIsland

**L'encoche de ton MacBook devient une Dynamic Island.**
Musique, AirPods, notifications et batterie, là où tu regardes déjà.

[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-000?logo=apple&logoColor=white)](#configuration-requise)
[![Swift](https://img.shields.io/badge/Swift-SwiftUI-F05138?logo=swift&logoColor=white)](Sources/main.swift)
[![Licence : MIT](https://img.shields.io/badge/licence-MIT-1ed760)](LICENSE)
[![Dernière version](https://img.shields.io/github/v/release/Andre27aj/NotchIsland?color=9646ff&label=version)](https://github.com/Andre27aj/NotchIsland/releases/latest)

<br/>

<img src="docs/demo.svg" width="760" alt="NotchIsland ouverte au-dessus de la barre des menus"/>

<br/>

**[⬇️ Télécharger](https://github.com/Andre27aj/NotchIsland/releases/latest/download/NotchIsland.zip)** · **[🌐 Site](https://ajoaquim.com/#notchisland)** · **[🛠 Compiler](#compiler)**

</div>

---

## ✨ Fonctionnalités

| | |
|---|---|
| 🎵 **Lecture en cours** | Pochette, titre, artiste et commandes pour Spotify, Apple Music et le navigateur Héon. Clique ou glisse sur la barre de progression pour avancer. |
| 🌊 **Onde en direct** | De petites barres façon iPhone qui suivent le **vrai** niveau sonore du Mac (YouTube, Discord, jeux…). Pas de son, pas d'animation. |
| 🎨 **Couleurs adaptées** | L'onde et la barre de progression prennent la couleur dominante de la pochette. |
| 🎧 **AirPods** | Connecte tes AirPods : l'encoche s'ouvre avec la batterie de gauche, de droite et du boîtier. |
| 📱 **Live Activities de l'iPhone** | *Nouveau en 1.5.* Les Live Activities de ton iPhone (scores, livraisons, minuteurs…) arrivent dans l'encoche : score sur les côtés, grande bannière quand il change, logos des équipes si l'enregistrement de l'écran est autorisé. |
| ⬇️ **Téléchargements** | *Nouveau en 1.5.* Une courte bannière à la fin d'un téléchargement (Héon, Safari…), désactivable. |
| 💬 **Notifications** | Discord, iMessage et toutes les autres apps s'affichent brièvement dans l'encoche. |
| 🔆 **Volume et luminosité** | Une barre fine dans l'encoche remplace l'affichage de macOS. ⇧⌥ + touche pour régler finement. |
| 🎙 **Micro et caméra** | Points orange et vert dans l'encoche, avec l'app qui écoute. |
| 🔋 **Batterie** | Animation de charge avec le temps restant, et alerte rouge à 20 % et 10 %. |
| 📁 **Étagère à fichiers** | Dépose des fichiers sur l'encoche, reprends-les où tu veux, ou envoie-les par AirDrop en un clic. |
| ⚙️ **Réglages** | Active ou coupe chaque module, ajuste le délai de survol, prévisualise les bannières. |
| 🖥 **Encoche virtuelle** | Optionnelle, coupée par défaut : dessine l'île en haut de l'écran principal si aucun écran n'a d'encoche. |
| 🌍 **Français et anglais** | L'interface est en français si c'est la langue préférée de ton Mac, en anglais sinon. |
| 🔄 **Mises à jour** | Vérifie les versions sur GitHub et ouvre la page de la nouvelle ; tu l'installes toi-même. |
| 🚀 **Lancement à l'ouverture** | Démarre avec ton Mac. Pas d'icône dans le Dock. |

### Légère pour la batterie 🔋

NotchIsland réagit aux événements, sans boucle qui tourne pour rien :

- Spotify et Musique **envoient** leurs changements : l'app ne les interroge jamais.
- Les changements de batterie et de sortie audio viennent des notifications de macOS.
- La mesure du son ne tourne que si quelque chose utilise les haut-parleurs, et s'endort après 3 s de silence.
- Les animations tournent à 30 images par seconde et s'arrêtent complètement quand rien ne joue.
- La souris n'est suivie que par événements ; les mouvements loin de l'encoche sont ignorés aussitôt.

---

## 📦 Installation

### Option 1 : une commande (conseillé)

Ouvre le **Terminal** et colle :

```bash
curl -fsSL https://raw.githubusercontent.com/Andre27aj/NotchIsland/main/install.sh | bash
```

La commande télécharge le code, le compile sur ton Mac, installe l'app dans `/Applications` et la lance.
Il te faut les outils en ligne de commande de Xcode (`xcode-select --install`) ; l'installateur te prévient s'ils manquent.

### Option 2 : télécharger l'app

1. Télécharge **[NotchIsland.zip](https://github.com/Andre27aj/NotchIsland/releases/latest/download/NotchIsland.zip)** et ouvre-le.
2. Glisse `NotchIsland.app` dans **Applications**.
3. L'app n'est pas notariée par Apple, donc lance ceci une fois :
   ```bash
   xattr -cr /Applications/NotchIsland.app
   ```
   (ou clic droit sur l'app → **Ouvrir** → **Ouvrir**).

---

## 🔐 Autorisations

macOS demande quelques autorisations. Chacune débloque une fonction.

| Autorisation | Pourquoi |
|---|---|
| **Automatisation → Spotify / Musique / Héon** | Lire le morceau en cours et contrôler la lecture |
| **Enregistrement audio du système** | Mesurer le niveau sonore pour animer l'onde (rien n'est enregistré) |
| **Accessibilité** | Lire les notifications et les Live Activities de l'iPhone, et capter les touches de volume et de luminosité pour remplacer l'affichage de macOS |
| **Bluetooth** | Afficher la batterie des AirPods à la connexion |
| **Enregistrement de l'écran** (optionnel) | Copier les logos des Live Activities, comme ceux des équipes (macOS 14+) |

Tu peux refuser chacune d'elles : seule la fonction liée est coupée.

**Vie privée.** L'app va sur Internet pour chercher les mises à jour sur GitHub (désactivable dans les Réglages) et pour récupérer les pochettes. Le journal de diagnostic est coupé par défaut. Pour l'activer en cas de problème, lance la commande ci-dessous et redémarre l'app ; les textes sont masqués dans `~/Library/Logs/NotchIsland/live-activities.log`.

```bash
defaults write com.ajoaquim.notchisland debug.liveLog -bool true
```

---

## 🖱 Utilisation

- **Survole** l'encoche → elle s'ouvre (ignoré pendant que tu tapes, pour qu'un frôlement du trackpad ne l'ouvre pas).
- **Clic droit** sur l'encoche ouverte → *Réglages* / *lancement à l'ouverture* / *Quitter*.
- **Ouvre l'app une deuxième fois** pendant qu'elle tourne → Réglages.
- **Glisse des fichiers** sur l'encoche → ils vont sur l'étagère. Double-clic pour ouvrir, glisser pour les reprendre, ⇪ pour AirDrop.
- **Clique sur la pochette** → ouvre l'app de musique.
- **Prévisualise les bannières** depuis les Réglages, ou depuis la fenêtre d'accueil au premier lancement.

---

## Configuration requise

- macOS **13 Ventura** ou plus récent (l'onde en direct demande **14.2+**)
- Apple Silicon ou Intel
- Idéal sur un MacBook à encoche. Si aucun écran à encoche n'est actif (capot fermé sur un écran externe, par exemple), l'île se cache, sauf si tu actives l'encoche virtuelle dans les Réglages.

---

## Compiler

```bash
git clone https://github.com/Andre27aj/NotchIsland.git
cd NotchIsland
./build.sh            # → build/NotchIsland.app
./build.sh --install  # compile, installe et lance
```

Pas besoin de projet Xcode : c'est un seul fichier SwiftUI (`Sources/main.swift`), compilé avec `swiftc`.
Avec un Apple Developer ID, tu peux signer et notarier : `SIGN_ID="Developer ID Application: …" NOTARY_PROFILE=<profil> ./build.sh`.
L'icône est dessinée en code (`Sources/icon.swift`).

## Désinstaller

1. Clic droit sur l'encoche ouverte → décoche le lancement à l'ouverture → **Quitter**.
2. Supprime `/Applications/NotchIsland.app`.

---

## 🗺 Feuille de route

- [x] Volume et luminosité dans l'encoche
- [ ] Défiler sur l'encoche pour changer le volume
- [ ] Calendrier : prochain événement
- [ ] Minuteur / Pomodoro sur les côtés de l'encoche
- [ ] Historique du presse-papiers

Une idée ou un bug ? **[Ouvre une issue](https://github.com/Andre27aj/NotchIsland/issues)**. Les PR sont les bienvenues !

<div align="center">
<br/>

Fait avec ❤️ par **[André Joaquim](https://github.com/Andre27aj)** · Licence MIT

Si l'app te plaît, laisse une ⭐, ça aide vraiment !

</div>
