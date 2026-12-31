"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const read = (file) => fs.readFileSync(path.join(__dirname, "..", file), "utf8");
const catalog = JSON.parse(read("internal/policy/catalog.json"));
const { validateConfig, buildRouteResolver, resolveLocally } = vm.runInNewContext(
  [
    read("web/validation.js"),
    read("web/resolve.js"),
    "({ validateConfig, buildRouteResolver, resolveLocally })",
  ].join("\n"),
  { TextEncoder },
);

const tv = "02:1D:00:00:00:23";
const laptop = "02:1D:00:00:00:12";
const blank = { default: "smart", devices: {}, rules: [] };
const unused = { name: "Список", domains: ["example.test"] };
const network = { ...unused, name: "Для дома", route: "vpn" };
const personal = { ...unused, name: "Для ТВ", devices: { [tv]: "direct" } };
function valid(lists) {
  const config = { ...blank, lists };
  assert.equal(validateConfig(config, catalog), config);
}
function reject(lists) {
  assert.throws(() => valid(lists), /[А-Яа-я]/);
}

valid([]);
valid([{ ...unused, route: "" }, network]);
valid([unused, network, personal, { ...unused, name: "Ноутбук", devices: { [laptop]: "block" } }]);
valid([
  { ...network, devices: { ...personal.devices } },
  { ...unused, devices: {} },
]);
for (const lists of [
  null,
  {},
  "bad",
  [null],
  [unused, unused],
  [network, { ...network, name: "Тот же маршрут" }],
  [personal, { ...personal, name: "Дубликат" }],
  [personal, { ...network, devices: { [tv]: "block" } }],
  [network, { ...personal, route: "direct" }],
])
  reject(lists);
for (const bad of [
  { extra: true },
  { name: "" },
  { name: " bad" },
  { name: "a\u0000" },
  { name: "я".repeat(41) },
  { domains: null },
  { domains: "test.org" },
  { domains: [] },
  { domains: ["example.test", "example.test"] },
  { route: "unknown" },
  { route: null },
  { devices: [] },
  { devices: null },
  { devices: { [tv]: "" } },
  { devices: { "*": "vpn" } },
  { devices: { [tv.toLowerCase()]: "vpn" } },
])
  reject([{ ...unused, ...bad }]);
for (const host of ["EXAMPLE.TEST", "a..b", "127.0.0.1", "test.123", "test.com.", "пример.рф", null])
  reject([{ ...unused, domains: [host] }]);

// Reject obsolete routes everywhere, including assignments that would be
// shadowed by a higher-priority rule. Never silently convert a saved plan.
for (const route of ["vpn-de", "vpn-nl", "vpn-fi", "vpn-us", "vpn-pl", "vpn-tr"]) {
  for (const change of [
    { default: route },
    { devices: { [tv]: route } },
    { rules: [{ device: "*", domain: "example.test", route }] },
    { services: [{ device: tv, service: "youtube", route }] },
    { smart: { name: "Дом", fallback: route, services: {} } },
    { smart: { name: "Дом", fallback: "direct", services: { youtube: route } } },
    { lists: [{ ...unused, route }] },
    { devices: { [tv]: "block" }, lists: [{ ...unused, devices: { [tv]: route } }] },
  ])
    assert.throws(() => validateConfig({ ...blank, ...change }, catalog), /маршрут/);
}

const lists = Array.from({ length: 64 }, (_, i) => ({ name: "Группа " + i, domains: [i + ".test"] }));
valid(lists);
reject([...lists, unused]);
// Repeat at both ends of a 64-list set, including indices above 31.
for (const i of [0, 31, 32, 62]) {
  const sample = lists.slice();
  sample[i] = network;
  sample[63] = { ...network, name: "Повтор" };
  reject(sample);
}
const devices = Object.fromEntries(
  Array.from({ length: 256 }, (_, i) => [
    "02:11:00:00:00:" + i.toString(16).padStart(2, "0").toUpperCase(),
    ["direct", "block", "smart", "vpn"][i % 4],
  ]),
);
const big = { name: "📺".repeat(40), devices, domains: Array.from({ length: 2048 }, (_, i) => i + ".test") };
valid([big]);
reject([big, unused]);
reject([{ ...big, devices: { ...devices, [tv]: "vpn" } }]);
const large = { ...blank, lists: [big], rules: [{ device: "*", domain: "other.test", route: "block" }] };
validateConfig(large, catalog);
const indexed = buildRouteResolver(large, catalog);
for (const [mac, route] of Object.entries(devices)) {
  const { matched, decision } = indexed(mac, "cdn.2047.test");
  assert.deepEqual(structuredClone(matched), { source: "list", domain: "2047.test", route });
  assert.deepEqual(decision, matched);
}

