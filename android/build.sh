#!/usr/bin/env bash
# Build an installable APK using only the Android SDK and JDK tools.
set -euo pipefail
cd "$(dirname "$0")"
android_root=$PWD
repo_root=$(cd .. && pwd)
sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}
VERSION=${VERSION:-0.4.0}
platform=35
tools="$sdk/build-tools/35.0.0"
jar="$sdk/platforms/android-$platform/android.jar"
viewer=${WALKTHROUGH_VIEWER_DIST:-$repo_root/viewer/dist}
out="$android_root/build/output"
if [[ ! -f $jar || ! -x $tools/aapt2 ]]; then
    echo 'Install platforms;android-35 and build-tools;35.0.0 with sdkmanager, then set ANDROID_HOME.' >&2; exit 1
fi
if [[ ! -s $viewer/index.html || ! -d $viewer/assets ]]; then
    echo 'Build the shared viewer first: cd viewer && npm ci && npm run build' >&2; exit 1
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/classes" "$work/dex" "$work/assets/viewer" "$out"
cp -R "$viewer"/. "$work/assets/viewer"
cp assets/native-save.js "$work/assets/native-save.js"
if [[ -n ${JAVA_HOME:-} ]]; then export PATH="$JAVA_HOME/bin:$PATH"; fi
javac --release 8 -d "$work/classes" src/org/openwalkthrough/android/ViewerOrigin.java tests/ViewerOriginTest.java
java -cp "$work/classes" org.openwalkthrough.android.ViewerOriginTest
rm "$work/classes/org/openwalkthrough/android/ViewerOriginTest.class"
javac -encoding UTF-8 --release 8 -cp "$jar" -d "$work/classes" src/org/openwalkthrough/android/*.java
jar cf "$work/classes.jar" -C "$work/classes" .
"$tools/d8" --release --min-api 26 --lib "$jar" --output "$work/dex" "$work/classes.jar"
"$tools/aapt2" compile --dir res -o "$work/res.zip"
"$tools/aapt2" link -I "$jar" --manifest AndroidManifest.xml "$work/res.zip" -A "$work/assets" \
    --min-sdk-version 26 --target-sdk-version 35 --version-code 18 --version-name "${VERSION#v}" -o "$work/app.apk"
python3 - "$work/app.apk" "$work/dex/classes.dex" <<'PYTHON'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], mode="a", compression=zipfile.ZIP_STORED) as apk:
    apk.write(sys.argv[2], "classes.dex")
PYTHON
"$tools/zipalign" -p 4 "$work/app.apk" "$work/aligned.apk"
# A private development key stays on this machine; distribute the unsigned release for owner signing.
key=${ANDROID_USER_HOME:-$HOME/.android}/openwalkthrough-debug.keystore
mkdir -p "$(dirname "$key")"
if [[ ! -e $key ]]; then
    candidate_dir=$(mktemp -d "$(dirname "$key")/.openwalkthrough-key.XXXXXX")
    (umask 077; keytool -genkeypair -keystore "$candidate_dir/key" -storepass android -keypass android -alias androiddebugkey -keyalg RSA -keysize 2048 -validity 10000 -dname 'CN=Android Debug,O=Android,C=US')
    # Concurrent builds keep the first completed developer key.
    if ! ln "$candidate_dir/key" "$key" 2>/dev/null && [[ ! -e $key ]]; then rm -rf "$candidate_dir"; exit 1; fi
    rm -rf "$candidate_dir"
fi
"$tools/apksigner" sign --ks "$key" --ks-key-alias androiddebugkey --ks-pass pass:android --key-pass pass:android \
    --v4-signing-enabled false --out "$work/signed.apk" "$work/aligned.apk"
"$tools/apksigner" verify "$work/signed.apk"
install -m 644 "$work/aligned.apk" "$out/OpenWalkthrough-android-unsigned.apk"
install -m 644 "$work/signed.apk" "$out/OpenWalkthrough-android-debug.apk"
