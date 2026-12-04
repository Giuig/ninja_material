#!/usr/bin/env bash
# Tests the occlusion check inside store_screenshots.sh.
#
# Why this exists: that script used to validate a screenshot by PNG magic, exact size and
# shot count, none of which can see a system window sitting over the app. A run where the
# launcher ANR-ed produced five dimmed, dialog-covered pictures and called them valid.
# The check added to catch that is only worth having if it can fail, so every case below
# declares the verdict it must produce and a mismatch exits non-zero.
#
# It extracts the block from the real script rather than copying it, so the script and the
# test cannot drift apart silently.
#
#   bash scripts/ci/test_store_screenshots.sh [path to store_screenshots.sh] [work dir]
#
# Both arguments are optional: they default to the sibling script and a fresh temp dir.
set -u
here=$(cd "$(dirname "$0")" && pwd)
SCRIPT="${1:-$here/store_screenshots.sh}"
WORK="${2:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/store-screenshots-occlusion-test}"
PKG=io.github.giuig.auraninja
rc=0

rm -rf "$WORK"; mkdir -p "$WORK"
if [ ! -f "$SCRIPT" ]; then
  echo "no script at $SCRIPT"; exit 1
fi

awk '/^: > "\$LOGS\/obstructed.txt"$/,/^fi$/' "$SCRIPT" > "$WORK/block.sh"
lines=$(wc -l < "$WORK/block.sh")

# The extraction must not silently truncate: a short block would still run and report every
# case as passing. Each needle is code, not prose - an earlier version looked for
# '" $PKG/"', which the explanatory comment above the arm satisfied all by itself.
for needle in 'failed=1' 'esac' 'no focused-window record' '*" $PKG/"*)'; do
  if ! grep -qF -- "$needle" "$WORK/block.sh"; then
    echo "EXTRACTION BROKEN: the block is missing [$needle]"
    echo "  got $lines lines; the awk anchors in this test no longer match the script."
    exit 1
  fi
done
echo "extracted $lines lines of the real check; all required parts present"
echo

run_case() {
  want="$1"; desc="$2"; shift 2
  OUT="$WORK/case"; LOGS="$OUT/logs"
  rm -rf "$OUT"; mkdir -p "$LOGS"
  : > "$LOGS/status.txt"
  : > "$LOGS/focus.txt"
  for spec in "$@"; do
    shot="${spec%%=*}"; focus="${spec#*=}"
    printf 'x' > "$OUT/$shot.png"
    case "$focus" in
      NORECORD) ;;
      EMPTY) printf '%s\t\n' "$shot" >> "$LOGS/focus.txt" ;;
      *) printf '%s\t%s\n' "$shot" "$focus" >> "$LOGS/focus.txt" ;;
    esac
  done
  failed=0
  # shellcheck disable=SC1090
  . "$WORK/block.sh"
  if [ "$failed" -eq 1 ]; then got=fail; else got=pass; fi
  if [ "$got" = "$want" ]; then
    printf '  ok    %-52s (%s)\n' "$desc" "$got"
  else
    printf '  FAIL  %-52s want %s, got %s\n' "$desc" "$want" "$got"
    [ -s "$LOGS/obstructed.txt" ] && sed 's/^/          /' "$LOGS/obstructed.txt"
    rc=1
  fi
}

# The activity form is verbatim from a real run's logcat; the dialog forms are Android's
# own "Application Not Responding: <process>" / "Application Error: <process>" titling.
APP="mCurrentFocus=Window{80333f1 u0 $PKG/$PKG.MainActivity}"
APP_ANR="mCurrentFocus=Window{b2 u0 Application Not Responding: $PKG}"
APP_ERR="mCurrentFocus=Window{b3 u0 Application Error: $PKG}"
PREFIX="mCurrentFocus=Window{c4 u0 $PKG.other/.Main}"
LAUNCH_ANR="mCurrentFocus=Window{d5 u0 Application Not Responding: com.google.android.apps.nexuslauncher}"
LAUNCH="mCurrentFocus=Window{e6 u0 com.google.android.apps.nexuslauncher/.NexusLauncherActivity}"

echo "=== each case states the verdict it must produce ==="
echo

run_case pass "every shot owned by the app (the good run)" \
  "01_sounds=$APP" "02_mixes=$APP" "03_binaural=$APP"

run_case fail "the app's OWN ANR dialog (contains the package!)" \
  "01_sounds=$APP" "02_mixes=$APP_ANR"

run_case fail "the app's OWN crash dialog" \
  "01_sounds=$APP" "02_mixes=$APP_ERR"

run_case fail "a different package that starts with ours" \
  "01_sounds=$APP" "02_mixes=$PREFIX"

run_case fail "the launcher's ANR dialog (the real failure)" \
  "01_sounds=$APP" "02_mixes=$LAUNCH_ANR"

run_case fail "the launcher in front, app backgrounded" \
  "01_sounds=$APP" "02_mixes=$LAUNCH"

run_case fail "detector broke, no record written (fail closed)" \
  "01_sounds=$APP" "02_mixes=NORECORD"

run_case fail "record written but the focus field is empty" \
  "01_sounds=$APP" "02_mixes=EMPTY"

run_case fail "mCurrentFocus=null (nothing focused)" \
  "01_sounds=$APP" "02_mixes=mCurrentFocus=null"

run_case fail "every shot occluded" \
  "01_sounds=$LAUNCH_ANR" "02_mixes=$LAUNCH_ANR"

echo
if [ "$rc" -eq 0 ]; then echo "ALL CASES AS EXPECTED"; else echo "SOME CASES WRONG"; fi
exit "$rc"
