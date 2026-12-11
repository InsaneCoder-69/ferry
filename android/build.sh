#!/bin/bash
# Builds build/Ferry.apk with the bare SDK tools (no Gradle, no dependencies). Needs JDK 17+ and
# Android SDK platform 36 + build-tools 36.0.0. Debug-signed with ~/.android/debug.keystore.
set -euo pipefail
cd "$(dirname "$0")"
SDK="${ANDROID_HOME:-/opt/homebrew/share/android-commandlinetools}"
BT="$SDK/build-tools/36.0.0"; JAR="$SDK/platforms/android-36/android.jar"
export JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@21}"; export PATH="$JAVA_HOME/bin:$PATH"
rm -rf build && mkdir -p build/classes build/dex
"$BT/aapt2" compile --dir res -o build/res.zip
"$BT/aapt2" link -o build/base.apk -I "$JAR" --manifest AndroidManifest.xml build/res.zip --java build/gen
javac --release 17 -nowarn -Xlint:none -cp "$JAR" -d build/classes $(find src build/gen -name '*.java')
# Host-side check, not packed: the Mac beacon token matches the Mac's derivation (same vector as ferry-harness).
mkdir -p build/test && javac --release 17 -nowarn -Xlint:none -cp build/classes -d build/test $(find test -name '*.java')
java -cp build/classes:build/test io.github.ferry_mtp.ferry.MacTokenTest
java -cp build/classes:build/test io.github.ferry_mtp.ferry.BleWireTest
java -cp build/classes:build/test io.github.ferry_mtp.ferry.PrivNetRulesTest
# Same for the device keyring: pair secrets, join numbers and list text match the Mac's (ferry-harness vectors).
java -cp build/classes:build/test io.github.ferry_mtp.ferry.KeyringTest
# The bug-report log export removes the same personal fields as the Mac's (LogRedact vectors).
java -cp build/classes:build/test io.github.ferry_mtp.ferry.LogRedactTest
# Relay room id and token (P3.2) match the Mac's (RelayToken vectors).
java -cp build/classes:build/test io.github.ferry_mtp.ferry.RelayTokenTest
java -cp build/classes:build/test io.github.ferry_mtp.ferry.RelaySocketTest
"$BT/d8" --release --min-api 33 --lib "$JAR" --output build/dex $(find build/classes -name '*.class')
cp build/base.apk build/unsigned.apk
(cd build/dex && zip -q ../unsigned.apk classes.dex)
"$BT/zipalign" -f 4 build/unsigned.apk build/aligned.apk
KS="$HOME/.android/debug.keystore"
[ -f "$KS" ] || keytool -genkeypair -keystore "$KS" -storepass android -keypass android -alias androiddebugkey \
    -keyalg RSA -validity 10000 -dname "CN=Android Debug,O=Android,C=US" >/dev/null 2>&1
# P0.2: a release key is used only when named (never in the repo); else the debug key, so CI keeps working.
if [ -n "${FERRY_RELEASE_KS:-}" ]; then
  "$BT/apksigner" sign --ks "$FERRY_RELEASE_KS" --ks-pass env:FERRY_RELEASE_KS_PASS --ks-key-alias "${FERRY_RELEASE_ALIAS:-ferry}" --out build/Ferry.apk build/aligned.apk
else
  "$BT/apksigner" sign --ks "$KS" --ks-pass pass:android --out build/Ferry.apk build/aligned.apk
fi
ls -l build/Ferry.apk
