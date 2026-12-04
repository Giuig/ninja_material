#!/usr/bin/env bash
# Takes the store screenshots for a ninja app. Called by store-screenshots.yml while
# the emulator is up, from the app's root, as
# .ninja-material-ci/scripts/ci/store_screenshots.sh (the workflow checks this repo out
# a second time at the commit it was called at, so the YAML and this script cannot drift).
#
# What every picture looks like, and why. The same on every app, so a store listing and
# a README read as one family:
#   - Dark mode: `cmd uimode night yes`, so the system bars match the app's dark theme.
#   - Gesture navigation: the API 34 emulator default (the script logs `navigation_mode`
#     to device.txt, 2 = gestures), so a pill and no three-button bar at the bottom.
#   - SystemUI demo mode: a fixed clock, full battery, full signal, no notification
#     icons. The clock is the platform default, the Android major version as the hour,
#     so 14:00 on Android 14, derived from the device and not hard-coded. The state demo
#     mode replaces is recorded first and put back at the end.
#   - 1080x2340, the Pixel 4a profile. Fail closed: a picture of any other size fails
#     the job, and so does a short count.
#
# CI is the source of record. A local AVD run is for debugging only: it shows the local
# Android version's hour (15:00 on Android 15, not 14:00) and its own GPU backend, so
# its pictures must never be mixed into a committed set.
#
# How a picture is taken:
# 1. Demo mode is entered and its clock verified in the status bar itself (re-sent until
#    it shows).
# 2. `flutter drive` runs the app's integration test in the profile APK built by the
#    workflow. At each screen the test prints `E2E_METRIC store_shot=<name>` and holds
#    still; the capture loop below sees the line in logcat and runs
#    `adb exec-out screencap -p`, which includes the system bars (a Flutter-side
#    screenshot would not). The test must use print(), not debugPrint: only print()
#    reaches logcat in a profile build.
# 3. A theme pixel check (SHOTS_THEME_PROBE) proves the app's own palette is on screen,
#    and not Material You's wallpaper palette. See the Python block at the end.
#
# Environment, set by the workflow (SHOTS_PACKAGE, SHOTS_EXPECTED, SHOTS_WIDTH and
# SHOTS_HEIGHT are required, the rest have defaults):
#   SHOTS_PACKAGE       the app's Android application id; crashes and ANRs of it fail the run.
#   SHOTS_TARGET        the integration test, default integration_test/store_screenshots_test.dart.
#   SHOTS_EXPECTED      how many valid PNGs the run must produce.
#   SHOTS_WIDTH/HEIGHT  the size every PNG must have.
#   SHOTS_LOCAL_STREAM  "1" starts loop_stream.py (an endless MP3 stand-in for a live
#                       station, reachable from the emulator as http://10.0.2.2:8099/stream).
#   SHOTS_THEME_PROBE   see the Python block at the end. Empty skips the check.
#   SHOTS_TOOLS_DIR     where loop_stream.py lives; defaults to this script's folder.
#   SHOTS_OUT, SHOTS_APK, E2E_DEVICE  output folder, APK path and adb serial, with defaults below.
#
# Optional hook in the app: if scripts/ci/shots_hook.sh exists and is executable it is
# started in the background just before `flutter drive` and waited for after it (the
# environment carries OUT, DEVICE and PKG). Its exit status gates the job, like the
# optional e2e_hook.sh of the shared android-e2e.yml. Use it for a check that looks at
# the device while the test holds a screen.
#
# Exit codes are captured without pipes. Output goes to $OUT (uploaded by the
# workflow): PNGs, manifest.json, logs/.
set -u

OUT=${SHOTS_OUT:-store-screenshots}
LOGS="$OUT/logs"
DEVICE=${E2E_DEVICE:-emulator-5554}
PKG=${SHOTS_PACKAGE:?SHOTS_PACKAGE (the application id) is required}
APK=${SHOTS_APK:-build/app/outputs/flutter-apk/app-profile.apk}
TARGET=${SHOTS_TARGET:-integration_test/store_screenshots_test.dart}
DRIVER=test_driver/integration_test.dart
EXPECTED_SHOTS=${SHOTS_EXPECTED:?SHOTS_EXPECTED is required}
WIDTH=${SHOTS_WIDTH:?SHOTS_WIDTH is required}
HEIGHT=${SHOTS_HEIGHT:?SHOTS_HEIGHT is required}
THEME_PROBE=${SHOTS_THEME_PROBE:-}
TOOLS_DIR=${SHOTS_TOOLS_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}
HOOK=scripts/ci/shots_hook.sh
HOOK_GRACE=${SHOTS_HOOK_GRACE:-60}

