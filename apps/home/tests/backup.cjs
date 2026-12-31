"use strict";

// Exercise browser downloads, validated imports and session history.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { chromium } = require("playwright");

const bundle = path.resolve(__dirname, "../build/iDrug-Home.html");
const origin = "https://demo.idrug-home.invalid/demo/index.html";
const mac = "02:1D:00:00:00:23";
const pc = "02:1D:00:00:FE:01";
const spare = "02:1D:00:00:FE:02";
const devices = Object.fromEntries(Array.from({ length: 256 }, (_, i) =>
  ["02:1D:00:00:AB:" + i.toString(16).padStart(2, "0").toUpperCase(), []]));
const ids = require("../internal/policy/catalog.json").map(service => service.id);

async function backup(browser) {
  const page = await browser.newPage({
    viewport: { width: 360, height: 720 },
    offline: true,
    serviceWorkers: "block",
    reducedMotion: "reduce",
  });
  page.setDefaultTimeout(5000);
  const errors = [];
  page.on("pageerror", e => errors.push(e.message));
  await page.route("**/*", route => {
    if (route.request().url() === origin) return route.fulfill({ path: bundle });
    errors.push(route.request().url());
    return route.abort();
  });
  await page.addInitScript(()=>localStorage.setItem("unrelated", "do-not-export"));
  const button = name => page.locator(`dialog [data-action="${name}"]`);
  const heading = label => page.locator("#modal-heading").filter({ hasText: label }).waitFor();
  const open = async () => {
    await page.click("main [data-action=transfer]");
    await heading("Резервные копии");
  };
  const submit = async () => {
    await page.click("dialog .submit");
    await page.locator("dialog").waitFor({ state: "hidden" });
  };
  const saved = () => page.evaluate(() => offlineDemo.load());
  const upload = value => page.setInputFiles("#restore-file", {
    name: "settings.json",
    mimeType: "application/json",
    buffer: Buffer.isBuffer(value) ? value : Buffer.from(JSON.stringify(value)),
  });
  const exported = async expected => {
    const pending=page.waitForEvent("download");
    await button("exportPlan").click();
    const download=await pending;
    assert.equal(download.suggestedFilename(),"iDrug-Home-"+expected.version+".json");
    const text=fs.readFileSync(await download.path(),"utf8");
    assert(!text.includes("do-not-export"));
    const copy=JSON.parse(text);
    assert.equal(new Date(copy.createdAt).toISOString(), copy.createdAt);
    assert.deepEqual(copy, {
      format: "idrug-home-v2",
      createdAt: copy.createdAt,
      version: expected.version,
      config: expected.config,
    });
    return copy;
  };
  await page.goto(origin + "#settings");
  await open();
  const initial = await saved();
  const copy = await exported(initial);
  const withOnly = only => ({ ...copy, config: { ...copy.config, only } });
  for (const [invalid, error] of [
    [withOnly(null), /объект/],
    [withOnly({ [pc.toLowerCase()]: [] }), /MAC/],
    [withOnly({ [pc]: null }), /список/],
    [withOnly({ [pc]: "youtube" }), /список/],
    [withOnly({ [pc]: ["youtube", "youtube"] }), /повторяется/],
    [withOnly({ [pc]: ["unknown"] }), /неизвестный сервис/],
    [withOnly({ [pc]: [""] }), /неизвестный сервис/],
    [withOnly({ [pc]: [["youtube"]] }), /неизвестный сервис/],
    [withOnly({ ...devices, [pc]: [] }), /256 настроек/],
    [withOnly(Object.fromEntries(Object.keys(devices).map(id => [id, ids]))), /258 КиБ/],
    [Buffer.alloc(0), /пуст/],
    [Buffer.alloc(258 * 1024 + 1), /258 КиБ/],
    [Buffer.from([0xff, 0x7b, 0x7d]), /JSON/],
    [Buffer.from("{"), /JSON/],
    [{ ...copy, format: "idrug-home-v3" }, /iDrug Home/],
    [{ ...copy, createdAt: "2026-02-31T12:00:00.000Z" }, /дат/],
    [{ ...copy, version: 1.5 }, /версии/],
    [{ ...copy, version: 0 }, /версии/],
    [{ ...copy, key: "unexpected" }, /Состав файла/],
    [{ ...copy, config: { ...copy.config, network: { password: "unexpected" } } }, /неизвестные поля/],
    [{ ...copy, config: { ...copy.config, bypass: { [mac]: false } } }, /Без VPN/],
  ]) {
    await upload(invalid);
    await page.locator("#import-status.danger").filter({ hasText: error }).waitFor();
    assert.equal(await page.inputValue("#restore-file"), "");
    assert.deepEqual(await saved(), initial);
  }

  // An old agent cannot apply this policy. Never strip it silently on restore.
  const only = { [pc]: ["youtube", "blocked"], [spare]: [] };
  const unsupported = await page.evaluate(copy => {
    const current = network;
    try {
      network = { demo: false, system: {} };
      const parse = file => parseBackup(new TextEncoder().encode(JSON.stringify(file)));
      const empty = parse({ ...copy, config: { ...copy.config, only: {} } });
      if (Object.hasOwn(empty.config, "only")) return "unexpected empty map";
      try {
        parse(copy);
        return "unexpected success";
      } catch (error) {
        return error.message;
      }
    } finally {
      network = current;
    }
  }, withOnly(only));
  assert.match(unsupported, /обновите панель/);
  assert.equal(await page.evaluate(data => Object.keys(offlineDemo.validate(data).only).length,
    withOnly(devices).config), 256);
  await upload(withOnly({}));
  await heading("Настройки совпадают");
  assert.equal(await page.locator("dialog .submit").count(), 0);
  await button("close").click();

  const config = {
    ...copy.config,
    network: { name: "Дом <img src=x>", ssid: "Кухня & зал" },
    aliases: { [mac]: "Телевизор" },
    bypass: { [mac]: true },
    only,
    traffic: { limits: { [mac]: { vpnMbps: 30 } } },
    services: [{ device: "*", service: "youtube", route: "direct" }],
  };
  const edited = { ...copy, version: 89, createdAt: "2024-08-03T10:15:00.000Z", config };
  await open();
  await upload(edited);
  await heading("Восстановить настройки?");
  const preview = await page.locator("dialog").innerText();
  for (const label of ["2024", "№89", config.network.name, config.network.ssid, "Лимиты", "Без VPN"])
    assert(preview.includes(label), "missing preview field " + label);
  assert.match(preview, /VPN для выбранных сервисов · 2/);
  assert.equal(await page.locator("dialog img").count(), 0);
  assert(await page.locator("dialog").evaluate(node => node.scrollWidth <= node.clientWidth + 1));
  assert.deepEqual(await saved(), initial, "opening a file must not replace the current plan");
  await exported(initial);
  await button("close").click();
  assert.deepEqual(await saved(), initial);

  await open();
  await upload(edited);
  await heading("Восстановить настройки?");
  await submit();
  const restored = await saved();
  assert.deepEqual(restored, { version: initial.version + 1, config });
  const result = await page.evaluate(({ pc, spare }) => {
    const blocked = smartSites.slice(0, smartSites.indexOf("\n"));
    const current = structuredClone(plan.config);
    current.services.push({ device: pc, service: "youtube", route: "direct" });
    current.rules = [{ device: pc, domain: "example.com", route: "vpn" }];
    const lookup = buildRouteResolver(current, catalog);
    current.only[pc].length = 0;
    const youtube = "www.youtube.com";
    const resolve = () => offlineDemo.resolve(current, pc, youtube);
    const empty = resolve();
    current.only[pc].push("youtube");
    current.bypass[pc] = true;
    const bypass = resolve();
    current.devices[pc] = "block";
    const block = resolve();
    delete current.devices[pc];
    delete current.bypass[pc];
    delete current.only;
    return {
      known: knownClients().map(row => row.mac),
      selected: lookup(pc, youtube),
      blocked,
      other: lookup(pc, "www." + blocked).decision,
      direct: [lookup(pc, "").decision, lookup(pc, "example.com").decision,
        lookup(spare, youtube).decision, lookup(spare, blocked).decision, empty],
      bypass, block, previous: resolve(),
    };
  }, { pc, spare });
  assert(result.known.includes(pc) && result.known.includes(spare));
  const selected = { route: "vpn", source: "only", service: "youtube", domain: "youtube.com" };
  assert.deepEqual(result.selected, { matched: selected, decision: selected });
  assert(result.blocked);
  assert.deepEqual(result.other, { ...selected, service: "blocked", domain: result.blocked });
  for (const row of result.direct) assert.deepEqual(row, { route: "direct", source: "only" });
  assert.deepEqual(result.bypass, { route: "direct", source: "bypass" });
  assert.deepEqual(result.block, { route: "block", source: "device" });
  assert.deepEqual(result.previous, { ...selected, route: "direct", source: "service" });
  await open();
  await exported(restored);
  await button("undo").click();
  await heading("Отменить изменение?");
  await submit();
  assert.deepEqual(await saved(), { version: initial.version + 2, config: initial.config });

  // Old exports have no metadata. The preview must explain the discarded
  // legacy routing rules before accepting the converted Smart plan.
  await open();
  await upload({ format: "idrug-home-v1", config: {
    ...config, rules: [{ device: "*", domain: "example.org", route: "block" }],
  } });
  await heading("Восстановить настройки?");
  assert.match(await page.locator("dialog").innerText(), /прежнего формата/);
  assert.match(await page.locator("dialog").innerText(), /не переносятся/);
  await submit();
  assert.deepEqual((await saved()).config, config);
  await page.reload();
  await open();
  assert.equal(await button("undo").count(), 0, "history must not be persisted");
  assert.deepEqual((await saved()).config, config);

  await button("close").click();
  await page.evaluate(value => forgetDevice(value), pc);
  await submit();
  assert.deepEqual((await saved()).config.only, { [spare]: [] });
  await page.evaluate(value => forgetDevice(value), spare);
  await submit();
  assert(!Object.hasOwn((await saved()).config, "only"));
  assert.deepEqual(errors, []);
  console.log("PASS browser backup, v1/v2 validation, preview, restore and rollback");
}

(async () => {
  const browser = await chromium.launch();
  try {
    await backup(browser);
  } finally {
    await browser.close();
  }
})().catch(err => {
  console.error(err);
  process.exitCode = 1;
});
