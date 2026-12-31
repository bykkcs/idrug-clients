"use strict";

function hvDifferences(count) {
  const end = count % 10, teens = count % 100;
  const word = teens >= 11 && teens <= 14 ? "отличий"
    : end === 1 ? "отличие" : end >= 2 && end <= 4 ? "отличия" : "отличий";
  return `${count} ${word}`;
}

function hvSmart() {
  const { count, vpn, total } = smartSummary();
  return `<a class="hv-smart" href="#services">
    <span class="hv-emblem">${icon("sparkles", 28)}</span>
    <span class="hv-smart-title"><strong>iDrug Smart</strong>
      <span>${count ? hvDifferences(count) + " от стандарта" : "Стандартные настройки"}</span>
    </span>
    <span class="hv-meter">
      <span>Сервисы через VPN <b>${vpn} из ${total}</b></span>
      <progress aria-hidden="true" value="${vpn}" max="${total || 1}"></progress>
    </span>
    <span class="hv-go"><span>Настроить</span>${icon("arrow-right", 19)}</span>
  </a>`;
}

function hvPower() {
  const pilot = network.system?.vpnPilot;
  const idle = !pilot?.active && !pilot?.auto;
  const unavailable = !pilot || typeof pilot.active !== "boolean" ||
    (idle && !pilot.homeAvailable && !network.system.vpnHome);
  const title = stale ? "Нет связи с роутером" : powerBusy ? (idle ? "Включаем VPN…" : "Выключаем VPN…")
    : !pilot ? "Настройте VPN" : unavailable ? "VPN недоступен" : pilot.active ? "VPN включён" :
      pilot.auto ? "VPN недоступен" : "VPN выключен";
  const detail = stale ? "Проверяем подключение…" : powerBusy ? "Ждём ответа роутера" :
    !pilot ? "Подключите подписку во вкладке «Профиль» приложения iDrug Home." :
    unavailable ? "Проверьте версию пакета на роутере." : pilot.active ?
      (pilot.scope !== "home" ? "Старый режим. Выключите и включите VPN для перехода на Smart." :
      pilot.udp ? "По правилам Smart" : "По правилам Smart · только TCP") :
    pilot.auto ? "Сейчас трафик идёт напрямую. Роутер повторит подключение." : "Трафик идёт напрямую";
  const error = !stale && !powerBusy && powerProblem();
  return `<section class="hv-power" aria-live="polite">
    <div><h2>${title}</h2><span>${detail}</span></div>
    ${unavailable ? "" : `<button type="button" class="primary" data-action="setPower" data-id="${idle ? "home" : "off"}"
      ${stale || powerBusy || plan.warning ? "disabled" : ""}>${icon("power",22)}${idle ? "Включить" : "Выключить"}</button>`}
    ${error ? `<div role="alert">${esc(error)}</div>` : ""}
  </section>`;
}

function hvRouter() {
  const model = network.demo ? "Cudy WR3000S" : network.system?.model || "Роутер";
  const ssid = network.demo ? plan.config.network?.ssid : network.system?.wifi?.ssid5 || network.system?.wifi?.ssid24;
  return `<section class="hv-hub">
    <a class="hv-scene" aria-label="Сеть и Wi-Fi · ${esc(model)}" href="#network">
      <span class="hv-model">
        <span class="hv-os">${icon("router", 18)}OpenWrt${network.demo ? " · Демо" : ""}</span>
        <strong>${esc(model)}</strong>
        <span class="hv-network">${icon("wifi", 17)}<span>${esc(ssid || "Сеть и Wi-Fi")}</span>${icon("chevron-right", 16)}</span>
      </span>
      <img class="hv-router" src="${routerImage}" alt="">
    </a>
    <button class="hv-account" data-action="system">
      ${icon("router",20)} <small>${esc(metrics().summary)}</small>${more}
    </button>
    ${network.demo ? `<button class="hv-account" data-action="account">
      ${icon("shield-check", 20)}Подписка iDrug
      <span>${linked ? "Активна" : "Привязать"}</span>${icon("chevron-right", 17)}
    </button>` :
      `<a class="hv-account" href="https://idrug.pw/profile" rel="noreferrer">${icon("shield-check",20)}Аккаунт iDrug
         <span>idrug.pw</span>${more}</a>`}
  </section>`;
}