mkdir -p "$OUT" "$LOGS"
failed=0
stream_pid=""
hook_pid=""
capture_pid=""
logcat_pid=""

adb_() { adb -s "$DEVICE" "$@"; }
demo() { adb_ shell am broadcast -a com.android.systemui.demo -e command "$@" >> "$LOGS/demo.txt" 2>&1; }

# The ANR and crash window titles in a window dump, deduplicated, space separated;
# empty when there is none. Reads the dump on stdin.
#
# A function and not an inline pipe, because the arm that fails a covered shot is
# worthless if what feeds it silently stops matching: a no-op here would write "none"
# for every shot and every fixture would still pass. The test drives this with a
# recorded dump, so the grep is covered as well as the verdict.
#
# "[^}]*" stops at the window title's closing brace. Android titles these windows
# "Application Not Responding: <process>" and "Application Error: <process>".
dialog_titles() {
  grep -o 'Application Not Responding: [^}]*\|Application Error: [^}]*' \
    | sort -u | tr '\n' ' '
}

adb_ wait-for-device
for _ in $(seq 1 90); do
  [ "$(adb_ shell getprop sys.boot_completed | tr -d '\r')" = "1" ] && break
  sleep 2
done

{
  echo "sdk=$(adb_ shell getprop ro.build.version.sdk | tr -d '\r')"
  echo "abi=$(adb_ shell getprop ro.product.cpu.abi | tr -d '\r')"
  echo "model=$(adb_ shell getprop ro.product.model | tr -d '\r')"
  echo "device=$(adb_ shell getprop ro.product.device | tr -d '\r')"
  adb_ shell wm size | tr -d '\r'
  adb_ shell wm density | tr -d '\r'
  echo "locale=$(adb_ shell getprop persist.sys.locale | tr -d '\r') $(adb_ shell getprop ro.product.locale | tr -d '\r')"
  echo "navigation_mode=$(adb_ shell settings get secure navigation_mode | tr -d '\r') (0 buttons, 2 gestures)"
} > "$LOGS/device.txt"
cat "$LOGS/device.txt"

# Wake and unlock; a dark system theme so the system UI matches the app's.
adb_ shell input keyevent KEYCODE_WAKEUP
adb_ shell wm dismiss-keyguard
adb_ shell cmd uimode night yes

# An ANR or crash dialog is a focusable system window: it covers the app, dims
# everything behind it, and still screencaps as a valid PNG of the right size.
# Run 47221617548 shipped five such pictures as valid, the Pixel Launcher having
# ANR-ed over auraninja. Suppressing the dialogs is the prevention; the focused-
# window record at each shot below is the detection, because a setting that was
# accepted is not evidence that nothing covered the app.
prev_hide=$(adb_ shell settings get global hide_error_dialogs | tr -d '\r')
echo "hide_error_dialogs before: $prev_hide" >> "$LOGS/demo.txt"
adb_ shell settings put global hide_error_dialogs 1

# That setting stops the NEXT dialog; it does not retract one already on screen, and the
# launcher can ANR during boot, before this script runs. Such a window holds focus, covers
# the app and dims every picture, so clear it here and fail fast if it will not go: a whole
# emulator session spent producing dimmed pictures is worse than an early, clear failure.
dialog_clear=1
for attempt in 1 2 3; do
  boot_focus=$(adb_ shell dumpsys window 2>/dev/null | grep -m1 'mCurrentFocus' | tr -d '\r')
  case "$boot_focus" in
    *"Application Not Responding"*|*"Application Error"*)
      echo "dialog up before capture (attempt $attempt): $boot_focus" >> "$LOGS/status.txt"
      dialog_clear=0
      adb_ shell input keyevent KEYCODE_BACK
      sleep 2
      ;;
    *)
      dialog_clear=1
      break
      ;;
  esac
