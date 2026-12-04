#!/usr/bin/env bash
# Tests the occlusion check inside store_screenshots.sh: both halves, plus itself.
#
# Why this exists: that script used to validate a screenshot by PNG magic, exact size and
# shot count, none of which can see a system window sitting over the app. A run where the
# launcher ANR-ed produced five dimmed, dialog-covered pictures and called them valid.
#
# Then the check that caught it went too wide and failed any shot whose focused window was
# not the app, which rejected all four of tvninja's correct pictures in run 47290521024:
# mCurrentFocus named the launcher while the app was plainly rendering. So the check now
# fails on the dialog, and only notes where focus was.
#
# Three parts:
#
#   PART 1  dialog_titles(), which pulls the dialog titles out of a window dump. Driven
#           with recorded dumps, so a grep that stops matching fails here.
#   PART 2  the verdict block, which turns the per-shot records into pass or fail. Driven
#           with recorded focus records.
#   PART 3  this file against deliberately broken copies of the script. Six times while
#           this rig was built, a check was added that could not fail in the case it
#           existed to catch - an arm that accepted the app's own ANR, a suite with no
#           assertions, a needle a comment satisfied, an untested grep, an untested call
#           site, an anchor a comment satisfied - and every one was found by a reviewer
#           rather than by this file. Checking a check by hand only proves what the author
#           thought of. PART 3 forces this suite to be SEEN failing on an edit to the
#           thing it guards, and to be seen NOT failing on an edit that does not matter.
#
# Both halves are extracted from the real script rather than copied, so script and test
# cannot drift apart silently. Every case declares the verdict it must produce, and a
# mismatch exits non-zero.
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

# Set when this file re-invokes itself on a mutant in PART 3, which that part must skip.
CHILD="${SS_MUTANT_CHILD:-0}"

rm -rf "$WORK"; mkdir -p "$WORK"
if [ ! -f "$SCRIPT" ]; then
  echo "no script at $SCRIPT"; exit 1
fi

# Anchors, asserted present before any awk range runs. Without this, a missing end marker
# makes a range run to end of file: the block then still "extracts", and it failed only by
# happening to reference an unbound variable further down the script.
for marker in 'dialog_titles() {' ': > "$LOGS/obstructed.txt"' '# --- end occlusion check ---'; do
  if ! grep -qF -- "$marker" "$SCRIPT"; then
    echo "EXTRACTION BROKEN: the script no longer contains the anchor [$marker]"
    exit 1
  fi
done

# The CALL, not the definition. Extracting the function and driving it proves the grep
# works; it proves nothing about whether the capture loop still goes through it. Anchored
# as a whole line of code, because a plain substring search for '| dialog_titles)' is
# satisfied by a COMMENT mentioning it - which is how the previous version of this anchor
# let `dialogs=none; : # dialogs=$(... | dialog_titles)` pass every case.
#
# This still only proves the call is present as code. Nothing here runs the capture loop,
# so it cannot prove the loop's behaviour; PART 3 covers the edits that remove or disable
# the call, and the device behaviour stays unproven. Recorded in STATE.md as such.
if ! grep -qE '^[[:space:]]*dialogs=\$\(printf .* \| dialog_titles\)$' "$SCRIPT"; then
  echo "EXTRACTION BROKEN: the capture loop no longer calls dialog_titles() as code"
  echo "  (a comment mentioning it does not count)"
  exit 1
fi

extract() {  # awk-range the named block out of the script, bounded
  awk "$1" "$SCRIPT" > "$WORK/$2"
  n=$(wc -l < "$WORK/$2")
  if [ "$n" -lt 3 ] || [ "$n" -gt "$3" ]; then
    echo "EXTRACTION BROKEN: $2 came out $n lines (expected 3..$3)"
    echo "  the awk anchors in this test no longer bound the block in the script."
    exit 1
  fi
  [ "$CHILD" = "1" ] || echo "  extracted $2: $n lines"
}

[ "$CHILD" = "1" ] || echo "=== extracting both halves from the real script ==="
extract '/^dialog_titles\(\) \{$/,/^\}$/' probe.sh 12
extract '/^: > "\$LOGS\/obstructed.txt"$/,/^# --- end occlusion check ---$/' block.sh 60

