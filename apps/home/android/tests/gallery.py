#!/usr/bin/env python3
"""Turn the Home Compose UI tests into a portable review of the signed version's UI.

Read only the explicit list of test fixtures. No phone or network
access is needed to open the resulting HTML in a local browser.
"""
from pathlib import Path
import base64
import json
import os
import re
import sys

if len(sys.argv) != 1 or not os.environ.get("IDRUG_HOME_PREVIEW"):
    sys.exit("Set IDRUG_HOME_PREVIEW to the output of the Compose UI tests.")
q = Path(os.environ["IDRUG_HOME_PREVIEW"]).resolve(strict=True)
gradle = Path(__file__).resolve().parents[1] / "app/build.gradle"
version = re.search(r"versionName '([0-9.]+)'", gradle.read_text())[1]
screens=[
('overview','Обзор','Скорость сети','Кнопка питания управляет VPN дома. Под ней видны текущая загрузка, отдача и объём за выбранный период.'),
('inspector','Обзор','Отдельный замер','Коснитесь линии или проведите по графику, чтобы выбрать момент. «Сейчас» вернёт к текущей скорости.'),
('devices','Обзор','Домашние устройства','В одном списке собраны скорость, объём и режим VPN каждого устройства. Поиск работает по имени, IP и MAC.'),
('client','Обзор','Личный график','Нажмите на устройство, чтобы увидеть его загрузку и отдачу. Отдельно показан расход с начала учёта.'),
('client-rules','Обзор','Игровой ПК','В режиме «Только выбранные» через VPN идут YouTube и Telegram. Остальной трафик ПК идёт напрямую.'),
('smart','Smart','Правила для дома','Новые устройства наследуют Smart. Если сервису нужен другой маршрут, измените его переключатель.'),
('changes','Smart','Проверка изменений','Выберите несколько сервисов, затем примените изменения вместе. До этого правила на роутере остаются прежними.'),
('network','Сеть','Настройка роутера','Выберите диапазон Wi-Fi. Ниже доступны сведения о Cudy, резервные копии правил и журнал событий.'),
('radio','Сеть','Диапазон 5 ГГц','Доступные каналы, режим и мощность зависят от радиомодуля. Здесь же меняются имя, пароль и защита.'),
('wifimerge','Сеть','Одна сеть на двух частотах','Можно объединить диапазоны под общим именем или разделить их и задать разные имена.','network'),
('wifipassword','Сеть','Пароль Wi-Fi','После применения подключитесь к новой сети и подтвердите изменения за две минуты. Иначе роутер вернёт старые настройки.','network'),
('guest-shell','Профиль','Вход в iDrug','Нажмите «Продолжить в iDrug». Первый вход подтверждается в системной вкладке браузера. Поддержка доступна и до входа.'),
('profile-shell','Профиль','Подписка','Здесь видны статус подписки, свободные места и способы входа. Поддержка и приглашения остаются доступны при прокрутке.'),
('profile-devices','Профиль','Устройства подписки','У привязанного Cudy есть собственная карточка. Клиенты домашней сети не расходуют дополнительные места.','profile-shell'),
('profile-plans','Профиль','Продление','Выберите срок и при необходимости проверьте промокод. Переход к оплате требует подтверждения.'),
('preferences','Профиль','Настройки приложения','Включите защиту входа, измените оформление или частоту обновления показаний сети.'),
('overview-dark','Обзор','Тёмная тема','Цветовая схема следует за настройками телефона. Её также можно выбрать вручную.'),
('compact','Обзор','Крупный шрифт','Так выглядит экран в узком окне с увеличенным размером текста.'),
]
def encode(name):
    file = q / (name + ".png")
    if file.is_symlink() or not file.is_file() or file.stat().st_size > 4 * 1024 * 1024:
        sys.exit(f"Missing or invalid test image {file.name}")
    data = file.read_bytes()
    if not data.startswith(b"\x89PNG\r\n\x1a\n"):
        sys.exit(f"Not a PNG: {file.name}")
    return 'data:image/png;base64,'+base64.b64encode(data).decode('ascii')
