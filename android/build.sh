#!/bin/bash
# Builds the phone app with the bare SDK tools (no Gradle). Needs JDK 17+ and Android SDK platform 36 + build-tools
# 36.0.0. Debug-signed with ~/.android/debug.keystore unless FERRY_RELEASE_KS names a release key.
# Two builds (P3.9), same package and signing, so either installs over the other:
#   FERRY_FLAVOR=github (default) -> build/Ferry.apk: far-apart wake by Firebase Cloud Messaging (Google Play
#       services phones) or UnifiedPush. Needs the Firebase libraries in libs/fcm (push/fcm-libs.sh) and, for FCM
#       to be on, push.properties (see push.properties.example; without it FCM is off and the build says so).
#   FERRY_FLAVOR=fdroid -> build/Ferry-fdroid.apk: no Google code or manifest entries at all; UnifiedPush only.
# With FERRY_FLAVOR unset and libs/fcm missing (CI, a fresh checkout), build/Ferry.apk is built without FCM, with a note.
set -euo pipefail
cd "$(dirname "$0")"
SDK="${ANDROID_HOME:-/opt/homebrew/share/android-commandlinetools}"
BT="$SDK/build-tools/36.0.0"; JAR="$SDK/platforms/android-36/android.jar"
export JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@21}"; export PATH="$JAVA_HOME/bin:$PATH"
FLAVOR="${FERRY_FLAVOR:-github}"
FCM=libs/fcm
case "$FLAVOR" in
  github) OUT=build/Ferry.apk; USE_FCM=1 ;;
  fdroid) OUT=build/Ferry-fdroid.apk; USE_FCM=0 ;;
  *) echo "FERRY_FLAVOR must be github or fdroid" >&2; exit 2 ;;
esac
if [ "$USE_FCM" = 1 ] && [ ! -d "$FCM" ]; then
  if [ -n "${FERRY_FLAVOR:-}" ]; then
    echo "github build needs the Firebase libraries: run android/push/fcm-libs.sh --fetch (or --from <dir>), or build FERRY_FLAVOR=fdroid" >&2
    exit 1
  fi
  # Default build (CI, a fresh checkout): never fail for lack of the libraries; build/Ferry.apk without FCM.
  echo "note: Firebase libraries not unpacked (android/push/fcm-libs.sh); building without FCM"
  USE_FCM=0
fi
if [ "$USE_FCM" = 1 ]; then FLAVOR_SRC=src-fcm; else FLAVOR_SRC=src-fdroid; fi
# FERRY_QUICK=1 (the dev deploy, kit/deploy.sh; never CI, localci or a release): nothing changed since the last APK
# of this flavor, debug-signed, means done, and the slow DirectStreamTest runs only when its code changed. Everything
# else (CI, localci, release.sh) builds and tests in full, as before.
if [ "${FERRY_QUICK:-}" = 1 ] && [ -z "${FERRY_RELEASE_KS:-}" ] && [ -f "$OUT" ] && [ -z "$(find AndroidManifest.xml build.sh src "$FLAVOR_SRC" res test push libs -newer "$OUT" -type f 2>/dev/null | head -1)" ]; then
  echo "$OUT is up to date (quick build)"; exit 0
fi
# Each build works in build/<flavor>/ and leaves the other build's APK in place.
mkdir -p build && find build -mindepth 1 -maxdepth 1 ! -name 'Ferry*.apk' ! -name 'Ferry*.apk.idsig' ! -name github ! -name fdroid ! -name .directstream-pass -exec rm -rf {} +
W="build/$FLAVOR"; rm -rf "$W" "$OUT" "$OUT.idsig" && mkdir -p "$W/classes" "$W/dex" "$W/gen"

# Manifest: AndroidManifest.xml is the shared base; the github build adds push/fcm-manifest-*.xml.
if [ "$USE_FCM" = 1 ]; then
  awk -v top=push/fcm-manifest-top.xml -v app=push/fcm-manifest-app.xml '
    /^[[:space:]]*<application[[:space:]>]/ && !t { while ((getline l < top) > 0) print l; t=1 }
    /^[[:space:]]*<\/application>/ && !a { while ((getline l < app) > 0) print l; a=1 }
    { print } END { if (!t || !a) exit 1 }' AndroidManifest.xml > "$W/AndroidManifest.xml"
else
  cp AndroidManifest.xml "$W/AndroidManifest.xml"
fi