# Each needle is code, not prose - an earlier version looked for '" $PKG/"', which the
# explanatory comment above the arm satisfied all by itself.
for needle in 'Application Not Responding: [^}]*' 'Application Error: [^}]*'; do
  grep -qF -- "$needle" "$WORK/probe.sh" || { echo "probe.sh missing [$needle]"; exit 1; }
done
for needle in 'failed=1' 'esac' '*/none) ;;' 'no window record' \
              'a system dialog was on screen' 'focus was elsewhere'; do
  grep -qF -- "$needle" "$WORK/block.sh" || { echo "block.sh missing [$needle]"; exit 1; }
done
[ "$CHILD" = "1" ] || { echo "  all required parts present"; echo; }

# shellcheck disable=SC1090
. "$WORK/probe.sh"

say() { [ "$CHILD" = "1" ] || printf "$@"; }

# ----------------------------------------------------------------- PART 1
# dialog_titles() against recorded window dumps. The app-window and launcher-window lines
# are verbatim from run 47221617548 and tvninja's 47290521024; the dialog lines use
# Android's own "Application Not Responding: <process>" / "Application Error: <process>"
# window titling, which is what 47221617548 carried in mCurrentFocus.
APPWIN="  mCurrentFocus=Window{e3c05bf u0 $PKG/$PKG.MainActivity}"
LAUNCHWIN="  mCurrentFocus=Window{9f0e601 u0 com.google.android.apps.nexuslauncher/com.google.android.apps.nexuslauncher.NexusLauncherActivity}"

mk_dump() { printf '%s\n' "$@" > "$WORK/dump.txt"; }

probe_case() {
  want="$1"; desc="$2"
  got=$(dialog_titles < "$WORK/dump.txt")
  if [ "$got" = "$want" ]; then
    say '  ok    %-50s (%s)\n' "$desc" "${got:-<empty>}"
  else
    printf '  FAIL  %-50s want [%s], got [%s]\n' "$desc" "$want" "$got"
    rc=1
  fi
}

say '=== PART 1: pulling the dialog titles out of a window dump ===\n\n'

mk_dump "$APPWIN" \
  "  mFocusedApp=ActivityRecord{a1 u0 $PKG/.MainActivity t42}" \
  "  Window #0 Window{e3c05bf u0 $PKG/$PKG.MainActivity}:" \
  "    mDisplayId=0 rootTaskId=42 isOnScreen=true mHasSurface=true"
probe_case "" "a clean dump: no dialog anywhere"

mk_dump "  mCurrentFocus=Window{d5 u0 Application Not Responding: com.google.android.apps.nexuslauncher}" \
  "  Window #0 Window{d5 u0 Application Not Responding: com.google.android.apps.nexuslauncher}:" \
  "    mDisplayId=0 isOnScreen=true" \
  "  Window #1 Window{e3c05bf u0 $PKG/$PKG.MainActivity}:"
probe_case "Application Not Responding: com.google.android.apps.nexuslauncher " \
  "the launcher's ANR dialog (the original damage)"

mk_dump "$APPWIN" \
  "  Window #1 Window{b2 u0 Application Not Responding: $PKG}:"
probe_case "Application Not Responding: $PKG " \
  "the app's own ANR, while the app still holds focus"

mk_dump "$APPWIN" \
  "  Window #1 Window{b3 u0 Application Error: $PKG}:"
probe_case "Application Error: $PKG " "the app's own crash dialog"

mk_dump "$LAUNCHWIN" \
  "  Window #0 Window{b3 u0 Application Error: com.example.one}:" \
  "  Window #1 Window{b4 u0 Application Not Responding: com.example.two}:"
probe_case "Application Error: com.example.one Application Not Responding: com.example.two " \
  "two different dialogs at once"

# The dump lists the same window more than once; the verdict text must not repeat it.
mk_dump "  mCurrentFocus=Window{b2 u0 Application Not Responding: $PKG}" \
  "  Window #0 Window{b2 u0 Application Not Responding: $PKG}:" \
  "  mFocusedWindow=Window{b2 u0 Application Not Responding: $PKG}"
probe_case "Application Not Responding: $PKG " "the same dialog named three times, deduplicated"

