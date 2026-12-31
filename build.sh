#!/bin/bash
# Build NotchIsland.app (universal arm64 + x86_64)
#   ./build.sh            → build/NotchIsland.app + build/NotchIsland.zip
#   ./build.sh --install  → same, then installs to /Applications and launches
#
# Optional signing (otherwise ad-hoc):
#   SIGN_ID="Developer ID Application: Name (TEAMID)"  → hardened runtime + entitlements
#   NOTARY_PROFILE=<keychain profile>                  → notarize + staple
#     (create it once: xcrun notarytool store-credentials <profile> --apple-id … --team-id …)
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
cp -R Resources/*.lproj "$APP/Contents/Resources/"   # demandes d'autorisation en français / anglais
if [[ -n "${SIGN_ID:-}" ]]; then
  echo "🔏 Signing with $SIGN_ID…"
  codesign --force --deep --options runtime --timestamp \
    --entitlements Resources/NotchIsland.entitlements --sign "$SIGN_ID" "$APP"
else
  codesign --force --deep --sign - "$APP"
fi
(cd "$OUT" && ditto -c -k --keepParent NotchIsland.app NotchIsland.zip)

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  [[ -n "${SIGN_ID:-}" ]] || { echo "❌ NOTARY_PROFILE needs SIGN_ID"; exit 1; }
  echo "📮 Notarizing…"
  xcrun notarytool submit "$OUT/NotchIsland.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
  rm "$OUT/NotchIsland.zip"
  (cd "$OUT" && ditto -c -k --keepParent NotchIsland.app NotchIsland.zip)
fi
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
