"use strict";

// History lives in the tab. Do not copy household data into persistent browser
// storage for an authenticated agent, or keep it around after sign-out.
const undoStack = [],
  redoStack = [];
function clearHistory() {
  undoStack.length = redoStack.length = 0;
}
function describeChange(old, next) {
  const differs = (key) => JSON.stringify(old[key]) !== JSON.stringify(next[key]);
  const labels = [];
  if (differs("network")) {
    const names = {
      name: "Название дома",
      ssid: "Имя Wi-Fi",
      band: "Диапазон",
      guest: "Гостевая сеть",
      dns: "DNS",
      customDNS: "DNS",
      onFailure: "Сбой VPN",
    };
    for (const key of Object.keys(names))
      if (old.network?.[key] !== next.network?.[key]) labels.push(names[key]);
  }
  if (differs("smart")) labels.push("iDrug Smart");
  if (differs("default")) labels.push("iDrug Smart");
  if (differs("aliases") || differs("devices")) labels.push("Устройства");
  if (differs("services")) labels.push("Сервисы");
  if (differs("traffic")) labels.push("Лимиты и торренты");
  if (differs("bypass")) labels.push("Устройства без VPN");
  if (differs("only")) labels.push("VPN для выбранных сервисов");
  if (differs("lists")) labels.push("Мои списки");
  if (differs("rules")) labels.push("Правила сайтов");
  return [...new Set(labels)].join(" · ") || "Настройки";
}
function supportedConfig(config) {
  const validated = validateConfig(config, catalog);
  if (validated.only && !canSelectOnly())
    throw new Error("Для выбора отдельных сервисов VPN обновите панель на роутере.");
  return validated;
}
async function commitPlan(config, msg, operation = "edit") {
  config = supportedConfig(config);
  const old = plan;
  const next = portable
    ? offlineDemo.save(config, old.version)
    : await request("/api/v1/plan", "PUT", { config, version: old.version });
  if (!network || plan !== old) return;
  if (operation === "restore") clearSmartSearch();
  if (next.version === old.version) {
    dialog.close();
    render();
    toast("Настройки уже сохранены");
    return;
  }
  const entry = {
    config: old.config,
    version: old.version,
    title: describeChange(old.config, config),
    restored: operation === "restore",
  };
  if (operation === "undo") {
    undoStack.pop();
    redoStack.push(entry);
  } else {
    if (operation === "redo") redoStack.pop();
    else redoStack.length = 0;
    undoStack.push(entry);
    if (undoStack.length > 5) undoStack.shift();
  }
  plan = next;
  dialog.close();
  render();
  toast(msg || (portable ? "Сохранено в этом браузере" : "Настройки сохранены"));
}
function historySheet() {
  const last = undoStack.at(-1),
    redo = redoStack.at(-1);
  modal(
    "Изменения",
    `<p>Текущая версия №${plan.version}. Здесь доступны последние пять изменений в этой вкладке.</p>
   ${
     last
       ? `<ol class="changes">${[...undoStack].reverse().map(historyEntry).join("")}</ol>
    <button class="primary wide" type="button" data-action="undo">${icon("rotate-ccw", 18)}Отменить последнее</button>`
       : ""
   }
   ${redo ? `<button class="secondary wide submit" type="button" data-action="redo">Повторить изменение</button>` : ""}
   ${!last && !redo ? '<p class="empty">В этой вкладке пока нет изменений.</p>' : ""}`,
  );
}
function historyEntry(entry) {
  return `<li><strong>${esc(entry.title)}</strong><small>После версии №${entry.version}</small></li>`;
}
function restoreStep(operation) {
  const item = (operation === "undo" ? undoStack : redoStack).at(-1);
  if (!item) return;
  modal(
    operation === "undo" ? "Отменить изменение?" : "Повторить изменение?",
    `<p>${esc(item.title)}</p><p>Настройки изменятся после подтверждения.</p>`,
    () => commitPlan(item.config, "Изменения сохранены", operation),
    operation === "undo" ? "Отменить изменение" : "Повторить",
  );
}
function exportJSON(name, value) {
  const href = URL.createObjectURL(new Blob([JSON.stringify(value)], { type: "application/json" }));
  const link = document.createElement("a");
  link.download = name + ".json";
  link.href = href;
  document.body.append(link);
  link.click();
  link.remove();
  setTimeout(() => URL.revokeObjectURL(href), 30000);
}
// Allow the 256 KiB settings payload plus the file envelope. Only the validated
// plan belongs in a backup, never the network snapshot, history or owner session.
const backupBytes = 258 * 1024;
function exportPlan() {
  const config = supportedConfig(plan.config);
  exportJSON("iDrug-Home-" + plan.version, {
    format: "idrug-home-v2",
    createdAt: new Date().toISOString(),
    version: plan.version,
    config,
  });
}

