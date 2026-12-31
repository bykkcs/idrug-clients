"use strict";

const assert = require("node:assert/strict");
const { chromium, webkit } = require("playwright");
const networkCheck = require("./network.cjs");
const desktop = process.env.BASE_URL, fixture=process.env.FIXTURE_URL;

async function layout(browser, url, external) {
  assert.equal(new URL(url).hostname,"127.0.0.1");
  const p = await browser.newPage({viewport:{width:1080,height:768},reducedMotion:"reduce"});
  p.setDefaultTimeout(5800);
  const errors = [];
  p.on("pageerror", e=>errors.push(e.message));
  try {
    await p.goto(url);
    await p.locator(external ? ".hv-power" : ".hv-smart").waitFor();
    assert.equal(await p.evaluate(()=>network.demo),!external);
    await p.evaluate(()=>document.fonts.ready);
    assert.equal(await p.locator('nav a').count(),external?3:5);
    assert.equal(await p.locator('nav a[href="#routes"]').count(),0);
    if (external) {
      assert.equal(await p.locator(".hv-client").count(),1);
      assert.match(await p.locator(".hv-client").innerText(),/TV/);
      assert.match(await p.locator(".hv-power").innerText(),/Настройте VPN/);
      assert.equal(await p.locator(".hv-smart").count(),0);
      assert.equal(await p.locator('[data-action="setPower"]').count(),0);
      assert.doesNotMatch(await p.locator("#app").innerText(),/Область действия Smart/);
    }
    for (const width of [320,375,720,821,875,1000,1051,1100,1440]) {
      await p.setViewportSize({width,height:780});
      for (const hash of ["home","services","devices","traffic","network"]) {
        await p.evaluate(hash=>location.hash=hash,hash);
        const destination=external && ["devices","traffic"].includes(hash)?"home":hash;
        await p.locator('body[data-page="'+destination+'"]').waitFor();
        if (external && destination==="home") {
          assert.equal(await p.locator(".hv-usage").count(),1);
          assert.equal(await p.locator(".hv-directory,.hv-preview").count(),0);
        }
        const layout=await p.evaluate(()=>{
          const visible=Array.from(document.querySelectorAll("nav a")).map(a=>a.getBoundingClientRect());
          return {
            width:document.documentElement.scrollWidth,
            bounds:visible.every(r=>r.x>=-1 && r.right<=innerWidth+1 && r.width>=44 && r.height>=44),
            old:/Режим сети|Мои списки|Расширенный|Отдельные сайты|Другие наборы/.test(document.body.innerText),
          }
        });
        assert(layout.width<=width+1 && layout.bounds && !layout.old, JSON.stringify({hash,width,layout}));
      }
    }
    if (!external) await networkCheck(p);
    assert.deepEqual(errors,[]);
  } finally {await p.close()}
}
(async()=>{
  for (const engine of [chromium,webkit]){
    const browser=await engine.launch(engine===webkit && process.env.WK_LOCAL?{executablePath:process.env.WK_LOCAL}:{});
    try {
      await layout(browser,desktop,false);
      await layout(browser,fixture,true);
      console.log("PASS", engine.name(), "demo and WAN, live and offline navigation at nine widths, Wi-Fi, validation, DNS, reload");
    } finally {await browser.close()}
  }
})().catch(err=>{console.error(err);process.exitCode=1;});
