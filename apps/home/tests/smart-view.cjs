"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs/promises");
const path = require("node:path");
const { pathToFileURL } = require("node:url");
const { chromium, webkit } = require("playwright");

const file = pathToFileURL(path.resolve(__dirname, "../build/iDrug-Home.html")).href;
const fixture = require("../web/demo.json").config;
const tv = "02:1D:00:00:00:23";
const projector = "02:AB:CD:00:12:34";
const oldKey = "idrug-home.settings.v1";
const newKey = "idrug-home.settings.v2";

function demoURL(raw) {
  const url = new URL(raw);
  assert.equal(url.protocol, "http:");
  assert.equal(url.hostname, "127.0.0.1", "Only the isolated local Go demo is supported");
  assert.equal(url.href, url.origin + "/", "Expected an uncredentialed demo root");
  return url.href;
}

// Import rebuilds shared rules in catalog order. Matching uses (device, service).
function byService(config) {
  return { ...config, services: [...config.services].sort((a, b) =>
    (a.device + "/" + a.service).localeCompare(b.device + "/" + b.service)) };
}

async function exercise(browser, url) {
  const local = url === file;
  const mobile = browser.browserType() === webkit;
  const page = await browser.newPage({
    viewport: mobile ? { width: 390, height: 844 } : { width: 1280, height: 850 },
    isMobile: mobile, hasTouch: mobile, colorScheme: "light", reducedMotion: "reduce",
    offline: local && !mobile, acceptDownloads: true, serviceWorkers: "block",
  });
  page.setDefaultTimeout(5000);
  const errors = [];
  page.on("pageerror", e => errors.push(e.message));
  // Do not allow the single-file app to fall back to a live panel.
  await page.route(/^https?:/, route => {
    const target = route.request().url();
    if (!local && target.startsWith(url)) return route.continue();
    errors.push(target);
    return route.abort();
  });
  const locate = selector => page.locator(selector);
  const action = name => locate(`[data-action="${name}"]`);
  const row = id => locate(`#sm-results [role=switch][data-id="${id}"]`);
  const rows = locate("#sm-results [role=switch]");
  const client = mac => locate(`main .hv-client[href="#device/${mac}"]`);
  const search = locate("#smart-search");
  const filter = action("smartFilter");
  const bypass = action("smartBypass");
  const dialog = locate("dialog");
  const text = async (selector, value) => {
    await locate(selector).filter({ hasText: value }).first().waitFor();
  };
  const nav = async tab => {
    await locate(`nav a[href="#${tab}"]`).click();
    await locate(`body[data-page="${tab}"]`).waitFor();
    if (tab === "services") await text(".sm-title h1", "iDrug Smart");
  };
  const openClient = async (mac, name) => {
    await client(mac).click();
    await text(".sm-title h1", name);
    assert.equal(await locate('nav a[aria-current="page"]').getAttribute("href"), "#devices");
  };
  const fit = async () => assert(
    await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1),
    "horizontal overflow at " + page.url(),
  );
  const saved = () => page.evaluate(() => portable ? offlineDemo.load() : request("/api/v1/plan"));
  const write = async control => {
    const before = await page.evaluate(() => plan.version);
    await control.click();
    if (await action("smartApply").isVisible()) {
      assert.equal((await saved()).version, before, "draft wrote to the plan");
      await action("smartApply").click();
    }
    await page.waitForFunction(v => plan.version === v + 1 && !changingService && !dialog.open, before);
    const persisted = await saved();
    assert.equal(persisted.version, before + 1);
    assert.deepEqual(persisted.config, await page.evaluate(() => plan.config));
    return persisted.config;
  };
  const submit = () => write(dialog.locator(".submit"));
  const menu = async name => {
    await action("settings").click();
    await locate(`main [data-action="${name}"]`).click();
  };
  const service = async (id, on, base = "") => {
    assert.equal(await row(id).getAttribute("aria-checked"), String(on), id);
    assert.deepEqual(await row(id).locator("small").allTextContents(), base ? [base] : [], id);
    assert.equal(await row(id).evaluate(el => el.classList.contains("sm-edited")), !!base);
  };
  const state = async (edits, vpn) => {
    assert.equal(await filter.locator("b").innerText(), String(edits));
    assert.equal(await filter.isDisabled(), edits === 0);
    assert.equal(await action("smartReset").isVisible(), edits > 0);
    assert.equal(await locate(".sm-top span").innerText(), vpn + " из 105");
  };
  const resolve = async (device, source, route) => {
    const choice = await page.evaluate(device => {
      const domain = "m.youtube.com";
      return portable ? offlineDemo.resolve(offlineDemo.load().config, device, domain)
        : request("/api/v1/resolve", "POST", { version: plan.version, device, domain });
    }, device);
    assert.deepEqual([choice.source, choice.route], [source, route]);
  };

  let restore = false;
  try {
    await page.goto(url + "#home");
    await locate(".hv-smart").waitFor();
    if (!local) {
      // Refuse to write to a real router or a previously customized demo.
      assert.equal(await page.evaluate(async () => (await request("/api/v1/snapshot")).demo), true);
    }
    const original = await saved();
    assert.deepEqual(original.config, fixture, "Expected unmodified demo settings");
    restore = !local;
    await text(".hv-smart", "102 из 105");
    await text(".hv-smart", "Стандартные настройки");
    assert.equal(await client(tv).locator(".hv-state").innerText(), "Как дома");
    await fit();
    await locate(".hv-smart").click();
    await text(".sm-title h1", "iDrug Smart");
    await state(0, 102);
    await text(".sm-state", "Как в iDrug Smart");
    assert.equal(await rows.count(), 105);
    assert.equal(await bypass.count(), 0);
    await service("youtube", true);
    await service("steam", false);
    await resolve(tv, "smart-service", "vpn");
    await fit();

    // The same stored profile can be opened by old and new routers. Simulate
    // the capability synchronously, without saving a plan or sending a request.
    const geo = await page.evaluate(() => {
      const current = network;
      try {
        network = {demo:true,system:{smartGeo:true}};
        const demo = smartState().enabledCount;
        network = {demo:false,system:{smartGeo:true}};
        const active = smartState();
        const choices = ["steam","playstation","twitch"].map(service=>({device:"*",service,route:"direct"}));
        const disabled = normalizeOverrides(plan.config, choices);
        const defaulted = normalizeOverrides(plan.config, choices.map(r=>({...r,route:"vpn"})));
        const personal = normalizeOverrides(plan.config, [choices[0],{...choices[0],device:"02:00:00:00:00:42",route:"vpn"}]);
        return {demo, geo:active.enabledCount, migration:needsTransition(plan.config), note:active.note,
          optional:disabled.services?.length, clean:!defaulted.services, personal:personal.services?.length};
      } finally { network = current; }
    });
    assert.deepEqual(geo, {demo:102,geo:105,migration:false,optional:3,clean:true,personal:2,
      note:"Россия и локальная сеть — напрямую. Остальные сайты — через VPN. Здесь можно изменить маршрут отдельных сервисов."});

    // A tentative change survives cancelling navigation, but not explicit discard.
    await row("youtube").click();
    await row("steam").click();
    await text(".sm-apply", "Применить (2)");
    await fit();
    assert.deepEqual(await saved(), original);
    await locate('nav a[href="#home"]').click();
    await text("#modal-heading", "Выйти без сохранения");
    await dialog.locator(".modal-head [data-action=close]").click();
    await text(".sm-apply", "Применить (2)");
    await row("steam").click();
    await text(".sm-apply", "Применить (1)");
    await action("smartDiscard").click();
    assert.equal(await action("smartApply").count(), 0);
    await service("youtube", true);
    assert.deepEqual(await saved(), original);
    await row("youtube").click();
    await locate('nav a[href="#home"]').click();
    await dialog.locator(".submit").click();
    await locate(".hv-smart").waitFor();
    assert.deepEqual(await saved(), original);
    await nav("services");

    // A home change applies to existing clients and later additions.
    await search.fill("ЮТУБ");
    assert.equal(await rows.count(), 1);
    const home = await write(row("youtube"));
    assert.deepEqual(home, { ...fixture, services: [{ device: "*", service: "youtube", route: "direct" }] });
    await service("youtube", false, "Напрямую");
    assert.equal(await search.inputValue(), "ЮТУБ");
    await state(1, 101);
    await resolve(tv, "global-service", "direct");
    await search.fill("неизвестный сервис");
    await action("smartShowAll").click();
    assert.equal(await rows.count(), 105);
    await locate('.sm-info a[href="#devices"]').click();
    await openClient(tv, "Телевизор LG");
    assert.equal(await search.inputValue(), "");
    await state(0, 101);
    await service("youtube", false);
    const personal = await write(row("youtube"));
    assert.deepEqual(personal.services, [...home.services, { device: tv, service: "youtube", route: "vpn" }]);
    await service("youtube", true, "Через VPN");
    await state(1, 102);
    await resolve(tv, "service", "vpn");
    await resolve("*", "global-service", "direct");
    await filter.click();
    assert.equal(await filter.getAttribute("aria-pressed"), "true");
    assert.equal(await rows.count(), 1);
    await fit();
    assert.deepEqual(await write(row("youtube")), home);
    assert.equal(await filter.getAttribute("aria-pressed"), "false");
    assert.equal(await rows.count(), 105);
    await text(".sm-state", "Как дома");

    // Changing the home to match the TV must remove the redundant TV override.
    assert.deepEqual(await write(row("youtube")), personal);
    await nav("services");
    await service("youtube", false, "Напрямую");
    assert.deepEqual(await write(row("youtube")), fixture);
    await state(0, 102);
    await resolve(tv, "smart-service", "vpn");
    await nav("devices");
    assert.equal(await client(tv).locator(".hv-state").innerText(), "Как дома");
    await openClient(tv, "Телевизор LG");

    // Bypass suspends the exception. A device block still takes precedence.
    const exception = await write(row("youtube"));
    await service("youtube", false, "Напрямую");
    const direct = await write(bypass);
    assert.deepEqual(direct, { ...exception, bypass: { [tv]: true } });
    await page.reload();
    await text(".sm-state", "Всё напрямую");
    assert.equal(await bypass.getAttribute("aria-checked"), "true");
    assert.equal(await search.count(), 0);
    assert.equal(await rows.count(), 0);
    await resolve(tv, "bypass", "direct");
    await locate(".sm-title [data-action=device]").click();
    await dialog.locator("[name=blocked]").check();
    assert.deepEqual(await submit(), { ...direct, devices: { [tv]: "block" } });
    await text(".sm-state", "Интернет заблокирован");
    assert.equal(await bypass.count(), 0);
    await resolve(tv, "device", "block");
    await locate(".sm-title [data-action=device]").click();
    await dialog.locator("[name=blocked]").uncheck();
    assert.deepEqual(await submit(), direct);
    assert.deepEqual(await write(bypass), exception);
    await service("youtube", false, "Напрямую");
    const only = action("smartOnly");
    await only.click();
    await state(0, 0);
    await service("telegram", false);
    await row("youtube").click();
    await only.click();
    await service("youtube", false, "Напрямую");
    await only.click();
    await service("youtube", true, "Через VPN");
    const selected = await write(row("telegram"));
    assert.deepEqual(selected, {...exception, only:{[tv]:["youtube","telegram"]}});
    await page.reload();
    await text(".sm-state", "Выбрано для VPN · 2");
    await state(2, 2);
    await resolve(tv, "only", "vpn");
    await resolve("*", "smart-service", "vpn");
    await filter.click();
    assert.equal(await rows.count(), 2);
    await fit();
    const routes = await page.evaluate(async mac => {
      const probe = domain => portable ? offlineDemo.resolve(offlineDemo.load().config,mac,domain) :
        request("/api/v1/resolve","POST",{version:plan.version,device:mac,domain});
      return Promise.all(["telegram.org","discord.com","store.steampowered.com","game.example.net"].map(probe));
    }, tv);
    assert.deepEqual(routes.map(r=>r.route), ["vpn","direct","direct","direct"]);
    assert(routes.every(r=>r.source === "only"));
    assert.deepEqual(await write(bypass), {...selected, bypass:{[tv]:true}});
    assert.equal(await only.count(), 0);
    assert.deepEqual(await write(bypass), selected);
    await nav("services");
    assert.equal(await only.count(),0);
    // Even a temporary change to the same route at home preserves the inactive override.
    const tempHome = await write(row("youtube"));
    assert(tempHome.services.some(r=>r.device === tv && r.route === "direct"));
    assert.deepEqual(await write(row("youtube")), selected);
    await nav("devices");
    await text(".hv-custom", "VPN · 2");
    await openClient(tv, "Телевизор LG");
    await action("smartReset").click();
    await text("#modal-heading", "Очистить выбор");
    assert.deepEqual(await submit(), {...exception, only:{[tv]:[]}});
    await page.reload();
    await text(".sm-state", "Всё напрямую");
    await resolve(tv,"only","direct");
    assert.deepEqual(await write(only),exception);
    await service("youtube", false, "Напрямую");
    assert.equal(await rows.count(), 105);
    await action("smartReset").click();
    await text("#modal-heading", "Вернуть настройки дома");
    assert.deepEqual((await saved()).config, exception);
    assert.deepEqual(await submit(), fixture);

    // Independent edits survive a home reset and a real JSON round trip.
    await write(row("telegram"));
    await nav("services");
    const beforeBatch = await saved();
    await row("youtube").click();
    await row("steam").click();
    await text(".sm-apply", "Применить (2)");
    assert.deepEqual(await saved(), beforeBatch);
    await action("smartApply").click();
    await page.waitForFunction(v => !changingService && plan.version === v + 1, beforeBatch.version);
    assert.equal((await saved()).version, beforeBatch.version + 1);
    await service("steam", true, "Через VPN");
    await state(2, 102);
    await nav("devices");
    await action("addDevice").click();
    await dialog.locator("[name=alias]").fill("Проектор");
    await dialog.locator("[name=mac]").fill("02-ab-cd-00-12-34");
    const customized = await submit();
    assert.deepEqual(customized.aliases, { [projector]: "Проектор" });
    assert.equal(customized.devices[projector], undefined);
    await locate("#hv-search").fill("02abcd001234");
    assert.equal(await locate(".hv-client:visible").count(), 1);
    await openClient(projector, "Проектор");
    await state(0, 102);
    await service("youtube", false);
    await service("steam", true);
    await resolve(projector, "global-service", "direct");
    await action("theme").click();
    await page.reload();
    await locate("html[data-theme=dark]").waitFor();
    await text(".sm-title h1", "Проектор");
    assert.deepEqual((await saved()).config, customized);
    await fit();
    await nav("services");
    await menu("transfer");
    const download = page.waitForEvent("download");
    await action("exportPlan").click();
    const backup = JSON.parse(await fs.readFile(await (await download).path(), "utf8"));
    assert.equal(backup.format, "idrug-home-v2");
    assert.equal(backup.version, (await saved()).version);
    assert(Number.isFinite(Date.parse(backup.createdAt)));
    assert.deepEqual(backup.config, customized);
    await dialog.locator("[data-action=close]").click();
    await nav("services");
    await action("smartReset").click();
    await text("#modal-heading", "Вернуть iDrug Smart");
    const reset = await submit();
    assert.deepEqual(reset, { ...fixture, aliases: customized.aliases,
      services: [{ device: tv, service: "telegram", route: "direct" }] });
    await nav("services");
    await state(0, 102);
    await menu("transfer");
    const upload = value => locate("#restore-file").setInputFiles({
      name: "backup.json", mimeType: "application/json", buffer: Buffer.from(JSON.stringify(value)),
    });
    await upload({ ...backup, config: { ...customized, invalidField: true } });
    await locate("#import-status.danger").waitFor();
    await upload(backup);
    await text("#modal-heading", "Восстановить настройки");
    assert.deepEqual((await saved()).config, reset, "opening a backup wrote the plan");
    const imported = await submit();
    assert.deepEqual(byService(imported), byService(customized));
    await nav("services");
    await state(2, 102);
    await menu("history");
    await action("undo").click();
    assert.deepEqual(await submit(), reset);
    await nav("services");
    await state(0, 102);
    await menu("history");
    await action("redo").click();
    assert.deepEqual(await submit(), imported);
    await nav("services");
    await page.reload();
    await search.waitFor();
    await service("youtube", false, "Напрямую");
    if (local) await migration(page);
    assert.deepEqual(errors, []);
    console.log("PASS", browser.browserType().name(), local ? "Smart portable + migration" : "Smart Go demo");
  } finally {
    if (restore) {
      // Use the last revision seen by this tab. A concurrent change must result in 409.
      const current = await saved();
      assert.deepEqual(current, await page.evaluate(() => plan));
      const restored = await page.evaluate(config =>
        request("/api/v1/plan", "PUT", { version: plan.version, config }), fixture);
      assert.deepEqual(restored.config, fixture);
    }
    await page.close();
  }
}

