// Does the DEPLOYED app actually offer to install? The half of the `pwa: true`
// claim that no repo check can see.
//
//   node scripts/ci/pwa_live_check.mjs https://giuig.github.io/auraninja/
//   node scripts/ci/pwa_live_check.mjs --expect none https://example.com/
//
// Environment (optional):
//   CHROME_BIN   Chrome/Chromium executable   (default: the installed "chrome" channel)
//   PWA_TIMEOUT  ms to wait for the event     (default 20000)
//
// The signal is `beforeinstallprompt`. Not a manifest that looks right, and not
// a service worker: the event is Chrome telling us it has decided this page is
// installable, which is exactly what the badge claims. Chrome's own
// Page.getInstallabilityErrors is read alongside it, so a failure can name the
// requirement that was missed instead of just reporting silence.
//
// Measured, rather than assumed: all three deployed ninja apps fire the event
// while navigator.serviceWorker.getRegistrations() returns 0, and
// getInstallabilityErrors lists nothing against them. Whatever Chrome's rule
// about service workers is written down as, it is not stopping these installs.
// Every run prints both numbers, so that stays checkable instead of remembered.
//
// Three details this script exists to get right. Each is here because the
// obvious version of it returned a wrong verdict first:
//
//   1. The listener goes in with addInitScript, so it is attached before any
//      page script runs. Attached after load it misses the event outright - a
//      hand check that was a moment late called an installable app broken.
//   2. The profile must be PERSISTENT. Measured both ways on 2026-12-04, same
//      Chrome, same four URLs: with chromium.launch() the event fired for
//      NOTHING - all three apps and the control alike - and
//      getInstallabilityErrors reported `in-incognito` against every one of
//      them, which is what named the cause. With launchPersistentContext on a
//      throwaway profile dir the event fires headless for all three apps and
//      not for the control. So a non-persistent profile does not weaken this
//      check, it empties it, while leaving it looking like it works.
//   3. `--expect none` is a requirement, not a courtesy. A browser check that
//      can only report success is the trap this whole gate was built to close:
//      the badge's old criterion asked for a registered service worker, no ninja
//      app has ever had one, and nothing ever said so. Always run at least one
//      control URL alongside the apps, so a run that has stopped measuring
//      anything fails instead of passing.
//
// It cannot be a pull-request check: it needs the deployed site, which does not
// exist until the deploy has run. Wire it after web-deploy, or on dispatch.
// The repo-side half is validate_pwa_claim in scripts/generate_readme.py.
import { chromium } from 'playwright-core';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const TIMEOUT = Number(process.env.PWA_TIMEOUT || 20000);
const DISPLAYS = ['standalone', 'fullscreen', 'minimal-ui'];
const ICON_SIZES = ['192x192', '512x512'];
const BOILERPLATE = 'A new Flutter project.';

// --expect install (default) | none, applying to the URLs that follow it.
const targets = [];
{
  let expect = 'install';
  const argv = process.argv.slice(2);
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--expect') {
      expect = argv[++i];
      if (expect !== 'install' && expect !== 'none') {
        console.error(`--expect takes install or none, got ${expect}`);
        process.exit(2);
      }
    } else {
      targets.push({ url: argv[i], expect });
    }
  }
}
if (!targets.length) {
  console.error('usage: node pwa_live_check.mjs [--expect install|none] URL...');
  process.exit(2);
}

// A fresh profile per URL: an installability verdict is per profile, and Chrome
// does not re-offer an app it believes that profile has already installed.
async function inspect(url) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'pwa-live-'));
  const ctx = await chromium.launchPersistentContext(dir, {
    ...(process.env.CHROME_BIN
      ? { executablePath: process.env.CHROME_BIN }
      : { channel: 'chrome' }),
  });
  const done = async (extra) => {
    await ctx.close().catch(() => {});
    fs.rmSync(dir, { recursive: true, force: true });
    return { url, ...extra };
  };

  const page = ctx.pages()[0] || (await ctx.newPage());
  await page.addInitScript(() => {
    window.__pwaFired = false;
    window.__pwaPlatforms = null;
    window.addEventListener('beforeinstallprompt', (e) => {
      // preventDefault so Chrome does not raise its own install UI; the event
      // having arrived at all is the whole measurement.
      e.preventDefault();
      window.__pwaFired = true;
      window.__pwaPlatforms = Array.from(e.platforms || []);
    });
  });
  const cdp = await ctx.newCDPSession(page);

  let status = null;
  let manifest = null;
  try {
    const resp = await page.goto(url, { waitUntil: 'load', timeout: TIMEOUT });
    status = resp ? resp.status() : null;
    manifest = await page.evaluate(async () => {
      const link = document.querySelector('link[rel="manifest"]');
      if (!link) return { error: 'no <link rel="manifest"> in the document' };
      try {
        const r = await fetch(link.href);
        if (!r.ok) return { error: `manifest fetch returned HTTP ${r.status}` };
        return { json: await r.json(), href: link.href };
      } catch (e) {
        return { error: `manifest fetch failed: ${e.message}` };
      }
    });
    await page
      .waitForFunction('window.__pwaFired === true', null, { timeout: TIMEOUT })
      .catch(() => {});
  } catch (e) {
    return done({ error: `navigation failed: ${e.message}` });
  }

  const fired = await page.evaluate(() => window.__pwaFired === true);
  const platforms = await page.evaluate(() => window.__pwaPlatforms);

  // Chrome's own list of what disqualifies the page. Empty is what an
  // installable page looks like; `in-incognito` here would mean the profile
  // above stopped being persistent, which silently disables the whole check.
  let installability = [];
  try {
    const r = await cdp.send('Page.getInstallabilityErrors');
    installability = (r.installabilityErrors || []).map((e) => e.errorId);
  } catch (e) {
    installability = [`getInstallabilityErrors failed: ${e.message}`];
  }

  // Reported, never required by this check. Measured 0 on all three deployed
  // apps, every one of which Chrome offers to install. It is printed because the
  // old rule demanded a registered service worker: the number sitting next to a
  // firing event is what makes that contradiction a fact rather than an argument.
  const workers = await page.evaluate(() =>
    navigator.serviceWorker
      ? navigator.serviceWorker.getRegistrations().then((r) => r.length)
      : -1
  );

  return done({ status, fired, platforms, workers, manifest, installability });
}

