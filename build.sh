#!/bin/bash
# Build NotchIsland.app (universal arm64 + x86_64)
#   ./build.sh            → build/NotchIsland.app + build/NotchIsland.zip
#   ./build.sh --install  → same, then installs to /Applications and launches
set -euo pipefail
cd "$(dirname "$0")"

OUT="build"
APP="$OUT/NotchIsland.app"
MIN_OS="13.0"

command -v swiftc >/dev/null || { echo "❌ swiftc not found — run: xcode-select --install"; exit 1; }

rm -rf "./${OUT:?}"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$OUT/AppIcon.iconset"

echo "🎨 Generating icon…"
swiftc -O Sources/icon.swift -o "$OUT/iconbuilder"
"$OUT/iconbuilder" "$OUT/icon_1024.png"
for s in 16 32 128 256 512; do
  sips -z $s $s "$OUT/icon_1024.png" --out "$OUT/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$OUT/icon_1024.png" --out "$OUT/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$OUT/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

echo "🔨 Compiling (arm64 + x86_64)…"
for arch in arm64 x86_64; do
  swiftc -O -target "$arch-apple-macos$MIN_OS" Sources/main.swift -o "$OUT/NotchIsland-$arch"
done
lipo -create "$OUT/NotchIsland-arm64" "$OUT/NotchIsland-x86_64" -output "$APP/Contents/MacOS/NotchIsland"

cp Resources/Info.plist "$APP/Contents/Info.plist"
codesign --force --deep --sign - "$APP"
(cd "$OUT" && ditto -c -k --keepParent NotchIsland.app NotchIsland.zip)
echo "✅ Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  DEST="/Applications"
  [ -w "$DEST" ] || { DEST="$HOME/Applications"; mkdir -p "$DEST"; }
  pkill -x NotchIsland 2>/dev/null || true
  sleep 0.5
  rm -rf "${DEST:?}/NotchIsland.app"
  cp -R "$APP" "$DEST/"
  xattr -cr "$DEST/NotchIsland.app" 2>/dev/null || true
  open "$DEST/NotchIsland.app"
  echo "✅ Installed to $DEST/NotchIsland.app and launched"
fi