# A title must stop at its window's closing brace, or it swallows the rest of the line.
mk_dump "  Window #0 Window{b2 u0 Application Not Responding: $PKG}: mDisplayId=0 more=stuff"
probe_case "Application Not Responding: $PKG " "the title stops at the closing brace"

say '\n'

# ----------------------------------------------------------------- PART 2
# Field 2 is the focused window, field 4 the dialogs the probe found, "none" when it
# looked and found none. Fields 3 and 5 are diagnostics nothing asserts on.
rec() { printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "-" "$3" "2" >> "$LOGS/focus.txt"; }

# want: pass | pass+note | fail   (a note is an entry in focus-notes.txt)
run_case() {
  want="$1"; desc="$2"; shift 2
  OUT="$WORK/case"; LOGS="$OUT/logs"
  rm -rf "$OUT"; mkdir -p "$LOGS"
  : > "$LOGS/status.txt"
  : > "$LOGS/focus.txt"
  for spec in "$@"; do
    shot="${spec%%|*}"; rest="${spec#*|}"
    focus="${rest%%|*}"; dialogs="${rest#*|}"
    printf 'x' > "$OUT/$shot.png"
    case "$focus" in
      NORECORD) ;;
      # A line the probe began and did not finish: two fields, so field 4 is empty.
      TRUNCATED) printf '%s\t%s\n' "$shot" "$APP" >> "$LOGS/focus.txt" ;;
      *) rec "$shot" "$focus" "$dialogs" ;;
    esac
  done
  failed=0
  # shellcheck disable=SC1090
  . "$WORK/block.sh"
  if [ "$failed" -eq 1 ]; then got=fail; else got=pass; fi
  if [ "$got" = pass ] && [ -s "$LOGS/focus-notes.txt" ]; then got=pass+note; fi
  if [ "$got" = "$want" ]; then
    say '  ok    %-54s (%s)\n' "$desc" "$got"
  else
    printf '  FAIL  %-54s want %s, got %s\n' "$desc" "$want" "$got"
    rc=1
  fi
}

APP="$APPWIN"
LAUNCH="$LAUNCHWIN"
PREFIX="  mCurrentFocus=Window{c4 u0 $PKG.other/.Main}"
NONE=none
ANR_APP="Application Not Responding: $PKG "
ANR_LAUNCH="Application Not Responding: com.google.android.apps.nexuslauncher "
ERR_APP="Application Error: $PKG "

say '=== PART 2: turning the per-shot records into a verdict ===\n\n'

run_case pass "the good run: app focused, no dialog" \
  "01_sounds|$APP|$NONE" "02_mixes|$APP|$NONE" "03_binaural|$APP|$NONE"

# The regression this rewrite is for. All four of tvninja's pictures were correct.
run_case pass+note "launcher focused, no dialog (tvninja 47290521024)" \
  "01_home|$LAUNCH|$NONE" "02_playlists|$LAUNCH|$NONE"

run_case fail "the launcher's ANR dialog (the original failure)" \
  "01_sounds|$APP|$NONE" "02_mixes|$APP|$ANR_LAUNCH"

run_case fail "the app's OWN ANR dialog (contains the package!)" \
  "01_sounds|$APP|$NONE" "02_mixes|$APP|$ANR_APP"

run_case fail "the app's OWN crash dialog" \
  "01_sounds|$APP|$NONE" "02_mixes|$APP|$ERR_APP"

run_case fail "a dialog up while the launcher also held focus" \
  "01_sounds|$APP|$NONE" "02_mixes|$LAUNCH|$ANR_LAUNCH"

run_case fail "every shot covered" \
  "01_sounds|$APP|$ANR_LAUNCH" "02_mixes|$APP|$ANR_LAUNCH"

run_case fail "detector broke, no record written (fail closed)" \
  "01_sounds|$APP|$NONE" "02_mixes|NORECORD|"

run_case fail "record written but the focus field is empty" \
  "01_sounds|$APP|$NONE" "02_mixes||$NONE"

run_case fail "record truncated, so the dialog field is missing" \
  "01_sounds|$APP|$NONE" "02_mixes|TRUNCATED|"

# Focus is a note now, so these pass. They are here to pin that down: if either ever
# fails again, the check has drifted back to asserting on input focus.
run_case pass+note "mCurrentFocus=null, no dialog" \
  "01_sounds|$APP|$NONE" "02_mixes|  mCurrentFocus=null|$NONE"

