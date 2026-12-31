"use strict";

// Serve only fixture files and synthetic owner-session responses. No router,
// subprocess, credentials, or external traffic required.
const assert = require("node:assert/strict");
const path = require("node:path");
const { chromium, webkit } = require("playwright");
const demo = require("../web/demo.json");
const profile = require("../presets.json");
const services = require("../internal/policy/catalog.json");
const origin = "https://router.invalid";

async function exercise(engine, width) {
  const browser = await engine.launch(
    engine === webkit && process.env.WK_LOCAL ? { executablePath: process.env.WK_LOCAL } : {},
  );
  try {
    const page = await browser.newPage({
      viewport: { width, height: 760 },
      reducedMotion: "reduce",
      serviceWorkers: "block",
      offline: engine === chromium,
    });
    const wifi = {
      ssid24: "Дом <img src=x>",
      ssid5: "Дом 5",
      enabled24: true,
      enabled5: true,
      security24: "WPA2",
      security5: "WPA2",
      channel24: 11,
      channel5: 44,
    };
    const info = { editable: true, canPassword24: true, canPassword5: true, revision: "a".repeat(64) };
    const writes = [],
      errors = [];
    let denied = false,
      wait = true;
    const token = "b".repeat(64);
    page.setDefaultTimeout(4500);
    page.on("pageerror", (e) => errors.push(e.message));
    await page.route("**/*", (route) => {
      const req = route.request(),
        url = new URL(req.url());
      const key = req.method() + " " + url.pathname + url.search;
      const respond = (json, status = 200) => route.fulfill({ json, status });
      if (url.origin === origin) {
        switch (key) {
          case "GET /api/v1/snapshot":
            return respond({
              ...demo,
              demo: false,
              system: { model: "Cudy WR3000S", release: "OpenWrt 24.10", wifi },
            });
          case "GET /api/v1/plan":
            return respond({ version: 1, config: demo.config });
          case "GET /api/v1/services":
            return respond(services);
          case "GET /api/v1/presets?builtin=1":
            return respond(profile);
          case "GET /api/v1/wifi":
            return denied ? respond({ error: "forbidden" }, 403) : respond({ ...info, ...wifi });
          case "POST /api/v1/wifi/apply":
            writes.push(req.postDataJSON());
            return respond({ token, seconds: 120 });
          case "POST /api/v1/wifi/confirm":
            writes.push(req.postDataJSON());
            if (wait) {
              wait = false;
              return respond({ error: "wait" }, 425);
            }
            return respond({ ok: true });
        }
        if (req.method() === "GET" && /^\/(?:[a-z0-9-]+\.(?:js|html|woff2|svg|png|css))?$/.test(url.pathname))
          return route.fulfill({ path: path.resolve("web", url.pathname.slice(1) || "index.html") });
      }
      errors.push("unexpected request: " + key);
      return route.abort();
    });
    await page.addInitScript(() => {
      const now = Date.now;
      let delta = 0;
      Date.now = () => now() + delta;
      window.forwardTime = (ms) => (delta += ms);
    });
    const dialog = page.locator("dialog");
    const submit = () => dialog.locator(".submit").click();
    const close = () => dialog.locator("[data-action=close]").click();
    const open = (setting) =>
      page.locator('main [data-action=routerWifi][data-id="' + setting + '"]').click();
    const heading = (title) => dialog.locator("h2").filter({ hasText: title }).waitFor();
    const fit = async () =>
      assert(
        await page.evaluate(
          () =>
            document.documentElement.scrollWidth <= innerWidth &&
            document.querySelector("dialog").scrollWidth <= document.querySelector("dialog").clientWidth + 1,
        ),
      );
    await page.goto(origin + "/#network");
    await page.getByText("Объединить сети", { exact: true }).waitFor();
    assert.equal(await page.locator("main img").count(), 0);
    assert.match(await page.innerText("main"), /WPA2 · Канал 44/);
    denied = true;
    await open("ssid5");
    await dialog.getByText(/по ключу владельца/).waitFor();
    await close();
    denied = false;
    info.editable = false;
    await open("bands");
    await dialog.getByText(/LuCI/).waitFor();
    await close();
    info.editable = true;
    await open("password5");
    const secret = dialog.locator("[name=wifiPassword]");
    await secret.fill("short");
    await fit();
    await submit();
    await dialog.locator("#error").waitFor();
    await secret.fill("test-only");
    await submit();
    await heading("Изменить Wi-Fi?");
    assert.equal(writes.length, 0);
    assert(!(await dialog.innerHTML()).includes("test-only"));
    await fit();
    await submit();
    await heading("Подключитесь к Wi-Fi");
    assert.deepEqual(writes, [
      { revision: info.revision, ssid24: wifi.ssid24, ssid5: wifi.ssid5, password5: "test-only" },
    ]);
    assert(await dialog.locator(".submit").isDisabled());
    await page.evaluate(() => window.forwardTime(9000));
    await submit();
    await dialog.locator("#error").filter({ hasText: "запускается" }).waitFor();
    await submit();
    await dialog.waitFor({ state: "hidden" });
    assert.deepEqual(writes.slice(1), [{ token }, { token }]);
    await open("bands");
    await dialog.locator("[name=ssid24]").fill("Общая");
    await submit();
    await submit();
    await heading("Подключитесь к Wi-Fi");
    assert.deepEqual(writes.at(-1), { revision: info.revision, ssid24: "Общая", ssid5: "Общая" });
    await page.evaluate(() => window.forwardTime(121000));
    await heading("Время истекло");
    await close();
    wifi.ssid24 = wifi.ssid5 = "Семья";
    await page.reload();
    await page.getByText("Разделить сети", { exact: true }).waitFor();
    await open("bands");
    await dialog.locator("[name=ssid5]").fill("я".repeat(17));
    await submit();
    await dialog.locator("#error").filter({ hasText: "32 байта" }).waitFor();
    await dialog.locator("[name=ssid5]").fill("Семья 5");
    await submit();
    await heading("Изменить Wi-Fi?");
    await close();
    assert.equal(writes.length, 4);
    await open("ssid24");
    await dialog.locator("[name=ssid24]").fill("Квартира");
    await submit();
    await submit();
    await heading("Подключитесь к Wi-Fi");
    assert.deepEqual(writes.at(-1), { revision: info.revision, ssid24: "Квартира", ssid5: "Квартира" });
    assert(
      await page.evaluate(
        (token) =>
          ![
            document.body.innerText,
            location.href,
            JSON.stringify(localStorage),
            JSON.stringify(sessionStorage),
            JSON.stringify(plan),
          ].some((s) => s.includes("test-only") || s.includes(token)),
        token,
      ),
    );
    await page.evaluate(() => window.forwardTime(121000));
    await heading("Время истекло");
    await close();
    info.radio5 = {channel:"36",actualChannel:36,actualMode:"HE80",actualPower:15,mode:"HE80",power:"20",
      hidden:false,isolate:false,powers:["auto","10","20"],securities:["WPA2","WPA2/WPA3","WPA3"],
      modes:{auto:["HE20","HE80"],36:["HE20","HE80"],44:["HE20","HE80"],165:["HE20"]}};
    info.radio24 = {...info.radio5};
    await open("radio5");
    await heading("Радиомодуль");
    await fit();
    await dialog.locator("[name=channel]").selectOption("165");
    assert.equal(await dialog.locator("[name=mode]").inputValue(),"HE20");
    await dialog.locator("[name=power]").selectOption("auto");
    await dialog.locator("[name=isolate]").check();
    await submit();
    await heading("Изменить Wi-Fi?");
    await dialog.getByText(/Канал · 165/).waitFor();
    await submit();
    await heading("Подключитесь к Wi-Fi");
    assert.deepEqual(writes.at(-1),{revision:info.revision,ssid24:"Семья",ssid5:"Семья",channel5:"165",mode5:"HE20",power5:"auto",isolate5:"1"});
    await page.evaluate(() => window.forwardTime(121000));
    await heading("Время истекло");
    await close();
    await open("password5");
    await dialog.locator("[name=security]").selectOption("WPA2/WPA3");
    await secret.fill("fixture-strong");
    await submit();
    await heading("Изменить Wi-Fi?");
    assert(!(await dialog.innerHTML()).includes("fixture-strong"));
    await submit();
    await heading("Подключитесь к Wi-Fi");
    assert.deepEqual(writes.at(-1),{revision:info.revision,ssid24:"Семья",ssid5:"Семья",
      security24:"WPA2/WPA3",security5:"WPA2/WPA3",password24:"fixture-strong",password5:"fixture-strong"});
    assert.deepEqual(errors, []);
    console.log("PASS", engine.name(), width, "owner Wi-Fi menu, merge, split, review, expiry, retry, channel, power, protection");
  } finally {
    await browser.close();
  }
}

(async () => {
  await exercise(chromium, 320);
  await exercise(webkit, 1100);
})().catch((err) => {
  console.error(err);
  process.exitCode = 1;
});
