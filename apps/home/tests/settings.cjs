"use strict";

const assert=require("node:assert/strict");
const { chromium,webkit }=require("playwright");
const { pathToFileURL }=require("node:url");

async function exercise(engine) {
  const browser=await engine.launch(engine===webkit && process.env.WK_LOCAL?{executablePath:process.env.WK_LOCAL}:{});
  try {
    const page=await browser.newPage({viewport:{width:368,height:765},colorScheme:"dark",reducedMotion:"reduce"});
    const errors=[];
    page.on("pageerror",error=>errors.push(error.message));
    page.setDefaultTimeout(5000);
    await page.goto(pathToFileURL("build/iDrug-Home.html").href+"#settings");
    const button=action=>page.locator('main [data-action="'+action+'"]');
    const close=()=>page.locator("dialog [data-action=close]").click();
    await button("system").waitFor();
    await page.selectOption("#pref-theme","light");
    assert.equal(await page.locator("html").getAttribute("data-theme"),"light");
    await page.selectOption("#pref-interval","30");
    await button("motion").click();
    assert.equal(await page.locator("html").getAttribute("data-motion"),"off");
    await page.reload();
    await page.locator("html[data-theme=light]").waitFor();
    assert.equal(await page.locator("#pref-interval").inputValue(),"30");
    assert.equal(await button("motion").getAttribute("aria-checked"),"false");
    assert.equal(await button("setPower").count(),0);
    assert.equal(await button("routerWifi").count(),0);
    await button("system").click();
    await page.locator("dialog #hardware").waitFor();
    assert.match(await page.locator("dialog").innerText(),/Cudy/);
    await close();
    await button("info").click();
    assert.match(await page.locator("dialog").innerText(),/0\.18\.0/);
    await close();
    await button("transfer").click();
    await page.locator("dialog #restore-file").waitFor({state:"attached"});
    await close();
    assert.deepEqual(errors,[]);
    console.log("PASS",engine.name(),"browser preferences, hardware, version and backup controls");
  } finally {await browser.close()}
}
(async()=>{for(const engine of [chromium,webkit])await exercise(engine)})().catch(err=>{console.error(err);process.exitCode=1});
