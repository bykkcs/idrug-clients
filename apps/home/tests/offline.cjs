"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const read = (file) => fs.readFileSync(path.join(__dirname, "..", file), "utf8");
const fixture = JSON.parse(read("web/demo.json"));
const catalog = JSON.parse(read("internal/policy/catalog.json"));
const adapter = read("scripts/offline.js");
const validator = read("web/validation.js");
const key = "idrug-home.settings.v2";
const db = new Map();
const storage = {
  getItem: (id) => db.get(id) ?? null,
  setItem: (id, value) => db.set(id, value),
};
function tab(localStorage = storage) {
  const box = vm.createContext({
    localStorage,
    structuredClone,
    TextEncoder,
    DEMO_FIXTURE: structuredClone(fixture),
    SERVICE_CATALOG: structuredClone(catalog),
  });
  // The standalone HTML prepends the adapter before validation.js.
  vm.runInContext(adapter, box);
  vm.runInContext(read("web/resolve.js"), box);
  vm.runInContext(validator, box);
  return vm.runInContext("offlineDemo", box);
}
const box = { TextEncoder };
vm.runInNewContext(validator, box);
assert.deepEqual(Object.keys(box), ["TextEncoder", "validateConfig"]);
const mac = "AA:BB:CC:00:11:22";
const base = { default: "smart", devices: {}, rules: [] };
const network = {
  name: "Дом",
  ssid: "Й".repeat(16),
  guest: "Guest",
  band: "both",
  dns: "custom",
  customDNS: "192.168.3.8",
  onFailure: "block",
};
const smart = { name: "Семья", fallback: "direct", services: { youtube: "vpn", telegram: "block" } };
const manual = { domain: "site.test", device: "*", route: "direct" };
const service = { service: "youtube", device: mac, route: "vpn" };
const full = {
  ...base,
  network,
  smart,
  devices: { [mac]: "direct" },
  aliases: { [mac]: "📺".repeat(40) },
  rules: [manual],
  services: [service],
};

const demo = tab();
assert.deepEqual(demo.load().config, fixture.config);
assert.equal(db.size, 0);

function valid(config) {
  assert.equal(demo.validate(config), config);
  assert.equal(box.validateConfig(config, catalog), config);
}
function invalid(changes) {
  const config = { ...base, ...changes };
  assert.throws(() => demo.validate(config), /[А-Яа-я]/);
  assert.throws(() => box.validateConfig(config, catalog), /[А-Яа-я]/);
}

for (const c of [base, fixture.config, full, { ...base, network: { name: "", ssid: "", guest: "" } }])
  valid(c);
for (const route of ["smart", "vpn", "direct", "block"])
  valid({
    ...base,
    default: route,
    devices: { [mac]: route },
    rules: [{ ...manual, route }],
    services: [{ ...service, route }],
  });
for (const c of [null, [], false, {}, "text", { default: "vpn", devices: {} }])
  assert.throws(() => demo.validate(c), /[А-Яа-я]/);
for (const c of [
  { default: "vpn-ar" },
  { password: "discard" },
  { devices: [] },
  { devices: { [mac.toLowerCase()]: "vpn" } },
  { aliases: { [mac]: "📺".repeat(41) } },
  { aliases: { [mac]: " bad" } },
  { aliases: { [mac]: "a\u200bb" } },
  { services: [service, service] },
  { services: [{ ...service, service: "not-in-list" }] },
  { services: [{ ...service, token: "secret" }] },
  { rules: [manual, manual] },
  { rules: [{ ...manual, device: "a" }] },
  { rules: [{ ...manual, route: "wrong" }] },
  { rules: [null] },
  { rules: null },
  { aliases: null },
  {
    devices: Object.fromEntries(
      Array.from({ length: 257 }, (_, i) => [
        "02:00:00:00:" + (i + 256).toString(16).padStart(4, "0").toUpperCase().replace(/(..)$/, ":$1"),
        "vpn",
      ]),
    ),
  },
  { rules: Array.from({ length: 513 }, (_, i) => ({ ...manual, domain: "d" + i + ".test" })) },
  { services: Array(513).fill(service) },
  JSON.parse('{"__proto__":{"bad":true}}'),
])
  invalid(c);
for (const domain of [
  "bad",
  "a..b",
  "10.1.1.2",
  "site.9",
  "UP.test",
  "abc.ru:80",
  "a.b/",
  "а.б",
  "a.-c",
  "-a.b",
  "x".repeat(64) + ".test",
  "x.".repeat(127) + "a",
  "<svg>",
])
  invalid({ rules: [{ ...manual, domain }] });
