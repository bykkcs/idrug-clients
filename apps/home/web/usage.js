"use strict";

// Historical examples only. Editing a plan cannot change traffic already used.
function usageSample(client) {
  if (!network.demo || client.gb == null) return null;
  const total = Math.round(client.gb * 1000);
  const vpn = Math.min(total, {
    "02:1D:00:00:00:12": 7540,
    "02:1D:00:00:00:23": 7710,
    "02:1D:00:00:00:15": 1450,
    "02:1D:00:00:00:17": 480,
  }[client.mac] || 0);
  return { total, vpn, direct: total - vpn };
}

function usageAmount(mb) {
  return mb >= 1000 ? number(mb / 1000, 3) + " ГБ" : number(mb, 0) + " МБ";
}

function usageSplit({ total, vpn, direct }) {
  return `<span class="usage-bar" aria-hidden="true"><i style="width:${total ? (100 * vpn) / total : 0}%"></i></span>
    <span class="usage-split">
      <span>VPN <b data-mb="${vpn}">${usageAmount(vpn)}</b></span>
      <span>Напрямую <b data-mb="${direct}">${usageAmount(direct)}</b></span>
    </span>`;
}

function usageStatus(limits) {
  if (!limits) return "";
  return ["vpn", "direct"].map((kind) => {
    const mb = limits[kind + "MB"], speed = limits[kind + "Mbps"];
    if (!mb && !speed) return "";
    const parts = [mb && usageAmount(mb) + " в день", speed && number(speed) + " Мбит/с"];
    return `<small class="usage-cap">${kind === "vpn" ? "VPN" : "Напрямую"} · ${parts.filter(Boolean).join(" · ")}</small>`;
  }).join("");
}

function usagePage() {
  const clients = knownClients().map((c) => ({ client: c, usage: usageSample(c) }));
  const day = { total: 0, vpn: 0, direct: 0 };
  if (network.demo) {
    for (const { usage } of clients) {
      if (!usage) continue;
      day.total += usage.total;
      day.vpn += usage.vpn;
      day.direct += usage.direct;
    }
    clients.sort((a, b) => (b.usage?.total || 0) - (a.usage?.total || 0));
  }
  const traffic = plan.config.traffic;
  const counter = (n) => network.missingWAN ? "—" : size(n);
  const rows = clients.map(({ client, usage }) => {
    const { mac } = client;
    const limits = usageStatus(traffic?.limits?.[mac]);
    return `<button class="row usage-client" data-action="usageLimits" data-id="${esc(mac)}">
      <span class="square">${deviceMark(client, 20)}</span>
      <span class="usage-info">
        <span class="usage-name"><strong>${esc(deviceName(mac))}</strong>
          ${usage ? `<b data-total-mb="${usage.total}">${usageAmount(usage.total)}</b>` : ""}</span>
        ${usage ? usageSplit(usage) : `<small>${esc(client.ip || "Нет в сети")}${limits ? "" : " · Без лимитов"}</small>`}
        ${limits}
      </span>${more}</button>`;
  }).join("");
  return `<div class="grid traffic-grid">
    <section class="card usage-summary">
      ${network.demo ? `<h2>Сегодня · Демо</h2>
        <strong data-total-mb="${day.total}">${usageAmount(day.total)}</strong>${usageSplit(day)}`
        : `<h2>Счётчики WAN · ${esc(network.iface)}</h2>`}
      <div class="usage-flow">
        <span>Получено<strong id="rx">${counter(network.rxBytes)}</strong></span>
        <span>Отправлено<strong id="tx">${counter(network.txBytes)}</strong></span>
      </div>
      ${network.demo ? "" : `<p>С последнего сброса счётчиков WAN. ${network.clientTraffic && network.clientTraffic !== "unavailable" ? '<a href="#home">Трафик по устройствам — на Обзоре</a>' : 'По устройствам данных нет.'}</p>`}
    </section>
    ${chart()}
  </div>
  <section class="card usage-policy">
    <div><h2 id="torrent-label">Блокировать торренты</h2>
      <p id="usage-notice">Для всего дома. Блокировка и лимиты сохраняются в плане. ${network.demo ? "В демо трафик не фильтруется." : "Роутер пока их не применяет."}</p>
    </div>
    <button class="vpn-toggle" role="switch" aria-checked="${!traffic?.allowTorrents}" data-action="torrentBlock"
      aria-labelledby="torrent-label" aria-describedby="usage-notice"><span>${icon("check", 15)}</span></button>
  </section>
  <section class="card breakdown">
    <div class="card-head"><h2>${network.demo ? "По устройствам" : "Лимиты устройств"}</h2></div>
    <p class="usage-help">Выберите устройство, чтобы задать дневной объём и скорость.</p>
    <div class="rows">${rows || '<p class="empty">Добавьте устройство в разделе «Устройства».</p>'}</div>
  </section>`;
}

