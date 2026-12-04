#!/usr/bin/env python3
"""Tests for the `pwa: true` manifest check in scripts/generate_readme.py.

Usage:
    python test_generate_readme_pwa.py [path/to/generate_readme.py]

Three parts, and the third is the one that matters:

  PART 1  validate_pwa_claim itself, against hand-built manifests. One case per
          condition, plus the cases that must NOT complain.
  PART 2  end-to-end: the generator as a subprocess against a fixture app whose
          manifest does not qualify. This is what covers the wiring in main() -
          a validator nothing calls would still pass every PART 1 case.
  PART 3  the suite run against deliberately broken copies of the generator.
          Each row names a mutation and the diff size it should produce; the row
          fails if the mutant passes, and fails differently if the mutation
          matched nothing. One control row must NOT fail, because a suite that
          goes red on everything looks perfect.

Why PART 3 exists: the rule this check replaces lived in a comment and asked for
a registered service worker that no ninja app has ever had. It was wrong for
months because nothing could tell anyone. A check with no mutation test is the
same trap one level in - it looks like coverage and proves only that the happy
path runs.

Exits non-zero on any mismatch. No network, no browser; the live half of the PWA
claim is scripts/ci/pwa_live_check.mjs, which needs the deployed site.
"""
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_GENERATOR = os.path.join(os.path.dirname(HERE), "generate_readme.py")
GENERATOR = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else DEFAULT_GENERATOR)
TEMPLATE = os.path.join(os.path.dirname(DEFAULT_GENERATOR), "readme_template.md")

# Set in a child run, so PART 3 does not recurse into itself.
CHILD = os.environ.get("PWA_TEST_MUTANT_CHILD") == "1"

failures = []
checks = 0


def say(msg):
    # Quiet in a child run: PART 3 reads the child's exit code, and its "ok"
    # lines would bury the parent's own output.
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
    # printf, not say(): a failure must surface even in a child run, because
    # that is how a mutation reports what it broke.
    print("  FAIL  %s - %s" % (label, detail))


def load_generator(path):
    spec = importlib.util.spec_from_file_location("gen_under_test", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


# --------------------------------------------------------------- fixtures
GOOD_MANIFEST = {
    "name": "fixtureapp",
    "short_name": "fixtureapp",
    "start_url": ".",
    "display": "standalone",
    "background_color": "#AD4567",
    "theme_color": "#AD4567",
    "description": "A real description of the fixture app",
    "icons": [
        {"src": "icons/Icon-192.png", "sizes": "192x192", "type": "image/png"},
        {"src": "icons/Icon-512.png", "sizes": "512x512", "type": "image/png"},
    ],
}

MIN_CONFIG = {
    "slug": "fixtureapp",
    "name": "fixtureapp",
    "github": "https://github.com/Giuig/fixtureapp",
    "description": "A fixture app used only by this test.",
    "web_url": "https://giuig.github.io/fixtureapp/",
    "build_commands": "flutter pub get\n",
    "features": ["**Something** - it does a thing"],
}


def write_app(root, manifest, pwa=True, config_extra=None, icon_files=True):
    """A fixture app directory, laid out the way the generator expects."""
    app = os.path.join(root, "fixtureapp")
    os.makedirs(os.path.join(app, "web"), exist_ok=True)
    cfg = dict(MIN_CONFIG)
    if pwa:
        cfg["pwa"] = True
    if config_extra:
        cfg.update(config_extra)
    # Written by hand rather than with yaml.dump, so the test needs no PyYAML of
    # its own and the file stays readable when a case fails.
    lines = []
    for key in ("slug", "name", "github", "description", "web_url"):
        lines.append("%s: %s" % (key, cfg[key]))
    if cfg.get("pwa"):
        lines.append("pwa: true")
    lines.append("build_commands: |")
    lines.append("  flutter pub get")
    lines.append("features:")
    for f in cfg["features"]:
        lines.append('  - "%s"' % f)
    with open(os.path.join(app, "readme_config.yml"), "w",
              encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines) + "\n")
    if manifest is not None:
        with open(os.path.join(app, "web", "manifest.json"), "w",
                  encoding="utf-8", newline="\n") as f:
            json.dump(manifest, f, indent=4)
        # The icon files the manifest names, unless the case asked for them to be
        # absent. Declaring an icon is not the same as shipping one, and the
        # validator checks both, so the fixture has to be able to do both.
        if icon_files:
            for icon in manifest.get("icons") or []:
                src = (icon or {}).get("src") or ""
                if not src or src.startswith(("http://", "https://", "//", "data:")):
                    continue
                dest = os.path.join(app, "web", *src.lstrip("/").split("/"))
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                with open(dest, "wb") as f:
                    f.write(b"\x89PNG\r\n\x1a\n")  # enough to exist
    return app


