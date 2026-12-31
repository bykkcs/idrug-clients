"use strict";

const assert = require("node:assert/strict");

module.exports = async function testNetwork(page) {
  const viewport = page.viewportSize();
  const dialog = page.locator("dialog");
  const field = (name) => dialog.locator(`[name="${name}"]`);
  const choose = (name, value) => dialog.locator(`[name="${name}"][value="${value}"]`).check();
  const button = (action) => page.locator(`main [data-action="${action}"]`);
  const config = () => page.evaluate(() => plan.config);
  const ready = async () => {
    await page.locator("main h1").filter({ hasText: "Сеть и Wi-Fi" }).waitFor();
    await page.evaluate(() => document.fonts.ready);
  };
  const fit = async () => {
    assert(
      await page.evaluate(() => {
        const dialog = document.querySelector("dialog");
        return (
          document.documentElement.scrollWidth <= innerWidth &&
          (!dialog.open || dialog.scrollWidth <= dialog.clientWidth + 1)
        );
      }),
      "network settings overflow the viewport",
    );
  };
  const edit = async (action) => {
    await button(action).click();
    await dialog.waitFor();
    await fit();
  };
  const submit = async () => {
    await dialog.locator(".submit").click();
    await dialog.waitFor({ state: "hidden" });
    await fit();
  };
  const invalid = async () => {
    const before = await config();
    await dialog.locator(".submit").click();
    await dialog.locator("#error").waitFor();
    assert((await dialog.locator("#error").textContent()).trim());
    assert.deepEqual(await config(), before, "invalid settings changed the plan");
    await fit();
  };

  try {
    await page.evaluate(() => {
      location.hash = "network";
    });
    await ready();
    const before = await config();
    for (const action of ["history", "transfer"]) assert.equal(await button(action).count(), 0);
    assert.equal(await page.locator('main a[href="#services"]').count(), 0, "Smart should have one destination");
    assert.equal(await button("setPower").count(), 0, "the only VPN control belongs to Overview");
    assert(await page.locator('nav a[href="#services"]').isVisible(), "Smart tab is missing");
    assert.equal(await page.locator('main a[href="#devices"]').count(),0,"network must not duplicate devices");
    await page.click("header [data-action=settings]");
    await page.locator('body[data-page="settings"]').waitFor();
    for (const action of ["history", "transfer"]) {
      await edit(action);
      await dialog.locator("[data-action=close]").click();
      await dialog.waitFor({ state: "hidden" });
    }
    await page.click('nav a[href="#network"]');
    await ready();
    assert.deepEqual(await config(), before);
    for (const width of [320, 356, 390, 821, 1024, 320]) {
      await page.setViewportSize({ width, height: 640 });
      await fit();
    }

    const name = "Дом <i> на даче";
    await edit("houseName");
    await field("name").fill("Д".repeat(41));
    await invalid();
    await field("name").fill("  " + name + " ");
    await submit();
    assert.equal(await button("houseName").locator("i").count(), 0, "home name interpreted as markup");

    const ssid = "я".repeat(16);
    await edit("wifi");
    await field("ssid").fill(ssid + "я");
    assert.equal(await dialog.locator("#net-counter").textContent(), "34 / 32 байт");
    await invalid();
    await field("ssid").fill(ssid);
    await submit();

    await edit("guest");
    await field("guestEnabled").check();
    await field("guest").fill(ssid);
    await invalid();
    await field("guest").fill("Гости");
    await submit();

    await edit("band");
    await choose("band", "2.4");
    await submit();

    await edit("failure");
    await choose("onFailure", "direct");
    await submit();

    await edit("dns");
    await choose("dns", "custom");
    await field("customDNS").fill("127.0.0.1");
    await invalid();
    await field("customDNS").fill("192.168.3.2");
    await submit();
    await page.reload();
    await ready();
    const network = {
      name,
      ssid,
      guest: "Гости",
      band: "2.4",
      onFailure: "direct",
      dns: "custom",
      customDNS: "192.168.3.2",
    };
    assert.deepEqual(await config(), { ...before, network });
    assert.equal(await button("houseName").locator("small").textContent(), name);
    assert.equal(await button("dns").locator("small").textContent(), network.customDNS);

    await edit("dns");
    assert.equal(await field("customDNS").inputValue(), network.customDNS);
    await choose("dns", "quad9");
    assert(await field("customDNS").isDisabled());
    await submit();
    await edit("guest");
    assert.equal(await field("guest").inputValue(), network.guest);
    await field("guestEnabled").uncheck();
    assert(await field("guest").isDisabled());
    await submit();
    await page.reload();
    await ready();
    delete network.guest;
    delete network.customDNS;
    network.dns = "quad9";
    assert.deepEqual(await config(), { ...before, network });
  } finally {
    if (viewport) await page.setViewportSize(viewport);
  }
};
