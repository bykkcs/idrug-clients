"use strict";

const assert=require("node:assert/strict");
const { chromium, webkit }=require("playwright");
const {pathToFileURL}=require("node:url");

async function run(engine) {
  const mobile=engine===webkit;
  const browser=await engine.launch(mobile && process.env.WK_LOCAL?{executablePath:process.env.WK_LOCAL}:{});
  try {
    const page=await browser.newPage({viewport:{width:mobile?375:1100,height:840},reducedMotion:"reduce"});
    const errors=[];
    page.on("pageerror", e=>errors.push(e.message));
    page.setDefaultTimeout(5000);
    await page.goto(pathToFileURL("build/iDrug-Home.html").href+"#home");
    await page.locator(".hv-smart").waitFor();
    await page.evaluate(()=>{
      clearInterval(refreshTimer);
      const now=Date.now();
      network={...network,demo:false,iface:"wan",clientTraffic:"active",rxBytes:10000,txBytes:5000,
        clients:Array.from({length:8},(_,i)=>({mac:"02:11:12:34:56:0"+i,ip:"192.168.7."+(20+i),
          name:i===0?"Игровой ПК":i===1?"Планшет":"Ноутбук "+i,
          traffic:{at:now,since:now-600000,rxBytes:2e6,txBytes:1e6}}))};
      network.clients[2].name="<img src=x onerror=alert()>";
      network.clients[3].name="Сверхдлинноеназвание".repeat(4);
      lastPoint={time:now-5000,...network};
      series=[];
      window.nextReading=async (patch={},first={},other={})=>{
        const next=structuredClone(network);
        Object.assign(next,other);
        next.rxBytes+=5e6;
        next.txBytes+=5e5;
        for (const c of next.clients) {
          c.traffic.at+=5000;
          c.traffic.rxBytes+=5e6;
          c.traffic.txBytes+=5e5;
        }
        Object.assign(next.clients[0],first);
        Object.assign(next.clients[0].traffic,patch);
        const saved=request;
        try {
          request=async path=>{
            if(path!=="/api/v1/snapshot") throw Error("Unexpected request");
            return next;
          };
          await tick();
        } finally { request=saved; }
      };
      render();
    });
    const first=page.locator("[data-meter]").first();
    const lookup=field=>first.locator('[data-measure="'+field+'"]').textContent();
    assert.equal(await lookup("down"),"—");
    assert.equal(await lookup("total"),"3 МБ");
    assert.equal(await page.locator(".meter-device img").count(),0);
    assert.equal(await page.locator(".meter-device:visible").count(),6);
    await page.locator("#meter-more").click();
    await first.locator("summary").click();
    await page.evaluate(()=>window.nextReading());
    assert.equal(await lookup("down"),"8 Мбит/с");
    assert.equal(await lookup("up"),"800 Кбит/с");
    assert.equal(await lookup("rx"),"7 МБ");
    assert.equal(await lookup("total"),"8,5 МБ");
    assert(await first.evaluate(el=>el.open));
    assert.equal(await page.locator(".meter-device:visible").count(),8);
    for(const width of [320,375,810,1280]){
      await page.setViewportSize({width,height:820});
      const clipped=await page.evaluate(()=>document.documentElement.scrollWidth <= innerWidth+1 ? [] :
        Array.from(document.querySelectorAll("body *")).filter(el=>el.getBoundingClientRect().right>innerWidth+1)
          .slice(0,8).map(el=>[el.tagName,el.className,el.getBoundingClientRect().right]));
      assert.deepEqual(clipped,[],engine.name()+" width "+width+" "+JSON.stringify(clipped));
    }
    if(process.env.IDRUG_METER_PREVIEW) {
      await page.setViewportSize({width:mobile?390:1100,height:820});
      await page.locator(".hv-usage").screenshot({path:process.env.IDRUG_METER_PREVIEW+engine.name()+".png"});
    }
    await page.evaluate(()=>window.nextReading({rxBytes:1}));
    assert.equal(await lookup("down"),"—");
    await page.evaluate(()=>window.nextReading({since:Date.now()}));
    assert.equal(await lookup("up"),"—");
    await page.evaluate(()=>window.nextReading({},{ip:"192.168.7.99"}));
    assert.equal(await lookup("up"),"—");
    await page.evaluate(()=>window.nextReading({}, {}, {clientTraffic:"partial"}));
    assert.match(await page.locator(".hv-usage p").textContent(),/часть/);
    await page.evaluate(()=>window.nextReading({}, {}, {clientTraffic:"unavailable"}));
    assert.equal(await page.locator(".meter-device").count(),0);
    await page.evaluate(()=>window.nextReading({}, {}, {clientTraffic:undefined}));
    assert.match(await page.locator(".hv-usage p").textContent(),/обновите пакет/);
    assert.deepEqual(errors,[]);
    console.log("PASS",engine.name(),"device counters, individual speeds, partial, missing, reset, reassignment, live row stability");
  } finally {await browser.close()}
}
(async()=>{for(const engine of [chromium,webkit]) await run(engine)})().catch(e=>{console.error(e);process.exitCode=1});
