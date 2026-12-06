#!/bin/bash
# Build the offscreen GLES3 benchmark APK without Gradle.
# Usage: ANDROID_HOME=~/Library/Android/sdk ./build.sh
# Then:  adb install -r build/gpu-offbench.apk
#        adb shell am start -n com.mmadwn.gpuoffbench/.MainActivity \
#          --ei width 1280 --ei height 720 --ei steps 128 --ei seconds 10 --es sync read1
#        (fragment throughput: shader mode, steps scales raymarch cost)
#
#        adb shell am start -n com.mmadwn.gpuoffbench/.MainActivity \
#          --es mode draws --ei draws 2000 --ei seconds 5
#        (draw-call submission throughput: N tiny quads per frame)
#        adb logcat -s GPUOFFBENCH
#
# sync modes: fence | finish | read1 | readfull  (read1 is the calibrated one:
# frame time scales linearly with steps, confirming GPU sync)
set -euo pipefail
cd "$(dirname "$0")"

SDK="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
BT="$(ls -d "$SDK"/build-tools/* | sort -V | tail -1)"
AJ="$(ls -d "$SDK"/platforms/android-* | sort -V | tail -1)/android.jar"
JAVAC="${JAVAC:-/Applications/Android Studio.app/Contents/jbr/Contents/Home/bin/javac}"
[ -x "$JAVAC" ] || JAVAC=javac

rm -rf build && mkdir -p build/classes build/dex
"$JAVAC" -source 17 -target 17 -classpath "$AJ" -d build/classes src/com/mmadwn/gpuoffbench/*.java
"$BT/d8" --lib "$AJ" --min-api 26 --output build/dex build/classes/com/mmadwn/gpuoffbench/*.class
"$BT/aapt2" link -o build/base.apk -I "$AJ" --manifest AndroidManifest.xml
(cd build/dex && zip -q -j ../base.apk classes.dex)
"$BT/zipalign" -f 4 build/base.apk build/aligned.apk

KS="$HOME/.android/debug.keystore"
if [ ! -f "$KS" ]; then
  keytool -genkeypair -keystore "$KS" -storepass android -keypass android \
    -alias androiddebugkey -keyalg RSA -keysize 2048 -validity 10000 \
    -dname "CN=Android Debug,O=Android,C=US" >/dev/null
fi
"$BT/apksigner" sign --ks "$KS" --ks-pass pass:android --key-pass pass:android \
  --ks-key-alias androiddebugkey --out build/gpu-offbench.apk build/aligned.apk
echo "built build/gpu-offbench.apk"
