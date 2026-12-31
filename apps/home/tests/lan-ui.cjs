// Run only in the network namespace created by tests/lan-ui.sh.
const { chromium, webkit } = require("playwright");
const fs = require("node:fs"),
  os = require("node:os"),
  crypto = require("node:crypto");
const { spawn } = require("node:child_process");
const assert = require("node:assert/strict");
const smart = require("../presets.json").presets.find((p) => p.id === "smart").profile;
const once = require("node:events").once;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const dir = fs.mkdtempSync(os.tmpdir() + "/idrug-https-");
const url = "https://192.168.53.1:9443/";
const owner = Array.from(crypto.randomBytes(32), (v) => "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"[v % 32]).join("");
fs.writeFileSync(dir + "/owner.sha256", crypto.createHash("sha256").update(owner).digest("hex") + "\n", {
  mode: 0o600,
});
fs.writeFileSync(
  dir + "/leases",
  "0 02:02:01:00:00:01 192.168.53.11 TV *\n0 02:02:01:00:00:02 192.168.53.12 Laptop *\n",
);
let child;
function startAgent() {
  const qemu = process.env.QEMU_AARCH64;
  return spawn(qemu || "build/lan-test", [
    ...(qemu ? ["-cpu", "cortex-a53", "build/idrug-home-arm64"] : []),
    "-lan",
    "192.168.53.1/24",
    "-lan-device",
    "lo",
    "-iface",
    "lo",
    "-port",
    "9443",
    "-state",
    dir + "/plan.json",
    "-owner",
    dir + "/owner.sha256",
    "-tls-dir",
    dir,
    "-leases",
    dir + "/leases",
  ]);
}
async function testBusyPort() {
  const net = require("node:net");
  const existing = net.createServer((socket) => socket.end("original listener"));
  existing.listen(9443, "192.168.53.1");
  await once(existing, "listening");
  try {
    child = startAgent();
    let log = "";
    child.stderr.on("data", (chunk) => (log += chunk));
    const [exitCode] = await once(child, "close", { signal: AbortSignal.timeout(6000) });
    assert(exitCode > 0 && log.includes("address already in use"));
    assert(!fs.existsSync(dir + "/local-tls.pem") && !fs.existsSync(dir + "/plan.json"));
    const client = net.connect(9443, "192.168.53.1");
    let received = "";
    client.on("data", (chunk) => (received += chunk));
    await once(client, "end");
    assert.equal(received, "original listener");
    console.log("PASS: busy port 9443 preserved, no certificate or plan written");
  } finally {
    existing.close();
    await once(existing, "close");
    await stop();
  }
}
async function launch() {
  child = startAgent();
  let log = "";
  child.stderr.on("data", (s) => (log += s));
  for (let i = 0; i < 60 && !log.includes("SHA256"); i++) await sleep(50);
  assert(log.includes("SHA256") && !log.includes(owner), "invalid startup log");
  const der = new crypto.X509Certificate(fs.readFileSync(dir + "/local-tls.pem"));
  assert(log.includes(der.fingerprint256.replaceAll(":", "")));
  assert(der.checkIP("192.168.53.1"));
  const status = await new Promise((resolve, reject) => {
    const req = require("node:https").get(
      url + "api/v1/snapshot",
      {
        localAddress: "192.168.54.1",
        ca: der.toString(),
        agent: false,
      },
      (r) => {
        r.resume();
        resolve(r.statusCode);
      },
    );
    req.on("error", reject);
  });
  assert.equal(status, 403);
}
async function stop() {
  if (child && child.exitCode === null && !child.signalCode) {
    child.kill();
    await once(child, "exit");
  }
}
async function exercise(browserType, name) {
  const b = await browserType.launch(
    name === "webkit" ? { executablePath: process.env.WK_LOCAL || undefined } : {},
  );
  const page = await b.newPage({
    viewport: { width: 390, height: 844 },
    isMobile: true,
    hasTouch: true,
    ignoreHTTPSErrors: true,
  });
  page.setDefaultTimeout(5000);
  const errors = [];
  page.on("pageerror", (err) => errors.push(err.message));
  try {
    await page.goto(url + "#home");
    const key = page.locator("#access-key");
    const signIn = async (input) => {
      await key.fill(input);
      await page.click(".signin .submit");
    };
    await key.waitFor();
    await page.evaluate(() => document.fonts.ready);
    await page.screenshot({ path: "build/screenshots/" + name + "-login.png" });
    for (const api of [
      "plan",
      "snapshot",
      "xray-preview",
      "services",
      "smart-sites.txt",
      "presets",
      "presets?builtin=1",
      "smart",
    ]) {
      assert.equal((await page.request.get(url + "api/v1/" + api)).status(), 401);
    }
    await signIn("invalid");
    await page.getByText("Неверный ключ доступа").waitFor();
    await signIn(owner.match(/.{8}/g).join("-"));
    const tv = "02:02:01:00:00:01", laptop = "02:02:01:00:00:02";
    const title = "Телевизор " + name;
    const client = page.locator(`.hv-client[href="#device/${tv}"]`);
    const renamed = client.filter({ hasText: title });
    const youtube = '[data-action=smartToggle][data-id=youtube]';
    const telegram = '[data-action=smartToggle][data-id=telegram]';
    const checked = (selector, on) => page.locator(selector + `[aria-checked="${on}"]`).waitFor();
    const readPlan = async () => {
      const response = await page.request.get(url + "api/v1/plan");
      assert.equal(response.status(), 200);
      return response.json();
    };
    const applyDraft = async () => {
      const old = await readPlan();
      await page.click("[data-action=smartApply]");
      await page.waitForFunction(v => !changingService && plan.version === v + 1, old.version);
      assert.equal((await readPlan()).version,old.version+1);
    };
    const checkSaved = async () => {
      await renamed.waitFor();
      const { config, version } = await readPlan();
      assert.equal(config.aliases[tv], title);
      assert.deepEqual(config.services, [{ device: tv, service: "youtube", route: "direct" }]);
      assert.deepEqual(config.smart, smart);
      for (const device of [tv, laptop, "*"]) {
        const response = await page.request.post(url + "api/v1/resolve", {
          headers: { Origin: new URL(url).origin },
          data: { version, device, domain: "www.youtube.com" },
        });
        assert.equal(response.status(), 200);
        const decision = await response.json();
        assert.equal(decision.route, device === tv ? "direct" : "vpn");
        assert.equal(decision.source, device === tv ? "service" : "smart-service");
        assert.equal(decision.service, "youtube");
      }
    };
    await client.waitFor();
    assert.equal(await page.locator(".hv-client").count(), 2);
    assert(!(await page.evaluate(() => document.cookie.includes("idrug-home"))));
    assert(!JSON.stringify(await page.evaluate(() => [localStorage, sessionStorage])).includes(owner));

    // Reset and undo a household change without mutating the Smart base.
    await page.click('nav a[href="#services"]');
    await checked(youtube, true);
    await checked(telegram, true);
    await page.click(telegram);
    await applyDraft();
    await checked(telegram, false);
    const beforeReset = (await readPlan()).config;
    assert.deepEqual(beforeReset.services.filter((r) => r.device === "*"), [
      { device: "*", service: "telegram", route: "direct" },
    ]);
    await page.click("[data-action=smartReset]");
    await page.click("dialog .submit");
    await applyDraft();
    await checked(telegram, true);
    assert.equal((await readPlan()).config.services?.some((r) => r.device === "*") ?? false, false);
    await page.click("#toast [data-action=revertLatest]");
    await checked(telegram, false);
    assert.deepEqual((await readPlan()).config, beforeReset);
    await page.click(telegram);
    await applyDraft();
    await checked(telegram, true);

    await page.click('nav a[href="#home"]');
    assert.equal(await page.locator('nav a[href="#devices"],nav a[href="#traffic"]').count(), 0);
    assert.equal(await page.locator('.hv-usage').count(), 1);
    await page.locator('#hv-search').fill('192.168.53.11');
    assert.equal(await page.locator('.hv-usage .hv-client:visible').count(), 1);
    await page.locator('#hv-search').fill('');
    await page.click(`.hv-settings[data-id="${tv}"]`);
    await page.fill('dialog input[name="alias"]', title);
    assert.equal(await page.locator("dialog [name=country]").count(), 0);
    await page.click("dialog .submit");
    await renamed.click();
    // WebKit reuses the plan persisted by Chromium. Restore inheritance first.
    if (name === "webkit") {
      await checked(youtube, false);
      await page.click(youtube);
      await applyDraft();
    }
    await checked(youtube, true);
    await page.click(youtube);
    await applyDraft();
    await checked(youtube, false);
    await page.click('nav a[href="#home"]');
    await checkSaved();
    await page.reload();
    await checkSaved();
    await page.evaluate(() => window.scrollTo(0, 0));
    await page.screenshot({ path: "build/screenshots/" + name + "-lan.png" });
    await page.click('[data-action="settings"]');
    await page.click('[data-action="events"]');
    const journal = page.locator("#router-events");
    await journal.locator("li").first().waitFor();
    assert.match(await journal.innerText(), /Настройки iDrug Home сохранены/);
    assert.match(await journal.innerText(), /Панель iDrug Home запущена/);
    assert.match(await journal.innerText(), /\d{2}:\d{2}:\d{2}/);
    for (const secret of [title, owner, tv, "youtube", "192.168."]) assert(!(await journal.innerText()).includes(secret));
    await page.click('dialog [data-action="close"]');
    await page.click('[data-action="signOut"]');
    await key.waitFor();
    assert.equal((await page.request.get(url + "api/v1/plan")).status(), 401);
    assert(!(await page.content()).includes(title));
    assert(!JSON.stringify(await page.evaluate(() => [localStorage, sessionStorage])).includes(title));
    await signIn(owner);
    // Browser login preserves the hash. Settings now has its own page.
    await page.click('nav a[href="#home"]');
    await checkSaved();
    const identity = fs.readFileSync(dir + "/local-tls.pem");
    await stop();
    await launch();
    assert(identity.equals(fs.readFileSync(dir + "/local-tls.pem")));
    await page.reload();
    await key.waitFor();
    await signIn(owner);
    // Browser login preserves the hash. Settings now has its own page.
    await page.click('nav a[href="#home"]');
    await checkSaved();
    const exported = await page.request.get(url + "api/v1/smart");
    assert.equal(exported.status(), 200);
    assert.deepEqual(await exported.json(), { format: "idrug-smart-v1", profile: smart });
    const password = crypto.randomBytes(20).toString("base64url");
    await page.click('[data-action="settings"]');
    await page.click('[data-action="panelPassword"]');
    await page.fill('dialog input[name=password][autocomplete=new-password]', password);
    await page.fill('dialog input[name=repeat]', password);
    await page.click("dialog .submit");
    await page.locator("dialog").waitFor({state:"hidden"});
    await page.click('[data-action="signOut"]');
    await page.fill('#panel-password[autocomplete=current-password]', password);
    await page.click(".signin .submit");
    await page.click('[data-action="panelPassword"]');
    await page.getByText("Чтобы сменить или отключить пароль", {exact:false}).waitFor();
    assert(!JSON.stringify(await page.evaluate(() => [localStorage, sessionStorage])).includes(password));
    await page.click("dialog .submit");
    await page.click("#switch-login");
    await signIn(owner);
    await page.click('[data-action="panelPassword"]');
    await page.click('[data-action="removePassword"]');
    await page.click("dialog .submit");
    await page.locator("dialog").waitFor({state:"hidden"});
    await page.click('[data-action="signOut"]');
    await key.waitFor();
    assert.equal(await page.locator("#switch-login").count(), 0);
    assert.deepEqual(errors, []);
    console.log(
      name + ": PASS, owner + separate password + logout + HTTPS API, Smart reset + undo, personal YouTube override, aliases, logout, restart and persistence",
    );
  } catch (e) {
    console.log(name, await page.locator("body").innerText(), errors);
    throw e;
  } finally {
    await b.close();
  }
}
(async () => {
  assert.deepEqual(Object.keys(os.networkInterfaces()), ["lo"]);
  fs.mkdirSync("build/screenshots", { recursive: true });
  await testBusyPort();
  await launch();
  await exercise(chromium, "chromium");
  await exercise(webkit, "webkit");
})()
  .catch((err) => {
    console.error(err.message.replaceAll(owner, "<redacted>"));
    process.exitCode = 1;
  })
  .finally(async () => {
    await stop();
    fs.rmSync(dir, { recursive: true });
  });
