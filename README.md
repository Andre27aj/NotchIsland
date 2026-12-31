<div align="center">

<sub>**English** · [Français](README.fr.md)</sub>

<img src="docs/logo.svg" width="128" alt="NotchIsland logo"/>

# NotchIsland

**Turn your MacBook notch into a Dynamic Island.**
Music, AirPods, notifications and battery, right where your eyes already are.

[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-000?logo=apple&logoColor=white)](#requirements)
[![Swift](https://img.shields.io/badge/Swift-SwiftUI-F05138?logo=swift&logoColor=white)](Sources/main.swift)
[![License: MIT](https://img.shields.io/badge/license-MIT-1ed760)](LICENSE)
[![Latest release](https://img.shields.io/github/v/release/Andre27aj/NotchIsland?color=9646ff&label=release)](https://github.com/Andre27aj/NotchIsland/releases/latest)

<br/>

<img src="docs/demo.svg" width="760" alt="NotchIsland expanded over the menu bar"/>

<br/>

**[⬇️ Download](https://github.com/Andre27aj/NotchIsland/releases/latest/download/NotchIsland.zip)** · **[🌐 Website](https://ajoaquim.com/#notchisland)** · **[🛠 Build from source](#build-from-source)**

</div>

---

## ✨ Features

| | |
|---|---|
| 🎵 **Now Playing** | Artwork, title, artist and controls for Spotify, Apple Music and the Héon browser. Click or drag the progress bar to seek. |
| 🌊 **Live waveform** | Little iPhone-style bars that follow the **real** audio level of your Mac (YouTube, Discord, games…). Silent = no animation. |
| 🎨 **Adaptive colors** | The waveform and progress bar take the dominant color of the album cover. |
| 🎧 **AirPods** | Connect your AirPods and the notch pops open with left / right / case battery rings. |
| 📱 **iPhone Live Activities** | *New in 1.5.* Live Activities from your iPhone (scores, deliveries, timers…) move into the notch, Dynamic Island style: score in the wings, big banner when it changes, team logos when Screen Recording is allowed. |
| ⬇️ **Downloads** | *New in 1.5.* A short “Download finished” banner (Héon, Safari…), can be turned off. |
| 💬 **Notifications** | Discord, iMessage and every other app show up briefly inside the notch. |
| 🔆 **Volume & brightness** | Replaces the macOS HUD with a slim bar in the notch. ⇧⌥ + key for fine steps. |
| 🎙 **Mic & camera** | Orange / green dots in the notch, with the app that is listening. |
| 🔋 **Battery** | Charging animation with time until full, and a red alert at 20 % and 10 %. |
| 📁 **File shelf** | Drop files on the notch, drag them back out anywhere, or AirDrop them in one click. |
| ⚙️ **Settings** | Turn every module on or off, tune the hover delay, preview the banners. |
| 🖥 **Virtual notch** | Optional, off by default: draws the island at the top of the main screen when no screen has a notch. |
| 🌍 **English & French** | The interface is in French if that is your Mac's preferred language, in English otherwise. |
| 🔄 **Update alerts** | Checks GitHub Releases and opens the new version's page; you install it yourself. |
| 🚀 **Launch at login** | Starts with your Mac. No Dock icon, no clutter. |

### Built to sip, not gulp 🔋

NotchIsland is event-driven, with no busy loops:

- Spotify & Music **push** their changes, so the app never polls them.
- Battery and audio-device changes come from macOS notifications.
- The audio meter only runs while something actually uses the speakers, and sleeps after 3 s of silence.
- Animations run at 30 fps and are fully paused when nothing plays.
- The mouse is tracked by events only; movements far from the notch are ignored instantly.

---

## 📦 Install

### Option 1: one command (recommended)

Open **Terminal** and paste:

```bash
curl -fsSL https://raw.githubusercontent.com/Andre27aj/NotchIsland/main/install.sh | bash
```

It downloads the source, builds it on your Mac, installs it to `/Applications` and launches it.
You need the Xcode Command Line Tools (`xcode-select --install`); the installer tells you if they're missing.

### Option 2: download the app

1. Download **[NotchIsland.zip](https://github.com/Andre27aj/NotchIsland/releases/latest/download/NotchIsland.zip)** and unzip it.
2. Move `NotchIsland.app` to **Applications**.
3. The app is not notarized by Apple, so run this once:
   ```bash
   xattr -cr /Applications/NotchIsland.app
   ```
   (or right-click the app → **Open** → **Open**).

---

## 🔐 Permissions

macOS asks for a few permissions. Each one unlocks a feature.

| Permission | Why |
|---|---|
| **Automation → Spotify / Music / Héon** | Read the current track and control playback |
| **System audio recording** | Measure the sound level to animate the waveform (nothing is recorded) |
| **Accessibility** | Read incoming notifications and iPhone Live Activities, and catch the volume / brightness keys to replace the macOS HUD |
| **Bluetooth** | Show your AirPods battery when they connect |
| **Screen Recording** (optional) | Copy the logos shown in Live Activities, such as team logos (macOS 14+) |

You can refuse any of them; the related feature is simply disabled.

**Privacy.** The app goes online to check GitHub for updates (you can turn this off in Settings) and to fetch album artwork. The diagnostic log is off by default. To turn it on for troubleshooting, run the command below and restart the app; texts are masked in `~/Library/Logs/NotchIsland/live-activities.log`.

```bash
defaults write com.ajoaquim.notchisland debug.liveLog -bool true
```

---

## 🖱 Usage

- **Hover** the notch → it expands (ignored while you type, so a brushed trackpad won't open it).
- **Right-click** the expanded notch → *Settings…* / *Launch at login* / *Quit*.
- **Open the app again** while it runs → Settings.
- **Drag files** onto the notch → they go to the shelf. Double-click to open, drag out to move, ⇪ to AirDrop.
- **Click the artwork** → opens the music app.
- **Preview the banners** from Settings (or from the welcome window on first launch) to see them with sample data.

---

## Requirements

- macOS **13 Ventura** or later (live audio waveform needs **14.2+**)
- Apple Silicon or Intel
- Best on a MacBook with a notch. When no notched screen is active (e.g. lid closed on an external display), the island hides itself unless you turn on the virtual notch in Settings.

---

## Build from source

```bash
git clone https://github.com/Andre27aj/NotchIsland.git
cd NotchIsland
./build.sh            # → build/NotchIsland.app
./build.sh --install  # build + install + launch
```

No Xcode project needed: it's a single SwiftUI file (`Sources/main.swift`) compiled with `swiftc`.
With an Apple Developer ID you can sign and notarize: `SIGN_ID="Developer ID Application: …" NOTARY_PROFILE=<profile> ./build.sh`.
The icon is drawn in code (`Sources/icon.swift`).

## Uninstall

1. Right-click the expanded notch → uncheck **Launch at login** → **Quit**.
2. Delete `/Applications/NotchIsland.app`.

---

## 🗺 Roadmap

- [x] Volume & brightness HUD in the notch
- [ ] Scroll on the notch to change volume
- [ ] Calendar: next event
- [ ] Timer / Pomodoro in the notch wings
- [ ] Clipboard history

Ideas or bugs? **[Open an issue](https://github.com/Andre27aj/NotchIsland/issues)**. PRs are welcome!

<div align="center">
<br/>

Made with ❤️ by **[André Joaquim](https://github.com/Andre27aj)** · MIT License

If you like it, leave a ⭐. It really helps!

</div>