const config = {
  ...blank,
  smart: { name: "Дом", fallback: "direct", services: { youtube: "vpn" } },
  devices: { [tv]: "vpn" },
  rules: [
    { device: "*", domain: "forced.example.test", route: "block" },
    { device: "*", domain: "img.youtube.com", route: "direct" },
    { device: tv, domain: "forced.tv.test", route: "block" },
  ],
  services: [
    { device: "*", service: "youtube", route: "block" },
    { device: tv, service: "youtube", route: "smart" },
  ],
  lists: [
    unused,
    network,
    personal,
    {
      name: "Видео",
      route: "direct",
      domains: ["youtube.com", "cdn.example.test", "child.forced.example.test"],
    },
    {
      name: "ТВ",
      devices: { [tv]: "vpn" },
      domains: ["tv.test", "studio.youtube.com", "cdn.forced.tv.test"],
    },
    { name: "Поддомены", devices: { [tv]: "block" }, domains: ["img.tv.test"] },
    { name: "Выключен", domains: ["unassigned.test"] },
    {
      name: "По набору",
      route: "smart",
      devices: { [tv]: "smart" },
      domains: ["ytimg.com", "profile.test"],
    },
  ],
};
function check(device, domain, matched, decision = matched) {
  for (const lists of [config.lists, [...config.lists].reverse()]) {
    const value = { ...config, lists };
    validateConfig(value, catalog);
    const lookup = buildRouteResolver(value, catalog);
    assert.deepEqual(structuredClone(lookup(device, domain)), { matched, decision }, domain);
    assert.deepEqual(structuredClone(resolveLocally(value, device, domain, catalog)), decision, domain);
  }
}
const site = (source, domain, route) => ({ source, domain, route });
check("*", "example.test", site("global-list", "example.test", "vpn"));
check(laptop, "x.cdn.example.test", site("global-list", "cdn.example.test", "direct"));
check(laptop, "child.forced.example.test", site("global", "forced.example.test", "block"));
check(tv, "x.cdn.example.test", site("list", "example.test", "direct"));
check(tv, "forced.example.test", site("list", "example.test", "direct"));
check(tv, "x.img.tv.test", site("list", "img.tv.test", "block"));
check(tv, "cdn.forced.tv.test", site("rule", "forced.tv.test", "block"));
check(tv, "studio.youtube.com", site("list", "studio.youtube.com", "vpn"));
check(laptop, "studio.youtube.com", site("global-list", "youtube.com", "direct"));
check(
  tv,
  "img.youtube.com",
  { ...site("service", "youtube.com", "smart"), service: "youtube" },
  { ...site("smart-service", "youtube.com", "vpn"), service: "youtube" },
);
check(laptop, "img.youtube.com", site("global", "img.youtube.com", "direct"));
check(laptop, "youtu.be", { ...site("global-service", "youtu.be", "block"), service: "youtube" });
for (const [device, source] of [
  [tv, "list"],
  [laptop, "global-list"],
]) {
  check(device, "i.ytimg.com", site(source, "ytimg.com", "smart"), {
    ...site("smart-service", "ytimg.com", "vpn"),
    service: "youtube",
  });
  check(device, "profile.test", site(source, "profile.test", "smart"), {
    source: "smart-default",
    route: "direct",
  });
}
for (const domain of ["", "notexample.test", "example.test.other.net", "unassigned.test"]) {
  check(tv, domain, { source: "device", route: "vpn" });
  check(laptop, domain, { source: "default", route: "smart" }, { source: "smart-default", route: "direct" });
}

// A compiled lookup must keep its own snapshot and independent decisions.
const draft = structuredClone(config);
const lookup = buildRouteResolver(draft, catalog);
draft.lists[2].devices[tv] = "vpn";
draft.devices[tv] = "block";
lookup(tv, "example.test").decision.route = "block";
assert.equal(lookup(tv, "example.test").decision.route, "direct");
assert.deepEqual(structuredClone(buildRouteResolver(draft, catalog)(tv, "example.test").decision), {
  source: "device",
  route: "block",
});
console.log("PASS: site list validation, budgets, conflicting scopes, priority, Smart and snapshots");
