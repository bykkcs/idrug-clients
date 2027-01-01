"use strict";

const networkOptions = {
  band: [
    ["both", "2,4 и 5 ГГц", "Оба диапазона под одним именем."],
    ["2.4", "2,4 ГГц", "Для старых устройств и умного дома."],
    ["5", "5 ГГц", "Для высокой скорости рядом с роутером."],
  ],
  dns: [
    ["auto", "Автоматически", "Получать адрес от провайдера."],
    ["cloudflare", "Cloudflare"],
    ["quad9", "Quad9"],
    ["custom", "Свой сервер"],
  ],
  onFailure: [
    ["block", "Приостановить доступ", "Не отправлять трафик в обход VPN до восстановления связи."],
    ["direct", "Перейти на прямое подключение", "Разрешить доступ через провайдера без защиты VPN."],
  ],
};

// Do not flash pre-confirmation SSIDs while OpenWrt refreshes its 15-second radio cache.
const confirmedWifi = new WeakMap();
function networkPage() {
  const net = plan.config.network || {};
  const system = network.system || {};
  const recent = confirmedWifi.get(plan);
  const radios = recent?.until > Date.now() ? { ...system.wifi, ...recent.names } : system.wifi;
  const selected = (field, fallback) =>
    networkOptions[field].find(([id]) => id === net[field])?.[1] || fallback;
  const row = (action, symbol, label, value, id = "") => {
    const link = action.startsWith("#");
    const start = link ? `a href="${action}"` : `button data-action="${action}" data-id="${id}"`;
    return `<${start} class="row"><span class="square">${icon(symbol, 22)}</span>
      <span class="description"><strong>${label}</strong>${value ? `<small dir="auto">${esc(value)}</small>` : ""}</span>
      ${more}</${link ? "a" : "button"}>`;
  };
  const group = (title, items) => `<section><h2>${title}</h2><div class="net-items">${items}</div></section>`;
  const home = row("houseName","router","Название дома",net.name || "Домашняя сеть");
  if (network.demo)
    return `<div class="grid net-groups">
    <div>${group(
      "Wi-Fi · Демо",
      row("wifi", "wifi", "Основная сеть", net.ssid || "Задать имя Wi-Fi") +
        row("band", "radio", "Диапазон", selected("band", "Выбрать частоту")) +
        row("guest", "monitor-smartphone", "Гостевая сеть", net.guest || "Не добавлена"),
    )}</div>
    <div>${group(
      "Интернет · Демо",
      row("failure", "shield-check", "Если VPN недоступен", selected("onFailure", "Выбрать действие")) +
        row(
          "dns",
          "globe",
          "DNS-сервер",
          net.dns === "custom" ? net.customDNS : selected("dns", "Выбрать сервер"),
        ),
    )}
      ${group("Домашняя сеть", home)}</div></div>`;

  if (!onlinePanel)
    return (
      group("Домашняя сеть", home) + "<p>Для управления Wi-Fi откройте защищённую HTTPS-панель роутера.</p>"
    );
  const band = (key, title) => {
    const security = radios?.["security" + key],
      channel = radios?.["channel" + key];
    const value =
      radios?.["enabled" + key] === false
        ? "Сеть выключена"
        : radios?.["ssid" + key] || "Прочитать с роутера";
    return group(
      title,
      row("routerWifi", "wifi", "Имя сети", value, "ssid" + key) +
        row(
          "routerWifi",
          "shield-check",
          "Пароль и защита",
          [security || "Проверить защиту", channel && "Канал " + channel].filter(Boolean).join(" · "),
          "password" + key,
        ) + row("routerWifi","radio","Канал, ширина и мощность", "Видимость сети и изоляция клиентов","radio"+key),
    );
  };
  const known = radios?.ssid24 && radios?.ssid5,
    shared = known && radios.ssid24 === radios.ssid5;
  const detail = (title, value, id = "") =>
    value ? `<div><dt>${title}</dt><dd${id ? ` id="${id}"` : ""}>${esc(value)}</dd></div>` : "";
  return `<div class="grid net-groups">
    <div>${group(
      "Домашний Wi-Fi",
      row(
        "routerWifi",
        "radio",
        !known ? "Диапазоны Wi-Fi" : shared ? "Разделить сети" : "Объединить сети",
        !known
          ? "Проверить настройки на роутере"
          : shared
            ? "Сейчас одно имя для обеих частот"
            : "Задать одно имя для 2,4 и 5 ГГц",
        "bands",
      ),
    )}
      ${band("24", "Wi-Fi · 2,4 ГГц")}${band("5", "Wi-Fi · 5 ГГц")}</div>
    <div>${group("Домашняя сеть", home)}
      <section><h2>Роутер</h2><dl class="net-data">
        ${detail("Модель", system.model)}${detail("Адрес", location.hostname)}${detail("Прошивка", system.release)}
        ${detail("Получено", network.missingWAN ? "—" : size(network.rxBytes), "rx")}
        ${detail("Отправлено", network.missingWAN ? "—" : size(network.txBytes), "tx")}
      </dl></section>
    </div></div>`;
}