# ------------------------------------------------- PART 1: the validator
def part1(gen):
    say("PART 1  validate_pwa_claim, one case per condition")

    def check(label, manifest, pwa, expect_problem, needle=None, icon_files=True):
        with tempfile.TemporaryDirectory() as root:
            app = write_app(root, manifest, pwa=pwa, icon_files=icon_files)
            config = {"pwa": True} if pwa else {}
            config["_repo_dir"] = app
            problems = gen.validate_pwa_claim(config)
            got = bool(problems)
            if got != expect_problem:
                bad(label, "expected %s, got %r"
                    % ("a problem" if expect_problem else "no problem", problems))
                return
            if needle and not any(needle in p for p in problems):
                bad(label, "problem did not mention %r: %r" % (needle, problems))
                return
            ok(label)

    # Must NOT complain.
    check("a qualifying manifest passes", GOOD_MANIFEST, True, False)
    check("pwa unset is ignored even with a bad manifest",
          dict(GOOD_MANIFEST, display="browser"), False, False)
    for d in ("standalone", "fullscreen", "minimal-ui"):
        check("display %s is accepted" % d,
              dict(GOOD_MANIFEST, display=d), True, False)
    check("an extra icon size does not upset it",
          dict(GOOD_MANIFEST, icons=GOOD_MANIFEST["icons"]
               + [{"src": "i.png", "sizes": "48x48"}]), True, False)
    check("one icon entry listing both sizes is enough",
          dict(GOOD_MANIFEST, icons=[{"src": "i.png", "sizes": "192x192 512x512"}]),
          True, False)

    # Must complain.
    check("display browser is rejected",
          dict(GOOD_MANIFEST, display="browser"), True, True, "display")
    check("a missing display is rejected",
          {k: v for k, v in GOOD_MANIFEST.items() if k != "display"},
          True, True, "display")
    check("a missing 192 icon is rejected",
          dict(GOOD_MANIFEST, icons=[{"src": "i.png", "sizes": "512x512"}]),
          True, True, "192x192")
    check("a missing 512 icon is rejected",
          dict(GOOD_MANIFEST, icons=[{"src": "i.png", "sizes": "192x192"}]),
          True, True, "512x512")
    check("no icons at all is rejected",
          dict(GOOD_MANIFEST, icons=[]), True, True, "icon")
    check("Flutter's boilerplate description is rejected",
          dict(GOOD_MANIFEST, description="A new Flutter project."),
          True, True, "boilerplate")
    check("a missing manifest is rejected", None, True, True, "no web/manifest.json")
    check("a declared icon whose file is absent is rejected",
          GOOD_MANIFEST, True, True, "is not", icon_files=False)
    check("an icon hosted elsewhere is not looked for in web/",
          dict(GOOD_MANIFEST, icons=[
              {"src": "https://cdn.example.com/i192.png", "sizes": "192x192"},
              {"src": "https://cdn.example.com/i512.png", "sizes": "512x512"}]),
          True, False, icon_files=False)

    # Unparseable manifest: written by hand, since json.dump cannot produce it.
    with tempfile.TemporaryDirectory() as root:
        app = write_app(root, GOOD_MANIFEST, pwa=True)
        with open(os.path.join(app, "web", "manifest.json"), "w",
                  encoding="utf-8", newline="\n") as f:
            f.write("{ not json")
        problems = gen.validate_pwa_claim({"pwa": True, "_repo_dir": app})
        if problems and any("could not be read" in p for p in problems):
            ok("an unparseable manifest is rejected")
        else:
            bad("an unparseable manifest is rejected", repr(problems))

    # A JSON array is valid JSON but not a manifest.
    with tempfile.TemporaryDirectory() as root:
        app = write_app(root, GOOD_MANIFEST, pwa=True)
        with open(os.path.join(app, "web", "manifest.json"), "w",
                  encoding="utf-8", newline="\n") as f:
            f.write("[]")
        problems = gen.validate_pwa_claim({"pwa": True, "_repo_dir": app})
        if problems and any("not a JSON object" in p for p in problems):
            ok("a manifest that is not an object is rejected")
        else:
            bad("a manifest that is not an object is rejected", repr(problems))


