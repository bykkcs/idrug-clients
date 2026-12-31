"use strict";

// Only the visible WAN or selected client has a cache. Ignore late replies
// after a route/period/session change and avoid polling inactive tabs.
let graphWindow = 300, graphRead = null;

function historyCard() {
  const title = scope === "*" ? "Трафик сети" : "Трафик IPv4";
  return `<section class="card chart saved-chart">
    <div class="card-head"><h2>${title}</h2>
      <label class="period"><select id="history-window" aria-label="Период графика">
        ${[[300,"5 мин"],[3600,"Час"],[86400,"Сутки"]].map(([n,label])=>
          `<option value="${n}" ${graphWindow===n?"selected":""}>${label}</option>`).join("")}
      </select>${icon("chevron-down",14)}</label>
    </div>
    <div class="stats">
      ${[["down","Загрузка"],["up","Отдача"]].map(([key,title])=>`<div>
        <small>${icon("arrow-"+key,16)}${title}</small>
        <strong id="${key}">—</strong>
        <span data-volume="${key}">—</span>
      </div>`).join("")}
    </div>
    <div class="plot" tabindex="0" role="group" aria-label="Скорость сети. Стрелками можно выбрать интервал"></div>
    <small data-coverage>Получаем показания…</small>
  </section>`;
}

function readHistory(root) {
  const key = scope + "/" + graphWindow;
  if (graphRead?.key !== key) graphRead = {key, time: 0};
  const source = graphRead;
  const live = scope === "*" ? series.at(-1) : clientRates.get(scope);
  for (const dir of ["down","up"]) {
    const bps = live?.[dir] * (scope === "*" ? 1e6 : 1);
    root.querySelector("#"+dir).textContent = !stale && Number.isFinite(bps) ? rateText(bps) : "—";
  }
  if (source.graph && root.dataset.version !== String(source.time)) displayHistory(root,source);
  else if (!source.graph && source.error) root.querySelector("[data-coverage]").textContent=source.error;
  if (source.loading || stale || document.hidden || Date.now()-source.time<14000) return;
  source.loading=true;
  const args={window:graphWindow};
  if (scope!=="*") args.device=scope;
  request("/api/v1/traffic","POST",args).then(data=>{
    if (source!==graphRead || !network) return;
    if (!Array.isArray(data.points) || ![15,60,900].includes(data.step) ||
        data.step*data.points.length!==args.window || data.points.length>96 ||
        !Number.isSafeInteger(data.end) || data.end<=0 ||
        !data.points.every(p=>[p.rx,p.tx,p.ms].every(n=>Number.isSafeInteger(n) && n>=0) &&
          p.ms<=data.step*1000 && p.rx<=1e7*p.ms && p.tx<=1e7*p.ms)) throw Error();
    source.graph=data;
    source.error=null;
  }).catch(e=>{
    source.graph=null;
    source.error=e.status===404 ? "Пока нет показаний для устройства" : "Не удалось получить историю";
  }).finally(()=>{
    source.loading=false;
    source.time=Date.now();
    const card=document.querySelector(".saved-chart");
    if (card && network && source===graphRead) displayHistory(card,source);
  });
}

function displayHistory(root,source) {
  const graph=source.graph, target=root.querySelector(".plot"), note=root.querySelector("[data-coverage]");
  root.dataset.version=String(source.time);
  target.onpointermove=target.onpointerleave=target.onkeydown=null;
  const list=graph?.points || [];
  const sum=key=>list.reduce((v,p)=>v+p[key],0);
  const ms=sum("ms");
  for (const [dir,b] of [["down","rx"],["up","tx"]])
    root.querySelector('[data-volume="'+dir+'"]').textContent=ms ? meterBytes(sum(b)) : "—";
  if (!ms) {
    target.innerHTML='<p class="empty"></p>';
    target.firstElementChild.textContent=source.error || "Собираем первые замеры…";
    note.textContent="";
    return;
  }
  const elapsed=ms<60000 ? Math.round(ms/1000)+" с" : ms<3600000 ? number(ms/60000,0)+" мин" : number(ms/3600000,1)+" ч";
  const peak=Math.max(1,...list.map(p=>p.ms?Math.max(p.rx,p.tx)*8000/p.ms:0));
  const n=list.length;
  const x=i=>+(600*i/(n-1)).toFixed(2);
  const y=(p,key)=>+(100-96*(p[key]*8000/p.ms)/peak).toFixed(2);
  const lines=(key,dir)=> {
    let line="",gaps="";
    for (let i=0;i<n;i++) {
      const p=list[i];
      if (!p.ms) continue;
      line+=(list[i-1]?.ms?"L":"M")+x(i)+","+y(p,key);
      if(!list[i-1]?.ms && !list[i+1]?.ms) gaps+=`<circle cx="${x(i)}" cy="${y(p,key)}" r="2" fill="var(--${dir})"/>`;
    }
    return `<path d="${line}" fill="none" stroke="var(--${dir})" ${dir==="up"?'stroke-dasharray="6 4"':""} stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round" vector-effect="non-scaling-stroke"/>${gaps}`;
  };
  const time=i=>new Date(graph.end-(n-i)*graph.step*1000).toLocaleTimeString("ru-RU",{
    hour:"2-digit",minute:"2-digit",second:graph.step<60?"2-digit":undefined
  });
  const labels=[0,Math.floor(n/2),n-1];
  target.innerHTML=`<svg aria-label="График скорости" role="img" viewBox="0 0 600 102" preserveAspectRatio="none">
    <path stroke="currentColor" stroke-dasharray="4 5" d="M0 5H600 M0 52H600 M0 100H600"/>
    ${lines("rx","down")}${lines("tx","up")}</svg>
    <div class="times">${labels.map(i=>`<span>${time(i)}</span>`).join("")}</div>
    <output hidden></output>`;
  note.textContent=`Замеры за ${elapsed} · пик ${rateText(peak)}`+(graph.partial?" · учтена часть трафика":"");
  const out=target.querySelector("output");
  let index=n-1;
  function show(i) {
    index=Math.min(n-1,Math.max(0,i));
    const p=list[index];
    out.textContent=time(index)+(p.ms ? `  ↓ ${rateText(p.rx*8000/p.ms)}  ↑ ${rateText(p.tx*8000/p.ms)}` : " · нет данных");
    out.hidden=false;
    out.style.left=Math.max(0,Math.min(target.clientWidth-out.offsetWidth,index*target.clientWidth/(n-1)-out.offsetWidth/2))+"px";
  }
  target.onpointermove=e=>show(Math.round((n-1)*(e.clientX-target.getBoundingClientRect().left)/target.clientWidth));
  target.onpointerleave=target.onblur=()=>{out.hidden=true};
  target.onkeydown=e=>{
    if (e.key==="Escape") out.hidden=true;
    if (e.key==="ArrowLeft" || e.key==="ArrowRight") {
      e.preventDefault();show(index+(e.key==="ArrowRight"?1:-1));
    }
  };
}
