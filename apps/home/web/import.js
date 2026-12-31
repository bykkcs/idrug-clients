"use strict";

const checkImportSize = (rawText, maxKiB = 128) => {
  // Count UTF-8 bytes without allocating a second copy of the input.
  let bytes = 0;
  for (const char of rawText) {
    const code = char.codePointAt(0);
    bytes += code < 128 ? 1 : code < 2048 ? 2 : code < 65536 ? 3 : 4;
    if (bytes > maxKiB * 1024) throw new Error(`Список слишком большой. Ограничение — ${maxKiB} КиБ.`);
  }
};

const readSiteList = async (file, previous, maxKiB) => {
  if (!/\.txt$/i.test(file.name)) throw new Error("Выберите файл .txt в кодировке UTF-8.");
  if (file.size > 128 * 1024) throw new Error("Файл слишком большой. Ограничение — 128 КиБ.");
  let text;
  try {
    text = new TextDecoder("utf-8", { fatal: true }).decode(await file.arrayBuffer());
  } catch {
    throw new Error("Не удалось прочитать файл. Сохраните его как текст в кодировке UTF-8.");
  }
  if (text.includes("\0")) throw new Error("Нужен обычный текстовый файл в кодировке UTF-8.");
  if (!text.trim()) throw new Error("Файл пуст. Выберите список сайтов.");
  const combined = previous ? previous + "\n" + text : text;
  checkImportSize(combined, maxKiB);
  return combined;
};

const forEachSite = (rawText, normalizeDomain, visit) => {
  let count = 0;
  for (const [lineIndex, line] of rawText.split(/\r\n?|\n/).entries()) {
    const content = line.split("#", 1)[0];
    for (const [column, item] of content.split(",").entries()) {
      const text = item.trim();
      if (!text) continue;
      count++;
      let domain;
      try {
        domain = normalizeDomain(text);
      } catch {
        throw new Error(`Строка ${lineIndex + 1}, элемент ${column + 1}. Проверьте адрес сайта или ссылку.`);
      }
      visit(domain);
    }
  }
  return count;
};

function prepareImport(existingRules, rawText, device, route, normalizeDomain, preview = false) {
  checkImportSize(rawText);
  // Index reversed labels once, so a later parent can cover an earlier child
  // without comparing every pair of domains or changing the input order.
  const root = { children: new Map() };
  function nodeFor(domain) {
    let node = root;
    for (const label of domain.split(".").reverse()) {
      if (!node.children.has(label)) {
        node.children.set(label, { parent: node, children: new Map() });
      }
      node = node.children.get(label);
    }
    return node;
  }
  for (const rule of existingRules) {
    if (rule.device === device) nodeFor(rule.domain).route = rule.route;
  }

  const candidates = [];
  const conflicts = [];
  const count = forEachSite(rawText, normalizeDomain, (domain) => {
    const node = nodeFor(domain);
    if (node.route && node.route !== route) {
      if (!preview)
        throw new Error(`Для домена ${domain} уже задан другой маршрут. Измените существующее правило.`);
      if (!node.conflict) conflicts.push(domain);
      node.conflict = true;
    }
    if (!node.route) {
      node.route = route;
      candidates.push({ domain, node });
    }
  });

  const added = [];
  for (const { domain, node } of candidates) {
    // An intervening exception can override a more distant matching parent.
    let parent = node.parent;
    while (parent && !parent.route) parent = parent.parent;
    if (parent?.route !== route) added.push({ domain, device, route });
  }
  if (existingRules.length + added.length > 512) {
    throw new Error("После импорта будет больше 512 правил для доменов. Сократите список.");
  }
  const skipped = count - added.length - conflicts.length;
  return preview ? { added, skipped, conflicts } : { added, skipped };
}

const siteListFields = (value = "") => `
  <div class="site-import-head">
    <label for="import-list">Сайты или ссылки</label>
    <button type="button" class="text-btn" id="import-open">${icon("list-plus", 18)}Из файла .txt</button>
    <input hidden type="file" id="import-file" accept=".txt,text/plain">
  </div>
  <textarea name="list" id="import-list" rows="4" placeholder="example.com&#10;https://video.example.org/watch"
    aria-describedby="import-format" spellcheck="false" autocapitalize="off" autocomplete="off">${esc(value)}</textarea>
  <small id="import-format">По одному адресу в строке или через запятую. Сохраняются только домены. Поддомены тоже учитываются.</small>`;