for (const n of [
  null,
  [],
  { password: "unused" },
  { name: " " },
  { ssid: " " },
  { ssid: "я".repeat(17) },
  { guest: "abc", ssid: "abc" },
  { guest: "a\nb" },
  { band: 5 },
  { band: "2" },
  { dns: "custom" },
  { dns: "manual" },
  { dns: "auto", customDNS: "8.8.8.8" },
  { onFailure: "smart" },
  { dns: false },
])
  invalid({ network: n });
for (const customDNS of [
  "0.0.0.0",
  "127.2.3.4",
  "224.1.2.3",
  "239.255.0.1",
  "255.255.255.255",
  "8.8.8.8:53",
  "::1",
  "1.01.01.1",
  "256.0.1.1",
  "dns.test",
  "1.1.1",
  " 1.1.1.1",
])
  invalid({ network: { dns: "custom", customDNS } });
for (const profile of [
  null,
  {},
  { name: "X", fallback: "vpn" },
  { ...smart, name: " " },
  { ...smart, fallback: "smart" },
  { ...smart, services: [] },
  { ...smart, services: { youtube: "smart" } },
  { ...smart, services: { missing: "direct" } },
  { ...smart, services: { youtube: "fake" } },
  { ...smart, password: "secret" },
])
  invalid({ smart: profile });

// Smart applies after ordinary routing regardless of the winning rule scope.
const resolve = (config, domain = "cdn.googlevideo.com") =>
  structuredClone(demo.resolve(config, mac, domain));
assert.deepEqual(resolve(base), { source: "default", route: "smart" });
for (const c of [
  base,
  { ...base, default: "block", devices: { [mac]: "smart" } },
  { ...base, default: "direct", rules: [{ ...manual, domain: "googlevideo.com", route: "smart" }] },
  {
    ...base,
    default: "direct",
    rules: [{ ...manual, domain: "googlevideo.com", device: mac, route: "smart" }],
  },
  { ...base, default: "direct", services: [{ ...service, route: "smart" }] },
  { ...base, default: "direct", services: [{ ...service, device: "*", route: "smart" }] },
]) {
  const config = { ...c, smart };
  valid(config);
  assert.deepEqual(resolve(config), {
    source: "smart-service",
    service: "youtube",
    domain: "googlevideo.com",
    route: "vpn",
  });
}
assert.deepEqual(resolve({ ...base, smart }, "notyoutube.com"), { source: "smart-default", route: "direct" });
assert.deepEqual(resolve({ ...base, smart }, ""), { source: "smart-default", route: "direct" });
assert.equal(resolve({ ...base, smart }, "t.me").route, "block");
assert.equal(resolve(full).route, "vpn");
assert.equal(resolve(full, "site.test").route, "direct");
assert.equal(resolve(full, "other.test").route, "direct");
assert.deepEqual(resolve({ ...full, devices: { [mac]: "block" } }), { source: "device", route: "block" });

// Independent tabs, no-op writes, invalid data and quota failures.
const first = demo.load();
first.config.default = "block";
assert.deepEqual(demo.load().config, fixture.config);
db.set(key, JSON.stringify({ version: 7, config: base }));
const stale = tab();

const old = stale.load();
assert.equal(old.version, 7);
assert.deepEqual(structuredClone(old.config), base);
assert.deepEqual([...db.keys()], [key]);
const stored = demo.save(full, 7);
assert.equal(stored.version, 8);
assert.deepEqual(structuredClone(tab().load()), { version: 8, config: full });
assert.throws(() => stale.save(base, old.version), /вкладке/);
assert.throws(() => demo.save({ ...base, default: "bad" }, 8), /маршрут/);
assert.equal(demo.save(full, 8).version, 8);
const denied = tab({
  ...storage,
  setItem() {
    throw new Error("quota");
  },
});
assert.throws(() => denied.save(base, 8), /хранилище/);
assert.equal(denied.load().version, 8);
assert.throws(() => tab({ ...storage, setItem() {} }).save(base, 8), /не подтверждено/);
assert.equal(JSON.parse(db.get(key)).version, 8);
const unavailable = tab({
  getItem() {
    throw new Error("disabled");
  },
});
assert.deepEqual(structuredClone(unavailable.load().config), fixture.config);
assert.match(unavailable.load().warning, /недоступно/);
assert.throws(() => unavailable.save(full, 1), /недоступно/);
for (const raw of [
  "{",
  "null",
  '{"version":0}',
  '{"version":1,"config":{}}',
  JSON.stringify({ version: 1, config: full, token: "forbidden" }),
]) {
  db.set(key, raw);
  assert.match(demo.load().warning, /прочитать/);
  assert.throws(() => demo.save(full, 1), /прочитать/);
  assert.equal(db.get(key), raw);
}
console.log("PASS: settings validation, storage, network, Smart, routing, stale tabs and failed writes");
