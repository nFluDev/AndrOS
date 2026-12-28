#!/bin/bash
# AndrOS.app paketini olusturur. LSUIElement=1 -> dock'ta HIC gorunmez,
# yalniz menu cubugunda tek simge birakir.
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Hedef mimari: ARCH=arm64 | x86_64 (varsayilan: bu makine). Surucu ve
# kamera uzantisi betikleri de ayni degiskeni okuyor.
export ARCH="${ARCH:-$(uname -m)}"
APP="${APP:-$ROOT/build/AndrOS.app}"

SWIFT=(swift build -c release --package-path "$ROOT/mac" --triple "${ARCH}-apple-macosx14.0"
       --scratch-path "$ROOT/mac/.build/$ARCH")
"${SWIFT[@]}"
BIN="$("${SWIFT[@]}" --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/AndrOSApp" "$APP/Contents/MacOS/AndrOS"
# Sunucu jar'ini paketin icine goem: sistemdeki scrcpy kurulumuna bagimli kalma.
cp "$ROOT/vendor/scrcpy-server" "$APP/Contents/Resources/scrcpy-server"
cp "$ROOT/vendor/VERSION"       "$APP/Contents/Resources/VERSION"
# Temiz klonda .icns yok (build/ git disinda); iconset'ten uret.
[ -f "$ROOT/build/AndrOS.icns" ] || iconutil -c icns "$ROOT/build/AndrOS.iconset" -o "$ROOT/build/AndrOS.icns"
cp "$ROOT/build/AndrOS.icns"    "$APP/Contents/Resources/AndrOS.icns"

# Ses surucusu PAKETIN ICINDE geliyor: uygulamayi indiren herkes
# kaynaktan derlemeden kurabilsin (kurulumu uygulama kendi yapiyor,
# macOS'un parola penceresiyle).
"$ROOT/tools/audio-driver.sh" >/dev/null
cp -R "$ROOT/build/AndrOSAudio.driver" "$APP/Contents/Resources/AndrOSAudio.driver"

# Sanal kamera SISTEM UZANTISI. Uygulamanin icinden kuruluyor; macOS
# yalnizca Contents/Library/SystemExtensions altindakini kabul ediyor
# ve uygulamanin /Applications altinda olmasini sart kosuyor.
"$ROOT/tools/camera-extension.sh" >/dev/null
mkdir -p "$APP/Contents/Library/SystemExtensions"
cp -R "$ROOT/build/AndrOSCamera.systemextension" \
      "$APP/Contents/Library/SystemExtensions/dev.naer.andros.camera.systemextension"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>              <string>AndrOS</string>
    <key>CFBundleDisplayName</key>       <string>AndrOS</string>
    <key>CFBundleIdentifier</key>        <string>dev.naer.andros</string>
    <key>CFBundleExecutable</key>        <string>AndrOS</string>
    <key>CFBundlePackageType</key>       <string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0-beta.22</string>
    <key>CFBundleVersion</key>           <string>1</string>
    <!-- Gorusmede mikrofon: izin metni OLMADAN macOS uygulamayi
         sessizce olduruyor, hata da vermiyor. -->
    <key>NSMicrophoneUsageDescription</key>
    <string>AndrOS görüşmelerinde konuşabilmen için mikrofonu kullanır.</string>
    <key>NSCameraUsageDescription</key>
    <string>AndrOS görüntülü görüşmelerde kamerayı kullanır.</string>
    <key>LSMinimumSystemVersion</key>    <string>14.0</string>
    <key>NSHighResolutionCapable</key>   <true/>
    <key>CFBundleIconFile</key>          <string>AndrOS</string>
</dict>
</plist>
PLIST

# IMZA KIMLIGI: sabit bir sertifika. Ad-hoc imza her derlemede
# degisiyor ve macOS'un izin veritabani izni imzaya bagladigi icin
# "Erisilebilirlik" izni her guncellemede sessizce gecersiz oluyordu
# (listede isaretli gorunuyor ama calismiyor). Ayrinti: tools/signing.sh
SIGN_ARGS=(--sign -)
if source "$ROOT/tools/signing.sh" 2>/dev/null && [ -n "$ANDROS_SIGN_IDENTITY" ]; then
  SIGN_ARGS=(--sign "$ANDROS_SIGN_IDENTITY" --keychain "$ANDROS_SIGN_KEYCHAIN")
else
  echo "  (sabit imza kimligi kurulamadi, ad-hoc imzalaniyor)"
fi

# Once uzanti, sonra uygulama: ic paketler disaridan once imzalanmali.
codesign --force "${SIGN_ARGS[@]}" --entitlements "$ROOT/mac/CameraExtension/Extension.entitlements" \
    "$APP/Contents/Library/SystemExtensions/dev.naer.andros.camera.systemextension" 2>/dev/null || true
codesign --force "${SIGN_ARGS[@]}" "$APP/Contents/Resources/AndrOSAudio.driver" 2>/dev/null || true
codesign --force "${SIGN_ARGS[@]}" --entitlements "$ROOT/mac/CameraExtension/App.entitlements" \
    "$APP" 2>/dev/null || echo "  (imzasiz, sorun degil)"
codesign -d -r- "$APP" 2>&1 | grep -q "certificate root" \
    && echo "  imza: sabit kimlik (izinler guncellemeden sonra da gecerli)" \
    || echo "  imza: ad-hoc (izinler her guncellemede yenilenmeli)"
echo "Hazir: $APP"
