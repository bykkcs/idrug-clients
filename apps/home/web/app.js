"use strict";

const $ = (selector) => document.querySelector(selector);
const app = $("#app"),
  dialog = $("dialog");
const routerImage = typeof cudyPhoto==="string" ? cudyPhoto :
  "wr3000s.svg";
const sections = {
  home: ["Обзор", "layout-dashboard"],
  services: ["Smart", "shield-check"],
  devices: ["Устройства", "monitor-smartphone"],
  traffic: ["Трафик", "chart-no-axes-combined"],
  network: ["Сеть", "wifi"],
  settings: ["Настройки","settings"],
};
const esc = (s) =>
  String(s).replace(
    /[&<>"']/g,
    (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c],
  );
const icon = (name, size = 20) =>
  `<svg width="${size}" height="${size}" class="icon" aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">${icons[name] || icons.router}</svg>`;
const number = (n, digits = 1) => n.toLocaleString("ru-RU", { maximumFractionDigits: digits });
const size = (n) =>
  n >= 1e9 ? number(n / 1e9, 2) + " ГБ" : n >= 1e6 ? number(n / 1e6) + " МБ" : number(n / 1e3) + " КБ";
const deviceName = (mac) =>
  mac === "*"
    ? "Весь дом"
    : plan.config.aliases?.[mac] || network.clients.find((c) => c.mac === mac)?.name || mac;
const more = icon("chevron-right", 17);
const portable = typeof offlineDemo !== "undefined";
let network,
  sample,
  plan,
  page,
  lastPoint,
  series = [],
  period = 5,
  toastTimer;
let   stale = false,
  linked = true;

const onlinePanel = location.protocol === "https:" && !portable;
let refreshTimer;
function applyTheme(mode) {
  document.documentElement.dataset.theme = mode;
  const light = mode === "light";
  const toggle = $("[data-action=theme]");
  toggle.innerHTML = icon(light ? "moon" : "sun", 21);
  toggle.setAttribute("aria-label", light ? "Включить тёмную тему" : "Включить светлую тему");
  $("meta[name=theme-color]").content = getComputedStyle(document.documentElement)
    .getPropertyValue("--bg")
    .trim();
}
const appVersion = "0.18.0";
const themes = {system:"Системная",light:"Светлая",dark:"Тёмная"};
const systemTheme = matchMedia("(prefers-color-scheme: dark)");
const preference = (key, fallback, allowed) => {
  try {
    const value = localStorage.getItem("idrug-home." + key);
    if (allowed.includes(value)) return value;
  } catch {}
  return fallback;
};
let preferred = preference("theme","system",Object.keys(themes));
let refreshSeconds = Number(preference("interval","5",["5","10","30"]));
let motion = preference("motion","on",["on","off"]) === "on";
function applyPreferences() {
  const root = document.documentElement;
  root.dataset.motion = motion ? "on" : "off";
  applyTheme(preferred === "system" ? (systemTheme.matches ? "dark" : "light") : preferred);
}
function scheduleRefresh() {
  clearInterval(refreshTimer);
  refreshTimer = setInterval(tick, refreshSeconds*1000);
}
function changePreference(key, value) {
  if (key === "theme" && Object.hasOwn(themes, value)) preferred = value;
  else if (key === "interval" && [5,10,30].includes(Number(value))) {
    refreshSeconds = Number(value);
    scheduleRefresh();
  } else if (key === "motion") motion = value === "on";
  else return;
  try { localStorage.setItem("idrug-home."+key,value); }
  catch { toast("Настройка действует до закрытия панели."); }
  applyPreferences();
  if (page === "settings") render();
}
function theme() {
  changePreference("theme", document.documentElement.dataset.theme === "light" ? "dark" : "light");
}
systemTheme.addEventListener("change", () => { if (preferred === "system") applyPreferences(); });
applyPreferences();
let passwordEnabled = false;
const panelUser = '<input name="username" autocomplete="username" value="iDrug Home" hidden>';
function lockPanel(byPassword = passwordEnabled) {
  clearInterval(refreshTimer);
  clearHistory();
  clearSmartDraft();
  clearSmartSearch();
  smartSites = "";
  clearTimeout(toastTimer);
  $("#toast").replaceChildren();
  smartBase = null;
  window.removeEventListener("hashchange", navigate);
  if (dialog.open) dialog.close();
  $("#modal").replaceChildren();
  $("#toast").hidden = true;
  clientRates.clear();
  graphRead = null;
  network = plan = lastPoint = undefined;
  series = [];
  document.title = "Вход · iDrug Home";
  document.body.classList.add("locked");
  app.innerHTML = `<section class="signin card">
    <div class="scene">
      <img class="router" src="${routerImage}" alt="">
      <div class="hero-meta"><span class="online">${icon("wifi", 15)} Домашняя сеть</span>
      <h1>Вход в панель</h1><p>${esc(location.hostname)}</p></div>
    </div>
    <form method="post" autocomplete="${byPassword?"on":"off"}">
      ${byPassword ? panelUser : ""}
      <label class="field">${byPassword ? "Пароль панели" : "Ключ владельца"}
        <input type="password" ${byPassword ? 'id="panel-password" name="password" autocomplete="current-password"' : 'id="access-key" autocomplete="off" maxlength="64"'}
          spellcheck="false" autocapitalize="off" required placeholder="${byPassword ? "Введите пароль" : "Вставьте ключ iDrug Home"}">
      </label>
      <p class="note">${byPassword ? "Можно использовать автозаполнение из менеджера паролей." :
        "Нужен ключ iDrug Home, полученный при установке. С ним можно задать пароль в настройках панели."}</p>
      <p id="login-error" role="alert" hidden></p>
      <button class="primary wide submit" type="submit">${icon("lock-keyhole", 18)}Войти</button>
      ${passwordEnabled ? `<button class="link wide" type="button" id="switch-login">${byPassword ? "Войти по ключу владельца" : "Войти по паролю"}</button>` : ""}
    </form>
  </section>
  <footer>Локальное подключение · Сеанс на ${byPassword ? "30 минут" : "12 часов"}</footer>`;
  const form = $(".signin form"), field = $(".signin input[type=password]"),
    submit = $(".signin .submit"), error = $("#login-error"), change = $("#switch-login");
  if (change) change.onclick = () => lockPanel(!byPassword);
  form.onsubmit = async (e) => {
    e.preventDefault();
    if (submit.disabled) return;
    if (change) change.disabled = true;
    submit.disabled = true;
    error.hidden = true;
    try {
      await request("/api/v1/session", "POST", byPassword ? {password:field.value} : {key:field.value});
      location.reload();
    } catch (err) {
      field.value = "";
      error.textContent = err.message;
      error.hidden = false;
      submit.disabled = false;
      if (change) change.disabled = false;
      field.focus();
    }
  };
}

async function panelPassword() {
  let state;
  try {
    state = await request("/api/v1/password");
  } catch (e) {
    if (network) toast(e.message);
    return;
  }
  if (!network || page !== "settings") return;
  if (!state.canChange) {
    return modal("Пароль панели", "<p>Чтобы сменить или отключить пароль, выйдите из панели и войдите по ключу владельца.</p>",
      signOut, "Выйти из панели");
  }
  const enabled = state.enabled;
  modal(enabled ? "Сменить пароль панели" : "Создать пароль панели", `
    <p>Для входа в браузере. Ключ владельца останется действующим.</p>
    ${panelUser}
    <label class="field">Новый пароль
      <input type="password" name="password" autocomplete="new-password" required placeholder="От 15 до 128 символов">
    </label>
    <label class="field">Повторите пароль
      <input type="password" name="repeat" autocomplete="new-password" required>
    </label>
    <small class="note">Используйте отдельный пароль. Не вводите сюда пароль Wi-Fi или роутера.</small>
    ${enabled ? '<button type="button" class="link danger" data-action="removePassword">Отключить вход по паролю</button>' : ""}`,
    async data => {
      const password = data.get("password");
      if (password !== data.get("repeat")) throw Error("Пароли не совпадают");
      if ([...password].length < 15 || [...password].length > 128) throw Error("Нужно от 15 до 128 символов");
      await request("/api/v1/password", "PUT", {password});
      dialog.close();
      toast(enabled ? "Пароль изменён. Прежние сеансы по паролю закрыты" : "Вход по паролю включён");
    }, enabled ? "Сменить пароль" : "Создать пароль");
  const form = $("#modal form");
  form.method = "post";
  dialog.addEventListener("close", () => form.reset(), {once:true});
}

function removePassword() {
  modal("Отключить вход по паролю?", "<p>Сеансы по паролю закроются. Войти в панель можно будет по ключу владельца.</p>",
    async () => {
      await request("/api/v1/password", "DELETE");
      dialog.close();
      toast("Вход по паролю отключён");
    }, "Отключить");
}

async function signOut() {
  try {
    await request("/api/v1/session", "DELETE");
    lockPanel();
  } catch (e) {
    if (e.status === 401) lockPanel();
    else toast("Нет связи с роутером. Выход не подтверждён.");
  }
}

async function request(path, method = "GET", body) {
  const response = await fetch(path, {
    method,
    headers: body && { "Content-Type": "application/json" },
    body: body && JSON.stringify(body),
  });
  if ((response.status === 401 && path !== "/api/v1/session") || (method === "DELETE" && path === "/api/v1/session"))
    passwordEnabled = response.headers?.get?.("X-Panel-Password") === "1";
  const data = await response.json();
  if (!response.ok) {
    if (response.status === 401 && path !== "/api/v1/session" && network) lockPanel();
    throw Object.assign(new Error(data.error || "Данные недоступны"), { status: response.status });
  }
  return data;
}

// A single owner control is shared by the browser and the native overview.
// Ignore any snapshot that started before the latest power operation.
let powerBusy = false, powerGeneration = 0, powerError;
function refreshPower() {
  if (page === "home" && network && plan && !dialog.open) render();
}
function powerProblem() {
  const pilot = network?.system?.vpnPilot;
  if (!pilot || pilot.device !== powerError?.device || pilot.active !== powerError?.active ||
      !!pilot.auto !== powerError?.auto) powerError = undefined;
  return powerError?.message;
}
async function setPower(id) {
  const pilot = network?.system?.vpnPilot;
  if (!pilot || network.demo || stale || powerBusy || page !== "home" || dialog.open || plan.warning ||
      needsTransition(plan.config) || typeof pilot.active !== "boolean") return;
  const enable = !(pilot.active || pilot.auto);
  if (id !== (enable ? "home" : "off") || (enable && !pilot.homeAvailable && !network.system.vpnHome)) return;
  powerBusy = true;
  powerGeneration++;
  powerError = undefined;
  refreshPower();
  try {
    const status = await request("/api/v1/pilot", "POST", {enable, scope:"home"});
    if (!network?.system) return;
    if (status?.active !== enable || (enable ? status.scope !== "home" : !!status.auto)) {
      throw new Error("Роутер не подтвердил переключение. Обновляем состояние.");
    }
    network.system.vpnPilot = status;
  } catch (e) {
    if (!network) return;
    powerError = {device:pilot.device, active:pilot.active,auto:!!pilot.auto,
      message:e.status ? e.message : "Не удалось изменить состояние VPN. Проверьте подключение к роутеру."};
  } finally {
    powerGeneration++;
    powerBusy = false;
    refreshPower();
  }
}

async function start() {
  try {
    if (portable) {
      sample = offlineDemo.data;
      network = sample;

      catalog = offlineDemo.catalog;
    } else {
      [network, plan, catalog] = await Promise.all([
        request("/api/v1/snapshot"),
        request("/api/v1/plan"),
        request("/api/v1/services"),
      ]);
      if (network.demo) network = sample = await request("demo.json");
    }
    const data = portable ? portablePresets : await request("/api/v1/presets?builtin=1");
    initSmart(data);
    if (network.demo) await loadSmartSites(catalog);
    if (portable) plan = offlineDemo.load();
    validateConfig(plan.config, catalog);
    $("nav").innerHTML = Object.entries(sections).filter(([id])=>id!=="settings" && (network.demo || !["devices","traffic"].includes(id)))
      .map(([id, [label, symbol]]) => `<a href="#${id}"><span>${icon(symbol, 23)}</span>${label}</a>`)
      .join("");
    $("#mode").innerHTML = network.demo ? icon("flask-conical", 15) + "Демо" : icon("router", 16) + "OpenWrt";
    $("[data-action=settings]").innerHTML = icon("settings", 21);
    if (network.demo) {
      try {
        linked = localStorage.getItem("idrug-home.linked") !== "no";
      } catch {}
      series = Array.from({ length: 60 }, (_, i) => demoPoint(i - 59));
    } else lastPoint = { time: Date.now(), ...network };
    window.addEventListener("hashchange", navigate);
    navigate();
    scheduleRefresh();
  } catch (e) {
    if (e.status === 401) return lockPanel();
    app.innerHTML = `<section class="card pad"><h1>Панель недоступна</h1><p>${esc(e.message)}</p><button class="primary" data-action="reload">Повторить</button></section>`;
  }
}
function navigate() {
  if (hasSmartDraft()) {
    const target = location.hash;
    const current = scope==="*" ? "#services" : "#device/"+scope;
    if (target !== current) {
      history.replaceState(null,"",current);
      return guardSmartLeave(() => {
        history.replaceState(null,"",target || "#home");
        navigate();
      });
    }
  }
  if (dialog.open) dialog.close();
  const hash = location.hash.slice(1);
  const mac = hash.startsWith("device/") ? hash.slice(7) : "";
  if (scope !== mac) pausedSelection = undefined;
  scope = mac && knownClients().some(c => c.mac === mac) ? mac : "*";
  page = mac ? (scope === "*" ? "devices" : "services") : Object.hasOwn(sections, hash) ? hash : "home";
  if (!network.demo && ["devices","traffic"].includes(page)) page="home";
  clearSmartSearch();
  document.body.dataset.page = page;
  $("#toast").hidden = true;
  window.scrollTo(0, 0);
  render();
  if (!network.demo && (hash==="devices" || hash==="traffic"))
    $(hash==="devices" ? ".hv-usage" : ".chart")?.scrollIntoView({block:"start"});
}
function render() {
  if (scope !== "*" && !hasSmartDraft() && !knownClients().some(c => c.mac === scope)) {
    scope = "*";
    page = network.demo ? "devices" : "home";
    document.body.dataset.page = page;
    history.replaceState(null,"","#devices");
  }
  const tab = scope === "*" ? page : network.demo ? "devices" : "home";
  for (const a of document.querySelectorAll("nav a")) {
    if (a.hash === "#" + tab) a.setAttribute("aria-current", "page");
    else a.removeAttribute("aria-current");
  }
  document.title = (scope === "*" ? sections[page][0] : deviceName(scope)) + " · iDrug Home";
  const title = page === "settings" ? "Настройки" : page === "network" ? "Сеть и Wi-Fi" : page === "traffic" ? "Трафик сети" : "";
  const incompatible = needsTransition(plan.config);
  const screen = incompatible ? transitionView() :
    ({home:homeView,devices:clientsView,network:networkPage,traffic:usagePage,settings:settingsPage,services:smartView})[page]();
  app.innerHTML = `
    ${plan.warning ? `<div class="notice" role="alert">${esc(plan.warning)}</div>` : ""}
    <div id="dhcp" class="notice" ${network.missingDHCP ? "" : "hidden"}>Список устройств DHCP недоступен.</div>
    <div id="missing" class="notice" ${network.missingWAN ? "" : "hidden"}>Счётчики WAN недоступны. Скорость временно не отображается.</div>
    <div id="stale" class="notice" ${stale ? "" : "hidden"}>Нет свежих данных с роутера. Повторяем запрос…</div>
    ${title && !incompatible ? `<div class="page-head"><h1>${title}</h1></div>` : ""}
    ${screen}`;
  if (!incompatible && page === "services") wireSmartView();
  if (!incompatible && ["home","devices"].includes(page)) wireHomeView();
  draw();
}
// The demo has its own synthetic timeline. Hardware counters are never interpolated into demo data.
function demoPoint(i) {
  const values = [
    37, 44, 43, 30, 27, 42, 45, 38, 53, 60, 55, 63, 86, 79, 80, 54, 42, 47, 51, 43, 49, 46, 74, 63, 57, 69,
    62, 54, 49, 56, 63, 62, 70, 89, 85, 91, 58, 66, 55, 43, 48, 36, 51, 53, 44, 57, 69, 59, 68, 72, 65, 58,
    62, 54, 71, 79, 74, 90, 74, 82.4,
  ];
  return {
    time: Date.now() + i * 5000,
    down: values[59 + i],
    up:
      i === 0
        ? 16.8
        : Math.max(3, values[59 + i] * 0.225 + 6 * Math.cos(i * 0.76) + 3.6 * Math.cos(i * 1.72)),
  };
}
let busy = false,
  refreshDevices = false;
async function tick() {
  if (busy || powerBusy || !network || document.hidden || (network.demo && !["home","settings","traffic"].includes(page))) return;
  const wasStale = stale, generation = powerGeneration;
  busy = true;
  try {
    if (network.demo) {
      const prev = series.at(-1);
      const next = (value, step, min, max) =>
        Math.min(max, Math.max(min, value + step * (Math.random() - 0.5)));
      series.push({ time: Date.now(), down: next(prev.down, 35, 27, 97), up: next(prev.up, 13, 4, 27) });
    } else {
      const current = await request("/api/v1/snapshot"),
        now = Date.now();
      if (!network || generation !== powerGeneration) return;
      if (current.demo) return location.reload();
      const elapsed = (now - lastPoint.time) / 1000;
      if (
        current.iface===network.iface && !current.missingWAN &&
        !lastPoint.missingWAN &&
        elapsed > 0 &&
        elapsed < refreshSeconds * 3 + 1 &&
        current.rxBytes >= lastPoint.rxBytes &&
        current.txBytes >= lastPoint.txBytes
      ) {
        const rate = (bytes) => (bytes * 8) / 1e6 / elapsed;
        series.push({
          time: now,
          down: rate(current.rxBytes - lastPoint.rxBytes),
          up: rate(current.txBytes - lastPoint.txBytes),
        });
      } else series = [];
      if (page==="network" && JSON.stringify(current.system?.wifi)!==JSON.stringify(network.system?.wifi)) refreshDevices=true;
      if (page==="home" && (wasStale || ["active","auto","scope","udp","notice","homeAvailable"].some(
          key => current.system?.vpnPilot?.[key] !== network.system?.vpnPilot?.[key]))) refreshDevices=true;
      // Counter changes alone must not tear down forms, focus or expanded rows.
      clientRates = wasStale ? new Map() : nextClientRates(network,current);
      refreshDevices ||= current.clientTraffic!==network.clientTraffic ||
        current.clients.length!==network.clients.length || current.clients.some((c,i)=>{
          const old=network.clients[i];
          return c.mac!==old.mac || c.ip!==old.ip || c.name!==old.name;
        });
      if (current.iface!==network.iface || current.system?.uptimeSeconds<network.system?.uptimeSeconds) graphRead=null;
      network = current;
      lastPoint = { time: now, ...current };
      stale = false;
      $("#stale").hidden = true;
      $("#missing").hidden = !current.missingWAN;
      $("#dhcp").hidden = !current.missingDHCP;

      if (refreshDevices && !dialog.open && !$("main input:focus,main select:focus")) {
        render();
        refreshDevices = false;
      }
      if ($("#rx")) {
        $("#rx").textContent = current.missingWAN ? "—" : size(current.rxBytes);
        $("#tx").textContent = current.missingWAN ? "—" : size(current.txBytes);
      }
    }
    series = series.slice(-60);
    refreshMetrics();
    refreshMeter();
    draw();
  } catch {
    if (!network || generation !== powerGeneration) return;
    stale = true;
    clientRates.clear();
    refreshMeter();
    $("#stale").hidden = false;
    if (!wasStale) refreshPower();
    draw();
  } finally {
    busy = false;
  }
}
function chart() {
  if (!network.demo && network.history) return historyCard();
  return `<section class="card chart">
    <div class="card-head"><h2>${page === "home" && network.demo ? `<a href="#traffic">Скорость сети ${more}</a>` : "Скорость сети"}</h2>
      <label class="period"><select id="period" aria-label="Период графика">
        ${[1, 3, 5].map((m) => `<option value="${m}" ${period === m ? "selected" : ""}>${m} мин</option>`).join("")}</select>${icon("chevron-down", 14)}</label>
    </div>
    <div class="stats">
      <div><small>${icon("arrow-down", 16)}Загрузка</small><strong id="down"></strong> Мбит/с</div>
      <div><small>${icon("arrow-up", 16)}Отдача</small><strong id="up"></strong> Мбит/с</div>
    </div>
    <div class="plot"></div>
  </section>`;
}
function draw() {
  const saved=$(".saved-chart");
  if(saved) return readHistory(saved);
  const target = $(".plot");
  if (!target) return;
  const points = chartPoints(),
    last = points.at(-1);
  for (const key of ["up", "down"])
    $("#" + key).textContent = last && !stale ? number(last[key], last[key] < 1 ? 3 : 1) : "—";
  if (points.length < 2 || stale) {
    target.innerHTML = `<p class="empty">${stale || network.missingWAN ? "Измерения приостановлены" : "Собираем первые измерения…"}</p>`;
    return;
  }
  const max = Math.max(1, ...points.flatMap((d) => [d.up, d.down])) * 1.1;
  const path = (key) => {
    let d = "";
    points.forEach((v, i) => {
      const x = (600 * i) / (points.length - 1),
        y = 99 - (97 * v[key]) / max;
      const mid = x - 300 / (points.length - 1);
      d += i ? `C${mid},${99 - (97 * points[i - 1][key]) / max} ${mid},${y} ${x},${y}` : `M0,${y}`;
    });
    return `<defs><linearGradient id="grad-${key}" x1="0" x2="0" y1="0" y2="1">
      <stop stop-color="var(--${key})" stop-opacity=".29"/><stop offset="1" stop-color="var(--${key})" stop-opacity=".015"/></linearGradient></defs>
      <path d="${d}L600,102 H0Z" fill="url(#grad-${key})" />
      <path d="${d}" stroke="var(--${key})" stroke-width="2.1" fill="none" vector-effect="non-scaling-stroke" />`;
  };
  const time = (i) =>
    new Date(points[i].time).toLocaleTimeString("ru-RU", {
      hour: "2-digit",
      minute: "2-digit",
      second: points.length <= 13 ? "2-digit" : undefined,
    });
  const steps = Math.min(3, points.length - 1);
  target.innerHTML = `<svg role="img" aria-label="Скорость загрузки и отдачи за ${Math.round((last.time - points[0].time) / 1000)} секунд" viewBox="0 0 600 102" preserveAspectRatio="none">
      <path stroke="currentColor" stroke-dasharray="4 5" d="M0 10H600 M0 40H600 M0 70H600 M0 100H600"/>${path("down")}${path("up")}</svg>
      <div class="times">${Array.from({ length: steps + 1 }, (_, i) => `<span>${i === steps ? "Сейчас" : time(Math.round((i * (points.length - 1)) / steps))}</span>`).join("")}</div>
      <output hidden></output>`;
  target.onpointermove = (e) => {
    const f = Math.max(
      0,
      Math.min(1, (e.clientX - target.getBoundingClientRect().left) / target.clientWidth),
    );
    const i = Math.round((points.length - 1) * f);
    const out = target.querySelector("output");
    out.textContent = `${time(i)}  ↓ ${number(points[i].down)}  ↑ ${number(points[i].up)} Мбит/с`;
    out.hidden = false;
    out.style.left =
      Math.max(
        0,
        Math.min(target.clientWidth - out.offsetWidth, f * target.clientWidth - out.offsetWidth / 2),
      ) + "px";
  };
  target.onpointerleave = () => (target.querySelector("output").hidden = true);
}

function toast(msg) {
  clearTimeout(toastTimer);
  $("#toast").textContent = msg;
  $("#toast").hidden = false;
  toastTimer = setTimeout(() => ($("#toast").hidden = true), 3200);
}
function modal(title, content, submit, button = "Сохранить") {
  $("#modal").innerHTML = `<form>
    <div class="modal-head"><h2 id="modal-heading">${esc(title)}</h2>
      <button type="button" class="round" data-action="close" aria-label="Закрыть">${icon("x", 21)}</button></div>
    ${content}
    <p id="error" role="alert" hidden></p>
    ${submit ? `<button class="primary wide submit" type="submit">${button}</button>` : ""}
  </form>`;
  dialog.showModal();
  dialog.scrollTop = 0;
  const form = $("#modal form");
  const error = $("#error");
  form.onsubmit = async (e) => {
    e.preventDefault();
    if (!submit || form.ariaBusy === "true") return;
    form.ariaBusy = "true";
    const data = new FormData(form);
    error.hidden = true;
    const save = form.querySelector("[type=submit]");
    save.disabled = true;
    try {
      await submit(data);
    } catch (e) {
      error.textContent = e.message;
      error.hidden = false;
      error.scrollIntoView({ block: "nearest" });
    } finally {
      save.disabled = false;
      form.ariaBusy = "false";
    }
  };
}
function save(config, msg) {
  return commitPlan(config, msg);
}
function setLink(value) {
  linked = value;
  try {
    localStorage.setItem("idrug-home.linked", value ? "yes" : "no");
  } catch {}
  dialog.close();
  render();
  toast(value ? "Демо · Роутер привязан" : "Демо · Роутер отвязан");
}
function account() {
  if (!network.demo) {
    return modal(
      "Подписка iDrug",
      '<p>Войдите в личный кабинет, чтобы проверить срок подписки или продлить её. Для привязки этого роутера откройте «Профиль» в приложении iDrug Home на Android.</p><a class="primary wide" target="_blank" rel="noopener noreferrer" href="https://idrug.pw/profile">Личный кабинет iDrug</a>',
    );
  }
  if (linked)
    return modal(
      "Подписка iDrug",
      `
    <div class="info-panel"><strong>Cudy WR3000S · Демо</strong>
    <p>Подписка активна. Роутер занимает одно место в тестовом аккаунте.</p></div>
    <p>Домашние устройства не занимают дополнительных мест. Их список хранится в домашней сети.</p>
    <dl class="sys-details">${knownClients().map(c=>`<div><dt>${esc(deviceName(c.mac))}</dt><dd>${esc(c.ip||"Без адреса")}</dd></div>`).join("")}</dl>
    <button class="link danger" type="button" data-action="unlink">${icon("link-2-off", 18)}Отвязать в демо</button>`,
    );
  modal(
    "Привязать роутер",
    `<p>Откройте кабинет iDrug на телефоне. Сверьте код на обоих экранах и подтвердите привязку.</p>
    <div class="info-panel code">HOME · 5824</div><small>Демо. Это пример кода, вводить его нигде не нужно.</small>`,
    () =>
      modal(
        "Подключить iDrug Home?",
        `<p>Демонстрация личного кабинета</p>
      <div class="info-panel"><strong>Cudy WR3000S · HOME 5824</strong><p>После подтверждения роутер займёт одно место в подписке.</p></div>`,
        () => setLink(true),
        "Подтвердить в демо",
      ),
    "Открыть демо кабинета",
  );
}
const demoStart = Date.now();
function metrics() {
  const elapsed = Math.floor((Date.now() - demoStart) / 1000);
  const s = network.demo ? {
    model:"Cudy WR3000S v1", release:"Демо", uptimeSeconds:367125 + elapsed,
    cpuPercent:14 + Math.round(5*Math.sin(elapsed/15)), load1:0.31, load5:0.42, load15:0.38,
    totalKiB:262144, availableKiB:147456, diskTotalKiB:95232, diskAvailableKiB:65536,
    agentRSSKiB:9032, panelVersion:appVersion,
  } : network.system || {};
  const memory = (total,available) => total && available >= 0 && available <= total ?
    number((total - available)/1024,0) + " из " + number(total/1024,0) + " МиБ" : "—";
  const seconds = s.uptimeSeconds;
  const uptime = seconds == null ? "—" : [
    seconds >= 86400 && Math.floor(seconds/86400)+" д",
    seconds >= 3600 && Math.floor(seconds/3600)%24+" ч",
    seconds >= 60 ? Math.floor(seconds/60)%60+" мин" : seconds+" с"
  ].filter(Boolean).join(" ");
  const cpu = s.cpuPercent == null ? "—" : number(s.cpuPercent,0) + "%";
  const ram = memory(s.totalKiB,s.availableKiB);
  const load = [s.load1,s.load5,s.load15].map(n=>n==null?"—":number(n,2)).join("  /  ");
  const percent = s.totalKiB && s.availableKiB <= s.totalKiB ?
    number(100*(1-s.availableKiB/s.totalKiB),0)+"%" : "—";
  return {
    summary: "CPU " + cpu + "  ·  ОЗУ " + percent + "  ·  " + uptime,
    model:s.model || "Роутер", ram, cpu, uptime,
    details:[
      ["Время работы",uptime], ["Процессор",cpu], ["Занято ОЗУ",ram],
      ["Занято на диске",memory(s.diskTotalKiB,s.diskAvailableKiB)],
      ["Нагрузка за 1, 5 и 15 мин",load], ["Память iDrug Home",s.agentRSSKiB ? number(s.agentRSSKiB/1024,1)+" МиБ" : "—"],
    ],
    versions:[["Модель",s.model || "—"], ["OpenWrt",s.release || "—"],
      ["Панель iDrug Home",appVersion], ["Агент на роутере",network.demo?"Демо":s.panelVersion||"—"],
      ["Версия настроек","№ "+plan.version]]
  };
}
function hardware(versions=false) {
  const data = metrics();
  return '<dl class="sys-details">'+(versions?data.versions:data.details).map(([label,value]) =>
    `<div><dt>${esc(label)}</dt><dd>${esc(value)}</dd></div>`).join("")+'</dl>';
}
function showSystem() {
  modal("Состояние роутера",`<p>${esc(metrics().model)}${network.demo?" · Демо":""}</p>
    <div id="hardware">${hardware()}</div>
    <small>Данные обновляются каждые ${refreshSeconds} с. Нагрузка показывает среднее число задач, выполняющихся или ожидающих ресурсы.</small>`);
}
function eventRows() {
  const format = new Intl.DateTimeFormat("ru-RU", {dateStyle:"medium",timeStyle:"medium"});
  const rows = network.system?.events?.slice(0,64).map(item =>
    `<li><small>${esc(format.format(item.time))}</small><strong${item.level==="warn"?' class="danger"':""}>${esc(item.message)}</strong></li>`).join("");
  return rows ? `<ol class="changes">${rows}</ol>` : '<p class="empty">Событий пока нет.</p>';
}
function showEvents() {
  if (network.demo || !Array.isArray(network.system?.events)) return;
  modal("Журнал событий",`<p>До 64 последних событий с запуска панели. Время этого устройства. История посещений не записывается.</p>
    <div id="router-events">${eventRows()}</div>`);
}
function settings() {
  if (page !== "settings") location.hash="settings";
}
function settingsPage() {
  const item = (action, symbol, title, caption="") =>
    `<button class="row" data-action="${action}"><span class="square">${icon(symbol)}</span>
      <span class="description"><strong>${title}</strong>${caption ? "<small>"+esc(caption)+"</small>" : ""}</span>${more}</button>`;
  const select = (name,title,options,selected) => `<label class="row"><span class="description"><strong>${title}</strong></span>
    <select aria-label="${title}" id="pref-${name}">${Object.entries(options).map(([k,v])=>`<option value="${k}" ${k===String(selected)?"selected":""}>${v}</option>`).join("")}</select></label>`;
  return `<div class="grid net-groups prefs">
    <div><section class="card">
      <div class="card-head"><h2>Интерфейс</h2></div><div class="rows">
      ${select("theme","Тема",themes,preferred)}
      ${select("interval","Обновление данных",{5:"5 с",10:"10 с",30:"30 с"},refreshSeconds)}
      <div class="row"><span class="description"><strong>Анимация</strong></span>
      <button class="vpn-toggle" role="switch" aria-label="Анимация" aria-checked="${motion}" data-action="motion"><span>${icon("check",15)}</span></button></div>
      </div></section>
      <section class="card"><div class="card-head"><h2>Роутер</h2></div><div class="rows">
        ${item("system","router","Состояние роутера",metrics().summary)}
        ${!network.demo && Array.isArray(network.system?.events) ? item("events","rotate-ccw","Журнал событий","Подключение VPN и настройки") : ""}
        ${item("info","info","О панели","iDrug Home "+appVersion)}
      </div></section>
    </div>
    <div><section class="card"><div class="card-head"><h2>Данные</h2></div><div class="rows">
        ${item("transfer","layers","Резервные копии","Сохранить в файл или восстановить из копии")}
        ${item("history","rotate-ccw","История изменений","Отменить или повторить изменение")}
        ${network.demo ? item("reset","rotate-ccw","Сбросить демо") : ""}
    </div></section>
    ${onlinePanel && !network.demo ? `<section class="card"><div class="card-head"><h2>Доступ</h2></div><div class="rows">
        ${item("panelPassword","lock-keyhole","Пароль панели","Вход через браузер")}
        ${item("signOut","lock-keyhole","Выйти из панели")}` : ""}
    ${onlinePanel && !network.demo ? "</div></section>" : ""}</div></div>`;
}
function refreshMetrics() {
  if (dialog.open && $("#router-events")) {
    const rows = eventRows();
    if ($("#router-events").innerHTML !== rows) $("#router-events").innerHTML = rows;
  }
  if (dialog.open && $("#hardware")) $("#hardware").innerHTML = hardware();
  const summary = $('[data-action=system] small');
  if (summary) summary.textContent = metrics().summary;
}
function chartPoints() {
  return series.filter(p=>p.time >= Date.now()-period*60000);
}
const actions = {
  ...smartViewActions,
  ...usageActions,
  ...networkActions,
  setPower,
  ...editorActions,
  revertLatest,
  theme,
  signOut,
  panelPassword,
  removePassword,
  close: () => dialog.close(),
  reload: () => location.reload(),
  account,
  settings,
  system: showSystem,
  events: showEvents,
  motion: () => changePreference("motion",motion?"off":"on"),
  unlink: () =>
    modal(
      "Отвязать роутер?",
      "<p>Отвязка затронет только демонстрационную подписку. Настройки сохранятся.</p>",
      () => setLink(false),
      "Отвязать в демо",
    ),
  reset: () =>
    modal(
      "Восстановить демоданные?",
      "<p>Дом и устройства вернутся к iDrug Smart. Настройки Wi-Fi и лимиты в демо тоже сбросятся.</p>",
      () => commitPlan(structuredClone(sample.config), "Демонстрационные настройки восстановлены", "restore"),
      "Сбросить",
    ),
  info: () =>
    modal(
      "Об iDrug Home",
      `${hardware(true)}<p>${
        network.demo
          ? "Интерактивная демонстрация. Роутер, подписка, скорость и статистика вымышлены. Вы можете настроить и проверить правила без подключения к реальной сети."
          : "После применения правила сохраняются на роутере. Они действуют при включённом VPN."
      }</p>
    <p>В Smart выберите сервисы для дома. Новые устройства получат эти настройки автоматически. Чтобы изменить их только на одном устройстве, откройте его в списке устройств.</p>`,
    ),
};
document.addEventListener("click", (event) => {
  if (event.target === dialog) {
    dialog.close();
    return;
  }
  if (!network || !plan) {
    if (event.target.closest("[data-action=reload]")) location.reload();
    return;
  }
  const btn = event.target.closest("[data-action]");
  if (changingService && btn && btn.dataset.action !== "close") return;
  if (btn) actions[btn.dataset.action]?.(btn.dataset.id ?? btn.dataset.service);
});
app.addEventListener("change", (e) => {
  if (e.target.id === "history-window") {
    const next=Number(e.target.value);
    if ([300,3600,86400].includes(next)) {
      graphWindow=next;
      const previous=$(".saved-chart");
      if (previous) { previous.outerHTML=historyCard(); draw(); $("#history-window").focus({preventScroll:true}); }
    }
  } else if (e.target.id === "period") {
    period = Number(e.target.value);
    draw();
  } else if (["pref-theme","pref-interval"].includes(e.target.id)) {
    changePreference(e.target.id.slice(5),e.target.value);
  }
});
start();