// This path is only for the browser signed in with the owner's key.
// Native clients have a separate editor for the same versioned API.
async function routerWifi(setting) {
  if (
    !onlinePanel ||
    network.demo ||
    dialog.open ||
    !["bands", "ssid24", "ssid5", "password24", "password5","radio24","radio5"].includes(setting)
  )
    return;
  const access = "Войдите в панель по ключу владельца. Сеанс по паролю не разрешает менять Wi-Fi.";
  const fallback =
    "Проверьте обе основные сети в LuCI → Сеть → Беспроводная сеть. Сохраните изменения и включите обе частоты.";
  const message = (title, text) => modal(title, `<p>${esc(text)}</p>`);
  message("Настройки Wi-Fi", "Читаем настройки с роутера…");
  const loading = $("#modal form");
  const visible = (form) => form.isConnected && dialog.open && network && page === "network";
  let info;
  try {
    info = await request("/api/v1/wifi");
  } catch (e) {
    if (visible(loading))
      message(
        "Wi-Fi недоступен",
        e.status === 403
          ? access
          : e.status === 409 || e.status === 503
            ? fallback
            : "Проверьте связь с роутером и версию панели в iDrug Home.",
      );
    return;
  }
  if (!visible(loading)) return;
  if (!info.editable || !info.enabled24 || !info.enabled5 || !/^[a-f0-9]{64}$/i.test(info.revision))
    return message("Настройки только для просмотра", fallback);

  const bands = setting === "bands",
    password = setting.startsWith("password");
  const shared = info.ssid24 === info.ssid5;
  const both = bands || shared,
    merge = bands && !shared;
  const key = setting.endsWith("24") ? "24" : "5";
  const stop = new AbortController();
  if(setting.startsWith("radio")) {
    dialog.addEventListener("close",()=>stop.abort(),{once:true});
    return radioForm();
  }
  const security = info["security" + key];
  const canChange = both ? info.canPassword24 && info.canPassword5 : info["canPassword" + key];
  if (password && !canChange)
    return message(
      "Пароль недоступен",
      "Для этой защиты нельзя изменить пароль в iDrug Home. Настройте защиту в LuCI → Сеть → Беспроводная сеть.",
    );
  if ((merge || (!bands && shared)) && info.security24 !== info.security5)
    return message(
      "Проверьте защиту Wi-Fi",
      "Для общего имени обеим сетям нужна одинаковая защита. Параметры защиты можно изменить в LuCI → Сеть → Беспроводная сеть.",
    );
  const title = bands
    ? merge
      ? "Объединить сети"
      : "Разделить сети"
    : password
      ? "Пароль и защита"
      : "Имя сети";
  const field = (id, label) => `<label class="field">${label}
    <input type="text" name="ssid${id}" value="${esc(info["ssid" + id])}" required
      autocomplete="off" autocapitalize="off" spellcheck="false"></label>`;
  const names = bands
    ? merge
      ? field("24", "Общее имя сети")
      : field("24", "Имя сети 2,4 ГГц") + field("5", "Имя сети 5 ГГц")
    : password
      ? ""
      : field(key, "Имя Wi-Fi");
  const secret =
    password || (merge && canChange)
      ? `<label class="field">${password ? "Новый пароль" : "Новый общий пароль, если нужен"}
    <input name="wifiPassword" type="password" autocomplete="new-password" spellcheck="false" ${password ? "required" : ""}></label>
    <small>8–63 символа ASCII. ${merge ? "Если пароли сейчас разные, задайте новый общий пароль." : "Прежний пароль не отображается."}</small>`
      : "";
  const securities=(info["radio"+key]?.securities||[]).filter(v=>!both || (info.radio24?.securities?.includes(v) && info.radio5?.securities?.includes(v)));
  const protection=password && securities.length ? `<label class="field">Защита<select name="security">
    ${[...new Set([security,...securities])].map(v=>`<option value="${esc(v)}">${esc(v)}</option>`).join("")}</select></label>`
    : `<small>Защита · ${esc(security)}</small>`;
  const caption = bands
    ? merge
      ? "Оба диапазона будут использовать одно имя и пароль."
      : "Укажите разные имена для ручного выбора частоты."
    : shared
      ? "Изменение коснётся обеих частот. Для отдельных настроек сначала разделите сети."
      : "Изменение коснётся только сети " + (key === "24" ? "2,4" : "5") + " ГГц.";
  modal(
    title,
    `<p>${caption}</p>${protection}${names}${secret}`,
    (data) => {
      const next = { revision: info.revision, ssid24: info.ssid24, ssid5: info.ssid5 };
      if (!password) {
        if (both && !(bands && shared)) next.ssid24 = next.ssid5 = data.get(merge ? "ssid24" : "ssid" + key);
        else for (const id of ["ssid24", "ssid5"]) if (data.has(id)) next[id] = data.get(id);
        for (const value of [next.ssid24, next.ssid5])
          if (
            !value ||
            value !== value.trim() ||
            new TextEncoder().encode(value).length > 32 ||
            !/^[ \p{L}\p{M}\p{N}\p{P}\p{S}]+$/u.test(value) ||
            value.includes("\ufffd")
          )
            throw new Error(
              "Имя должно занимать 1–32 байта в UTF-8. Уберите пробелы по краям и служебные символы.",
            );
        if (next.ssid24 === next.ssid5 && (bands ? shared : !shared))
          throw new Error(
            bands ? "Задайте разные имена сетей." : "Для общего имени выберите «Объединить сети».",
          );
      }
      const value = data.get("wifiPassword");
      if (password || value) {
        if (!/^[ -~]{8,63}$/.test(value || "")) throw new Error("Введите 8–63 символа ASCII.");
        if (both || key === "24") next.password24 = value;
        if (both || key === "5") next.password5 = value;
      }
      if (!value && next.ssid24 === info.ssid24 && next.ssid5 === info.ssid5)
        throw new Error("Настройки не изменились.");
      const selected=data.get("security");
      if (password && selected && selected!==security) {
        if(!securities.includes(selected))throw Error("Выберите доступную защиту.");
        if(both || key==="24")next.security24=selected;
        if(both || key==="5")next.security5=selected;
      }
      clearPassword();
      review(next);
    },
    "Посмотреть изменения",
  );
  const form = $("#modal form");
  form.autocomplete = "off";
  const input = form.querySelector('input[type="password"]');
  const clearPassword = () => {
    if (input) input.value = "";
  };
  dialog.addEventListener(
    "close",
    () => {
      clearPassword();
      stop.abort();
    },
    { once: true },
  );
  document.addEventListener(
    "visibilitychange",
    () => {
      if (document.hidden) clearPassword();
    },
    { signal: stop.signal },
  );

  function radioForm() {
    const radio=info["radio"+key];
    if (!radio?.modes || !Array.isArray(radio.powers)) {
      message("Настройки радио недоступны", "Проверьте поддержку iwinfo и версию пакета iDrug Home на роутере.");
      return;
    }
    const label=key==="24"?"2,4 ГГц":"5 ГГц";
    const channel=v=>v==="auto"?"Авто":v;
    const power=v=>v==="auto"?"Авто":v+" дБм";
    const mode=v=>({HT:"Wi-Fi 4",VHT:"Wi-Fi 5",HE:"Wi-Fi 6"}[v.replace(/\d/g,"")]||v)+" · "+v.replace(/\D/g,"")+" МГц";
    const options=(all,active,show)=>all.map(v=>`<option value="${esc(v)}" ${v===active?"selected":""}>${esc(show(v))}</option>`).join("");
    const select=(title,name,values)=>`<label class="field">${title}<select name="${name}">${values}</select></label>`;
    const toggle=(title,name)=>`<label class="radio-toggle">${title}<input type="checkbox" name="${name}" ${radio[name]?"checked":""}></label>`;
    const channels=Object.keys(radio.modes).sort((a,b)=>(Number(a)||0)-(Number(b)||0));
    const withCurrent=(all,current)=>[...new Set([current,...all])];
    const currentModes=withCurrent(radio.modes[radio.channel]||[],radio.mode);
    modal("Радиомодуль · "+label,`
      <small>Сейчас · канал ${esc(radio.actualChannel)} · ${esc(mode(radio.actualMode))} · ${esc(power(radio.actualPower))}</small>
      ${select("Канал","channel",options(withCurrent(channels,radio.channel),radio.channel,channel))}
      ${select("Стандарт и ширина","mode",options(currentModes,radio.mode,mode))}
      ${select("Мощность передатчика","power",options(withCurrent(radio.powers,radio.power),radio.power,power))}
      ${toggle("Скрыть имя сети","hidden")}
      ${toggle("Изоляция клиентов точки доступа","isolate")}`,data=>{
        const next={revision:info.revision,ssid24:info.ssid24,ssid5:info.ssid5};
        const changes=[];
        for (const [k,name,show] of [["channel","Канал",channel],["mode","Стандарт",mode],["power","Мощность",power]]) {
          const value=data.get(k);
          if(value!==radio[k]) { next[k+key]=value; changes.push(name+" · "+show(value)); }
        }
        for (const [k,name] of [["hidden","Скрыть имя сети"],["isolate","Изоляция"]]) {
          if(data.has(k)!==radio[k]) {
            next[k+key]=data.has(k)?"1":"0";
            changes.push(name+" · "+(data.has(k)?"да":"нет"));
          }
        }
        if(!changes.length)throw Error("Настройки не изменились.");
        review(next,[label,...changes]);
      },"Посмотреть изменения");
    const form=$("#modal form");
    const width=form.elements.mode;
    form.elements.channel.onchange=e=>{
      const all=e.target.value===radio.channel?currentModes:radio.modes[e.target.value];
      width.innerHTML=options(all,all.includes(width.value)?width.value:all[0],mode);
    };
  }

  function review(next,changes=[]) {
    const line = (id, title) =>
      `<div><dt>${title}</dt><dd>${esc(next["ssid" + id])}${next["security"+id]?" · "+esc(next["security"+id]):""}${next["password" + id] ? "<br>Новый пароль" : ""}</dd></div>`;
    modal(
      "Изменить Wi-Fi?",
      `<dl class="net-data">${line("24", "2,4 ГГц")}${line("5", "5 ГГц")}</dl>
      ${changes.length?`<p>${changes.map(esc).join("<br>")}</p>`:""}
      <p>Обе сети перезапустятся. Подключитесь снова и подтвердите изменения за 2 минуты. Иначе роутер вернёт прежние настройки.</p>`,
      async () => {
        if (stale) throw new Error("Нет связи с роутером. Дождитесь восстановления связи.");
        const applying = request("/api/v1/wifi/apply", "POST", next);
        forget();
        let receipt;
        try {
          receipt = await applying;
        } catch (e) {
          if (visible(reviewForm))
            message(
              "Проверьте Wi-Fi",
              e.status === 403
                ? access
                : e.status === 400
                  ? "Проверьте совместимость каналов и ширины. Для общего имени нужны одинаковые защита и пароль."
                  : e.status === 409
                    ? "Настройки изменились. Откройте их заново."
                    : "Связь прервалась. Если роутер начал менять Wi-Fi, через 2 минуты вернутся прежние настройки.",
            );
          return;
        }
        if (!visible(reviewForm)) return;
        if (
          !/^[a-f0-9]{64}$/i.test(receipt.token) ||
          !Number.isInteger(receipt.seconds) ||
          receipt.seconds < 1 ||
          receipt.seconds > 120
        )
          return message("Нет подтверждения", "Через 2 минуты роутер вернёт прежние настройки.");
        confirmWifi(receipt, { ssid24: next.ssid24, ssid5: next.ssid5 });
      },
      "Применить на роутере",
    );
    const reviewForm = $("#modal form");
    const forget = () => {
      delete next.password24;
      delete next.password5;
    };
    dialog.addEventListener("close", forget, { once: true });
    document.addEventListener(
      "visibilitychange",
      () => {
        if (document.hidden && (next.password24 || next.password5)) {
          forget();
          dialog.close();
        }
      },
      { signal: stop.signal },
    );
  }

  function confirmWifi(receipt, names) {
    const started = Date.now(),
      limit = started + receipt.seconds * 1000;
    modal(
      "Подключитесь к Wi-Fi",
      `<p>Подключитесь к новой сети и вернитесь в эту вкладку.</p>
      <p id="wifi-left"></p><small>Без подтверждения роутер вернёт прежние настройки. Не закрывайте окно.</small>`,
      async () => {
        if (Date.now() < started + 8000 || Date.now() >= limit) return;
        try {
          const answer = await request("/api/v1/wifi/confirm", "POST", { token: receipt.token });
          if (!answer.ok) throw new Error();
        } catch (e) {
          if (!visible(check)) return;
          if (e.status === 410) return expired();
          if (e.status === 403) return message("Подтверждение недоступно", access);
          throw new Error(
            e.status === 425
              ? "Wi-Fi ещё запускается. Повторите через несколько секунд."
              : "Не удалось подтвердить связь. Подключитесь к сети роутера и повторите.",
          );
        }
        if (!visible(check)) return;
        confirmedWifi.set(plan, { names, until: Date.now() + 15000 });
        dialog.close();
        render();
        toast("Настройки Wi-Fi сохранены");
        tick();
      },
      "Подтвердить подключение",
    );
    const check = $("#modal form");
    function expired() {
      message(
        "Время истекло",
        "Роутер вернёт прежние настройки. Проверьте подключение и откройте Wi-Fi заново.",
      );
    }
    function update() {
      if (!visible(check)) return;
      const left = Math.ceil((limit - Date.now()) / 1000);
      if (left <= 0 && check.ariaBusy !== "true") return expired();
      const wait = Date.now() < started + 8000;
      check.querySelector(".submit").disabled = wait || check.ariaBusy === "true";
      $("#wifi-left").textContent =
        (wait ? "Перезапуск Wi-Fi" : "До возврата настроек") + " · " + Math.max(0, left) + " с";
      setTimeout(update, 500);
    }
    dialog.addEventListener(
      "close",
      () => {
        receipt.token = "";
      },
      { once: true },
    );
    update();
  }
}

