#!/usr/bin/env python3
"""A version bump must carry the changelog that bump will publish.

Usage:
    python changelog_gate.py [app-dir]        # default: the current directory

Run from version-bump.yml, on the path that has just decided a new version tag
is due. Exits 0 when the changelog for the new versionCode is present and
publishable, non-zero otherwise, naming the exact file to write.

Why a gate rather than a scaffold
---------------------------------
It refuses. It could just as easily write a stub and let the bump through, and
that was the tempting option: nothing blocks, the file exists, the build goes
green. But metadata/android/en-US/changelogs/<code>.txt is not a bookkeeping
file - F-Droid and IzzyOnDroid show it to users as "what changed in this
version". A scaffolded one is a store-visible claim with no author, which is the
same class of defect as a feature bullet for a feature that was never built.
Refusing costs one commit. Scaffolding ships filler to every user who checks
what changed before updating.

The evidence it was needed: at the time this was written tvninja sat at 1.9.0
with no changelogs directory at all, and decisioninja at 1.7.0 with changelogs
for 10500 and 10601 only. Both had shipped bumps whose changelog was simply
never written, and nothing had ever said so.

What it checks
--------------
  1. The versionCode formula in android/app/build.gradle still matches the one
     computed here. This gate necessarily recomputes a number gradle also
     computes, and a silent disagreement would make it guard the wrong file -
     so the duplication is asserted rather than hoped for.
  2. metadata/android/en-US/changelogs/<versionCode>.txt exists.
  3. It has real content, not whitespace.
  4. It is at most 500 bytes. Both stores cut a changelog off at 500 and the
     cut is silent. The two publishers word the limit differently - F-Droid's
     forum guidance says 500 characters, IzzyOnDroid's Fastlane page
     (https://izzyondroid.org/docs/general/Fastlane/) says "max size: 500
     bytes, plain ASCII" - so bytes is the stricter of the two readings and the
     one used here. Corroborated in this fleet: auraninja's newest changelog
     sits at 496 bytes.
"""
import os
import re
import sys

CHANGELOG_DIR = os.path.join("metadata", "android", "en-US", "changelogs")
GRADLE_PATH = os.path.join("android", "app", "build.gradle")
MAX_BYTES = 500

# The formula gradle uses, as it appears in every app's build.gradle. Checked for
# literally: see the comment on check 1 above.
GRADLE_FORMULA = "major * 10000 + minor * 100 + patch"


def pubspec_version(app_dir: str) -> str:
    path = os.path.join(app_dir, "pubspec.yaml")
    if not os.path.exists(path):
        fail(f"no pubspec.yaml in {app_dir}; this does not look like an app repo")
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            m = re.match(r"^version:\s*(\S+)", line)
            if m:
                return m.group(1)
    fail("pubspec.yaml has no `version:` line")


def version_code(version: str) -> int:
    """Mirror of the formula in each app's android/app/build.gradle.

    `1.2.3+58` takes the explicit build number, 58, exactly as gradle does;
    `1.2.3` becomes 1*10000 + 2*100 + 3. Check 1 in the module docstring is what
    keeps this honest.
    """
    if "+" in version:
        build = version.split("+", 1)[1]
        if not build.isdigit():
            fail(f"version {version!r} has a build number that is not an integer")
        return int(build)
    parts = version.split(".")
    if len(parts) != 3 or not all(p.isdigit() for p in parts):
        fail(f"version {version!r} is neither major.minor.patch nor major.minor.patch+build")
    major, minor, patch = (int(p) for p in parts)
    return major * 10000 + minor * 100 + patch


def fail(message: str, hint: str = "") -> None:
    print(f"CHANGELOG_GATE: {message}")
    if hint:
        print(hint)
    sys.exit(1)


def main() -> None:
    app_dir = sys.argv[1] if len(sys.argv) > 1 else "."
    version = pubspec_version(app_dir)
    code = version_code(version)

    gradle = os.path.join(app_dir, GRADLE_PATH)
    if not os.path.exists(gradle):
        fail(f"no {GRADLE_PATH}, so the versionCode this gate computes cannot be confirmed")
    with open(gradle, "r", encoding="utf-8") as f:
        if GRADLE_FORMULA not in f.read():
            fail(
                f"{GRADLE_PATH} no longer contains {GRADLE_FORMULA!r}",
                "This gate computes the versionCode the same way gradle does, so a\n"
                "change there has to be made here too (scripts/ci/changelog_gate.py,\n"
                "version_code and GRADLE_FORMULA). Until then the gate would be\n"
                "guarding the wrong file, so it stops instead.",
            )

    path = os.path.join(app_dir, CHANGELOG_DIR, f"{code}.txt")
    rel = os.path.join(CHANGELOG_DIR, f"{code}.txt")

    if not os.path.exists(path):
        existing = []
        d = os.path.join(app_dir, CHANGELOG_DIR)
        if os.path.isdir(d):
            existing = sorted(n for n in os.listdir(d) if n.endswith(".txt"))
        fail(
            f"version {version} is about to be tagged with no changelog at {rel}",
            "Write it before bumping. F-Droid and IzzyOnDroid show this file to\n"
            "users as what changed in this version, so it is not scaffolded for\n"
            "you: a generated one would be a store-visible claim nobody wrote.\n"
            "One line per change, sentence case, no bullets, no version header,\n"
            f"at most {MAX_BYTES} bytes.\n"
            + (f"Changelogs that do exist: {', '.join(existing)}\n" if existing
               else f"There is no {CHANGELOG_DIR} directory yet; create it.\n"),
        )

    with open(path, "rb") as f:
        raw = f.read()
    # Measured with newlines normalised to LF, because that is what gets
    # committed (every changelog is `i/lf` in the index) and therefore what the
    # store reads. Without this the gate would answer differently on a Windows
    # checkout than in CI - a file comfortably inside the limit on Linux could be
    # refused locally purely for its line endings.
    raw = raw.replace(b"\r\n", b"\n")
    if not raw.strip():
        fail(f"{rel} exists but is empty",
             "An empty changelog publishes as a blank 'what changed' on the store.")

    if len(raw) > MAX_BYTES:
        fail(
            f"{rel} is {len(raw)} bytes; F-Droid truncates past {MAX_BYTES}",
            "The cut is silent, so the store would show a sentence ending mid-word.\n"
            "Shorten it here, where it is still visible.",
        )

    print(f"CHANGELOG_GATE: ok - {rel} ({len(raw)} bytes) for version {version}")


if __name__ == "__main__":
    main()