done
if [ "$dialog_clear" -ne 1 ]; then
  echo "a system dialog could not be dismissed; every picture would be dimmed" >> "$LOGS/status.txt"
  failed=1
fi

# Record what demo mode and the install touch, to restore it at the end.
prev_demo=$(adb_ shell settings get global sysui_demo_allowed | tr -d '\r')
echo "sysui_demo_allowed before: $prev_demo" >> "$LOGS/demo.txt"

# The commands are re-sent until the status bar's own clock shows the demo time: right
# after boot SystemUI may not be ready for them, and a first attempt that came
# too early left the real clock frozen on screen (run 43189625331: the real "9:20").
# The clock is Android's own System UI demo-mode default: AOSP's DemoModeFragment
# uses the platform major version as the hour ("%02d00"), "1010" when it cannot
# tell, so Android 14 shows 14:00. It is derived from the device, not hard-coded.
release=$(adb_ shell getprop ro.build.version.release | tr -d '[:space:]')
major=${release%%.*}
case "$major" in
  ''|*[!0-9]*) DEMO_HHMM=1010 ;;
  *) DEMO_HHMM=$(printf '%02d00' $((major % 24))) ;;
esac
DEMO_TEXT="${DEMO_HHMM:0:2}:${DEMO_HHMM:2:2}"
echo "demo clock: release=$release hhmm=$DEMO_HHMM (expects '$DEMO_TEXT')" >> "$LOGS/status.txt"
prev_24h=$(adb_ shell settings get system time_12_24 | tr -d '[:space:]')
# 24-hour display, so the status bar says 14:00 and not 2:00.
adb_ shell settings put system time_12_24 24

demo_on() {
  adb_ shell settings put global sysui_demo_allowed 1
  demo enter
  demo clock -e hhmm "$DEMO_HHMM"
  demo battery -e level 100 -e plugged false
  demo network -e wifi show -e level 4 -e fully true
  demo network -e mobile show -e datatype none -e level 4 -e fully true
  demo notifications -e visible false
}
status_bar_clock() {
  adb_ shell uiautomator dump /sdcard/ui_status.xml > /dev/null 2>&1
  adb_ shell cat /sdcard/ui_status.xml 2> /dev/null | grep -o 'resource-id="com.android.systemui:id/clock"[^>]*' | head -1
}
demo_ok=0
for attempt in $(seq 1 10); do
  demo_on
  sleep 2
  clock_node=$(status_bar_clock)
  echo "demo attempt $attempt: ${clock_node:-no clock node found}" >> "$LOGS/demo_check.txt"
  case "$clock_node" in
    *"text=\"$DEMO_TEXT\""*) demo_ok=1; break ;;
  esac
done
echo "demo_clock_verified=$demo_ok" >> "$LOGS/status.txt"

# Install with every runtime permission granted (POST_NOTIFICATIONS on API 33+);
# `flutter drive` reinstalls over it and keeps the grants.
s=0
adb_ install -g -r "$APK" > "$LOGS/install.txt" 2>&1 || s=$?
echo "install -g exit=$s" >> "$LOGS/status.txt"
[ "$s" -ne 0 ] && failed=1

# The stand-in station for an app with a radio screen (also the fallback when a
# third-party station is unreachable). Only when the workflow asks for it.
if [ "${SHOTS_LOCAL_STREAM:-0}" = "1" ]; then
  python3 "$TOOLS_DIR/loop_stream.py" --log "$LOGS/stream_server.log" > "$LOGS/stream_server.out" 2>&1 &
  stream_pid=$!
  for _ in $(seq 1 20); do
    (exec 3<>/dev/tcp/127.0.0.1/8099) 2>/dev/null && break
    sleep 0.5
  done
fi

adb_ logcat -c
adb_ logcat -v threadtime > "$LOGS/logcat.txt" 2>&1 &
logcat_pid=$!
# The test's markers, from the app's own output (print() reaches logcat as `flutter`).
adb_ logcat -v brief flutter:I '*:S' > "$LOGS/flutter_log.txt" 2>&1 &
flutter_log_pid=$!

