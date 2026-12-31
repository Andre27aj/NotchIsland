#!/bin/bash
# NotchIsland — one-line installer
#   curl -fsSL https://raw.githubusercontent.com/Andre27aj/NotchIsland/main/install.sh | bash
set -euo pipefail

echo ""
echo "  🏝️  NotchIsland installer"
echo ""

if [[ "$(uname)" != "Darwin" ]]; then
  echo "❌ NotchIsland only runs on macOS."; exit 1
fi

if ! command -v swiftc >/dev/null; then
  echo "❌ Xcode Command Line Tools are missing."
  echo "   Run: xcode-select --install   — then run this installer again."
  xcode-select --install 2>/dev/null || true
  exit 1
fi

WORK="$(mktemp -d)"
echo "⬇️  Downloading sources…"
curl -fsSL "https://github.com/Andre27aj/NotchIsland/archive/refs/heads/main.tar.gz" | tar xz -C "$WORK"

cd "$WORK/NotchIsland-main"
./build.sh --install

echo ""
echo "🎉 Done! Hover the notch to open NotchIsland."
echo "   Allow the permissions macOS asks for (Spotify/Music, system audio, Accessibility)."
echo "   Screen Recording is optional: it is only used for Live Activity logos."