"$BT/aapt2" compile --dir res -o "$W/res.zip"
LIBCP=""; LIBJARS=()
if [ "$USE_FCM" = 1 ]; then
  # Firebase Messaging from unpacked AARs/jars (libs/fcm/<artifact>/: classes.jar, res/, proguard.txt; P3.1 spike).
  LIBRES=(); i=0
  for d in "$FCM"/*/; do
    [ -s "$d/classes.jar" ] && { LIBCP="$LIBCP:$d/classes.jar"; LIBJARS+=("$d/classes.jar"); }
    if [ -d "$d/res" ]; then i=$((i+1)); "$BT/aapt2" compile --dir "$d/res" -o "$W/lib$i.zip"; LIBRES+=("$W/lib$i.zip"); fi
  done
  # Libraries are the base, the app's own resources overlay them; R classes for the library packages whose code reads R.
  "$BT/aapt2" link -o "$W/base.apk" -I "$JAR" --manifest "$W/AndroidManifest.xml" "${LIBRES[@]}" -R "$W/res.zip" --auto-add-overlay \
      --extra-packages androidx.core:androidx.lifecycle.runtime:com.google.android.gms.base:com.google.android.gms.common \
      --java "$W/gen" --proguard "$W/aapt-rules.pro"
  # Firebase settings from push.properties, read line by line (never sourced); only these keys, only safe characters.
  PC="$W/gen/io/github/ferry_mtp/ferry/PushConfig.java"; mkdir -p "$(dirname "$PC")"
  app_id=""; api_key=""; project_id=""; sender_id=""
  if [ -f push.properties ]; then
    while IFS='=' read -r k v || [ -n "$k" ]; do
      k="$(echo "$k" | tr -d '[:space:]')"; v="$(echo "${v:-}" | tr -d '[:space:]')"
      case "$k" in ''|'#'*) continue ;; esac
      [[ "$v" =~ ^[A-Za-z0-9:._-]{1,200}$ ]] || { echo "push.properties: bad value for $k" >&2; exit 1; }
      case "$k" in app_id) app_id="$v" ;; api_key) api_key="$v" ;; project_id) project_id="$v" ;; sender_id) sender_id="$v" ;;
        *) echo "push.properties: unknown key $k" >&2; exit 1 ;; esac
    done < push.properties
  fi
  if [ -n "$app_id" ] && [ -n "$api_key" ] && [ -n "$project_id" ] && [ -n "$sender_id" ]; then ENABLED=true; else ENABLED=false
    echo "note: no complete android/push.properties; this github build has FCM off (UnifiedPush still works)"; fi
  cat > "$PC" <<JAVA
package io.github.ferry_mtp.ferry;
/** Generated by build.sh from push.properties (not committed). */
final class PushConfig {
    private PushConfig() {}
    static final boolean ENABLED = $ENABLED;
    static final String APP_ID = "$app_id", API_KEY = "$api_key", PROJECT_ID = "$project_id", SENDER_ID = "$sender_id";
}
JAVA
else
  "$BT/aapt2" link -o "$W/base.apk" -I "$JAR" --manifest "$W/AndroidManifest.xml" "$W/res.zip" --java "$W/gen"
fi
javac --release 17 -nowarn -Xlint:none -cp "$JAR$LIBCP" -d "$W/classes" $(find src "$FLAVOR_SRC" "$W/gen" -name '*.java')
# Host-side check, not packed: the Mac beacon token matches the Mac's derivation (same vector as ferry-harness).
mkdir -p "$W/test" && javac --release 17 -nowarn -Xlint:none -cp "$W/classes" -d "$W/test" $(find test -name '*.java')
T="$W/classes:$W/test"
# Host tests in parallel (one JVM each, ~1-2 s of start-up apiece): output in this order, any failure fails the build.
TESTS="Ed25519Test CopySignalTest MacSideTest DirectPathIpv4Test NowPlayingTest InstallPromptTest MirrorConsentTest SignerPinTest MacTokenTest BleWireTest PrivNetRulesTest FarGuardTest CableRouteTest CableWatchTest PresenceStateTest HeldLogTest NightCutTest KeyringTest LogRedactTest RelayTokenTest RelaySocketTest WakeTagTest DirectPathTest DirectStreamTest NamesTest LeftoverFrameTest TransfersTest EncoderPickTest PhoneLaneTest BatteryGapTest RelayWakeTest AppCatalogTest AudioBridgeTest QrMatrixTest FolderSyncTest"   # PhoneLaneTest: 12-13 phone → Mac big files over the cable; BatteryGapTest: P1.6 flip gap (same timeline as heldBackTests); RelayWakeTest: P3.8 wake relay apart from the room relay
# DirectStreamTest simulates loss and multi-MB streams in real time (~48 s of the ~60 s build): it runs when the direct
# path's code or its tests changed since it last passed (build/.directstream-pass), and only in a quick build.
DS_STAMP=build/.directstream-pass
if [ "${FERRY_QUICK:-}" = 1 ] && [ -f "$DS_STAMP" ] && [ -z "$(find src/io/github/ferry_mtp/ferry/Direct*.java src/io/github/ferry_mtp/ferry/Relay*.java src/io/github/ferry_mtp/ferry/Link.java test/io/github/ferry_mtp/ferry/Direct*.java -newer "$DS_STAMP" 2>/dev/null | head -1)" ]; then
  TESTS="${TESTS/DirectStreamTest/}"; echo "DirectStreamTest: unchanged since it last passed; skipped"