// Hostnames never leave the panel. Keep explicit device types ahead of guesses,
// and check specific product families before broad matches like Galaxy or Pixel.
const devicePaths = {
  desktop: "M4 5H13Q15 5 15 7V14Q15 16 13 16H4Q2 16 2 14V7Q2 5 4 5ZM8.5 16V20M5.5 20H11.5M19 4H21Q22 4 22 5V19Q22 20 21 20H19Q18 20 18 19V5Q18 4 19 4ZM20 8h.01",
  streamer: "M4 10H12Q14 10 14 12V17Q14 19 12 19H4Q2 19 2 17V12Q2 10 4 10ZM5 15H8M5 6Q8 3.5 11 6M18 4H21Q22 4 22 5V19Q22 20 21 20H18Q17 20 17 19V5Q17 4 18 4ZM19.5 8h.01M19.5 12V15",
  watch: "M8 5L9 2H15L16 5M8 19L9 22H15L16 19M9 5H15Q19 5 19 9V15Q19 19 15 19H9Q5 19 5 15V9Q5 5 9 5ZM12 8.5V12L14.5 14M21 10V12",
  camera: "M4.5 10A7.5 7.5 0 1 1 19.5 10V11A7.5 7.5 0 1 1 4.5 11ZM9 10.5A3 3 0 1 1 15 10.5A3 3 0 1 1 9 10.5ZM9.5 18L8 21H16L14.5 18",
  printer: "M6 8V3H18V8M6 17H4Q2 17 2 15V10Q2 8 4 8H20Q22 8 22 10V15Q22 17 20 17H18M6 14H18V21H6ZM9 17.5H15M18 11h.01",
  hub: "M2 11L11 3.5Q12 2.7 13 3.5L22 11M5 10V19Q5 21 7 21H17Q19 21 19 19V10M8.5 12Q12 9 15.5 12M10.5 14.5Q12 13.4 13.5 14.5M12 17h.01",
  server: "M5 3.5H19Q21 3.5 21 5.5V8.5Q21 10.5 19 10.5H5Q3 10.5 3 8.5V5.5Q3 3.5 5 3.5ZM6.5 7h.01M13 7H17M5 13.5H19Q21 13.5 21 15.5V18.5Q21 20.5 19 20.5H5Q3 20.5 3 18.5V15.5Q3 13.5 5 13.5ZM6.5 17h.01M13 17H17",
  projector: "M5 6H19Q22 6 22 9V15Q22 18 19 18H5Q2 18 2 15V9Q2 6 5 6ZM12.5 12A3.5 3.5 0 1 1 19.5 12A3.5 3.5 0 1 1 12.5 12ZM5.5 10.5H9M5.5 13.5H9M6 18V20M18 18V20",
  bulb: "M9 17C9 14 5.5 13.5 5.5 9A6.5 6.5 0 1 1 18.5 9C18.5 13.5 15 14 15 17ZM10 20.5H14M12 17V12L10 10M12 12L14 10",
  vacuum: "M2.5 12A9.5 9.5 0 1 1 21.5 12A9.5 9.5 0 1 1 2.5 12ZM9 9A3 3 0 1 1 15 9A3 3 0 1 1 9 9ZM9 17H15",
  router: "M4 12V5M20 12V5M5 12H19Q22 12 22 15V17Q22 20 19 20H5Q2 20 2 17V15Q2 12 5 12ZM6 16h.01M10 16h.01M15 16H18M8 6Q12 2.5 16 6M10.5 8.5Q12 7.2 13.5 8.5",
  headset: "M3 16V11A9 9 0 1 1 21 11V16M5 12H7Q8 12 8 13V19Q8 20 7 20H5Q3 20 3 18V14Q3 12 5 12ZM19 12H17Q16 12 16 13V19Q16 20 17 20H19Q21 20 21 18V14Q21 12 19 12Z",
};
const devicePatterns = [
  ["watch", /watch|smart ?band|mi ?band|garmin|часы|браслет/],
  ["tablet", /ipad|tablet|galaxy ?tab|pixel ?tab|sm (t|x)\d{3}|kindle|pocketbook|планшет|айпад/],
  ["headset", /airpods|headphones|headset|galaxy ?buds|pixel ?buds|наушник|гарнитур/],
  ["gamepad-2", /play ?station|xbox|nintendo|steam ?deck|gamepad|(?:^| )ps[345](?: |$)|геймпад|консол/],
  ["projector", /projector|xgimi|проектор/],
  ["streamer", /apple ?tv|chromecast|fire ?tv|roku|mi ?box|tv ?box|shield ?tv|медиаплеер|приставк/],
  ["tv", /smart ?tv|webos|bravia|телевизор|телек|(?:^| )(?:тв|tv)(?: |$)/],
  ["printer", /printer|laserjet|officejet|deskjet|pixma|epson|brother (?:hl|dcp|mfc)|принтер|мфу/],
  ["camera", /camera|webcam|ip ?cam|cctv|reolink|hikvision|dahua|камера|домофон/],
  ["vacuum", /vacuum|roborock|roomba|пылесос/],
  ["bulb", /bulb|yeelight|ламп|светильник/],
  ["speaker", /speaker|homepod|sonos|echo dot|nest audio|sberboom|yandex ?station|колонк|алиса|станция|капсула/],
  ["router", /router|openwrt|keenetic|mikrotik|cudy|repeater|роутер|маршрутизатор|репитер/],
  ["hub", /smart ?home|home ?assistant|homebridge|zigbee|aqara|shelly|tuya|esphome|esp32|умный дом|датчик|розетк|(?:^| )hub(?: |$)/],
  ["server", /server|diskstation|synology|truenas|qnap|raspberry ?pi|сервер|хранилище|(?:^| )nas(?: |$)/],
  ["laptop", /laptop|notebook|macbook|thinkpad|ideapad|zenbook|chromebook|ноут|макбук/],
  ["desktop", /desktop|imac|mac mini|workstation|компьютер|(?:^| )(?:pc|пк)(?: |$)/],
  ["smartphone", /phone|pixel|galaxy|sm [ags]\d{3}|redmi|poco|oneplus|realme|телефон|смартфон|айфон/],
];