# --------------------------------- PART 2: the wiring, end to end
def part2(generator_path):
    say("PART 2  the generator as a subprocess, so main()'s wiring is covered")

    def run(root, extra_args):
        # The generator derives its search root from its own location, so the
        # copy must sit at <root>/ninja_material/scripts/ for --repo fixtureapp
        # to resolve to <root>/fixtureapp.
        return subprocess.run(
            [sys.executable, os.path.join(root, "ninja_material", "scripts",
                                          "generate_readme.py")] + extra_args,
            capture_output=True, text=True, cwd=root)

    def stage(root, manifest):
        scripts = os.path.join(root, "ninja_material", "scripts")
        os.makedirs(scripts, exist_ok=True)
        shutil.copy(generator_path, os.path.join(scripts, "generate_readme.py"))
        shutil.copy(TEMPLATE, os.path.join(scripts, "readme_template.md"))
        return write_app(root, manifest, pwa=True)

    # A bad manifest must fail the run AND say why.
    with tempfile.TemporaryDirectory() as root:
        stage(root, dict(GOOD_MANIFEST, display="browser"))
        r = run(root, ["--repo", "fixtureapp"])
        out = r.stdout + r.stderr
        if r.returncode != 0 and "PWA_CLAIM_PROBLEM" in out:
            ok("a write run refuses to emit a badge the manifest cannot back")
        else:
            bad("a write run refuses to emit a badge the manifest cannot back",
                "exit=%d, output had no PWA_CLAIM_PROBLEM: %s" % (r.returncode, out[-300:]))

        # It must also not have written a README claiming installability.
        readme = os.path.join(root, "fixtureapp", "README.md")
        if not os.path.exists(readme):
            ok("no README was written on a false claim")
        elif "logo=pwa" in open(readme, encoding="utf-8").read():
            bad("no README was written on a false claim",
                "README.md exists and carries logo=pwa")
        else:
            ok("no README was written on a false claim")

    with tempfile.TemporaryDirectory() as root:
        stage(root, dict(GOOD_MANIFEST, display="browser"))
        r = run(root, ["--repo", "fixtureapp", "--check"])
        out = r.stdout + r.stderr
        if r.returncode != 0 and "PWA_CLAIM_PROBLEM" in out:
            ok("--check fails on a false claim")
        else:
            bad("--check fails on a false claim",
                "exit=%d: %s" % (r.returncode, out[-300:]))

    # A good manifest must leave the run green, and must actually emit the mark -
    # otherwise this case would pass even if the badge silently stopped working.
    with tempfile.TemporaryDirectory() as root:
        stage(root, GOOD_MANIFEST)
        r = run(root, ["--repo", "fixtureapp"])
        out = r.stdout + r.stderr
        readme = os.path.join(root, "fixtureapp", "README.md")
        emitted = os.path.exists(readme) and "logo=pwa" in open(
            readme, encoding="utf-8").read()
        if r.returncode == 0 and "PWA_CLAIM_PROBLEM" not in out and emitted:
            ok("a qualifying app still generates, and the mark is emitted")
        else:
            bad("a qualifying app still generates, and the mark is emitted",
                "exit=%d emitted=%s: %s" % (r.returncode, emitted, out[-300:]))

    # pwa unset: green, and no mark.
    with tempfile.TemporaryDirectory() as root:
        scripts = os.path.join(root, "ninja_material", "scripts")
        os.makedirs(scripts, exist_ok=True)
        shutil.copy(generator_path, os.path.join(scripts, "generate_readme.py"))
        shutil.copy(TEMPLATE, os.path.join(scripts, "readme_template.md"))
        write_app(root, dict(GOOD_MANIFEST, display="browser"), pwa=False)
        r = run(root, ["--repo", "fixtureapp"])
        readme = os.path.join(root, "fixtureapp", "README.md")
        marked = os.path.exists(readme) and "logo=pwa" in open(
            readme, encoding="utf-8").read()
        if r.returncode == 0 and not marked:
            ok("an app without pwa: true is unaffected and gets no mark")
        else:
            bad("an app without pwa: true is unaffected and gets no mark",
                "exit=%d marked=%s" % (r.returncode, marked))