# Capture loop: one picture per new marker, named after the marker.
capture_loop() {
  local done_count=0 total name tick=0
  while [ ! -f "$OUT/.stop" ]; do
    # Re-send the clock every few seconds: cheap, and it puts it back if SystemUI
    # ever dropped it.
    tick=$((tick + 1))
    if [ $((tick % 25)) -eq 0 ]; then demo clock -e hhmm "$DEMO_HHMM"; fi
    total=$(grep -c 'E2E_METRIC store_shot=' "$LOGS/flutter_log.txt" 2>/dev/null)
    while [ "${total:-0}" -gt "$done_count" ]; do
      done_count=$((done_count + 1))
      name=$(grep 'E2E_METRIC store_shot=' "$LOGS/flutter_log.txt" | sed -n "${done_count}p" | sed 's/.*store_shot=//' | tr -d '\r ')
      adb_ exec-out screencap -p > "$OUT/$name.png" 2> "$LOGS/screencap_$name.err"
      # After the picture, never before: the query costs a few hundred ms and the
      # shot's timing is what makes it look right. A window that covered the shot
      # is still up a moment later.
      #
      # One dump, four fields, because a second adb round trip per shot is the
      # expensive part. Field 4 is the only one anything fails on; "none" is
      # written deliberately so that an empty field means a probe that broke.
      #
      # Fields 3 and 5 are measurements, not assertions. Once a run shows what
      # appwins reads on a good capture, "the app has at least one window" can
      # become a real check - asserting on a format nobody has seen yet is what
      # failed tvninja's four correct pictures.
      win=$(adb_ shell dumpsys window 2>/dev/null | tr -d '\r' | tr '\t' ' ')
      focus=$(printf '%s\n' "$win" | grep -m1 'mCurrentFocus')
      fapp=$(printf '%s\n' "$win" | grep -m1 'mFocusedApp')
      dialogs=$(printf '%s\n' "$win" | dialog_titles)
      appwins=$(printf '%s\n' "$win" | grep -cF " $PKG/")
      printf '%s\t%s\t%s\t%s\t%s\n' "$name" "${focus:-}" "${fapp:--}" \
        "${dialogs:-none}" "${appwins:--}" >> "$LOGS/focus.txt"
      echo "$(date +%T) captured $name ($(wc -c < "$OUT/$name.png") bytes)" >> "$LOGS/capture.txt"
    done
    sleep 0.2
  done
}
rm -f "$OUT/.stop"
capture_loop &
capture_pid=$!

if [ -x "$HOOK" ]; then
  OUT="$OUT" DEVICE="$DEVICE" PKG="$PKG" "$HOOK" > "$LOGS/hook.txt" 2>&1 &
  hook_pid=$!
elif [ -e "$HOOK" ]; then
  # A hook committed without the exec bit - easy to do from Windows - must not
  # pass silently: the app's own setup would never run and the job would still
  # go green. Same rule as run_android_e2e.sh for a gating file.
  echo "$HOOK exists but is not executable, so it was not run" >> "$LOGS/status.txt"
  failed=1
fi

s=0
flutter drive --profile -d "$DEVICE" \
  --use-application-binary="$APK" \
  --target="$TARGET" --driver="$DRIVER" > "$LOGS/drive.txt" 2>&1 || s=$?
cat "$LOGS/drive.txt"
echo "flutter drive exit=$s" >> "$LOGS/status.txt"
if [ "$s" -ne 0 ]; then
  failed=1
elif ! grep -q 'All tests passed' "$LOGS/drive.txt"; then
  echo "flutter drive: exit 0 but no 'All tests passed' line" >> "$LOGS/status.txt"
  failed=1
fi
# The driver prints "All tests passed." and exits 0 even when the on-device test
# timed out (run 43187239628: "Some tests failed." just above it), so the
# on-device result is read from the device's own output as well.
if grep -qE 'Some tests failed|\[E\]' "$LOGS/drive.txt"; then
  echo "flutter drive: the on-device test reported a failure" >> "$LOGS/status.txt"
  failed=1