// Reasons the manifest cannot support an install. Mirrors validate_pwa_claim in
// scripts/generate_readme.py - deliberately, so a live failure and a repo
// failure name the same requirement in the same words. Keep them in step: once
// the wording here drifts from the Python, the pair stops being comparable,
// which is half of what either message is for.
function manifestProblems(m) {
  if (!m) return ['manifest was not inspected'];
  if (m.error) return [m.error];
  const j = m.json;
  if (!j || typeof j !== 'object' || Array.isArray(j)) {
    return ['manifest is not a JSON object'];
  }
  const out = [];
  if (!DISPLAYS.includes(j.display)) {
    out.push(
      `display is ${JSON.stringify(j.display)}; this check allows only ${DISPLAYS.join(', ')}`
    );
  }
  const sizes = new Set();
  for (const icon of j.icons || []) {
    for (const s of String(icon.sizes || '').split(/\s+/)) if (s) sizes.add(s);
  }
  const missing = ICON_SIZES.filter((s) => !sizes.has(s));
  if (missing.length) out.push(`no ${missing.join(' and no ')} icon`);
  if (j.description === BOILERPLATE) {
    out.push(`description is still Flutter's boilerplate ${JSON.stringify(BOILERPLATE)}`);
  }
  return out;
}

let failed = 0;
for (const { url, expect } of targets) {
  const r = await inspect(url);
  const problems = r.error ? [r.error] : manifestProblems(r.manifest);
  // A control URL must have LOADED and then not been offered for install. Without
  // the load requirement a typo or an outage would satisfy `--expect none` - the
  // control would go green having measured nothing, which is precisely the
  // failure it is there to detect.
  const ok =
    expect === 'install'
      ? r.fired === true
      : !r.error && r.status === 200 && r.fired !== true;

  console.log(`${ok ? 'PASS' : 'FAIL'}  ${url}`);
  console.log(`      expected: ${expect === 'install' ? 'INSTALLABLE' : 'NOT INSTALLABLE'}`);
  console.log(
    `      beforeinstallprompt: ${
      r.error
        ? 'n/a'
        : r.fired
          ? `fired, platforms ${JSON.stringify(r.platforms)}`
          : 'did not fire'
    }`
  );
  if (!r.error) {
    console.log(
      `      chrome says: ${r.installability.length ? r.installability.join(', ') : 'nothing disqualifies it'}`
    );
    console.log(`      http ${r.status}, service workers registered: ${r.workers}`);
  }
  console.log(`      manifest: ${problems.length ? problems.join('; ') : 'qualifies'}`);

  if (!ok) {
    failed++;
    if (expect === 'install') {
      if (r.error) {
        // Checked first: on a navigation failure `problems` holds that failure,
        // and the manifest branch below would then tell someone to go and fix a
        // web/manifest.json that was never fetched.
        console.log('      -> the page never loaded, so nothing was measured; check the URL');
      // `|| []` because a navigation failure returns no installability list at
      // all; without it this line threw and the remaining targets never ran.
      } else if ((r.installability || []).includes('in-incognito')) {
        console.log(
          '      -> the profile is not persistent, so NOTHING would pass here; fix the launch, not the app'
        );
      } else if (problems.length) {
        console.log('      -> the manifest explains it; fix web/manifest.json');
      } else {
        console.log(
          '      -> nothing in the repo explains it, so look at the deploy: HTTPS, the served path, or a stale build'
        );
      }
    } else if (r.fired === true) {
      console.log(
        '      -> a control URL was judged installable; this check is no longer discriminating'
      );
    } else {
      console.log(
        '      -> the control did not load, so it proved nothing; fix the control URL'
      );
    }
  }
}

console.log(`\n${targets.length - failed}/${targets.length} as expected.`);
process.exit(failed ? 1 : 0);
