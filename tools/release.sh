#!/bin/bash
# Yayin paketleri: Apple Silicon ve Intel icin ayri DMG, dist/ altina.
#
# NOT: beta.22 ve oncesinin guncelleyicisi yalniz zip acabiliyor. Gecis
# zip'i ve DMG secen guncelleyici hazir olmadan bunlari yayinlama.
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
mkdir -p "$DIST"

for ARCH in arm64 x86_64; do
  case "$ARCH" in arm64) LABEL=AppleSilicon ;; x86_64) LABEL=Intel ;; esac
  STAGE="$ROOT/build/dmg-$ARCH"
  rm -rf "$STAGE" && mkdir -p "$STAGE"
  ARCH="$ARCH" APP="$STAGE/AndrOS.app" "$ROOT/tools/bundle.sh"

  # Yanlis mimari pakete girmesin.
  for bin in Contents/MacOS/AndrOS \
             Contents/Resources/AndrOSAudio.driver/Contents/MacOS/AndrOSAudio \
             Contents/Library/SystemExtensions/dev.naer.andros.camera.systemextension/Contents/MacOS/AndrOSCamera; do
    got="$(lipo -archs "$STAGE/AndrOS.app/$bin")"
    [ "$got" = "$ARCH" ] || { echo "HATA: $bin mimarisi $got, beklenen $ARCH"; exit 1; }
  done

  VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$STAGE/AndrOS.app/Contents/Info.plist")"
  ln -s /Applications "$STAGE/Applications"
  OUT="$DIST/AndrOS-${VERSION}-macOS_${LABEL}.dmg"
  hdiutil create -volname "AndrOS" -srcfolder "$STAGE" -ov -format UDZO "$OUT" >/dev/null
  hdiutil verify "$OUT" >/dev/null 2>&1
  echo "Hazir: $OUT"
done
( cd "$DIST" && shasum -a 256 *.dmg | tee SHA256SUMS )
