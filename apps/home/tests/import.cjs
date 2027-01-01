"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const { domainToASCII } = require("node:url");

const sandbox = vm.createContext({ TextDecoder });
vm.runInContext(fs.readFileSync(path.join(__dirname, "../web/import.js"), "utf8"), sandbox);
assert.deepEqual(Object.keys(sandbox), ["TextDecoder", "prepareImport", "importList"]);

const tv = "02:1D:00:00:00:23";
const rule = (domain, device = "*", route = "vpn") => ({ domain, device, route });
function normalizeDomain(text) {
  assert.equal(text, text.trim());
  if (!text.includes(".") || /[\s/:]/.test(text)) throw new Error("invalid");
  return domainToASCII(text.replace(/\.$/, "")).toLowerCase();
}
function prepare(existing, raw, device = "*", route = "vpn") {
  const result = sandbox.prepareImport(existing, raw, device, route, normalizeDomain);
  return structuredClone(result); // Adopt the VM's arrays and objects into this realm.
}

assert.deepEqual(prepare([], "# example.com,skip.org\r\n  ,\n#hi"), { added: [], skipped: 0 });
assert.deepEqual(
  prepare([], "  Foo.Example., foo.example\r\nпример.рф, xn--e1afmkfd.xn--p1ai # skip.org\r bar.example"),
  { added: [rule("foo.example"), rule("xn--e1afmkfd.xn--p1ai"), rule("bar.example")], skipped: 2 },
);
assert.deepEqual(
  prepare([], "img.a.site.test, othersite.test, a.site.test, site.test,site.test,site.test.extra"),
  { added: [rule("othersite.test"), rule("site.test"), rule("site.test.extra")], skipped: 3 },
);

const existing = Object.freeze([
  Object.freeze(rule("site.test")),
  Object.freeze(rule("ad.site.test", "*", "block")),
  Object.freeze(rule("tv.test", tv, "direct")),
]);
assert.deepEqual(
  prepare(existing, "site.test, test.site.test, a.video.ad.site.test, video.ad.site.test, img.ad.site.test"),
  { added: [rule("video.ad.site.test"), rule("img.ad.site.test")], skipped: 3 },
);
assert.deepEqual(prepare([rule("ad.site.test", "*", "direct")], "a.ad.site.test,site.test"), {
  added: [rule("a.ad.site.test"), rule("site.test")],
  skipped: 0,
});
assert.deepEqual(prepare(existing, "site.test, tv.test"), { added: [rule("tv.test")], skipped: 1 });
assert.deepEqual(prepare(existing, "child.site.test, ad.site.test", tv), {
  added: [rule("child.site.test", tv), rule("ad.site.test", tv)],
  skipped: 0,
});
assert.deepEqual(prepare(existing, "tv.test, a.tv.test, b.test", tv, "direct"), {
  added: [rule("b.test", tv, "direct")],
  skipped: 2,
});
assert.throws(() => prepare(existing, "site.test, AD.site.test."), /ad\.site\.test.*другой маршрут/);
assert.throws(() => prepare(existing, "tv.test", tv), /другой маршрут/);
assert.throws(() => prepare(existing, "ok.test\r\na.test, https:\/\/example.org"), /Строка 2, элемент 2/);

const full = Array.from({ length: 512 }, (_, i) => rule("d" + i + ".test", tv));
assert.deepEqual(prepare(full, "a.d1.test", tv), { added: [], skipped: 1 });
assert.throws(() => prepare(full, "global.test"), /512/);
assert.deepEqual(prepare(full.slice(1), "a.test, b.a.test"), { added: [rule("a.test")], skipped: 1 });
assert.throws(() => prepare([], full.map((r) => r.domain).join(",") + ",extra.test"), /512/);

const exactBytes = "# " + "я".repeat(65535);
assert.deepEqual(prepare([], exactBytes), { added: [], skipped: 0 });
assert.throws(() => prepare([], exactBytes + " "), /128 КиБ/);
assert.throws(() => prepare([], "#" + "🙂".repeat(32768)), /128 КиБ/);
assert.throws(() => prepare([], "a".repeat(131073)), /128 КиБ/);
const many = Array.from({ length: 9000 }, (_, i) => i + ".a.test");
assert.deepEqual(prepare([], many.join("\n") + "\na.test"), {
  added: [rule("a.test")],
  skipped: many.length,
});
console.log("PASS: domain import, scope, exceptions, conflicts, UTF-8 size and rule limits");

// Simulate the shared siteDomain adapter. The preview and save calls should
// process only normalized names, never URLs, path segments or query values.
const siteDomain = (value) => normalizeDomain(/^https?:\/\//i.test(value) ? new URL(value).hostname : value);
const urls =
  "https://Example.COM/watch?private=1#video\nexample.com,cdn.example.com\nhttps://пример.рф:443/path";
for (const route of ["smart", "direct", "block", "vpn"]) {
  const expected = [rule("example.com", tv, route), rule("xn--e1afmkfd.xn--p1ai", tv, route)];
  for (const preview of [true, false]) {
    const result = structuredClone(sandbox.prepareImport(existing, urls, tv, route, siteDomain, preview));
    assert.deepEqual(result, { added: expected, skipped: 2, ...(preview ? { conflicts: [] } : {}) });
  }
}
const conflictText = "site.test, ad.site.test, AD.site.test, foo.ad.site.test, bar.test, bar.test";
const preview = sandbox.prepareImport(existing, conflictText, "*", "direct", siteDomain, true);
assert.deepEqual(structuredClone(preview), {
  added: [rule("foo.ad.site.test", "*", "direct"), rule("bar.test", "*", "direct")],
  skipped: 2,
  conflicts: ["site.test", "ad.site.test"],
});
assert.throws(
  () => sandbox.prepareImport(existing, conflictText, "*", "direct", siteDomain),
  /другой маршрут/,
);
assert.throws(
  () => sandbox.prepareImport(existing, "new.test\ninvalid", "*", "vpn", siteDomain, true),
  /Строка 2/,
);

(async () => {
  const readFile = vm.runInContext("readSiteList", sandbox);
  const file = (text, name = "domains.txt") => {
    const data = typeof text === "string" ? new TextEncoder().encode(text) : text;
    return { name, size: data.length, arrayBuffer: async () => data.buffer };
  };
  assert.equal(await readFile(file("\uFEFFпример.рф", "LIST.TXT"), "a.test"), "a.test\nпример.рф");
  assert.equal(await readFile(file(exactBytes), ""), exactBytes);
  await assert.rejects(readFile(file(exactBytes), "a.test"), /128 КиБ/);
  await assert.rejects(readFile(file("a.test", "list.csv"), ""), /\.txt/);
  await assert.rejects(readFile(file(" \r\n"), ""), /пуст/);
  await assert.rejects(readFile(file("a\0b"), ""), /UTF-8/);
  await assert.rejects(readFile(file(Uint8Array.of(255, 254)), ""), /UTF-8/);
  let read = false;
  const oversized = {
    name: "big.txt",
    size: 131073,
    arrayBuffer: () => {
      read = true;
    },
  };
  await assert.rejects(readFile(oversized, ""), /128 КиБ/);
  assert.equal(read, false);
  console.log(
    "PASS: URL preview, route selection, duplicate and conflict counts, local UTF-8 TXT validation",
  );
})().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