fi

if [ -n "$hook_pid" ]; then
  # The capture is over, so the hook gets HOOK_GRACE seconds and is then killed.
  # An unbounded wait would hang here until the job timeout, which would skip the
  # demo-mode restore, the crash grep and the manifest, leaving no summary at all.
  for _ in $(seq 1 "$HOOK_GRACE"); do
    kill -0 "$hook_pid" 2>/dev/null || break
    sleep 1
  done
  if kill -0 "$hook_pid" 2>/dev/null; then
    kill "$hook_pid" 2>/dev/null || true
    wait "$hook_pid" 2>/dev/null || true
    echo "shots hook timeout after ${HOOK_GRACE}s" >> "$LOGS/status.txt"
    failed=1
  else
    h=0
    wait "$hook_pid" || h=$?
    echo "shots hook exit=$h" >> "$LOGS/status.txt"
    [ "$h" -ne 0 ] && failed=1
  fi
  cat "$LOGS/hook.txt" 2>/dev/null || true
fi

# Let the loop take any marker printed at the very end, then stop it.
sleep 3
touch "$OUT/.stop"
wait "$capture_pid" 2>/dev/null || true
rm -f "$OUT/.stop"

# Was anything covering the app when each picture was taken? The failure this catches is
# a system error dialog: run 47221617548 shipped five dimmed pictures as valid, the Pixel
# Launcher having ANR-ed over auraninja, and PNG magic, size and shot count all passed.
#
# It fails on the dialog itself, not on who holds input focus. An earlier version failed
# any shot whose focused window was not ours and rejected all four of tvninja's correct
# pictures in run 47290521024, where mCurrentFocus named the launcher while the app was
# plainly rendering and flutter drive exited 0. Focus and the focused app are recorded
# below instead, as notes, until a run shows which of them tracks what is on screen here.
#
# Still fails closed: a missing or malformed record is a broken probe, and a probe whose
# result is unknown is not evidence that nothing covered the app - the exact defect this
# check exists to repair. Hence the literal "none", written by the probe when it looked
# and found no dialog, which an absent field cannot imitate.
: > "$LOGS/obstructed.txt"
: > "$LOGS/focus-notes.txt"
for png in "$OUT"/*.png; do
  [ -e "$png" ] || continue
  shot=$(basename "$png" .png)
  rec=$(awk -F'\t' -v s="$shot" '$1==s{v=$0} END{print v}' "$LOGS/focus.txt" 2>/dev/null)
  probe=$(printf '%s' "$rec" | cut -f2)
  dialogs=$(printf '%s' "$rec" | cut -f4)
  case "${probe:-}/${dialogs:-}" in
    # No record at all, or either field empty: the probe did not run or did not finish.
    /*|*/) echo "$shot: no window record - the probe did not run" >> "$LOGS/obstructed.txt" ;;
    */none) ;;
    *) echo "$shot: a system dialog was on screen - $dialogs" >> "$LOGS/obstructed.txt" ;;
  esac
  # A note, never a verdict. " $PKG/" and not "$PKG" because Android titles an error
  # window "Application Not Responding: <package>", which contains the package; only the
  # activity form "Window{hash u0 pkg/activity}" has the slash.
  case "${probe:-}" in
    *" $PKG/"*) ;;
    *) echo "$shot: focus was elsewhere - $probe" >> "$LOGS/focus-notes.txt" ;;
  esac
done
case $([ -s "$LOGS/focus-notes.txt" ] && echo notes) in
  notes)
    echo "focused window was not the app (a note, not a failure):" >> "$LOGS/status.txt"
    sed 's/^/  /' "$LOGS/focus-notes.txt" >> "$LOGS/status.txt"
    ;;
esac
case $([ -s "$LOGS/obstructed.txt" ] && echo covered) in
  covered)
    echo "covered shots (logs/obstructed.txt):" >> "$LOGS/status.txt"
    sed 's/^/  /' "$LOGS/obstructed.txt" >> "$LOGS/status.txt"
    failed=1
    ;;
esac
# --- end occlusion check ---

