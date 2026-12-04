#!/usr/bin/env python3
"""Tests for scripts/ci/changelog_gate.py.

Usage:
    python test_changelog_gate.py [path/to/changelog_gate.py]

PART 1  the gate against fixture app trees, one case per condition, including
        the cases where it must stay QUIET - a gate that refuses every bump
        would be removed within a week and would deserve to be.
PART 2  the suite against deliberately broken copies of the gate. Each row
        names a mutation and must turn PART 1 red; one control row must not.

PART 2 is the part that matters. The thing being prevented here is a release
step that looks like it is checking something and is not, which is how tvninja
reached 1.9.0 with no changelogs directory at all while its release workflow
reported green every time.
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
GATE = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else
                       os.path.join(HERE, "changelog_gate.py"))
CHILD = os.environ.get("CHANGELOG_TEST_MUTANT_CHILD") == "1"

GRADLE_FORMULA = "major * 10000 + minor * 100 + patch"
CHANGELOG_DIR = os.path.join("metadata", "android", "en-US", "changelogs")

failures = []
checks = 0


def say(msg):
    if not CHILD:
        print(msg)


def ok(label):
    global checks
    checks += 1
    say("  ok    %s" % label)


def bad(label, detail):
    global checks
    checks += 1
    failures.append("%s: %s" % (label, detail))
    print("  FAIL  %s - %s" % (label, detail))


def make_app(version, changelogs=None, gradle_formula=GRADLE_FORMULA,
             with_gradle=True, with_pubspec=True):
    """A throwaway app tree: pubspec, build.gradle, and whatever changelogs."""
    root = tempfile.mkdtemp(prefix="clgate-")
    if with_pubspec:
        with open(os.path.join(root, "pubspec.yaml"), "w",
                  encoding="utf-8", newline="\n") as f:
            f.write("name: fixtureapp\n")
            f.write("version: %s\n" % version)
            f.write("environment:\n  sdk: '>=3.0.0 <4.0.0'\n")
    if with_gradle:
        d = os.path.join(root, "android", "app")
        os.makedirs(d)
        with open(os.path.join(d, "build.gradle"), "w",
                  encoding="utf-8", newline="\n") as f:
            f.write("def versionParts = pubspecVersionName.split('\\\\.')\n")
            f.write("pubspecVersionCode = %s\n" % gradle_formula)
    if changelogs:
        d = os.path.join(root, CHANGELOG_DIR)
        os.makedirs(d)
        for name, body in changelogs.items():
            with open(os.path.join(d, name), "wb") as f:
                f.write(body if isinstance(body, bytes) else body.encode("utf-8"))
    return root


def run(app_dir):
    return subprocess.run([sys.executable, GATE, app_dir],
                          capture_output=True, text=True)


def case(label, app_dir, expect_pass, needle=None):
    try:
        r = run(app_dir)
        out = r.stdout + r.stderr
        passed = r.returncode == 0
        if passed != expect_pass:
            bad(label, "expected %s, exit was %d: %s"
                % ("exit 0" if expect_pass else "a non-zero exit",
                   r.returncode, out.strip().replace("\n", " | ")[:300]))
            return
        # A crash is not a refusal. Without this, a gate whose checks had been
        # removed would still "fail" the bad cases - by tripping over the file it
        # no longer checks for - and every refusal case would go green against a
        # gate that refuses nothing. That is exactly what happened the first time
        # this suite was run against its own mutants.
        if not passed:
            if "Traceback" in out:
                bad(label, "the gate crashed instead of refusing: %s"
                    % out.strip().split("\n")[-1][:200])
                return
            if "CHANGELOG_GATE:" not in out:
                bad(label, "refused without saying so in its own voice: %s"
                    % out.strip().replace("\n", " | ")[:200])
                return
        if needle and needle not in out:
            bad(label, "output did not mention %r: %s"
                % (needle, out.strip().replace("\n", " | ")[:300]))
            return
        ok(label)
    finally:
        shutil.rmtree(app_dir, ignore_errors=True)


def part1():
    say("PART 1  the gate against fixture app trees")

    # --- must stay quiet
    case("a bump with its changelog passes",
         make_app("1.9.0", {"10900.txt": "Fixed a thing\nAdded another\n"}),
         True, "10900.txt")
    case("exactly 500 bytes is allowed",
         make_app("1.9.0", {"10900.txt": b"x" * 500}), True)
    case("an explicit build number is used as the versionCode",
         make_app("1.2.3+58", {"58.txt": "Changed something\n"}), True, "58.txt")
    case("older changelogs alongside the new one are fine",
         make_app("1.9.0", {"10900.txt": "New\n", "10800.txt": "Old\n",
                            "10418.txt": "Older\n"}), True)
    case("a patch version maps to its own code",
         make_app("1.7.2", {"10702.txt": "Fixed\n"}), True, "10702.txt")
    # A CRLF working tree must not change the verdict: the committed file is LF,
    # so 250 CRLF lines are 500 bytes on the store, not 750.
    # 640 raw bytes, 480 once the CRLFs are LF: must pass, or the gate is
    # refusing a file for its line endings.
    case("a CRLF checkout is measured as the LF it commits as",
         make_app("1.9.0", {"10900.txt": b"ab\r\n" * 160}), True)
    # 720 raw, 540 normalised: still over, so still refused.
    case("a CRLF file that is too long even as LF is refused",
         make_app("1.9.0", {"10900.txt": b"ab\r\n" * 180}), False, "540 bytes")

    # --- must refuse
    case("a bump with no changelog is refused",
         make_app("1.9.0"), False, "10900.txt")
    case("the refusal says the directory does not exist yet",
         make_app("1.9.0"), False, "There is no")
    case("a changelog for the PREVIOUS version does not satisfy it",
         make_app("1.9.0", {"10800.txt": "Last version's notes\n"}),
         False, "10900.txt")
    case("the refusal lists the changelogs that do exist",
         make_app("1.9.0", {"10800.txt": "Old\n"}), False, "10800.txt")
    case("an empty changelog is refused",
         make_app("1.9.0", {"10900.txt": ""}), False, "empty")
    case("a whitespace-only changelog is refused",
         make_app("1.9.0", {"10900.txt": "\n   \n\t\n"}), False, "empty")
    case("501 bytes is refused",
         make_app("1.9.0", {"10900.txt": b"x" * 501}), False, "501 bytes")
    case("a changelog named for the wrong code is refused",
         make_app("1.9.0", {"1900.txt": "Mis-named\n"}), False, "10900.txt")

    # --- the drift guard on the duplicated formula
    case("a changed gradle formula stops the gate",
         make_app("1.9.0", {"10900.txt": "Fine\n"},
                  gradle_formula="major * 1000 + minor * 10 + patch"),
         False, "no longer contains")
    case("a missing build.gradle stops the gate",
         make_app("1.9.0", {"10900.txt": "Fine\n"}, with_gradle=False),
         False, "versionCode this gate computes")

    # --- malformed input
    case("a missing pubspec.yaml is refused",
         make_app("1.9.0", {"10900.txt": "Fine\n"}, with_pubspec=False),
         False, "pubspec.yaml")
    case("a non-numeric build number is refused",
         make_app("1.2.3+beta", {"10203.txt": "Fine\n"}), False, "build number")
    case("a two-part version is refused",
         make_app("1.9", {"10900.txt": "Fine\n"}), False, "major.minor.patch")


# (expect, diff lines, pattern, replacement, label)
MUTATIONS = [
    ("break", 2, r"MAX_BYTES = 500", "MAX_BYTES = 100000",
     "the 500-byte limit raised out of reach"),
    # Anchored on the line below it: `if not os.path.exists(path):` also appears
    # in pubspec_version, and the bare pattern mutated that one instead.
    ("break", 2, r"    if not os\.path\.exists\(path\):\n        existing = \[\]",
     "    if False:\n        existing = []",
     "the missing-changelog check made dead"),
    ("break", 2, r"    if not raw\.strip\(\):", "    if False:",
     "the empty-changelog check made dead"),
    ("break", 2, r"        if GRADLE_FORMULA not in f\.read\(\):", "        if False:",
     "the gradle drift guard made dead"),
    ("break", 2, r"    if len\(raw\) > MAX_BYTES:", "    if False:",
     "the size check made dead"),
    ("break", 2, r'    raw = raw\.replace\(b"\\r\\n", b"\\n"\)', "    pass",
     "CRLF no longer normalised, so a Windows checkout is refused for its line endings"),
    ("break", 2, r"    return major \* 10000 \+ minor \* 100 \+ patch",
     "    return major * 1000 + minor * 100 + patch",
     "the versionCode formula changed, so the gate guards the wrong file"),
    ("break", 2, r'    if "\+" in version:', "    if False:",
     "the explicit build-number form ignored"),
    ("break", 2, r"    print\(f\"CHANGELOG_GATE: \{message\}\"\)\n    if hint:\n        print\(hint\)\n    sys\.exit\(1\)",
     '    print(f"CHANGELOG_GATE: {message}")\n    if hint:\n        print(hint)\n    return',
     "fail() stopped exiting, so every refusal reports success"),
    # Control: a comment reworded. Must stay green, or the suite is vacuous.
    ("keep", 2, r"# The formula gradle uses, as it appears in every app's build\.gradle\. Checked for",
     "# The formula gradle uses, as every app's build.gradle spells it. Looked for",
     "a comment reworded (control)"),
]


def part2():
    say("PART 2  the suite against broken copies of the gate")
    src = open(GATE, encoding="utf-8", newline="").read()
    env = dict(os.environ, CHANGELOG_TEST_MUTANT_CHILD="1")

    with tempfile.TemporaryDirectory() as work:
        for expect, want_size, pattern, replacement, label in MUTATIONS:
            # Counted over the WHOLE file, not with count=1. A pattern that
            # matches twice would silently mutate the first occurrence, and the
            # row would then be named for one check while breaking another: the
            # `if not os.path.exists(path):` row did exactly that, hitting the
            # pubspec check instead of the changelog one, and neither the match
            # count nor the diff size could see it. Every row must be anchored
            # uniquely.
            hits = len(re.findall(pattern, src))
            if hits != 1:
                bad("mutation %r" % label,
                    "its pattern matches %d places in the gate; anchor it so it "
                    "names exactly the check it claims to break" % hits)
                continue
            mutant, n = re.subn(pattern, replacement, src, count=1)
            if n != 1:
                bad("mutation %r" % label,
                    "its pattern matched %d times, so the row tests nothing" % n)
                continue
            got = sum(1 for a, b in zip(src.splitlines(), mutant.splitlines())
                      if a != b) * 2
            if got != want_size:
                bad("mutation %r" % label,
                    "changed %d diff line(s), expected %d" % (got, want_size))
                continue
            path = os.path.join(work, "gate_%d.py" % abs(hash(label)))
            with open(path, "w", encoding="utf-8", newline="") as f:
                f.write(mutant)
            r = subprocess.run([sys.executable, os.path.abspath(__file__), path],
                               capture_output=True, text=True, env=env)
            if expect == "break" and r.returncode == 0:
                bad("mutation %r" % label,
                    "the suite PASSED against it, so nothing here catches this")
            elif expect == "keep" and r.returncode != 0:
                bad("mutation %r" % label,
                    "the control mutation failed the suite: %s"
                    % (r.stdout + r.stderr)[-300:])
            else:
                ok(("mutation caught: %s" if expect == "break"
                    else "control unaffected: %s") % label)


def main():
    if not os.path.exists(GATE):
        sys.exit("no gate at %s" % GATE)
    part1()
    if not CHILD:
        part2()
    say("")
    if failures:
        print("SOME CASES FAILED (%d of %d):" % (len(failures), checks))
        for f in failures:
            print("  - %s" % f)
        sys.exit(1)
    say("ALL CASES PASSED (%d)" % checks)
    sys.exit(0)


if __name__ == "__main__":
    main()