function usageConfig(traffic) {
  const next = { ...plan.config };
  if (!traffic.allowTorrents) delete traffic.allowTorrents;
  if (!Object.keys(traffic.limits || {}).length) delete traffic.limits;
  if (Object.keys(traffic).length) next.traffic = traffic;
  else delete next.traffic;
  return next;
}

function usageLimits(mac) {
  if (!knownClients().some((c) => c.mac === mac)) return;
  const opened = plan;
  const current = opened.config.traffic?.limits?.[mac] || {};
  function fields(kind, name) {
    const mb = current[kind + "MB"] || 0;
    const gb = !mb || mb >= 1000;
    return `<fieldset>
      <legend>${icon(kind === "vpn" ? "shield-check" : "globe", 18)}${name}</legend>
      <div class="usage-fields">
        <div>
          <label for="${kind}-quota">Объём в день</label>
          <div class="usage-value">
            <input id="${kind}-quota" name="${kind}MB" inputmode="decimal" type="text" autocomplete="off"
              aria-label="${name}, объём в день" value="${gb ? mb / 1000 : mb}" maxlength="14">
            <select name="${kind}Unit" aria-label="${name}, единица объёма">
              <option value="MB">МБ</option><option value="GB" ${gb ? "selected" : ""}>ГБ</option>
            </select>
          </div>
        </div>
        <label>Скорость, Мбит/с
          <input name="${kind}Mbps" inputmode="numeric" type="text" autocomplete="off"
            aria-label="${name}, скорость в Мбит/с" value="${current[kind + "Mbps"] || 0}" maxlength="10">
        </label>
      </div>
    </fieldset>`;
  }
  modal(deviceName(mac), `<div class="usage-editor">
    <p>Лимиты только для этого устройства. Ноль означает без ограничений.</p>
    ${fields("vpn", "Через VPN")}${fields("direct", "Напрямую")}
    <small>1 ГБ = 1 000 МБ. Лимиты сохранятся в плане. Пока они не влияют на трафик.</small>
  </div>`, (data) => {
    if (opened !== plan) throw new Error("Настройки изменились. Откройте лимиты заново.");
    const traffic = { ...opened.config.traffic };
    const limits = { ...traffic.limits };
    const values = {};
    for (const kind of ["vpn", "direct"]) {
      const via = kind === "vpn" ? "Для VPN" : "Для прямого подключения";
      const quota = data.get(kind + "MB").trim();
      const gb = data.get(kind + "Unit") === "GB";
      const valid = gb ? /^\d+([.,]\d{1,3})?$/.test(quota) : /^\d+$/.test(quota);
      const mb = Math.round(Number(quota.replace(",", ".")) * (gb ? 1000 : 1));
      if (!valid || mb > 10000000)
        throw new Error(via + (gb ? " укажите от 0 до 10 000 ГБ, до трёх знаков после запятой." : " укажите целое число от 0 до 10 000 000 МБ."));
      const speed = data.get(kind + "Mbps").trim();
      if (!/^\d+$/.test(speed) || Number(speed) > 10000)
        throw new Error(via + " укажите целую скорость от 0 до 10 000 Мбит/с.");
      if (mb) values[kind + "MB"] = mb;
      if (Number(speed)) values[kind + "Mbps"] = Number(speed);
    }
    if (Object.keys(values).length) limits[mac] = values;
    else delete limits[mac];
    if (Object.keys(limits).length > 256) throw new Error("Лимиты можно настроить для 256 устройств.");
    return save(usageConfig({ ...traffic, limits }), "Лимиты сохранены в плане");
  });
}

const usageActions = {
  usageLimits,
  torrentBlock() {
    const traffic = { ...plan.config.traffic };
    traffic.allowTorrents = !traffic.allowTorrents;
    return dashboardCommit(usageConfig(traffic), "Настройка торрентов сохранена в плане", "[data-action=torrentBlock]");
  },
};
