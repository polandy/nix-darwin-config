#!/usr/bin/env bash
# Usage: modules/macos/agent-account/tests/browsers.sh <browsers> <version> — opens a page in both Chromium builds and records it, with that Playwright version from npm.
set -euo pipefail
export PLAYWRIGHT_BROWSERS_PATH=$1
S=$(mktemp -d)
trap 'rm -rf "$S"' EXIT
cd "$S"
npm install --silent --no-save --ignore-scripts "playwright@$2"
node -e '
  const { chromium } = require("playwright");
  const { browsers } = JSON.parse(require("fs").readFileSync("node_modules/playwright-core/browsers.json"));
  const wanted = browsers.find(b => b.name === "chromium").browserVersion;
  (async () => {
    // Without a channel the headless shell, with it the full Chromium.
    for (const channel of [undefined, "chromium"]) {
      const browser = await chromium.launch({ channel });
      if (browser.version() !== wanted) throw new Error(browser.version() + " instead of " + wanted);
      const context = await browser.newContext({ recordVideo: { dir: "video" } });
      const page = await context.newPage();
      await page.setContent("<title>works</title>");
      if (await page.title() !== "works") throw new Error("no page");
      await context.close();
      console.log(channel ?? "headless shell", browser.version(), await page.video().path());
      await browser.close();
    }
  })().catch(error => { console.error(error); process.exit(1); });'
[ "$(find video -name '*.webm' -size +0 | wc -l)" -eq 2 ]