# Put the system back.
demo exit
if [ "$prev_24h" = "null" ] || [ -z "$prev_24h" ]; then
  adb_ shell settings delete system time_12_24 >> "$LOGS/demo.txt" 2>&1
else
  adb_ shell settings put system time_12_24 "$prev_24h" >> "$LOGS/demo.txt" 2>&1
fi
if [ "$prev_demo" = "null" ] || [ -z "$prev_demo" ]; then
  adb_ shell settings delete global sysui_demo_allowed >> "$LOGS/demo.txt" 2>&1
else
  adb_ shell settings put global sysui_demo_allowed "$prev_demo" >> "$LOGS/demo.txt" 2>&1
fi
if [ "$prev_hide" = "null" ] || [ -z "$prev_hide" ]; then
  adb_ shell settings delete global hide_error_dialogs >> "$LOGS/demo.txt" 2>&1
else
  adb_ shell settings put global hide_error_dialogs "$prev_hide" >> "$LOGS/demo.txt" 2>&1
fi

if [ -n "$stream_pid" ]; then
  kill "$stream_pid" 2>/dev/null || true
  wait "$stream_pid" 2>/dev/null || true
fi
sleep 2
kill "$flutter_log_pid" "$logcat_pid" 2>/dev/null || true
wait "$flutter_log_pid" "$logcat_pid" 2>/dev/null || true

# A crash or ANR of the app fails the run even when every picture was taken.
grep -E 'FATAL EXCEPTION|ANR in '"$PKG" "$LOGS/logcat.txt" > "$LOGS/crashes.txt" 2>&1
if [ -s "$LOGS/crashes.txt" ]; then
  echo "logcat: crash or ANR found (logs/crashes.txt)" >> "$LOGS/status.txt"
  failed=1
fi

# Fail closed on the pictures, and write the manifest (name, size, sha256).
python3 - "$OUT" "$EXPECTED_SHOTS" "$WIDTH" "$HEIGHT" "$THEME_PROBE" <<'PY' || failed=1
import hashlib, json, os, struct, sys, zlib

