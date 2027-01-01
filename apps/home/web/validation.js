"use strict";

// Shared by plan import and the portable editor. Validate plain JSON without
// coercing, silently deleting, or copying unknown fields into the saved plan.
function validateConfig(config, catalog) {
  const routes = new Set(["smart", "vpn", "direct", "block"]);
  const check = (valid, message) => {
    if (!valid) throw new Error(message);
  };
  function record(value, fields) {
    check(value && typeof value === "object" && !Array.isArray(value), "Ожидается объект настроек.");
    const proto = Object.getPrototypeOf(value);
    check(proto === null || Object.getPrototypeOf(proto) === null, "Неверный формат объекта настроек.");
    if (fields) {
      check(
        Object.keys(value).every((key) => fields.includes(key)),
        "В настройках есть неизвестные поля.",
      );
    }
  }
  function mac(value) {
    check(
      typeof value === "string" && /^([0-9A-F]{2}:){5}[0-9A-F]{2}$/.test(value),
      "Укажите MAC-адрес в формате AA:BB:CC:DD:EE:FF.",
    );
  }
  function route(value) {
    check(routes.has(value), "В настройках указан неизвестный маршрут.");
  }
  function printable(value) {
    // Match Go unicode.IsPrint, including ASCII spaces inside a name.
    return (
      typeof value === "string" && value === value.trim() && /^[ \p{L}\p{M}\p{N}\p{P}\p{S}]+$/u.test(value)
    );
  }
  function name(value) {
    check(
      printable(value) && [...value].length <= 40,
      "Название должно содержать от 1 до 40 печатных символов.",
    );
  }
  function domain(value) {
    const labels = typeof value === "string" && value.length <= 253 ? value.split(".") : [];
    check(
      labels.length > 1 &&
        !/^\d+$/.test(labels.at(-1)) &&
        labels.every((label) => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label)),
      "Укажите домен строчными латинскими буквами без протокола и пути.",
    );
  }
  function dnsAddress(value) {
    const parts = value.split(".");
    if (parts.length !== 4 || !parts.every((s) => /^(?:0|[1-9]\d{0,2})$/.test(s) && Number(s) <= 255))
      return false;
    const first = Number(parts[0]);
    return (
      value !== "0.0.0.0" && value !== "255.255.255.255" && first !== 127 && (first < 224 || first > 239)
    );
  }

  record(config, [
    "default",
    "devices",
    "aliases",
    "bypass",
    "only",
    "rules",
    "services",
    "network",
    "smart",
    "lists",
    "traffic",
  ]);
  route(config.default);
  const clients = (entries, validate) => {
    record(entries);
    check(Object.keys(entries).length <= 256, "Допускается до 256 настроек устройств.");
    for (const [device, value] of Object.entries(entries)) {
      mac(device);
      validate(value, device);
    }
  };
  clients(config.devices, route);
  if (Object.hasOwn(config, "bypass"))
    clients(config.bypass, (value) =>
      check(value === true, "Для режима «Без VPN» допустимо только значение true."),
    );
  if (Object.hasOwn(config, "aliases")) clients(config.aliases, name);
  if (Object.hasOwn(config, "traffic")) {
    const traffic = config.traffic;
    record(traffic, ["allowTorrents", "limits"]);
    if (Object.hasOwn(traffic, "allowTorrents"))
      check(typeof traffic.allowTorrents === "boolean", "Проверьте настройку торрент-трафика.");
    if (Object.hasOwn(traffic, "limits"))
      clients(traffic.limits, (limit) => {
        record(limit, ["vpnMB", "directMB", "vpnMbps", "directMbps"]);
        for (const [field, value] of Object.entries(limit)) {
          const speed = field.endsWith("Mbps");
          check(
            Number.isInteger(value) && value >= 0 && value <= (speed ? 10_000 : 10_000_000),
            speed
              ? "Укажите целую скорость от 0 до 10 000 Мбит/с."
              : "Укажите целую квоту от 0 до 10 000 000 МБ.",
          );
        }
      });
  }

  function rules(list, field, validate) {
    check(Array.isArray(list) && list.length <= 512, "Нужен список не более чем из 512 правил.");
    const seen = new Set();
    for (const row of list) {
      record(row, ["device", field, "route"]);
      if (row.device !== "*") mac(row.device);
      route(row.route);
      validate(row[field]);
      const key = row.device + "/" + row[field];
      check(!seen.has(key), "Одно правило задано повторно для того же устройства или группы.");
      seen.add(key);
    }
  }
  rules(config.rules, "domain", domain);
  if (Object.hasOwn(config, "lists")) {
    check(Array.isArray(config.lists) && config.lists.length <= 64, "Можно создать до 64 списков сайтов.");
    const names = new Set();
    const byDevice = new Map();
    const byDomain = new Map();
    let total = 0;
    for (const [index, list] of config.lists.entries()) {
      record(list, ["name", "domains", "route", "devices"]);
      name(list.name);
      check(!names.has(list.name), "Список с таким названием уже есть.");
      names.add(list.name);
      check(Array.isArray(list.domains) && list.domains.length > 0, "Добавьте в список хотя бы один домен.");
      total += list.domains.length;
      check(total <= 2048, "Во всех списках вместе может быть до 2048 доменов.");

      // One bit per list. Intersect memberships instead of creating a record
      // for every combination of device and domain.
      const bit = 1n << BigInt(index);
      let overlaps = 0n;
      const assign = (value, device) => {
        route(value);
        const previous = byDevice.get(device) ?? 0n;
        overlaps |= previous;
        byDevice.set(device, previous | bit);
      };
      // Go represents a missing home route with the empty string.
      if (Object.hasOwn(list, "route") && list.route !== "") assign(list.route, "*");
      if (Object.hasOwn(list, "devices")) clients(list.devices, assign);
      for (const site of list.domains) {
        domain(site);
        const previous = byDomain.get(site) ?? 0n;
        check(!(previous & bit), "В списке повторяется домен " + site + ".");
        if (previous & overlaps) {
          const target =
            list.route && byDevice.get("*") & previous ? "всего дома" : "одного из выбранных устройств";
          throw new Error("Сайт " + site + " уже есть в другом списке для " + target + ".");
        }
        byDomain.set(site, previous | bit);
      }
    }
  }
  if (Object.hasOwn(config, "only")) {
    record(config.only);
    // An empty map has no effect, but an empty selection for one MAC means direct-only.
    if (!Object.keys(config.only).length) {
      config = { ...config };
      delete config.only;
    }
  }
  if (config.only || Object.hasOwn(config, "services") || Object.hasOwn(config, "smart")) {
    check(Array.isArray(catalog), "Список сервисов недоступен.");
    const ids = new Set(catalog.map((entry) => entry.id));
    const service = (id) =>
      check(typeof id === "string" && id.length && ids.has(id), "В настройках указан неизвестный сервис.");
    if (config.only)
      clients(config.only, (selection) => {
        check(Array.isArray(selection), "Для устройства нужен список выбранных сервисов.");
        const seen = new Set();
        for (const id of selection) {
          service(id);
          check(!seen.has(id), "В списке устройства повторяется сервис.");
          seen.add(id);
        }
      });
    if (Object.hasOwn(config, "services")) rules(config.services, "service", service);
    if (Object.hasOwn(config, "smart")) {
      const smart = config.smart;
      record(smart, ["name", "fallback", "services"]);
      name(smart.name);
      const concrete = (value) => {
        route(value);
        check(value !== "smart", "В наборе выберите конкретный маршрут.");
      };
      concrete(smart.fallback);
      record(smart.services);
      for (const [id, value] of Object.entries(smart.services)) {
        service(id);
        concrete(value);
      }
    }
  }

  const encoder = new TextEncoder();
  if (Object.hasOwn(config, "network")) {
    const n = config.network;
    record(n, ["name", "ssid", "band", "guest", "dns", "customDNS", "onFailure"]);
    check(
      Object.values(n).every((v) => typeof v === "string"),
      "Все настройки сети должны быть строками.",
    );
    if (n.name) name(n.name);
    for (const ssid of [n.ssid, n.guest]) {
      if (ssid)
        check(
          printable(ssid) && encoder.encode(ssid).length <= 32,
          "Имя Wi-Fi должно занимать до 32 байт UTF-8 без пробелов по краям.",
        );
    }
    check(!n.guest || n.guest !== n.ssid, "Для гостевой сети задайте другое имя Wi-Fi.");
    check(["", "both", "2.4", "5"].includes(n.band || ""), "Выберите диапазон Wi-Fi.");
    check(["", "auto", "cloudflare", "quad9", "custom"].includes(n.dns || ""), "Выберите режим DNS.");
    check(
      n.dns === "custom" ? dnsAddress(n.customDNS || "") : !n.customDNS,
      n.dns === "custom"
        ? "Введите корректный IPv4-адрес DNS без порта. Адрес 127.x.x.x недоступен."
        : "Свой IPv4-адрес DNS можно указать только в ручном режиме.",
    );
    check(["", "block", "direct"].includes(n.onFailure || ""), "Выберите действие при отключении VPN.");
  }

  // Include the persisted envelope and Go's extra escaping of HTML characters.
  const stored = JSON.stringify({ mode: "openwrt", version: Number.MAX_SAFE_INTEGER, config });
  const htmlEscapes = stored.match(/[<>&]/g)?.length || 0;
  check(
    encoder.encode(stored).length + htmlEscapes * 5 + 1 <= 256 * 1024,
    "Размер настроек превышает 256 КиБ.",
  );
  return config;
}