const summarizeSites = (items, limit = 3) =>
  items
    .slice(0, limit)
    .map((item) => esc(item.domain ?? item))
    .join(", ") + (items.length > limit ? " и ещё " + (items.length - limit) : "");

const bindSiteList = (form, preview, maxKiB) => {
  const list = form.elements.list;
  const error = $("#error");
  const picker = $("#import-file");
  const open = $("#import-open");
  const submit = form.querySelector(".submit");
  function update() {
    error.hidden = true;
    preview();
  }
  form.oninput = (event) => {
    if (event.target !== picker) update();
  };
  open.onclick = () => picker.click();
  picker.onchange = async () => {
    const file = picker.files[0];
    if (!file || list.readOnly) return;
    picker.value = "";
    list.readOnly = open.disabled = submit.disabled = true;
    try {
      const text = await readSiteList(file, list.value, maxKiB);
      if (!form.isConnected || !dialog.open) return;
      list.value = text;
      update();
    } catch (e) {
      error.textContent = e.message;
      error.hidden = false;
    } finally {
      list.readOnly = open.disabled = submit.disabled = false;
    }
  };
  preview();
};

function importList() {
  const opened = plan;
  const config = opened.config;
  const initial = ["direct", "block", "smart"].includes(filter) ? filter : "vpn";
  const options = ["vpn", "direct", "smart", "block"]
    .map((key) => `<option value="${key}" ${key === initial ? "selected" : ""}>${routes[key][0]}</option>`)
    .join("");
  modal(
    "Добавить отдельные сайты",
    `<div class="site-import">
      ${siteListFields()}
      <div class="site-import-options">
        ${selectDevice(siteDevice || "*", true, "Для кого")}
        <label class="field">Маршрут
          <select name="route">${options}</select>
        </label>
      </div>
      <div id="import-preview" aria-live="polite" aria-atomic="true"></div>
    </div>`,
    (data) => {
      if (form.elements.list.readOnly) throw new Error("Дождитесь загрузки файла.");
      if (plan !== opened) throw new Error("Правила изменились. Откройте список заново.");
      const { added } = prepareImport(
        config.rules,
        data.get("list"),
        data.get("device"),
        data.get("route"),
        siteDomain,
      );
      if (!added.length) throw new Error("Нет новых сайтов. Введите адреса или выберите другой файл.");
      const next = { ...config, rules: [...added, ...config.rules] };
      return saveSitePlan(next, "Добавлено правил · " + added.length, added[0]);
    },
    "Добавить сайты",
  );

  const form = $("#modal form");
  const { list, device, route } = form.elements;
  const output = $("#import-preview");
  const submit = form.querySelector(".submit");

  function preview() {
    const target = deviceName(device.value);
    const label = routes[route.value][0];
    const heading = `<strong>${esc(target)} · ${esc(label)}</strong>`;
    submit.textContent = "Добавить сайты";
    if (!list.value.trim()) {
      output.innerHTML =
        heading + `<small>Свободно правил · ${512 - config.rules.length} из 512. TXT до 128 КиБ.</small>`;
      return;
    }
    try {
      const { added, skipped, conflicts } = prepareImport(
        config.rules,
        list.value,
        device.value,
        route.value,
        siteDomain,
        true,
      );
      const examples = added.length ? `<div>${summarizeSites(added)}</div>` : "";
      const conflict = conflicts.length
        ? `<p class="danger">Другой маршрут · ${conflicts.length}<br>${summarizeSites(conflicts)}. Уберите эти адреса или измените их правила.</p>`
        : "";
      output.innerHTML =
        heading +
        `<small>Новых правил · ${added.length} &nbsp; Уже учтено · ${skipped}</small>` +
        examples +
        conflict +
        vpnConflictHint(
          route.value,
          added.map((r) => r.domain),
        );
      if (added.length && !conflicts.length) submit.textContent = "Добавить сайты · " + added.length;
    } catch (e) {
      output.innerHTML = heading + `<p class="danger">${esc(e.message)}</p>`;
    }
  }

  bindSiteList(form, preview);
}