out, expected, width, height = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
probe = sys.argv[5].strip()
shots, problems = [], []
for name in sorted(os.listdir(out)):
    if not name.endswith(".png"):
        continue
    data = open(os.path.join(out, name), "rb").read()
    if data[:8] != b"\x89PNG\r\n\x1a\n" or len(data) < 33:
        problems.append(f"{name}: not a PNG ({len(data)} bytes)")
        continue
    w, h = struct.unpack(">II", data[16:24])
    shots.append({"screen": name[:-4], "file": name, "width": w, "height": h,
                  "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()})
    if (w, h) != (width, height):
        problems.append(f"{name}: {w}x{h}, expected {width}x{height}")
if len(shots) < expected:
    problems.append(f"{len(shots)} valid PNGs, expected {expected}")

# Occlusion, recorded by the shell above. A dialog over the app produces a PNG of
# exactly the right size, so size and count cannot see it.
obstructed = os.path.join(out, "logs", "obstructed.txt")
if os.path.exists(obstructed):
    for line in open(obstructed, encoding="utf-8"):
        if line.strip():
            problems.append(line.strip())

# Theme pixel check. THEME_PROBE is "RRGGBB" or "RRGGBB@shot,shot": the colour the app's
# ColorScheme.fromSeed(...).primary resolves to in dark mode (NOT the seed itself; the
# caller computes it), and optionally the shots to look in (default: every shot).
# For each of them, at least PROBE_MIN pixels anywhere in the PNG must be within
# PROBE_TOL per channel of that colour. Deliberately not a fixed coordinate: a layout
# change would then fail forever or, worse, pass forever on the wrong pixel. The trade:
# this proves Material You's wallpaper palette did not take over, not that the colour
# is in the right place. Empty THEME_PROBE skips the check. Pure Python (no Pillow on
# the runner): a small 8-bit PNG decoder, a few seconds per picture.
PROBE_MIN = int(os.environ.get("SHOTS_PROBE_MIN_PIXELS", "500"))
PROBE_TOL = int(os.environ.get("SHOTS_PROBE_TOLERANCE", "12"))

def decode_png(data):
    pos, idat, ihdr = 8, [], None
    while pos + 8 <= len(data):
        n, kind = struct.unpack(">I4s", data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + n]
        if kind == b"IHDR":
            ihdr = struct.unpack(">IIBBBBB", body)
        elif kind == b"IDAT":
            idat.append(body)
        pos += 12 + n
    w, h, depth, ctype, _, _, interlace = ihdr
    if depth != 8 or ctype not in (2, 6) or interlace:
        raise ValueError(f"unsupported PNG (depth {depth}, colour type {ctype}, interlace {interlace})")
    bpp = 4 if ctype == 6 else 3
    raw = zlib.decompress(b"".join(idat))
    stride = w * bpp
    rows, prev = [], bytearray(stride)
    for y in range(h):
        base = y * (stride + 1)
        ft = raw[base]
        cur = bytearray(raw[base + 1:base + 1 + stride])
        if ft == 1:
            for i in range(bpp, stride):
                cur[i] = (cur[i] + cur[i - bpp]) & 255
        elif ft == 2:
            for i in range(stride):
                cur[i] = (cur[i] + prev[i]) & 255
        elif ft == 3:
            for i in range(stride):
                left = cur[i - bpp] if i >= bpp else 0
                cur[i] = (cur[i] + ((left + prev[i]) >> 1)) & 255
        elif ft == 4:
            for i in range(stride):
                a = cur[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if pa <= pb and pa <= pc else (b if pb <= pc else c)
                cur[i] = (cur[i] + pr) & 255
        elif ft != 0:
            raise ValueError(f"bad PNG filter type {ft}")
        rows.append(cur)
        prev = cur
    return w, h, bpp, rows

def count_near(png_bytes, rgb):
    w, h, bpp, rows = decode_png(png_bytes)
    r0, g0, b0 = rgb
    hits = 0
    for row in rows:
        for x in range(0, w * bpp, bpp):
            if (abs(row[x] - r0) <= PROBE_TOL and abs(row[x + 1] - g0) <= PROBE_TOL
                    and abs(row[x + 2] - b0) <= PROBE_TOL):
                hits += 1
    return hits

if probe:
    colour, _, named = probe.partition("@")
    colour = colour.lstrip("#")
    try:
        rgb = tuple(int(colour[i:i + 2], 16) for i in (0, 2, 4))
        if len(colour) != 6:
            raise ValueError
    except ValueError:
        rgb = None
        problems.append(f"theme probe: {probe!r} is not RRGGBB[@shot,shot]")
    if rgb:
        wanted = [n for n in named.split(",") if n] or [s["screen"] for s in shots]
        have = {s["screen"] for s in shots}
        for name in wanted:
            if name not in have:
                problems.append(f"theme probe: no valid picture named {name}")
                continue
            try:
                hits = count_near(open(os.path.join(out, name + ".png"), "rb").read(), rgb)
            except Exception as e:  # a decoder failure must fail the run, not skip the check
                problems.append(f"theme probe: {name}: {e}")
                continue
            print(f"theme probe {name}: {hits} pixel(s) within {PROBE_TOL} of {colour}")
            if hits < PROBE_MIN:
                problems.append(f"{name}: only {hits} pixels near {colour} (need {PROBE_MIN}); the app's own palette is not on screen")
with open(os.path.join(out, "manifest.json"), "w") as f:
    json.dump({"expected": expected, "size": f"{width}x{height}", "shots": shots,
               "problems": problems}, f, indent=2)
for p in problems:
    print("STORE_SHOTS_PROBLEM", p)
print(f"store shots: {len(shots)} PNG(s), {len(problems)} problem(s)")
sys.exit(1 if problems else 0)
PY

grep -h 'E2E_METRIC' "$LOGS/flutter_log.txt" > "$LOGS/metrics.txt" 2>&1 || true

{
  echo '```'
  cat "$LOGS/device.txt"
  cat "$LOGS/status.txt"
  cat "$LOGS/capture.txt" 2>/dev/null
  cat "$LOGS/metrics.txt"
  echo '```'
} > "$OUT/summary.md"
cat "$OUT/summary.md"

exit "$failed"
