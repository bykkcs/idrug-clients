"use strict"
const folder = process.env.IDRUG_HOME_PREVIEW
if (!folder) throw new Error("Specify IDRUG_HOME_PREVIEW")
const {chromium,webkit}=require('playwright'),assert=require('node:assert/strict'),{pathToFileURL}=require('node:url');
async function run(engine) {
 const b=await engine.launch(engine===webkit?{executablePath:process.env.WK_LOCAL}:{});
 try {
   const p=await b.newPage({viewport:{width:1250,height:835}});
   p.setDefaultTimeout(7500)
   const errors=[];
   p.on('pageerror',e=>errors.push(e.message));p.on('request',r=>{if(/^https?:/.test(r.url()))errors.push('external request')});
   await p.goto(pathToFileURL(folder+'/Экраны.html').href);
   await p.waitForSelector('#preview[src]');
   const n=await p.locator('#track button').count(); assert.equal(n,18);
   for(const [width,height] of [[1250,835],[770,630],[320,640],[393,840]]){
     await p.setViewportSize({width,height});
     for(let i=0;i<n;i++) {
       const d=await p.evaluate(async()=>{
         const img=document.getElementById('preview');await img.decode();
         return [img.naturalWidth,document.documentElement.scrollWidth,document.documentElement.clientWidth,document.querySelector('#track button[aria-current]').title,document.querySelector('h1').textContent];
       })
       assert.ok(d[0]>270 && d[1]<=d[2]+1 && d[3]===d[4],JSON.stringify(d));
       if(i===0&&width===1250&&engine===chromium)await p.screenshot({path:folder+'/gallery-preview.png'})
       await p.keyboard.press('ArrowRight')
     }
   }
   await p.getByRole('button',{name:'Профиль',exact:true}).click();
   assert.ok(p.url().includes('guest-shell'));
   await p.getByRole('button',{name:'Сеть',exact:true}).click();
   await p.keyboard.press('ArrowRight')
   await p.keyboard.press('ArrowRight')
   assert.ok(p.url().endsWith('#wifimerge'))
   await p.locator('#back').evaluate(img=>img.decode())
   assert.ok(await p.locator('#back').isVisible())
   await p.keyboard.press('ArrowLeft')
   assert.ok(await p.locator('#back').isHidden())
   await p.reload()
   assert.ok(p.url().endsWith('#radio'))
   assert.equal(await p.locator('h1').innerText(),'Диапазон 5 ГГц')
   assert.deepEqual(errors,[]);
   console.log(engine.name(),'offline, 18 screens, 4 sizes, keyboard, links and network isolation OK')
 }finally{await b.close()}
}
(async()=>{for(const e of [chromium,webkit])await run(e)})().catch(e=>{console.error(e.message.slice(0,320));process.exit(1)})
