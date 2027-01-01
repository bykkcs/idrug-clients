"use strict";

const assert = require("node:assert/strict");
const path = require("node:path");
const { pathToFileURL } = require("node:url");
const { chromium, webkit } = require("playwright");

const file = pathToFileURL(path.resolve("build/iDrug-Home.html")).href;
const tv = "02:1D:00:00:00:23";
const laptop = "02:1D:00:00:00:12";

async function usage(engine) {
  const mobile = engine === webkit;
  const browser = await engine.launch(
    mobile && process.env.WK_LOCAL ? { executablePath: process.env.WK_LOCAL } : {},
  );
  try {
    const page = await browser.newPage({
      viewport: mobile ? { width: 390, height: 844 } : { width: 1180, height: 800 },
      isMobile: mobile,
      hasTouch: mobile,
      offline: !mobile,
      reducedMotion: "reduce",
    });
    page.setDefaultTimeout(5000);
    const errors = [];
    page.on("pageerror", (e) => errors.push(e.message));
    page.on("request", (r) => {
      if (!/^(?:file|data|blob):/.test(r.url())) errors.push(r.url());
    });
    const dialog = page.locator("dialog");
    const toggle = page.getByRole("switch", { name: "Блокировать торренты" });
    const field = (name) => dialog.locator(`[name="${name}"]`);
    const row = (mac) => page.locator(`[data-action=usageLimits][data-id="${mac}"]`);
    const saved = () => page.evaluate(() => offlineDemo.load().config);
    const fit = async () => assert(await page.evaluate(() => {
      const dialog = document.querySelector("dialog[open]");
      return document.documentElement.scrollWidth <= innerWidth &&
        (!dialog || dialog.scrollWidth <= dialog.clientWidth + 1);
    }), "traffic page overflow");
    const submit = async () => {
      await dialog.locator(".submit").click();
      await dialog.waitFor({ state: "hidden" });
    };
    const reset = async (mac) => {
      await row(mac).click();
      for (const key of ["vpnMB", "directMB", "vpnMbps", "directMbps"]) await field(key).fill("0");
      await submit();
    };

    await page.goto(file + "#traffic");
    await page.getByRole("heading", { name: "Трафик сети", level: 1 }).waitFor();
    await page.locator(".plot svg").waitFor();
    await page.selectOption("#period", "1");
    assert.equal(await page.locator(".breakdown .row").count(), 6);
    await fit();
    const counts = await page.evaluate(() => {
      const metrics = (el) => [
        Number(el.querySelector("[data-total-mb]").dataset.totalMb),
        ...Array.from(el.querySelectorAll("[data-mb]"), (s) => Number(s.dataset.mb)),
      ];
      return {
        all: metrics(document.querySelector(".usage-summary")),
        rows: Array.from(document.querySelectorAll(".usage-client"), metrics),
        wan: (network.rxBytes + network.txBytes) / 1e6,
      };
    });
    const sum = [0, 0, 0];
    for (const item of counts.rows) {
      assert.equal(item[0], item[1] + item[2]);
      item.forEach((value, i) => sum[i] += value);
    }
    assert.deepEqual(sum, counts.all);
    assert.equal(sum[0], counts.wan);
    const initial = await saved();
    assert.equal(await toggle.getAttribute("aria-checked"), "true");
    await toggle.click();
    assert.equal((await saved()).traffic.allowTorrents, true);
    await row(tv).click();
    await fit();
    await field("vpnUnit").selectOption("GB");
    await field("vpnMB").fill("1,125");
    await field("directUnit").selectOption("MB");
    await field("directMB").fill("700");
    await field("directMbps").fill("10001");
    await dialog.locator(".submit").click();
    await dialog.locator("#error").filter({ hasText: "Мбит/с" }).waitFor();
    assert.equal((await saved()).traffic.limits, undefined);
    await field("directMbps").fill("10000");
    await field("vpnMbps").fill("20");
    await submit();
    await row(laptop).click();
    await field("vpnUnit").selectOption("GB");
    await field("vpnMB").fill("10000.001");
    await dialog.locator(".submit").click();
    await dialog.locator("#error").filter({ hasText: "ГБ" }).waitFor();
    await field("vpnMB").fill("10000");
    await submit();
    await page.reload();
    await row(tv).waitFor();
    assert.equal(await toggle.getAttribute("aria-checked"), "false");
    assert.deepEqual((await saved()).traffic, {
      allowTorrents: true,
      limits: {
        [tv]: { vpnMB: 1125, directMB: 700, vpnMbps: 20, directMbps: 10000 },
        [laptop]: { vpnMB: 10000000 },
      },
    });
    await page.setViewportSize({ width: 320, height: 720 });
    await fit();
    await row(tv).click();
    await fit();
    assert.equal(await field("vpnMB").inputValue(), "1.125");
    assert.equal(await field("directUnit").inputValue(), "MB");
    await dialog.locator("[data-action=close]").click();
    await toggle.click();
    await reset(tv);
    assert.deepEqual((await saved()).traffic.limits, { [laptop]: { vpnMB: 10000000 } });
    await reset(laptop);
    assert.deepEqual(await saved(), initial);

    // Keep demo clients in the fixture to ensure live mode never displays
    // their synthetic usage, even when a client has the same MAC.
    await page.evaluate(() => {
      clearInterval(refreshTimer);
      network = { ...network, demo: false, iface: "test-wan", missingWAN: true };
      series = [];
      render();
    });
    assert.equal(await page.locator("[data-mb], [data-total-mb]").count(), 0);
    for (const id of ["#rx", "#tx"]) assert.equal(await page.locator(id).innerText(), "—");
    await row(tv).click();
    await field("directMbps").fill("42");
    await submit();
    assert.deepEqual((await saved()).traffic.limits[tv], { directMbps: 42 });
    assert.deepEqual(errors, []);
    console.log("PASS", engine.name(), "traffic totals, limits, torrent switch and no demo usage on WAN");
  } finally {
    await browser.close();
  }
}

(async () => {
  for (const engine of [chromium, webkit]) await usage(engine);
})().catch((err) => {
  console.error(err);
  process.exitCode = 1;
});
