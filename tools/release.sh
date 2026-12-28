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
# GECIS ZIP'I: beta.22 ve oncesi yalniz zip acabiliyor. Iki mimariyi
# birlestirip yeniden imzaliyoruz.
UNI="$ROOT/build/universal/AndrOS.app"
rm -rf "$ROOT/build/universal" && mkdir -p "$ROOT/build/universal"
cp -R "$ROOT/build/dmg-arm64/AndrOS.app" "$UNI"
EXT=Contents/Library/SystemExtensions/dev.naer.andros.camera.systemextension
DRV=Contents/Resources/AndrOSAudio.driver
for bin in Contents/MacOS/AndrOS $DRV/Contents/MacOS/AndrOSAudio $EXT/Contents/MacOS/AndrOSCamera; do
  lipo -create "$ROOT/build/dmg-arm64/AndrOS.app/$bin" "$ROOT/build/dmg-x86_64/AndrOS.app/$bin" -output "$UNI/$bin"
done
source "$ROOT/tools/signing.sh"
SIGN=(--force --sign "$ANDROS_SIGN_IDENTITY" --keychain "$ANDROS_SIGN_KEYCHAIN")
codesign "${SIGN[@]}" --entitlements "$ROOT/mac/CameraExtension/Extension.entitlements" "$UNI/$EXT"
codesign "${SIGN[@]}" "$UNI/$DRV"
codesign "${SIGN[@]}" --entitlements "$ROOT/mac/CameraExtension/App.entitlements" "$UNI"
codesign --verify --deep --strict "$UNI"
rm -f "$DIST/AndrOS-${VERSION}-macOS.zip"
ditto -c -k --keepParent "$UNI" "$DIST/AndrOS-${VERSION}-macOS.zip"
( cd "$DIST" && shasum -a 256 AndrOS-${VERSION}-* | tee SHA256SUMS )