function deviceIcon(client) {
  for (const type of [client.icon, client.type]) {
    if (devicePatterns.some(([kind]) => kind === type)) return type;
  }
  for (const label of [plan.config.aliases?.[client.mac], client.name]) {
    if (!label || label === client.mac) continue;
    const name = label.toLowerCase().replace(/[^a-zа-яё0-9]+/g, " ").trim();
    const hit = devicePatterns.find(([, pattern]) => pattern.test(name));
    if (hit) return hit[0];
  }
  return "monitor-smartphone";
}

function deviceMark(client, size) {
  const type = deviceIcon(client);
  if (!Object.hasOwn(devicePaths, type)) return icon(type, size);
  return `<svg width="${size}" height="${size}" class="icon" aria-hidden="true" viewBox="0 0 24 24"
    fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="${devicePaths[type]}"/></svg>`;
}

function hvClient(c, full) {
  const { blocked, bypass, count, only } = smartSummary(c.mac);
  const state = blocked ? "blocked" : bypass ? "bypass" : count || only ? "custom" : "home";
  const status = blocked ? "Блокировка" : bypass ? "Без VPN" : only ? count ? "VPN · "+count : "Всё напрямую" : count ? hvDifferences(count) : "Как дома";
  const name = deviceName(c.mac);
  const address = c.ip || (name !== c.mac ? c.mac : "Добавлено вручную");
  const mac = esc(c.mac);
  return `<div class="hv-row hv-${state}" ${full ? `data-search="${esc([name, c.name, c.ip, c.mac, c.mac.replaceAll(":", "")].join(" ").toLowerCase())}"` : ""}>
    <a class="hv-client" href="#device/${mac}">
      <span class="hv-glyph">${deviceMark(c, 21)}</span>
      <span class="hv-ident"><strong>${esc(name)}</strong><small>${esc(address)}${c.link ? `<span> · ${esc(c.link)}</span>` : ""}</small></span>
      ${full && network.demo && c.gb != null ? `<span class="hv-data">${size(c.gb * 1e9)}</span>` : ""}
      <span class="hv-state">${status}</span>${icon("chevron-right", 17)}
    </a>
    ${full ? `<button class="hv-settings" aria-label="Настройки устройства ${esc(name)}" data-action="device" data-id="${mac}">${icon("settings", 20)}</button>` : ""}
  </div>`;
}

function hvEmpty() {
  return `<p class="hv-empty">Устройств пока нет. Новые устройства получат настройки дома.</p>`;
}