async function migration(page) {
  const old = {
    version: 17,
    config: {
      ...fixture, devices: { [tv]: "vpn", [projector]: "block" }, aliases: { [projector]: "Проектор" },
      services: [{ device: "*", service: "youtube", route: "direct" },
        { device: "02:1D:00:00:00:32", service: "playstation", route: "direct" }],
      lists: [{ name: "Кино", domains: ["movie.test"], route: "vpn" }],
      rules: [{ device: "*", domain: "movie.test", route: "direct" }],
    },
  };
  const raw = JSON.stringify(old, null, 2);
  await page.evaluate(([v1, v2, raw]) => {
    localStorage.removeItem(v2);
    localStorage.setItem(v1, raw);
  }, [oldKey, newKey, raw]);
  await page.reload();
  await page.locator("#smart-search").waitFor();
  const storage = key => page.evaluate(key => localStorage.getItem(key), key);
  assert.equal(await storage(newKey), null, "migration wrote v2 before a user edit");
  const config = { ...fixture, aliases: old.config.aliases, devices: { [projector]: "block" },
    services: [old.config.services[0]] };
  assert.deepEqual(await page.evaluate(() => offlineDemo.load()), { version: 17, config });
  await page.locator('[data-action="smartToggle"][data-id=youtube]').click();
  assert.equal(await storage(newKey), null);
  await page.locator('[data-action="smartApply"]').click();
  const expected = { version: 18, config: { ...config } };
  delete expected.config.services;
  assert.deepEqual(JSON.parse(await storage(newKey)), expected);
  await page.reload();
  await page.locator("#smart-search").waitFor();
  assert.deepEqual(await page.evaluate(() => offlineDemo.load()), expected);
  assert.equal(await storage(oldKey), raw, "legacy settings changed in place");
}

(async () => {
  const urls = [file];
  if (process.env.BASE_URL) urls.push(demoURL(process.env.BASE_URL));
  for (const engine of [chromium, webkit]) {
    const browser = await engine.launch(
      engine === webkit && process.env.WK_LOCAL ? { executablePath: process.env.WK_LOCAL } : {},
    );
    try {
      for (const url of urls) await exercise(browser, url);
    } finally {
      await browser.close();
    }
  }
})().catch(err => {
  console.error(err);
  process.exitCode = 1;
});
