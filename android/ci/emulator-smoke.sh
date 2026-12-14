#!/bin/bash
# emulator-smoke.sh APK OUT_DIR: the phone app on an Android emulator, used the way a person first uses it: install,
# open, turn the phone, share text to "Send to Mac", leave and come back, dark mode, a force stop, then 1500 random
# taps and swipes inside the app (monkey). Fails on any crash or "app not responding" from the app.
# Screenshots and the screen's layout at each step go to OUT_DIR. CI runs it on a Linux runner with KVM.
set -uo pipefail
APK=$1; OUT=$2; PKG=io.github.ferry_mtp.ferry; mkdir -p "$OUT"
n=0; fail=0
shot() { n=$((n+1)); adb exec-out screencap -p > "$OUT/$n-$1.png"; adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1 && adb pull /sdcard/ui.xml "$OUT/$n-$1.xml" >/dev/null 2>&1; }
alive() { if adb shell pidof $PKG >/dev/null; then echo "ok: $1"; else echo "FAIL: $1 (the app is not running)"; fail=1; fi; }
adb logcat -c; adb logcat -b crash -c 2>/dev/null
adb install -r -g "$APK" || { echo "FAIL: install"; exit 1; }
echo "ok: installed $(adb shell dumpsys package $PKG | grep -m1 versionName | tr -d ' ')"
adb shell input keyevent KEYCODE_WAKEUP; adb shell wm dismiss-keyguard 2>/dev/null
adb shell am start -W -n $PKG/.MainActivity | grep -E 'Status|TotalTime'; sleep 4; alive "first open"; shot first-open
adb shell settings put system accelerometer_rotation 0; adb shell settings put system user_rotation 1; sleep 3
alive "turned sideways"; shot sideways
adb shell settings put system user_rotation 0; sleep 2
adb shell am start -W -a android.intent.action.SEND -t text/plain --es android.intent.extra.TEXT "hello from the emulator" \
  -n $PKG/.ClipActivity | grep -E 'Status'; sleep 3; shot share-text
adb shell input keyevent KEYCODE_HOME; sleep 2; adb shell am start -W -n $PKG/.MainActivity >/dev/null; sleep 3
alive "back from the home screen"; shot back-again
adb shell cmd uimode night yes; sleep 3; alive "dark mode"; shot dark; adb shell cmd uimode night no
adb shell am force-stop $PKG; sleep 1; adb shell am start -W -n $PKG/.MainActivity >/dev/null; sleep 3
alive "open after a force stop"; shot after-force-stop
echo "monkey: 1500 random taps, swipes and back presses inside the app"
adb shell monkey -p $PKG -s 42 --throttle 150 --pct-syskeys 0 --pct-appswitch 5 \
  --ignore-security-exceptions -v 1500 > "$OUT/monkey.txt" 2>&1
if grep -qE '// CRASH|// NOT RESPONDING|ANR in' "$OUT/monkey.txt"; then echo "FAIL: monkey found a crash or a freeze"; grep -A15 -E '// CRASH|NOT RESPONDING' "$OUT/monkey.txt" | head -40; fail=1
else echo "ok: monkey $(grep -m1 -o 'Events injected: [0-9]*' "$OUT/monkey.txt")"; fi
shot after-monkey
adb logcat -d > "$OUT/logcat.txt"; adb logcat -b crash -d > "$OUT/crash.txt" 2>/dev/null
if grep -q "$PKG" "$OUT/crash.txt" || grep -A3 'FATAL EXCEPTION' "$OUT/logcat.txt" | grep -q "$PKG"; then
  echo "FAIL: the app crashed"; grep -B2 -A20 'FATAL EXCEPTION' "$OUT/logcat.txt" | head -60; fail=1; fi
[ $fail = 0 ] && echo "EMULATOR: everything passed" || echo "EMULATOR: something failed"
exit $fail