fi
# FERRY_NO_TESTS=1 (CI's second flavour only): the host tests already ran on the first build of the same sources.
[ "${FERRY_NO_TESTS:-}" = 1 ] && { TESTS=""; echo "host tests: skipped (FERRY_NO_TESTS, they ran on the other flavour)"; }
mkdir -p "$W/testout"; pids=""
# Run DirectStreamTest solo after the fast parallel suite so 30+ sibling JVMs cannot starve its real-time pacing checks.
RUN_DS=0
for t in $TESTS; do
  if [ "$t" = "DirectStreamTest" ]; then RUN_DS=1; continue; fi
  java -cp "$T" "io.github.ferry_mtp.ferry.$t" > "$W/testout/$t.txt" 2>&1 & pids="$pids $!"
done
fail=0; for p in $pids; do wait "$p" || fail=1; done
if [ "$RUN_DS" = 1 ]; then
  java -cp "$T" "io.github.ferry_mtp.ferry.DirectStreamTest" > "$W/testout/DirectStreamTest.txt" 2>&1 || fail=1
fi
for t in $TESTS; do cat "$W/testout/$t.txt"; done
[ "$fail" = 0 ] || { echo "phone host tests FAILED" >&2; exit 1; }
case " $TESTS " in *" DirectStreamTest "*) touch "$DS_STAMP" ;; esac
if [ "$USE_FCM" = 1 ]; then
  # R8 with the libraries' consumer rules (proguard.txt), as Gradle's minify would. Ferry's own code is kept whole and
  # unoptimized: R8 can't scope -dontoptimize to one package, so it is global (~+140 KB; quality over size).
  # Plain d8 would add ~2.8 MB of unused library code; R8 adds ~0.6 MB (docs/P3.1-SPIKE.md).
  (cat "$FCM"/*/proguard.txt "$W/aapt-rules.pro" 2>/dev/null; printf '%s\n' '-keep class io.github.ferry_mtp.** { *; }' \
     '-dontwarn **' '-dontobfuscate' '-dontoptimize' '-ignorewarnings') > "$W/rules.pro"
  (cd "$W/classes" && jar cf ../app.jar .)
  java -cp "$BT/lib/d8.jar" com.android.tools.r8.R8 --release --min-api 33 --lib "$JAR" --output "$W/dex" \
      --pg-conf "$W/rules.pro" "$W/app.jar" "${LIBJARS[@]}" > "$W/r8.log" 2>&1 || { cat "$W/r8.log"; exit 1; }
else
  "$BT/d8" --release --min-api 33 --lib "$JAR" --output "$W/dex" $(find "$W/classes" -name '*.class')
fi
cp "$W/base.apk" "$W/unsigned.apk"
(cd "$W/dex" && zip -q ../unsigned.apk classes*.dex)
"$BT/zipalign" -f 4 "$W/unsigned.apk" "$W/aligned.apk"
KS="$HOME/.android/debug.keystore"
# A fresh machine (GitHub's Linux runners, 12-15) has no ~/.android: make it, and show keytool's error if it fails.
if [ ! -f "$KS" ]; then
  mkdir -p "$(dirname "$KS")"
  keytool -genkeypair -keystore "$KS" -storepass android -keypass android -alias androiddebugkey \
      -keyalg RSA -validity 10000 -dname "CN=Android Debug,O=Android,C=US" > "$W/keytool.log" 2>&1 || { cat "$W/keytool.log" >&2; exit 1; }
fi
# P0.2: a release key is used only when named (never in the repo); else the debug key, so CI keeps working.
if [ -n "${FERRY_RELEASE_KS:-}" ]; then
  "$BT/apksigner" sign --ks "$FERRY_RELEASE_KS" --ks-pass env:FERRY_RELEASE_KS_PASS --ks-key-alias "${FERRY_RELEASE_ALIAS:-ferry}" --out "$OUT" "$W/aligned.apk"
else
  "$BT/apksigner" sign --ks "$KS" --ks-pass pass:android --out "$OUT" "$W/aligned.apk"
fi
ls -l "$OUT"
