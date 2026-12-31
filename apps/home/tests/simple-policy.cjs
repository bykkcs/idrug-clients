"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const read = (file) => fs.readFileSync(path.join(__dirname, "..", file), "utf8");
const fixture = JSON.parse(read("web/demo.json"));
const catalog = JSON.parse(read("internal/policy/catalog.json"));
const policy = vm.runInNewContext(read("web/simple-policy.js") + "\nsimplePolicy");
const offline = vm.runInNewContext(
  [read("web/validation.js"), read("web/resolve.js"), read("scripts/offline.js"), "({ ...offlineDemo, resolver: buildRouteResolver })"].join("\n"),
  { TextEncoder, DEMO_FIXTURE: fixture, SERVICE_CATALOG: catalog },
);
function freeze(value) {
  if (value && typeof value === "object") {
    Object.freeze(value);
    for (const item of Object.values(value)) freeze(item);
  }
  return value;
}
const equal = (actual, expected) => assert.deepEqual(structuredClone(actual), structuredClone(expected));
const project = freeze({ default: "smart", rules: [], devices: {} });
const mac = "02:1D:00:00:00:01";
const profile = freeze({
  name: "Дом",
  fallback: "vpn",
  services: { youtube: "vpn", telegram: "block", steam: "direct" },
});
const full = freeze({
  ...project,
  aliases: { [mac]: "ТВ" },
  network: { ssid: "Family" },
  devices: { [mac]: "block" },
  rules: [{ device: "*", domain: "youtube.com", route: "block" }],
  lists: [{ name: "Видео", route: "block", domains: ["youtu.be"] }],
  services: [
    { device: mac, service: "youtube", route: "vpn" },
    { device: "*", service: "youtube", route: "direct" },
    { device: "*", service: "discord", route: "smart" },
    { device: "*", service: "spotify", route: "vpn" },
  ],
  smart: profile,
});

// Compare only the network layer. Site exceptions may differ by domain,
// and a device's block must never influence a switch for the whole network.
function compare(config) {
  offline.validate(config);
  const network = { ...config, rules: [], lists: [], devices: {} };
  const resolve = offline.resolver(network, catalog);
  const expected = (domain) => {
    const { route } = resolve("*",domain).decision;
    return route === "smart" ? "direct" : route;
  };
  assert.equal(policy.base(config), expected("other.test"));
  for (const { id, domains } of catalog) {
    for (const domain of domains) {
      assert.equal(policy.service(config, id), expected("cdn." + domain), id + " " + domain);
    }
  }
}

const first = freeze(policy.toggle(project, "youtube"));
equal(first, {
  ...project,
  smart: { name: "Домашний", fallback: "direct", services: { youtube: "vpn" } },
});
const off = policy.toggle(first, "youtube");
equal(off.smart.services, {});
assert.equal(policy.service(project, "youtube"), "direct");
assert.equal(policy.base(project), "direct");
const personal = freeze({ ...project, smart: profile });
const exception = freeze(policy.toggle(personal, "netflix"));
assert.equal(exception.smart.services.netflix, "direct");
equal(policy.toggle(exception, "netflix"), personal);
assert.equal(policy.toggle(personal, "steam").smart.services.steam, undefined);
const unblocked = policy.toggle(personal, "telegram");
assert.equal(unblocked.smart.services.telegram, undefined);
assert.equal(policy.service(unblocked, "telegram"), "vpn");
assert.equal(policy.toggle(personal, "youtube").smart.services.youtube, "direct");

assert.equal(policy.service(full, "youtube"), "direct");
assert.equal(offline.resolve(full, "*", "youtube.com").route, "block");
const global = policy.toggle(full, "youtube");
equal(
  global.services,
  full.services.map((r, i) => (i === 1 ? { ...r, route: "vpn" } : r)),
);
equal(global.smart, full.smart);
equal(global.rules, full.rules);
assert.equal(policy.toggle(full, "discord").services[2].route, "direct");
assert.equal(policy.toggle(full, "spotify").services[3].route, "direct");

const assigned = freeze(policy.device(full, mac, "direct"));
equal(assigned, { ...full, devices: { [mac]: "direct" } });
assert.equal(offline.resolve(assigned, mac, "youtube.com").route, "vpn");
assert.equal(offline.resolve(assigned, mac, "other.test").route, "direct");
const inherited = policy.device(assigned, mac, "auto");
equal(inherited, { ...full, devices: {} });
const installed = policy.preset(freeze({ ...full, default: "block" }), profile);
equal(installed, full);
assert.notEqual(installed.smart, profile);
assert.notEqual(installed.smart.services, profile.services);

for (const config of [
  project,
  fixture.config,
  first,
  off,
  full,
  personal,
  assigned,
  inherited,
  installed,
  global,
])
  compare(freeze(config));
for (const route of ["smart", "direct", "block", "vpn"]) {
  const plain = freeze({ ...project, default: route });
  const explicit = freeze({ ...full, default: route });
  for (const previous of [plain, explicit]) {
    compare(previous);
    for (const { id } of catalog) {
      const before = policy.service(previous, id);
      const next = policy.toggle(previous, id);
      const after = policy.service(next, id);
      assert.notEqual(next, previous);
      assert.equal(policy.base(next), policy.base(previous));
      assert.equal(after, before === "vpn" ? "direct" : "vpn");
      for (const item of catalog) {
        if (item.id !== id) assert.equal(policy.service(next, item.id), policy.service(previous, item.id));
      }
      if (route !== "smart") equal(next.smart, previous.smart);
      equal(next.devices, previous.devices);
      equal(next.rules, previous.rules);
      equal(next.lists, previous.lists);
      equal(next.network, previous.network);
      compare(next);
    }
  }
}
console.log("PASS: simple VPN switches, Smart fallbacks, overrides, device inheritance and presets");