const networkActions = (() => {
  const current = (field) => plan.config.network?.[field] || "";
  const submit = "Сохранить";

  function update(fields) {
    const next = structuredClone(plan.config);
    const net = next.network || {};
    for (const [field, value] of Object.entries(fields)) {
      if (value) net[field] = value;
      else delete net[field];
    }
    if (Object.keys(net).length) next.network = net;
    else delete next.network;
    validateConfig(next, catalog);
    return save(next);
  }
  function options(field, title) {
    const items = [...networkOptions[field], ["", "Не задавать"]];
    return `<fieldset class="choices net-options"><legend>${title}</legend>
      ${items
        .map(
          ([id, text, hint]) => `<label>
      <input type="radio" name="${field}" value="${id}" ${current(field) === id ? "checked" : ""}>
      <span><strong>${text}</strong>${hint ? `<small>${hint}</small>` : ""}</span><i></i>
      </label>`,
        )
        .join("")}</fieldset>`;
  }

  function editSSID(guest) {
    const field = guest ? "guest" : "ssid";
    const toggle = guest
      ? `<label class="net-switch">
      Включить гостевую сеть<input type="checkbox" role="switch" name="guestEnabled" ${current(field) ? "checked" : ""}>
    </label>`
      : "";
    modal(
      guest ? "Гостевая сеть" : "Основная сеть",
      `
      ${toggle}
      <div id="net-ssid">
        <label class="field">Имя Wi-Fi (SSID)
          <input type="text" name="${field}" autocomplete="off" autocapitalize="off" spellcheck="false"
            placeholder="${guest ? "Гости" : "Мой Wi-Fi"}" value="${esc(current(field))}"
            aria-describedby="net-counter" ${guest ? "required" : ""}>
        </label>
        <div class="net-size"><small>Буква «я» занимает 2 байта.</small><output id="net-counter"></output></div>
      </div>
      <p class="note">${guest ? "Для гостей нужно отдельное имя сети. " : ""}Пароль не сохраняется.</p>`,
      (data) => {
        const value = data.get(field)?.trim();
        if (guest && data.has("guestEnabled") && !value) throw new Error("Укажите имя гостевой сети.");
        return update({ [field]: value });
      },
      submit,
    );
    const input = $("#net-ssid input");
    const refresh = () => {
      const enabled = !guest || $("dialog [name=guestEnabled]").checked;
      $("#net-ssid").hidden = input.disabled = !enabled;
      const used = new TextEncoder().encode(input.value.trim()).length;
      const counter = $("#net-counter");
      counter.textContent = used + " / 32 байт";
      counter.classList.toggle("net-over", used > 32);
    };
    if (guest) $("dialog [name=guestEnabled]").onchange = refresh;
    input.oninput = refresh;
    refresh();
  }

  return {
    routerWifi,
    houseName() {
      modal(
        "Название дома",
        `<label class="field">Название в iDrug Home
        <input type="text" autocomplete="off" name="name" value="${esc(current("name"))}" placeholder="Например, Дача">
      </label><small class="note">До 40 символов. Название дома и имя Wi-Fi задаются отдельно.</small>`,
        (data) => update({ name: data.get("name").trim() }),
        submit,
      );
    },
    wifi: () => editSSID(false),
    guest: () => editSSID(true),
    band() {
      modal(
        "Диапазон Wi-Fi",
        options("band", "Частота"),
        (data) => update({ band: data.get("band") }),
        submit,
      );
    },
    failure() {
      modal(
        "Если VPN недоступен",
        options("onFailure", "Для трафика, направленного через VPN"),
        (data) => update({ onFailure: data.get("onFailure") }),
        submit,
      );
    },
    dns() {
      modal(
        "DNS-сервер",
        `${options("dns", "Кто обрабатывает запросы доменных имён")}
       <label class="field" id="net-dns">IPv4-адрес
        <input type="text" autocomplete="off" name="customDNS" inputmode="url" spellcheck="false" required
          placeholder="192.168.1.2" value="${esc(current("customDNS"))}">
       </label>`,
        (data) => update({ dns: data.get("dns"), customDNS: data.get("customDNS")?.trim() }),
        submit,
      );
      const refresh = () => {
        const custom = $("dialog [name=dns]:checked").value === "custom";
        $("#net-dns").hidden = $("#net-dns input").disabled = !custom;
      };
      $("dialog .net-options").onchange = refresh;
      refresh();
    },
  };
})();
