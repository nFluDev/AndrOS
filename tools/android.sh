#!/bin/bash
# Android uygulamasini derler ve (cihaz varsa) yukler.
#
# Gradle ve Android SDK, AndrOS'un kendi destek klasorunde tutuluyor:
# sistem geneline bir sey kurulmuyor, silmek isteyince tek klasor.
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SUPPORT="$HOME/Library/Application Support/AndrOS"
GRADLE="$SUPPORT/tools/gradle-8.11.1/bin/gradle"
SDK="$SUPPORT/android-sdk"

[ -x "$GRADLE" ] || { echo "Gradle yok: $GRADLE"; exit 1; }
[ -d "$SDK" ]    || { echo "Android SDK yok: $SDK"; exit 1; }

export ANDROID_HOME="$SDK"
# Gradle 8.11 en fazla JDK 23 ile calisiyor.
J="$(ls -d "$HOME"/.gradle/jdks/*-21-*/*/Contents/Home 2>/dev/null | head -1)"
if [ -n "$J" ]; then export JAVA_HOME="$J"; fi

cd "$ROOT/android"
"$GRADLE" --no-daemon "${1:-assembleDebug}"

APK="$ROOT/android/app/build/outputs/apk/debug/app-debug.apk"
echo "APK: $APK ($(du -h "$APK" | cut -f1))"

if [ "$2" = "install" ]; then
  ADB="$SDK/platform-tools/adb"
  "$ADB" install -r "$APK"
  echo "Yuklendi."
fi