function parseBackup(bytes) {
  let obj;
  try {
    obj = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
  } catch {
    throw new Error("Не удалось прочитать JSON. Проверьте файл или выберите другую копию.");
  }
  if (!obj || !Object.hasOwn(obj, "config") || !["idrug-home-v1", "idrug-home-v2"].includes(obj.format))
    throw new Error("Выберите резервную копию настроек iDrug Home.");
  const legacy = obj.format === "idrug-home-v1";
  if (Object.keys(obj).length !== (legacy ? 2 : 4))
    throw new Error("Состав файла не соответствует формату копии.");
  if (!legacy) {
    const date = new Date(obj.createdAt);
    if (typeof obj.createdAt !== "string" || !Number.isFinite(date.getTime()) || date.toISOString() !== obj.createdAt)
      throw new Error("В копии указана неверная дата создания.");
    if (!Number.isSafeInteger(obj.version) || obj.version < 1)
      throw new Error("В копии указан неверный номер версии настроек.");
  }
  obj.config = supportedConfig(obj.config);
  return obj;
}

function backupSummary(config, version) {
  const net = config.network || {};
  const rules = config.services || [];
  const home = rules.filter(row => row.device === "*").length;
  const personal = rules.length - home;
  const selective = Object.keys(config.only || {});
  const devices = new Set([
    ...selective,
    ...Object.keys(config.aliases || {}),
    ...Object.keys(config.devices),
    ...Object.keys(config.bypass || {}),
    ...Object.keys(config.traffic?.limits || {}),
    ...rules.filter(row => row.device !== "*").map(row => row.device),
  ]);
  const details = [];
  if (net.ssid) details.push("Wi-Fi «" + esc(net.ssid) + "»");
  if (net.guest) details.push("Гостевая сеть «" + esc(net.guest) + "»");
  const limits = Object.keys(config.traffic?.limits || {}).length;
  const blocked = Object.values(config.devices).filter(route => route === "block").length;
  const direct = Object.keys(config.bypass || {}).length;
  const access = [];
  if (limits) access.push("Лимиты · " + limits);
  if (direct) access.push("Без VPN · " + direct);
  if (selective.length) access.push("VPN для выбранных сервисов · " + selective.length);
  if (blocked) access.push("Блокировка · " + blocked);
  return `<div class="info-panel">
    <strong>${esc(net.name || "Домашняя сеть")}${version ? " · Версия №" + version : ""}</strong>
    ${details.length ? "<p>" + details.join(" · ") + "</p>" : ""}
    <p>Изменения Smart · дома ${home}, на устройствах ${personal}</p>
    <p>Устройств с настройками · ${devices.size}</p>
    ${access.length ? "<p>" + access.join(" · ") + "</p>" : ""}
  </div>`;
}

