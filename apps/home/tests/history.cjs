"use strict";

const assert = require("node:assert/strict");
const path = require("node:path");
const { chromium, webkit } = require("playwright");
const demo = require("../web/demo.json");
const presets = require("../presets.json");
const catalog = require("../internal/policy/catalog.json");
const root = "https://router.invalid";

async function run(engine) {
  const browser = await engine.launch(engine===webkit && process.env.WK_LOCAL?{executablePath:process.env.WK_LOCAL}:{});
  try {
    const page=await browser.newPage({viewport:{width:392,height:820},reducedMotion:"reduce",serviceWorkers:"block"});
    const errors=[], queries=[];
    const clients=demo.clients.map((c,i)=>({...c,traffic:{rxBytes:100000*i,txBytes:32000*i,since:Date.now()-40000,at:Date.now()}}));
    const network={...demo,clients,demo:false,history:true,clientTraffic:"active",system:{model:"Cudy WR3000S v1",
      release:"24.10.5",smartGeo:true,selectiveVPN:true,vpnHome:true,
      vpnPilot:{active:true,scope:"home",auto:true,udp:true,homeAvailable:true}}};
    page.on("pageerror",err=>errors.push(err.message));
    page.setDefaultTimeout(5800);
    await page.route("**/*",route=>{
      const req=route.request(), url=new URL(req.url());
      const key=req.method()+" "+url.pathname+url.search;
      const reply=json=>route.fulfill({json});
      if(url.origin===root) {
        switch(key) {
          case "GET /api/v1/snapshot":return reply(network);
          case "GET /api/v1/plan":return reply({version:1,config:demo.config});
          case "GET /api/v1/presets?builtin=1":return reply(presets);
          case "GET /api/v1/services":return reply(catalog);
          case "POST /api/v1/traffic":{
            const query=req.postDataJSON();
            queries.push(query);
            const step=({300:15,3600:60,86400:900})[query.window];
            const points=Array.from({length:query.window/step},(_,i)=>i===4?{ms:0,rx:0,tx:0}:
              {ms:step*1000,rx:step*(1+i%4)*1000000,tx:step*(2+i%8)*100000});
            return reply({step,end:Date.now(),points,partial:!!query.device});
          }
        }
        if(req.method()==="GET" && /^\/(?:[a-z0-9-]+\.(?:js|html|woff2|svg|png|css))?$/.test(url.pathname))
          return route.fulfill({path:path.resolve("web",url.pathname.slice(1)||"index.html")});
      }
      errors.push(key);
      return route.abort();
    });
    await page.goto(root+"/#home");
    await page.locator(".saved-chart .plot svg").waitFor();
    assert.deepEqual(queries[0],{window:300});
    assert.equal(await page.locator("nav a").count(),3);
    assert.equal(await page.locator("nav [href='#devices'], nav [href='#traffic']").count(),0);
    assert.equal(await page.locator(".hv-preview,.hv-directory").count(),0);
    assert.equal(await page.locator(".hv-usage").count(),1);
    const checkWidths=async()=>{
      for(const width of [320,392,768,1280]) {
        await page.setViewportSize({width,height:820});
        const gap=await page.evaluate(()=>document.documentElement.scrollWidth-innerWidth);
        assert(gap<=1,engine.name()+" width "+width+" overflow "+gap);
      }
    };
    await checkWidths();
    await page.locator("#history-window").selectOption("3600");
    await page.locator(".saved-chart .plot svg").waitFor();
    assert.deepEqual(queries.at(-1),{window:3600});
    await page.locator(".plot").press("ArrowLeft");
    assert.match(await page.locator(".plot output").innerText(),/Мбит/);
    await page.locator("#hv-search").fill(clients[0].mac);
    assert.equal(await page.locator(".meter-device:visible").count(),1);
    await page.locator(".meter-device:visible summary").click();
    await page.locator(".meter-device:visible a").click();
    // hashchange is asynchronous: the already-visible WAN chart is not proof
    // that the selected device has rendered or its history request completed.
    const deviceChart=page.locator(".saved-chart").filter({has:page.getByRole("heading",{name:"Трафик IPv4",exact:true})});
    await deviceChart.locator(".plot svg").waitFor();
    assert.deepEqual(queries.at(-1),{window:3600,device:clients[0].mac});
    await checkWidths();
    await page.locator("#history-window").selectOption("86400");
    await page.locator(".saved-chart .plot svg").waitFor();
    assert.deepEqual(queries.at(-1),{window:86400,device:clients[0].mac});
    assert.match(await page.locator("[data-coverage]").innerText(),/часть/);
    await page.locator(".sm-back").click();
    await page.locator(".hv-usage").waitFor();
    assert.equal(await page.locator(".hv-usage").count(),1);
    assert.equal(await page.locator("nav [aria-current]").getAttribute("href"),"#home");
    assert.deepEqual(errors,[]);
    console.log("PASS",engine.name(),"WAN and client history, chart keyboard controls, responsive single device directory");
  } finally {await browser.close()}
}
(async()=>{for(const engine of [chromium,webkit])await run(engine)})().catch(err=>{console.error(err);process.exitCode=1});