run_case pass+note "a different package that starts with ours" \
  "01_sounds|$APP|$NONE" "02_mixes|$PREFIX|$NONE"

say '\n'

# ----------------------------------------------------------------- PART 3
# This file against broken copies of the script. Each row is
#
#   break|keep <TAB> sed expression <TAB> what it does
#
# "break": the edit disables part of the check, so a run of this file against the mutant
# MUST exit non-zero. "keep": the edit touches nothing that matters, so the run MUST still
# pass - without that row, a suite that failed on everything would look perfect here.
#
# A mutation that does not change the file at all is itself a failure: a sed that silently
# stops matching would otherwise turn its row into a check that cannot fail, which is the
# whole reason this part exists.
mutants() {
  printf '%s\n' \
    'break	2	s@| dialog_titles)@| true)@	the call to dialog_titles deleted' \
    'break	2	s@dialogs=[$](printf .* | dialog_titles)@dialogs=none; : # &@	the call commented out, its text kept' \
    'break	2	s@Application Not Responding: \[^}\]\*@ZZZ@	the dialog grep made dead' \
    'break	2	s@ | sort -u@@	the title dedupe dropped' \
    'break	1	s@^\( *\)\*/none) ;;@\1*/none) ;;\n\1*) ;;@	any dialog accepted (an inserted line)' \
    'break	2	s@^\( *\)/\*|\*/) echo@\1NEVER) echo@	the fail-closed arm disabled' \
    'break	1	/^# --- end occlusion check ---$/d	the block end marker removed' \
    'keep	2	s@# Put the system back.@# Restore the system settings.@	a comment reworded (control)'
}
if [ "$CHILD" != "1" ]; then
  say '=== PART 3: this suite against deliberately broken copies ===\n\n'
  mdir="$WORK/mutants"; mkdir -p "$mdir"
  i=0
  while IFS="$(printf '\t')" read -r expect want_diff expr desc; do
    [ -n "${expect:-}" ] || continue
    i=$((i + 1))
    mutant="$mdir/m$i.sh"
    sed "$expr" "$SCRIPT" > "$mutant" 2>/dev/null || true
    # Diff lines in BOTH directions, against the size measured when the row was written.
    # Counting only '<' reads zero for a pure insertion, which reported the working
    # "any dialog accepted" mutation as a sed that changed nothing.
    #
    # The bound matters in both directions. A sed that stops matching makes the row a
    # check that cannot fail; a sed that matches MORE than intended is worse, because the
    # child then fails for a reason the row is not testing and the row passes regardless.
    # That is how "the call commented out" once hid a weakened call-site anchor: its
    # pattern also caught `dialogs=$(... | cut -f4)` inside the verdict block.
    got_diff=$(diff "$SCRIPT" "$mutant" | grep -cE '^[<>]')
    if [ "$got_diff" -ne "$want_diff" ]; then
      printf '  FAIL  %-52s changed %s diff line(s), expected %s\n' \
        "$desc" "$got_diff" "$want_diff"
      rc=1
      continue
    fi
    SS_MUTANT_CHILD=1 bash "$0" "$mutant" "$mdir/w$i" > "$mdir/o$i.txt" 2>&1
    child=$?
    case "$expect" in
      break) [ "$child" -ne 0 ] && ok=1 || ok=0 ;;
      keep)  [ "$child" -eq 0 ] && ok=1 || ok=0 ;;
      *) echo "  bad expectation [$expect]"; rc=1; continue ;;
    esac
    if [ "$ok" = 1 ]; then
      say '  ok    %-52s (%s, child exit %s)\n' "$desc" "$expect" "$child"
    else
      printf '  FAIL  %-52s (%s, child exit %s)\n' "$desc" "$expect" "$child"
      sed 's/^/          /' "$mdir/o$i.txt" | head -6
      rc=1
    fi
  done <<EOF
$(mutants)
EOF
  say '\n'
fi

if [ "$CHILD" = "1" ]; then exit "$rc"; fi
if [ "$rc" -eq 0 ]; then echo "ALL CASES AS EXPECTED"; else echo "SOME CASES WRONG"; fi
exit "$rc"
