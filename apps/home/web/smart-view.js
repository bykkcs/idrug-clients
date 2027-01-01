"use strict";

// Only differences are stored. No copied per-device profiles or hidden fallback modes.
let smartBase, smartQuery = "", onlyChanges = false;
function initSmart(data) {
  const profile = data.presets?.find(p => p.id === "smart")?.profile;
  if (!profile || profile.fallback !== "direct" || Object.values(profile.services).some(r => !["vpn","direct"].includes(r)))
    throw new Error("Не удалось получить iDrug Smart.");
  validateConfig({default:"smart",smart:profile,devices:{},rules:[]},catalog);
  smartBase = profile;
}
function clearSmartSearch() { smartQuery = ""; onlyChanges = false; }
// The stored preset stays compatible with older agents. Only a live router
// reporting Smart Geo changes the fallback for services without a factory row.
const usesSmartGeo = () => typeof network !== "undefined" && !network?.demo && network?.system?.smartGeo === true;
function canSelectOnly() {
  return typeof network !== "undefined" && (network?.demo === true || network?.system?.selectiveVPN === true);
}
const presetRoute = id => smartBase.services[id] || smartBase.fallback;
const factoryRoute = id => smartBase.services[id] || (usesSmartGeo() ? "vpn" : smartBase.fallback);
function needsTransition(c) {
  return c.default !== "smart" || !c.smart || c.smart.fallback !== smartBase.fallback ||
    c.rules.length || c.lists?.length || Object.values(c.devices).some(r => r !== "block") ||
    c.services?.some(r => !["vpn","direct"].includes(r.route)) ||
    catalog.some(s => (c.smart.services[s.id] || c.smart.fallback) !== presetRoute(s.id));
}
function normalizeOverrides(c, rows) {
  const home = new Map(rows.filter(r=>r.device==="*").map(r=>[r.service,r.route]));
  // While only selected services are active, normal personal overrides are dormant.
  const filtered = rows.filter(r => c.only?.[r.device] || r.route !==
    ((r.device !== "*" && home.get(r.service)) || factoryRoute(r.service)));
  const next = {...c};
  if (filtered.length) next.services = filtered;
  else delete next.services;
  return next;
}
function toSmartPlan(c, oldDemo = false) {
  const next = { ...c, default:"smart", smart:structuredClone(smartBase), rules:[],devices:{} };
  delete next.lists;
  for (const [mac,route] of Object.entries(c.devices)) if (route === "block") next.devices[mac] = route;
  const rows = new Map();
  // Preserve actual service edits. Never turn the old preconfigured demo TV into an exception.
  if (c.default === "smart" && c.smart && (!oldDemo || c.smart.name === smartBase.name)) {
    for (const {id} of catalog) {
      const route = c.smart.services[id] || c.smart.fallback;
      if (usesSmartGeo() && !c.smart.services[id] && route === presetRoute(id)) continue;
      if (route === "vpn" || route === "direct") rows.set("*/"+id,{device:"*",service:id,route});
    }
  }
  for (const r of c.services || []) {
    if (oldDemo && r.device === "02:1D:00:00:00:32" && r.service === "playstation" && r.route === "direct") continue;
    if (r.route === "direct" || r.route === "vpn") rows.set(r.device+"/"+r.service,r);
  }
  return normalizeOverrides(next,[...rows.values()]);
}
const transitionWarning = "Сохраним переключатели сервисов, имена устройств, блокировку устройств, лимиты и Wi-Fi. Прежние режимы, правила адресов и запреты отдельных сервисов в Smart не переносятся.";
function transitionView() {
  return `<section class="card pad sm-transition"><h1>Переход на iDrug Smart</h1>
    <p>Панель нашла настройки предыдущей версии. До подтверждения они останутся без изменений.</p>
    <p>${transitionWarning}</p>
    <button class="secondary" data-action="exportPlan">Скачать исходные настройки</button>
    <button class="primary" data-action="convertSmart">Перейти на Smart</button></section>`;
}
// Keep a single revision-bound draft. Only Apply writes to the router.
let smartDraft, pausedSelection;
function hasSmartDraft() {
  return !!smartDraft && smartDraft.base === plan && smartDraft.target === scope;
}
function smartConfig() {
  return hasSmartDraft() ? smartDraft.config : plan.config;
}
function clearSmartDraft() {
  smartDraft = pausedSelection = undefined;
}
function discardSmart() {
  if (changingService || !hasSmartDraft()) return;
  clearSmartDraft();
  render();
}
function guardSmartLeave(leave) {
  if (!hasSmartDraft()) return leave();
  if (changingService) return;
  modal("Выйти без сохранения?",
    `<p>Изменения Smart пока не применены. Если выйти сейчас, они будут потеряны.</p>
     <button type="button" class="secondary wide" data-action="close">Остаться</button>`,
    () => {
      clearSmartDraft();
      dialog.close();
      render();
      return leave();
    }, "Выйти без сохранения");
}
window.addEventListener("beforeunload", event => {
  if (!hasSmartDraft()) return;
  event.preventDefault();
  event.returnValue = "";
});
function stageSmart(rows, focus) {
  if (changingService) return;
  // Always take other devices from the saved plan. A tentative home edit
  // can temporarily make an exception redundant, then be toggled back.
  const others = serviceRules().filter(r=>r.device!==scope);
  stageConfig(normalizeOverrides(smartConfig(), others.concat(rows)), focus);
}
function stageConfig(next, focus) {
  // An old explicit VPN choice may now coincide with the factory route.
  const baseline = normalizeOverrides({}, serviceRules()).services || [];
  const before = new Map(baseline.filter(r=>r.device===scope).map(r=>[r.service,r.route]));
  const after = new Map((normalizeOverrides({},next.services||[]).services||[]).filter(r=>r.device===scope).map(r=>[r.service,r.route]));
  let pending = Number(!!plan.config.bypass?.[scope] !== !!next.bypass?.[scope]);
  for (const {id} of catalog) if (before.get(id)!==after.get(id)) pending++;
  const prev = plan.config.only?.[scope], choice = next.only?.[scope];
  pending += Number(!!prev !== !!choice);
  if (choice) {
    const a = new Set(prev), b = new Set(choice);
    for (const {id} of catalog) if (a.has(id) !== b.has(id)) pending++;
  }
  smartDraft = pending ? {base:plan,target:scope,config:next,pending} : undefined;
  $("#toast").hidden = true;
  render();
  if (focus) $(focus)?.focus({preventScroll:true});
}
async function applySmart() {
  if (changingService || !hasSmartDraft()) return;
  const base = plan;
  const saving = dashboardCommit(smartDraft.config,"Настройки Smart сохранены");
  await saving;
  if (plan !== base) clearSmartDraft();
}
let indexedConfig, homeChoices, personalChoices;
function indexChoices() {
  const config = smartConfig();
  if (config === indexedConfig) return;
  indexedConfig = config;
  homeChoices = new Map();
  personalChoices = new Map();
  for (const r of config.services || []) {
    if (r.device === "*") homeChoices.set(r.service,r.route);
    else {
      if (!personalChoices.has(r.device)) personalChoices.set(r.device,new Map());
      personalChoices.get(r.device).set(r.service,r.route);
    }
  }
}
function smartSummary(mac="*") {
  indexChoices();
  const config = smartConfig();
  const blocked = config.devices[mac] === "block", bypass = !blocked && !!config.bypass?.[mac];
  const selected = config.only?.[mac];
  if (selected) return {only:true, count:selected.length, vpn:blocked || bypass ? 0 : selected.length,
                        total:catalog.length, bypass, blocked};
  const personal = personalChoices.get(mac);
  let vpn = 0, count = 0;
  for (const {id} of catalog) {
    const standard = factoryRoute(id), home = homeChoices.get(id) || standard;
    const route = personal?.get(id) || home;
    if (route !== (mac === "*" ? standard : home)) count++;
    if (route === "vpn") vpn++;
  }
  return {only:false, count, vpn:blocked || bypass ? 0 : vpn, total:catalog.length, bypass,blocked};
}
function smartState() {
  const target = scope, home = target === "*", summary = smartSummary(target);
  const own = personalChoices.get(target);
  const pick = summary.only ? new Set(smartConfig().only[target]) : null;
  const services = summary.blocked || summary.bypass ? [] : catalog.map(s => {
    const original = factoryRoute(s.id), shared = homeChoices.get(s.id) || original;
    const base = pick ? false : (home ? original : shared) === "vpn";
    const on = pick ? pick.has(s.id) : (own?.get(s.id) || shared) === "vpn";
    return {id:s.id,name:s.name,search:[s.category,...(s.aliases||[])].join(" "),on,base,changed:on!==base};
  });
  const smartGeo = usesSmartGeo();
  const note = summary.blocked ? "Доступ в интернет заблокирован." :
    summary.bypass ? "Все сервисы открываются напрямую. Личные настройки сохранены." :
    summary.only ? "Через VPN идут только выбранные сервисы. Игры и остальные сайты открываются напрямую." :
    smartGeo ? "Россия и локальная сеть — напрямую. Остальные сайты — через VPN. Здесь можно изменить маршрут отдельных сервисов." :
    home ? "Новые устройства сразу получают настройки дома." : "Изменения действуют только на этом устройстве.";
  return {...summary,target,name:deviceName(target),services,note,smartGeo,canOnly:!home && canSelectOnly(),customized:summary.only || summary.count>0,
          pending:hasSmartDraft() ? smartDraft.pending : 0,enabledCount:summary.vpn,version:plan.version};
}
function stageOnly(ids, focus) {
  const c = smartConfig();
  const next = {...c, only:{...c.only}};
  // An empty selection means direct for everything. Absence restores normal Smart rules.
  if (ids === undefined) delete next.only[scope];
  else next.only[scope] = ids;
  if (!Object.keys(next.only).length) delete next.only;
  stageConfig(next, focus);
}
function toggleOnly() {
  const c = smartConfig();
  if (scope === "*" || changingService || !canSelectOnly() || c.devices[scope] === "block" || c.bypass?.[scope]) return;
  clearSmartSearch();
  if (c.only?.[scope]) {
    pausedSelection = {base:plan, target:scope, ids:c.only[scope]};
    stageOnly(undefined, "[data-action=smartOnly]");
  } else {
    const resume = pausedSelection?.base === plan && pausedSelection.target === scope;
    stageOnly(resume ? pausedSelection.ids : plan.config.only?.[scope] ?? [], "[data-action=smartOnly]");
    pausedSelection = undefined;
  }
}
function toggleSmart(id) {
  const c = smartConfig();
  if (!serviceByID(id) || changingService || c.devices[scope] === "block" || c.bypass?.[scope]) return;
  const focus = '[data-action="smartToggle"][data-id="'+CSS.escape(id)+'"]';
  if (c.only?.[scope]) {
    const selected = new Set(c.only[scope]);
    if (selected.has(id)) selected.delete(id); else selected.add(id);
    return stageOnly(catalog.filter(s=>selected.has(s.id)).map(s=>s.id),focus);
  }
  indexChoices();
  const now = personalChoices.get(scope)?.get(id) || homeChoices.get(id) || factoryRoute(id);
  const rows = (c.services || []).filter(r=>r.device===scope && r.service!==id);
  rows.push({device:scope,service:id,route:now==="vpn" ? "direct" : "vpn"});
  stageSmart(rows,focus);
}
function resetSmart() {
  if (changingService) return;
  const mac=scope, home = mac==="*";
  const c = smartConfig();
  if (c.devices[mac] === "block" || c.bypass?.[mac]) return;
  if (c.only?.[mac]) return modal("Очистить выбор?",
    `<p>После применения все сервисы на устройстве «${esc(deviceName(mac))}» откроются напрямую. Режим «Только выбранные» останется включён.</p>`,
    () => { dialog.close(); clearSmartSearch(); stageOnly([]); }, "Очистить");
  modal(home ? "Вернуть iDrug Smart?" : "Вернуть настройки дома?",
    `<p>${home ? "Все сервисы дома вернутся к стандартным настройкам Smart. Отдельные настройки устройств останутся, если отличаются от дома." :
    "Все сервисы на устройстве «"+esc(deviceName(mac))+"» снова будут настроены как дома."}</p>
    <p>Проверьте результат и нажмите «Применить».</p>`,
    () => { dialog.close(); clearSmartSearch(); stageSmart([]); },"Вернуть");
}
function toggleBypass() {
  const c = smartConfig();
  if (scope==="*" || changingService || c.devices[scope]==="block") return;
  const bypass = {...c.bypass};
  if (bypass[scope]) delete bypass[scope]; else bypass[scope]=true;
  clearSmartSearch();
  const next = {...c,bypass};
  if (!Object.keys(bypass).length) delete next.bypass;
  stageConfig(next, "[data-action=smartBypass]");
}
function editClient(mac) {
  if (!knownClients().some(c=>c.mac===mac)) return;
  const c=plan.config;
  modal("Настройки устройства", `<p>${esc(mac)}</p>
    <label class="field">Название<input name="alias" maxlength="40" value="${esc(deviceName(mac))}" required></label>
    <label class="net-switch">Заблокировать интернет<input name="blocked" type="checkbox" role="switch" ${c.devices[mac]==="block"?"checked":""}></label>
    <div class="menu"><button type="button" data-action="usageLimits" data-id="${esc(mac)}">${icon("chart-no-axes-combined")}Лимиты трафика${more}</button>
    <button type="button" class="danger" data-action="forgetDevice" data-id="${esc(mac)}">${icon("rotate-ccw")}Забыть настройки</button></div>`,
    data=>{
      const alias=data.get("alias").trim();
      if (!alias) throw new Error("Укажите имя устройства.");
      const next=structuredClone(c);
      if (alias!==deviceName(mac)) (next.aliases??={})[mac]=alias;
      if (data.has("blocked")) next.devices[mac]="block"; else delete next.devices[mac];
      return save(next);
    });
}
function smartRows(state) {
  const q=smartQuery.toLowerCase().trim();
  return state.services.filter(s=>(!onlyChanges||s.changed) && (!q || [s.id,s.name,s.search].join(" ").toLowerCase().includes(q)))
    .map(s=>{
      const route = s.on ? "Через VPN" : "Напрямую";
      return `<button class="sm-row${s.changed?" sm-edited":""}" role="switch" aria-checked="${s.on}" aria-label="VPN для ${esc(s.name)}${s.changed?", "+route:""}" data-action="smartToggle" data-id="${esc(s.id)}">
        ${serviceMark(serviceByID(s.id))}<span class="sm-name"><strong>${esc(s.name)}</strong>${s.changed?`<small>${route}</small>`:""}</span>
        <span class="vpn-toggle" aria-hidden="true" aria-checked="${s.on}"><span>${icon("check",15)}</span></span></button>`;
    }).join("") || `<div class="empty">${q ? "Ничего не найдено" : "Пока нет изменений"}<button class="text-btn" data-action="smartShowAll">Показать все</button></div>`;
}
function smartView() {
  const state=smartState(), home = scope === "*";
  const {count,vpn,total,bypass,blocked,only}=state;
  if (!count) onlyChanges=false;
  const status=blocked ? "Интернет заблокирован" : bypass ? "Всё напрямую" :
    only ? (vpn ? "Выбрано для VPN · "+vpn : "Всё напрямую") :
    !count ? (home ? "Как в iDrug Smart" : "Как дома") :
    count+" "+(count%100>=11 && count%100<=14?"изменений":count%10===1?"изменение":count%10>=2 && count%10<=4?"изменения":"изменений");
  return `<div class="sm-page">
   <div class="sm-context">
    ${!home?`<a class="sm-back" href="#devices">${icon("arrow-right",18)}${network.demo?"Устройства":"К Обзору"}</a>`:""}
    <div class="sm-title"><h1>${home?"iDrug Smart":esc(state.name)}</h1>${!home?`<button aria-label="Настройки устройства" class="round" data-action="device" data-id="${esc(scope)}">${icon("settings")}</button>`:""}</div>
    ${!home && !network.demo && network.history ? historyCard() : ""}
    <p>${home&&!state.smartGeo?"Выберите, какие сервисы открывать через VPN для всего дома.":esc(state.note)}</p>
    <div class="sm-info">
      ${home || blocked ? "" : `<button class="sm-bypass" role="switch" aria-checked="${bypass}" data-action="smartBypass"><strong>Без VPN</strong><span class="vpn-toggle" aria-hidden="true" aria-checked="${bypass}"><span>${icon("check",15)}</span></span></button>`}
      ${state.canOnly && !blocked && !bypass ? `<button class="sm-bypass" role="switch" aria-checked="${only}" data-action="smartOnly"><strong>Только выбранные</strong><span class="vpn-toggle" aria-hidden="true" aria-checked="${only}"><span>${icon("check",15)}</span></span></button>` : ""}
      <div class="sm-state"><span>${icon(blocked?"ban":bypass||only&&!vpn?"globe":count?"settings":"shield-check",21)}${status}</span>
      ${!bypass&&!blocked&&count ? `<button class="text-btn" data-action="smartReset">${icon("rotate-ccw",16)}${only?"Очистить выбор":home?"Вернуть Smart":"Как дома"}</button>`:""}</div>
      ${home&&network.demo?`<a href="#devices">Настроить одно устройство ${more}</a>`:""}
    </div>
    ${state.pending ? `<div class="sm-apply">
      <span role="status">Не применено</span>
      <button class="text-btn" data-action="smartDiscard">Сбросить</button>
      <button class="primary" data-action="smartApply">Применить (${state.pending})</button>
    </div>` : ""}
   </div>
   ${bypass || blocked ? "" : `<section class="sm-panel">
     <div class="sm-top"><h2>Сервисы через VPN</h2><span>${vpn} из ${total}</span></div>
     <div class="sm-tools">
       <label class="search">${icon("search")}<input type="search" aria-label="Поиск сервиса" placeholder="Поиск сервиса" id="smart-search" value="${esc(smartQuery)}"></label>
       <button class="sm-filter" aria-pressed="${onlyChanges}" data-action="smartFilter" ${!count?"disabled":""}>${only?"Выбрано":"Изменения"} <b>${count}</b></button>
     </div>
     <div id="sm-results">${smartRows(state)}</div>
   </section>`}
  </div>`;
}
function wireSmartView() {
  const input=$("#smart-search");
  if (input) input.oninput=()=>{smartQuery=input.value;$("#sm-results").innerHTML=smartRows(smartState());};
}
const smartViewActions={
  smartToggle:toggleSmart,smartReset:resetSmart,smartBypass:toggleBypass,smartOnly:toggleOnly,device:mac=>guardSmartLeave(()=>editClient(mac)),
  smartApply:applySmart,smartDiscard:discardSmart,
  smartFilter:()=>{onlyChanges=!onlyChanges;render();$("[data-action=smartFilter]")?.focus({preventScroll:true});},
  smartShowAll:()=>{clearSmartSearch();render();},
  convertSmart:()=>modal("Перейти на iDrug Smart?",`<p>${transitionWarning}</p>`,()=>commitPlan(toSmartPlan(plan.config),"Теперь используется iDrug Smart"),"Перейти"),
};