function previewBackup(copy, current) {
  const transition = needsTransition(copy.config);
  const next = transition ? validateConfig(toSmartPlan(copy.config), catalog) : copy.config;
  const same = JSON.stringify(next) === JSON.stringify(current.config);
  const created = copy.createdAt
    ? "Создана " + new Date(copy.createdAt).toLocaleString("ru-RU", { dateStyle: "medium", timeStyle: "short" })
    : "Копия прежнего формата без даты и номера версии.";
  modal(
    same ? "Настройки совпадают" : "Восстановить настройки?",
    `<p>${esc(created)}</p>
     ${backupSummary(next, copy.version)}
     ${transition ? "<p>" + transitionWarning + "</p>" : ""}
     ${same ? "<p>Копия совпадает с текущими настройками. Замена не нужна.</p>" :
       `<p>В версии №${current.version} изменится следующее. ${esc(describeChange(current.config, next))}.</p>
        <button type="button" class="secondary wide" data-action="exportPlan">${icon("arrow-down", 18)}Сохранить текущие настройки</button>
        <small class="note">После замены можно вернуться к прежним настройкам в разделе «Резервные копии», пока эта панель открыта.</small>`}`,
    same ? null : () => {
      if (current !== plan) throw new Error("Настройки изменились. Откройте копию ещё раз.");
      return commitPlan(next, "Настройки восстановлены", "restore");
    },
    "Заменить настройки",
  );
}

function transferSheet() {
  const current = plan;
  modal(
    "Резервные копии",
    `${backupSummary(current.config, current.version)}
     <button type="button" class="primary wide" data-action="exportPlan">${icon("arrow-down", 18)}Сохранить копию</button>
     <small class="note">Файл содержит настройки iDrug Home, названия сетей и MAC-адреса. Пароли и ключи доступа в него не входят. Храните копию у себя.</small>
     ${undoStack.at(-1)?.restored ? `<button type="button" class="secondary wide" data-action="undo">${icon("rotate-ccw", 18)}Отменить восстановление</button>` : ""}
     <label class="field">Восстановить из файла<input id="restore-file" type="file" accept=".json,application/json"></label>
     <div id="import-status" class="note" role="status">JSON до 258 КиБ. Перед заменой вы увидите содержимое копии.</div>`,
  );
  const input = $("#restore-file"), status = $("#import-status");
  input.onchange = async () => {
    const file = input.files[0];
    if (!file) return;
    const active = () => input.isConnected && dialog.open && input.files[0] === file;
    status.classList.remove("danger");
    status.textContent = "Проверяем копию…";
    try {
      if (!file.size) throw new Error("Файл пуст. Выберите другую копию.");
      if (file.size > backupBytes) throw new Error("Файл слишком большой. Максимальный размер копии — 258 КиБ.");
      const bytes = await file.arrayBuffer();
      if (!active()) return;
      if (current !== plan) throw new Error("Настройки изменились. Откройте «Резервные копии» ещё раз.");
      previewBackup(parseBackup(bytes), current);
    } catch (error) {
      if (!active()) return;
      status.textContent = error instanceof DOMException ? "Не удалось открыть файл. Выберите копию ещё раз." : error.message;
      status.classList.add("danger");
      input.value = "";
    }
  };
}
function knownClients() {
  const cfg = plan.config;
  const known = new Map(network.clients.map((c) => [c.mac, c]));
  const ids = [
    ...Object.keys(cfg.aliases || {}),
    ...Object.keys(cfg.devices),
    ...Object.keys(cfg.bypass || {}),
    ...Object.keys(cfg.only || {}),
    ...Object.keys(cfg.traffic?.limits || {}),
    ...(cfg.lists || []).flatMap((list) => Object.keys(list.devices || {})),
    ...cfg.rules.map((r) => r.device),
    ...serviceRules().map((r) => r.device),
  ];
  for (const mac of ids) if (mac !== "*" && !known.has(mac)) known.set(mac, { mac, name: mac });
  return [...known.values()];
}
function addDevice() {
  modal(
    "Добавить устройство",
    `<p>Укажите MAC-адрес устройства. Правила будут доступны, даже если его пока нет в сети.</p>
     <label class="field">Название<input name="alias" maxlength="40" placeholder="Например, проектор" required></label>
     <label class="field">MAC-адрес<input name="mac" maxlength="17" autocapitalize="characters" autocomplete="off" spellcheck="false" placeholder="02:AB:CD:00:12:34" required></label>
     <small>Устройство получит настройки дома.</small>`,
    (data) => {
      const alias = data.get("alias").trim();
      if (!alias) throw new Error("Введите название устройства.");
      const raw = data.get("mac").trim().toUpperCase().replaceAll("-", ":");
      const mac = /^[0-9A-F]{12}$/.test(raw) ? raw.match(/../g).join(":") : raw;
      if (
        !/^([0-9A-F]{2}:){5}[0-9A-F]{2}$/.test(mac) ||
        mac === "00:00:00:00:00:00" ||
        parseInt(mac.slice(0, 2), 16) & 1
      )
        throw new Error("Проверьте MAC-адрес устройства.");
      if (knownClients().some((c) => c.mac === mac)) throw new Error("Это устройство уже есть в списке.");
      const next = structuredClone(plan.config);
      (next.aliases ??= {})[mac] = alias;
      return save(next);
    },
    "Добавить устройство",
  );
}
function forgetDevice(mac) {
  const next = structuredClone(plan.config);
  delete next.devices[mac];
  if (next.bypass) delete next.bypass[mac];
  if (next.only) delete next.only[mac];
  if (next.traffic?.limits) delete next.traffic.limits[mac];
  if (next.aliases) delete next.aliases[mac];

  next.rules = next.rules.filter((r) => r.device !== mac);
  if (next.services) next.services = next.services.filter((r) => r.device !== mac);
  modal(
    "Забыть устройство?",
    `<p>Будут удалены имя и все личные правила для «${esc(deviceName(mac))}». Устройство сохранит доступ к сети.</p>`,
    () => save(next),
    "Забыть устройство",
  );
}
const editorActions = {
  history: historySheet,
  undo: () => restoreStep("undo"),
  redo: () => restoreStep("redo"),
  transfer: transferSheet,
  exportPlan,
  addDevice,
  forgetDevice,
  openNetwork: () => {
    dialog.close();
    location.hash = "network";
  },
  openSmart: () => {
    dialog.close();
    if (location.hash !== "#services") location.hash = "services";
    else {
      render();
      window.scrollTo(0, 0);
    }
  },
  openTraffic: () => {
    dialog.close();
    location.hash = "traffic";
  },
};