data={r[0]:encode(r[0]) for r in screens}
page="""<!doctype html>
<html lang="ru"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="color-scheme" content="light dark"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:">
<title>iDrug Home · Экраны RELEASE_VERSION</title><style>
:root{color-scheme:light dark;--bg:#f4f4fa;--fg:#1a1c24;--quiet:#505567;--paper:#fff;--line:#c9cbd8;--accent:#42598e;--active:#dce4ff;--action:#142859}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:16px/1.48 "Segoe UI",Roboto,system-ui,sans-serif}
main{width:min(1080px,96%);min-height:100svh;margin:auto;display:grid;grid-template-columns:minmax(294px,414px) minmax(270px,1fr);align-items:center;gap:6vw;padding:26px 20px}
header{display:flex;align-items:center;justify-content:space-between;font-size:20px;letter-spacing:-.03em}header strong{display:flex;align-items:center;gap:.45em}header svg{color:var(--accent)}
small{font-size:14px;color:var(--quiet);letter-spacing:normal}nav{display:flex;flex-wrap:wrap;gap:5px;margin:32px 0 16px}
button{color:inherit;background:var(--paper);font:inherit;font-size:14px;line-height:1.18;font-weight:600;cursor:pointer;border:0;padding:12px 15px;min-height:44px;border-radius:28px;display:inline-flex;align-items:center;justify-content:center;gap:8px}button:hover{box-shadow:0 0 0 2px var(--line) inset}
:focus-visible{outline:3px solid var(--accent);outline-offset:3px}button[aria-pressed=true]{background:var(--active);color:var(--action)}
h1{font-size:clamp(28px,3vw,42px);line-height:1.09;letter-spacing:-.04em;text-wrap:balance;margin:.55em 0 .45em}
p{margin:0 0 20px;color:var(--quiet);max-width:42ch}
#info{min-height:176px}footer{margin-top:24px;padding-top:16px;border-top:1px solid var(--line);font-size:13px;color:var(--quiet)}
.controls{display:flex;align-items:center;gap:10px}#next{background:var(--accent);color:var(--paper);padding:14px 22px}
#count{font-variant-numeric:tabular-nums;margin-left:auto}
#track{display:flex;gap:3px;margin:10px 0}#track button{background:transparent;box-shadow:none;padding:0;flex:1;min-width:0;min-height:22px;border-radius:3px}
#track button:before{content:'';height:5px;border-radius:4px;width:100%;background:var(--line)}
#track button[aria-current]:before,#track button:hover:before{background:var(--accent)}
figure{display:grid;place-items:center;position:relative;margin:0 auto;width:fit-content;overflow:hidden;border-radius:30px;background:#d6d9e7;box-shadow:0 0 0 1px var(--line),0 10px 40px #181d4214}
figure img{display:block;position:relative;width:auto;max-height:min(92svh,916px);max-width:100%;object-fit:contain;touch-action:pan-y pinch-zoom}
figure img#back{position:absolute;inset:0;height:100%;width:100%;object-fit:cover}figure img[hidden]{display:none}
@media (prefers-color-scheme:dark){:root{--bg:#101117;--fg:#ecebf4;--quiet:#bfc3d3;--line:#404654;--paper:#20222b;--active:#36466e;--accent:#b6c8ff;--action:#e6ecff}}
@media(max-width:740px){main{grid-template-columns:1fr;padding:16px 10px;gap:16px;align-content:center}header{font-size:17px}small{font-size:12px}
section{display:contents}nav{margin:0;gap:3px;flex-wrap:nowrap;justify-content:center}nav button{flex:1;padding:8px 7px;font-size:13px}figure{grid-row:3;border-radius:20px}figure img{max-height:58svh;max-width:84vw}
#info{min-height:0;grid-row:5}h1{font-size:26px;margin:0 0 7px}p{font-size:14px;margin:0}footer{margin:0;padding-top:9px}#track{margin:3px 0}#controlbox{grid-row:4}#count{font-size:13px}button{padding:10px 14px}}
</style>
<main><section><header><strong><svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"><path d="M12 2v10M6.5 5.5a9 9 0 1 0 11 0"/></svg>iDrug Home</strong><small>Android · RELEASE_VERSION</small></header>
<nav aria-label="Разделы"></nav>
<div id="info" aria-live="polite"><h1></h1><p></p></div>
<div id="controlbox"><div class="controls"><button id="prev" aria-label="Предыдущий экран">← Назад</button><button id="next">Дальше →</button><span id="count"></span></div>
<div id="track"></div></div>
<footer>Снимки нативного приложения с тестовыми данными. Листайте стрелками или свайпом по экрану. Галерея работает без интернета.</footer>
</section>
<figure><img alt="" id="back" hidden><img alt="" id="preview"></figure></main>
<script>
const entries=ENTRIES,src=IMAGES,$=s=>document.querySelector(s)
let index=0,origin;
function show(i) {
 index=(i+entries.length)%entries.length
 const [k,tab,title,detail,back]=entries[index]
 $('#back').hidden=!back;if(back)$('#back').src=src[back]
 $('#preview').src=src[k];$('#preview').alt=title
 $('h1').textContent=title;$('p').textContent=detail
 $('#count').textContent=(index+1)+' / '+entries.length
 document.querySelectorAll('nav button').forEach(el=>el.setAttribute('aria-pressed',String(tab===el.textContent)))
 document.querySelectorAll('#track button').forEach((el,t)=>t===index?el.setAttribute('aria-current','step'):el.removeAttribute('aria-current'))
 location.replace('#'+k)
}
function jump(){const n=entries.findIndex(e=>e[0]===location.hash.slice(1));if(n!==-1&&n!==index)show(n)}
for (const tab of new Set(entries.map(e=>e[1]))) {const b=document.createElement('button');b.textContent=tab;b.onclick=()=>show(entries.findIndex(e=>e[1]===tab));$('nav').append(b)}
entries.forEach((v,i)=>{const b=document.createElement('button');b.title=v[2];b.setAttribute('aria-label',v[2]);b.onclick=()=>show(i);$('#track').append(b)})
$('#prev').onclick=()=>show(index-1);$('#next').onclick=()=>show(index+1);
addEventListener('keydown',e=>{if(e.altKey||e.ctrlKey||e.metaKey)return;if(e.key==='ArrowRight')show(index+1);if(e.key==='ArrowLeft')show(index-1)})
$('#preview').addEventListener('touchstart',e=>{origin=e.touches.length===1?e.touches[0]:null},{passive:true})
$('#preview').addEventListener('touchend',e=>{if(!origin)return;const t=e.changedTouches[0],x=t.clientX-origin.clientX,y=t.clientY-origin.clientY;if(Math.abs(x)>Math.max(50,1.3*Math.abs(y)))show(index+(x<0?1:-1));origin=null},{passive:true})
show(Math.max(0, entries.findIndex(e=>e[0]===location.hash.slice(1))))
addEventListener('hashchange',jump)
</script></html>"""
page=page.replace('RELEASE_VERSION', version).replace("ENTRIES",json.dumps(screens,ensure_ascii=False)).replace("IMAGES",json.dumps(data))
output = q / "Экраны.html"
if output.is_symlink():
    sys.exit("Refusing to overwrite a symlink")
output.write_text(page, encoding="utf-8")
print(len(data), 'screens', (q/'Экраны.html').stat().st_size)