// Rates are based on two readings of the same counters on the router.
// The time between HTTP replies may include a pause or a delayed response.
let clientRates = new Map();
function validCounters(t) {
  return !!t && [t.at, t.since, t.rxBytes, t.txBytes].every(n=>Number.isSafeInteger(n) && n>=0)
      && t.at>=t.since && t.at<8640000000000000;
}
function nextClientRates(prev, current) {
  const prior = new Map(prev.clients.map(c=>[c.mac,c]));
  const result = new Map();
  for (const {mac, ip, traffic:t} of current.clients) {
    const client=prior.get(mac), last=client?.traffic;
    if (!ip || ip !== client?.ip || !validCounters(t) || !validCounters(last) ||
        t.since !== last.since || t.rxBytes < last.rxBytes || t.txBytes < last.txBytes) continue;
    const ms = t.at-last.at;
    if (ms===0 && t.rxBytes===last.rxBytes && t.txBytes===last.txBytes && clientRates.has(mac)) {
      result.set(mac,clientRates.get(mac));
      continue;
    }
    if (ms < 250 || ms > Math.max(31000,(refreshSeconds * 3 + 1) * 1000)) continue;
    result.set(mac,{down:(t.rxBytes-last.rxBytes)*8000/ms,up:(t.txBytes-last.txBytes)*8000/ms});
  }
  return result;
}
function rateText(bits) {
  if (bits >= 1e9) return number(bits / 1e9,2)+" Гбит/с";
  if (bits >= 1e6) return number(bits / 1e6,2)+" Мбит/с";
  if (bits >= 1000) return number(bits / 1000,1)+" Кбит/с";
  return number(bits,0)+" бит/с";
}
const meterBytes = n=> n < 1000 ? n+" Б" : size(n);
const counterTime = new Intl.DateTimeFormat("ru-RU", {day:"numeric",month:"short",hour:"2-digit",minute:"2-digit"});
function clientMeter() {
  if (network.demo) return;
  const mode=network.clientTraffic;
  let note;
  if (stale) note="Связь с роутером потеряна. Показаны последние данные.";
  else if (network.missingDHCP) note="Список устройств DHCP недоступен.";
  else if (!mode) note="Для статистики устройств обновите пакет iDrug Home на роутере.";
  else if (mode==="unavailable") note="Счётчики устройств на этом роутере недоступны.";
  else if (mode==="partial") note="Роутер видит часть трафика. Показания могут быть ниже фактических.";
  else if (!network.clients.length) note="Нет устройств с адресом от роутера.";
  else note="IPv4 · с начала учёта каждого устройства";
  const rows = knownClients().map(c=>{
    const t=c.traffic;
    const name=deviceName(c.mac);
    const row={id:c.mac,name,ip:c.ip,client:c,search:[name,c.name,c.ip,c.mac,c.mac.replaceAll(":","")].join(" ").toLowerCase()};
    if (!validCounters(t) || mode==="unavailable") return row;
    const rate=stale ? null : clientRates.get(c.mac);
    return {...row,total:meterBytes(t.rxBytes+t.txBytes),rx:meterBytes(t.rxBytes),tx:meterBytes(t.txBytes),
      since:counterTime.format(t.since),down:rate ? rateText(rate.down) : "—",up:rate ? rateText(rate.up) : "—"};
  });
  return {note,rows,measured:mode && mode!=="unavailable"};
}

function meterTable() {
  const m=clientMeter();
  if (!m) return "";
  const query=$("#hv-search")?.value||"";
  return `<section class="hv-usage" aria-label="Устройства">
    <div class="hv-head"><h2>Устройства <span id="hv-found">${m.rows.length}</span></h2>
      <button class="hv-add" aria-label="Добавить устройство" data-action="addDevice">${icon("plus",18)}Добавить</button></div>
    <label class="hv-search">${icon("search",19)}<input id="hv-search" type="search" placeholder="Имя, IP или MAC"
      autocomplete="off" aria-label="Поиск устройства" value="${esc(query)}"></label>
    <p data-measure="note">${esc(m.note)}</p>
    <div class="meter-grid">${m.rows.map((row,i)=>m.measured?`<details class="meter-device" data-search="${esc(row.search)}" data-meter="${esc(row.id)}" ${i>=6?"hidden":""}>
      <summary>
        <span class="hv-glyph">${deviceMark(row.client,21)}</span>
        <span class="hv-usage-values">
          <span class="hv-usage-name"><strong>${esc(row.name)}</strong><b data-measure="total">${esc(row.total||"—")}</b></span>
          <span class="hv-usage-speeds">
            <span aria-label="Загрузка">${icon("arrow-down",15)}<span data-measure="down">${esc(row.down||"—")}</span></span>
            <span aria-label="Отдача">${icon("arrow-up",15)}<span data-measure="up">${esc(row.up||"—")}</span></span>
          </span>
        </span>${icon("chevron-down",18)}
      </summary>
      <div class="meter-detail">
        <span>Получено <b data-measure="rx">${esc(row.rx||"—")}</b></span>
        <span>Отправлено <b data-measure="tx">${esc(row.tx||"—")}</b></span>
        <span data-measure="period">${esc(meterPeriod(row))}</span>
        <a href="#device/${esc(row.id)}">Настроить Smart ${more}</a>
      </div>
    </details>`:hvClient(row.client,true)).join("")}</div>
    <div id="hv-none" hidden>По вашему запросу ничего не найдено</div>
    ${m.measured && m.rows.length>6?`<button class="text-btn" id="meter-more" aria-expanded="false">Показать все (${m.rows.length})</button>`:""}
  </section>`;
}
function meterPeriod(row) {
  if (!row.ip) return row.id+" · Вне сети";
  return row.since ? "С "+row.since+" · "+row.ip : "Ожидаем показания · "+row.ip;
}
function refreshMeter() {
  const root=$(".hv-usage");
  if (!root) return;
  const meter=clientMeter();
  if (!meter) return;
  const replace=(node,key,value)=>{
    const label=node.querySelector('[data-measure="'+key+'"]');
    if (label && label.textContent!==value) label.textContent=value;
  };
  replace(root,"note",meter.note);
  const index=new Map(meter.rows.map(r=>[r.id,r]));
  for (const el of root.querySelectorAll("[data-meter]")) {
    const row=index.get(el.dataset.meter);
    if (!row) continue;
    for (const key of ["total","rx","tx","down","up"]) replace(el,key,row[key]||"—");
    replace(el,"period",meterPeriod(row));
  }
}