let changingService = false;
async function dashboardCommit(next, message, focus) {
  if (changingService) return;
  changingService = true;
  const previous = plan.version;
  try {
    app.setAttribute("aria-busy", "true");
    await commitPlan(next, message);
    if (!network || previous === plan.version) return;
    const bar = $("#toast");
    clearTimeout(toastTimer);
    const undo = document.createElement("button");
    undo.textContent = "Отменить";
    undo.type = "button";
    undo.dataset.action = "revertLatest";
    undo.dataset.id = String(plan.version);
    bar.append(undo);
    toastTimer = setTimeout(() => {
      if (!bar.matches(":focus-within")) bar.hidden = true;
    }, 5500);
    if (focus) $(focus)?.focus({ preventScroll: true });
  } catch (error) {
    if (network)
      modal(
        "Не удалось сохранить",
        `<p>${esc(error.message)}</p>
     ${error.status === 409 ? '<button class="primary wide submit" data-action="reload" type="button">Загрузить новые настройки</button>' : ""}`,
      );
  } finally {
    changingService = false;
    app.removeAttribute("aria-busy");
  }
}
async function revertLatest(version) {
  if (!network || String(plan.version) !== version || !undoStack.length || changingService) return;
  changingService = true;
  try {
    await commitPlan(undoStack.at(-1).config, "Изменение отменено", "undo");
  } catch (e) {
    if (network) toast(e.message);
  } finally {
    changingService = false;
  }
}