# ------------------------- PART 3: can this suite actually fail?
# (expect, diff lines measured when the row was written, pattern, replacement, label)
MUTATIONS = [
    ("break", 2, r"if display not in PWA_DISPLAYS:", "if False:",
     "the display check made dead"),
    ("break", 2, r"missing = \[s for s in PWA_ICON_SIZES if s not in sizes\]",
     "missing = []", "the icon-size check made dead"),
    ("break", 2,
     r"        if not os\.path\.exists\(os\.path\.join\(repo_dir, \"web\", src\.lstrip\(\"/\"\)\)\):",
     "        if False:", "the icon-file-exists check made dead"),
    ("break", 2,
     r'if manifest\.get\("description"\) == PWA_BOILERPLATE_DESCRIPTION:',
     "if False:", "the boilerplate-description check made dead"),
    # Anchored on its `return []`: the same condition guards the skip in
    # pwa_urls(), and the bare pattern mutated whichever came first.
    ("break", 2, r"    if not config\.get\(\"pwa\"\):\n        return \[\]",
     "    if True:\n        return []",
     "the validator short-circuited to always return []"),
    ("break", 2, r"problems = validate_pwa_claim\(config\)",
     "problems = []", "the call deleted from main, validator left intact"),
    ("break", 2, r"            continue\n\n        content = generate",
     "            pass\n\n        content = generate",
     "the skip removed, so the false badge is written before the exit"),
    ("break", 2, r"    if false_claims:", "    if False:",
     "the exit path disabled, so problems print but do not fail"),
    # Control: a comment reworded. Must stay green, or the suite fails on anything.
    ("keep", 2, r"# Hosted elsewhere; nothing in web/ to look for\.",
     "# Hosted elsewhere; no file in web/ to find.",
     "a comment reworded (control)"),
]


def part3():
    say("PART 3  the suite against broken copies of the generator")
    src = open(GENERATOR, encoding="utf-8", newline="").read()
    env = dict(os.environ, PWA_TEST_MUTANT_CHILD="1")

    with tempfile.TemporaryDirectory() as work:
        for expect, want_size, pattern, replacement, label in MUTATIONS:
            # Counted over the WHOLE file, not with count=1. A pattern matching
            # twice would silently mutate the first occurrence, so the row would
            # be named for one check while breaking another - and neither the
            # match count nor the diff size below can see that. Every row must be
            # anchored uniquely. (The sibling suite had exactly this bug.)
            hits = len(re.findall(pattern, src))
            if hits != 1:
                bad("mutation %r" % label,
                    "its pattern matches %d places in the generator; anchor it so "
                    "it names exactly the check it claims to break" % hits)
                continue
            mutant_src, n = re.subn(pattern, replacement, src, count=1)
            if n != 1:
                bad("mutation %r" % label,
                    "its pattern matched %d times in the generator, so the row "
                    "cannot test anything" % n)
                continue
            # Size guard: a mutation that changes more than intended makes the
            # run fail for a reason this row is not testing, and the row would
            # pass anyway.
            got_size = sum(
                1 for a, b in zip(src.splitlines(), mutant_src.splitlines())
                if a != b) * 2
            if got_size != want_size:
                bad("mutation %r" % label,
                    "changed %d diff line(s), expected %d" % (got_size, want_size))
                continue

            path = os.path.join(work, "gen_%s.py" % abs(hash(label)))
            with open(path, "w", encoding="utf-8", newline="") as f:
                f.write(mutant_src)
            r = subprocess.run([sys.executable, os.path.abspath(__file__), path],
                               capture_output=True, text=True, env=env)
            if expect == "break" and r.returncode == 0:
                bad("mutation %r" % label,
                    "the suite PASSED against it, so nothing here catches this")
            elif expect == "keep" and r.returncode != 0:
                bad("mutation %r" % label,
                    "the control mutation failed the suite (exit %d): %s"
                    % (r.returncode, (r.stdout + r.stderr)[-300:]))
            else:
                ok("mutation caught: %s" % label if expect == "break"
                   else "control unaffected: %s" % label)


def main():
    if not os.path.exists(GENERATOR):
        sys.exit("no generator at %s" % GENERATOR)
    gen = load_generator(GENERATOR)
    if not hasattr(gen, "validate_pwa_claim"):
        sys.exit("%s has no validate_pwa_claim - the check is gone" % GENERATOR)

    part1(gen)
    part2(GENERATOR)
    if not CHILD:
        part3()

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