function homeView() {
  const clients = knownClients();
  return `<h1 class="hv-title">${esc(plan.config.network?.name || "Домашняя сеть")}</h1>
  <div class="hv-home">
    ${network.demo ? "" : hvPower()}
    ${hvRouter()}
    ${chart()}
    ${network.demo ? hvSmart() : meterTable()}
    ${network.demo ? `<section class="hv-preview">
      <div class="hv-head"><h2>Устройства <span>${clients.length}</span></h2>
        <a href="#devices">Все устройства ${icon("arrow-right", 17)}</a>
      </div>
      ${clients.length ? `<div class="hv-columns">${clients.slice(0, 6).map((c) => hvClient(c, false)).join("")}</div>` : hvEmpty()}
    </section>` : ""}
  </div>`;
}

function clientsView() {
  const clients = knownClients();
  // Keep the search when a fresh network snapshot refreshes this page.
  const query = document.getElementById("hv-search")?.value || "";
  return `<h1 class="hv-title">Устройства</h1>
  <section class="hv-directory">
    <div class="hv-tools">
      <label class="hv-search">${icon("search", 20)}
        <input id="hv-search" type="search" placeholder="Имя, IP или MAC" aria-label="Поиск устройства" value="${esc(query)}" autocomplete="off" spellcheck="false">
      </label>
      <button class="hv-add" aria-label="Добавить устройство" data-action="addDevice">${icon("plus", 19)}Добавить<span> устройство</span></button>
    </div>
    ${clients.length ? `<div class="hv-info">
      <span>Новые устройства наследуют <a href="#services">настройки дома</a></span>
      <span id="hv-found" aria-live="polite"></span>
    </div>
    <div class="hv-results">${clients.map((c) => hvClient(c, true)).join("")}</div>
    <p class="hv-empty" id="hv-none" hidden>По вашему запросу ничего не найдено</p>` : hvEmpty()}
  </section>`;
}

function wireHomeView() {
  const expand=$("#meter-more");
  if (expand) expand.onclick=()=>{
    const opened=expand.getAttribute("aria-expanded")==="true";
    const nodes=document.querySelectorAll("[data-meter]");
    nodes.forEach((node,i)=>node.hidden=opened && i>=6);
    expand.setAttribute("aria-expanded",String(!opened));
    expand.textContent=opened ? "Показать все ("+nodes.length+")" : "Свернуть";
  };
  const input = document.getElementById("hv-search");
  const found = document.getElementById("hv-found");
  if (!input || !found) return;
  const rows = document.querySelectorAll(".hv-results .hv-row, .hv-usage [data-search]");
  function filterClients() {
    const query = input.value.trim().toLowerCase();
    const needle = /^[0-9a-f-]+$/.test(query) ? query.replaceAll("-", ":") : query;
    let count = 0;
    if(expand) expand.hidden=!!query;
    let pos=0;
    for (const row of rows) {
      const shown=!query && expand && expand.getAttribute("aria-expanded")!=="true" ? pos<6 : true;
      pos++;
      row.hidden = !row.dataset.search.includes(query) && !row.dataset.search.includes(needle);
      if (!row.hidden) count++;
      if(!shown) row.hidden=true;
    }
    found.textContent = query ? `${count} из ${rows.length}` : network.demo ? `Всего ${count}` : String(count);
    document.getElementById("hv-none").hidden = count !== 0 || !query;
  }
  input.addEventListener("input", filterClients);
  filterClients();
}
