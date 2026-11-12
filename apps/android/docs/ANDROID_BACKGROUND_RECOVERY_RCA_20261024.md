# iDrug Connections: восстановление VPN после фона и сна

> Это исходный исследовательский снимок. Последующие исправления транспорта, сетевых событий, JNI и результаты release-сборок описаны в [BACKGROUND_RECOVERY_IMPLEMENTATION_20261024.md](BACKGROUND_RECOVERY_IMPLEMENTATION_20261024.md). Перечень оставшихся задач ниже относится к состоянию до этого этапа.

Дата исследования: 24 октября 2026. ADB, физическое Android-устройство, logcat и пользовательские логи не использовались. Сеть была доступна; референсные репозитории действительно загружены и прочитаны.

## 1. Результат и граница доказательств

**Наиболее сильная найденная причина для AmneziaWG — потерянный при сборке suspend-aware Go runtime.** В библиотеке, реально включённой в выданный website APK v124, `runtime.nanotime1` вызывает часы с ID 1 (`CLOCK_MONOTONIC`), а официальный WireGuard Android специально собирает Go с ID 7 (`CLOCK_BOOTTIME`). Первый вариант не учитывает глубокий сон Android, второй учитывает.

Это непосредственно влияет на используемый AWG-код: возраст Noise keypair и ограничение повторного handshake вычисляются через `time.Since`, а таймеры восстановления используют Go timers. Если телефон спал, а сервер продолжал работать, клиент может считать ещё пригодным ключ, который сервер уже отклоняет. После возвращения приложения новые данные сначала уходят со старым ключом; восстановление ждёт следующего события или таймера handshake. Android Network при этом может остаться прежним, поэтому наш обработчик смены сети ничего не перезапускает. Kotlin продолжает показывать CONNECTED, поскольку он проверяет создание backend, а не актуальный handshake.

**Доказано:** неверный clock ID в конкретных бинарниках, использование этих бинарников приложением, зависимость возрастных проверок AWG от этих часов, отсутствие специального recovery при пробуждении на неизменившейся сети, а также исправленный clock ID в новой библиотеке и собранном APK.

**Не доказано без runtime:** что именно этот путь объясняет каждый наблюдавшийся пользователем эпизод; длительность реального suspend/NAT lifetime; фактическая задержка до/после на Android. Обычное выключение экрана не означает, что ядро устройства немедленно вошло в suspend.

Для VLESS/XHTTP найден такой же выбор часов внутри libXray. Он способен продлить жизнь устаревшим pooled-соединениям и таймерам после suspend, но переносить на него AWG-механизм истечения ключей нельзя. Вклад в конкретные симптомы VLESS остаётся **обоснованной гипотезой**, а не доказанным единственным root cause.

Дополнительно обнаружены ограничения обработки LinkProperties, избыточная полная пересборка VPN при сетевых событиях, кэшированный статус native readiness и неограниченное ожидание reconfigure. Они разобраны ниже отдельно; исправление часов не объявляется исправлением всех этих механизмов.

## 2. Какие исходники исследованы

| Вариант | Путь | База | Фактическая архитектура |
|---|---|---|---|
| Play | `/home/bykk/projects/iDrugConnections-googleplay` | snapshot release 123, 2.0.85; без `.git` | `:ui`, IDrugVpnService, Xray + HEV, отдельный AWG backend |
| Website | `/home/bykk/projects/iDrugConnections-website` | `846cae4`, 2.0.86 / 124 | Та же VPN-архитектура; другая дистрибуция/OTA |
| Mihomo experiment | `/home/bykk/projects/iDrugConnections-mihomo` | `d7ea163`, 2.0.87 / 125 | `:ui`, ProxyTunnelCore = Xray либо Mihomo; оба через HEV; отдельный native AWG остаётся |
| Старый источник | `/home/bykk/projects/iDrugConnections-git-clean` | 2.0.74 | Исторический источник, не принят за текущую реализацию |

В этих checkout не обнаружены `:tunnel`, `AwgEngine`, `MihomoEngine`, `MihomoVpnService`. Их реальные аналоги: `AmneziaWgTunnel`, `XrayTunnelCore`, `MihomoTunnelCore`, `IDrugVpnService`. В реальном `OutboundProtocol` нет Hysteria2; отдельного работающего Hysteria2 backend в исследованных исходниках не обнаружено. Приписывать ему свойства Xray/WireGuard было бы ошибкой.

До работы website checkout был чистым. В Mihomo уже был изменён `MIHOMO_QA_RESULTS.md`; это чужое изменение сохранено и в наш diff не включено.

## 3. Карта исполнения и владельцы

```text
HomeActivity / HomeViewModel / QuickTileService
  → Application.ConnectionRepository
  → Application.ConnectionController
  → started + bound foreground IDrugVpnService
      → lifecycleRequest + lifecycleStateLock
      → single idrug-vpn-lifecycle executor
      → Android TUN и underlying-network monitoring

VLESS/Trojan/SS/SOCKS/HTTPS:
  TUN → native HEV/lwIP → authenticated loopback SOCKS → libXray → protected physical socket

AmneziaWG:
  TUN detached FD → AmneziaWgTunnel → GoBackend.awgTurnOn
      → AWG Device + StdNetBind → protected UDP sockets → сервер

Mihomo experiment:
  TUN → тот же HEV → authenticated SOCKS → libidrugmihomo.so
      → Mihomo outbound → DefaultSocketHook → VpnService.protect
```

UI не владеет работающим TUN. `HomeActivity.onStop()` отключает UI receiver и обновление account foreground state; он не останавливает VPN. `ConnectionController` и failover coordinator принадлежат Application. `DnsCache` имеет собственный process-owned scope. Отмена `viewModelScope` не отменяет native VPN worker.

Service `onCreate()` публикует liveInstance. `onStartCommand()` принимает START/STOP/SWITCH, а `queueConfig()` публикует новую generation до запуска работы на serial executor. `onBind()` различает system VPN binding и application binder. Собственных `onUnbind()`/`onTaskRemoved()` с уничтожением туннеля не найдено. `onRevoke()` ставит STOP; `onDestroy()` инвалидирует поколение и планирует cleanup. Это не подтверждает гипотезу «Activity закрылась и отменила сетевую корутину».

Service и UI находятся в одном Android-процессе. VPN — foreground `specialUse`; `START_NOT_STICKY`, always-on явно выключен в manifest. Поэтому после **смерти всего процесса** автоматического восстановления последней конфигурации нет. Это отдельная lifecycle-возможность; она не объясняет сама по себе живой TUN с временно зависшими запросами. FGS-лимит Android 15 в шесть часов относится к dataSync/mediaProcessing, а не к фактически используемому VPN specialUse. LatencyTestService — отдельный dataSync service.

Ключевые локальные источники:

- [Application: владельцы controller и scope](/home/bykk/projects/iDrugConnections-website/ui/src/main/java/pw/idrug/connections/Application.kt:33).
- [ConnectionController: service binding и команды](/home/bykk/projects/iDrugConnections-website/ui/src/main/java/pw/idrug/connections/connection/ConnectionController.kt:86).
- [Service lifecycle](/home/bykk/projects/iDrugConnections-website/ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:338).
- [Xray startup](/home/bykk/projects/iDrugConnections-website/ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:753).
- [AWG startup](/home/bykk/projects/iDrugConnections-website/ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:947).
- [Mihomo lifecycle](/home/bykk/projects/iDrugConnections-mihomo/ui/src/main/java/pw/idrug/connections/engine/mihomo/MihomoTunnelCore.kt:21).
- [Mihomo JNI Go boundary](/home/bykk/projects/iDrugConnections-mihomo/scripts/mihomo-native/api.go:39).

### Фактические state machines движков

| Движок | Запуск / состояние READY | Изменение конфигурации / сети | Остановка и ошибки |
|---|---|---|---|
| AWG | `handle=-1 → awgTurnOn(detached FD) → handle>=0 → protect UDP v4/v6`. Service публикует CONNECTED после успешного start. Handshake выполняется внутри Go независимо от этого статуса. | Native rekey/keepalive обслуживаются Go. Android path event в текущем integration layer вызывает полный rebuild, а не отдельный `BindUpdate`. | Неудачный native start закрывает detached FD; неудачный protect вызывает stop. `stop` сначала инвалидирует handle, затем `awgTurnOff`. Возраст ключа/потеря handshake не меняют Kotlin READY. |
| Xray + HEV | `PREPARING → core executor start → local SOCKS listener → CONNECTING → establish TUN → HEV worker → CONNECTED`. Успешный remote dial не является условием CONNECTED. | Reconfigure: quiesce packet consumer → activate нового core → resume либо rollback старого. Network recovery в service использует более тяжёлый полный rebuild. | `stopCallbacks` сериализует завершения; native core останавливается до финальной очистки. HEV READY кэшируется в Kotlin и не сбрасывается сам при неожиданном native worker exit. |
| Mihomo + HEV | Kotlin executor → native lifecycle mutex → load config/listeners → проверка обычного и health listener → READY → тот же HEV/TUN. | Через `XrayRuntimeTransition` останавливается packet consumer; stop/start native core с rollback. Отдельный event-driven `resetNetwork` в исследованной обёртке не обнаружен. | Native `Stop` вызывает suspend/close на shutdown, controller снимается атомарно. Socket hook отвергает создание outbound без актуального owner/protect. Kotlin READY — состояние listener/runtime, не подтверждение удалённого трафика. |

Источники переходов: [AmneziaWgTunnel start/stop](/home/bykk/projects/iDrugConnections-website/ui/src/main/java/pw/idrug/connections/vpn/AmneziaWgTunnel.kt:17), [Xray start/reconfigure](/home/bykk/projects/iDrugConnections-website/ui/src/main/java/pw/idrug/connections/engine/xray/XrayTunnelCore.kt:62), [HEV readiness](/home/bykk/projects/iDrugConnections-website/ui/src/main/java/pw/idrug/connections/engine/xray/HevTunnel.kt:21), [Mihomo start/reconfigure](/home/bykk/projects/iDrugConnections-mihomo/ui/src/main/java/pw/idrug/connections/engine/mihomo/MihomoTunnelCore.kt:37).

## 4. Root cause: часы внутри реально поставляемого AWG

### 4.1 Бинарное доказательство

Исходный `ui/libs/amneziawg-tunnel-3.1.20260814.aar`:

```text
AAR SHA-256: efd854265ecac295eefa7a01bdfa13f63a49f20caaa6ad61184211ad63551cb7
libwg-go.so SHA-256: 8bd1d044fcf1828924981bb8b1d66571b884c16d2d779de603d5b359d6ed4416
Go build info: go1.25.0, GOOS=android, GOARCH=arm64
dependency: github.com/amnezia-vpn/amneziawg-go/v3 v3.1.20260814
runtime.nanotime1: 0x120620
clock-ID load: ORR W0, WZR, #1
```

Из `/mnt/c/Users/bykk/Downloads/iDRUG-2.0.86-v124-website.apk` извлечена та же библиотека, SHA-256 совпал. Базовые AAR в Play/website/Mihomo checkout тоже совпали. Следовательно, исследуется не забытый файл рядом с проектом, а реально поставленный backend.

У stripped AWG ELF адрес функции восстановлен по Go pclntab и ELF RELA, затем проверены ARM64-инструкции. Для libXray исходного AAR функция также дизассемблирована: `runtime.nanotime1.abi0`, `ORRW $1, ZR, R0`. Проверка не основана на строке «boottime» в исходниках или названии библиотеки.

### 4.2 Почему патч мог потеряться

В pinned AWG Android upstream `5c16489e2cd9ed3a0a7a27c7445bba5238132f86`:

- [Makefile L23](https://github.com/amnezia-vpn/amneziawg-android/blob/5c16489e2cd9ed3a0a7a27c7445bba5238132f86/tunnel/tools/libwg-go/Makefile#L23) выбирает Go 1.24.2.
- [Makefile L40](https://github.com/amnezia-vpn/amneziawg-android/blob/5c16489e2cd9ed3a0a7a27c7445bba5238132f86/tunnel/tools/libwg-go/Makefile#L40) применяет runtime patch к этой копии Go.
- [go.mod L3](https://github.com/amnezia-vpn/amneziawg-android/blob/5c16489e2cd9ed3a0a7a27c7445bba5238132f86/tunnel/tools/libwg-go/go.mod#L3) уже требует Go 1.25.0.

При автоматическом выборе toolchain такой конфликт способен переключить сборку на другой, непропатченный Go. В нашем артефакте действительно Go 1.25.0 и непропатченные часы. **Историческую точную команду сборки AAR восстановить нельзя**; поэтому сам механизм auto-switch — установленная возможность и сильное объяснение происхождения, а не выдуманная запись build log. Бинарный дефект от этого не зависит.

### 4.3 Полная цепочка задержки

AWG Go закреплён на `1b86b2ae0e493e7ea93f8c1a0f0cb6735b1551f1`:

1. [noise-protocol.go L572](https://github.com/amnezia-vpn/amneziawg-go/blob/1b86b2ae0e493e7ea93f8c1a0f0cb6735b1551f1/device/noise-protocol.go#L572): keypair получает `time.Now()` с monotonic component.
2. Телефон входит в kernel suspend. Linux CLOCK_MONOTONIC не прибавляет этот период, сервер продолжает отсчитывать время.
3. Возвращается приложение и отправляет данные в тот же TUN. [send.go L436](https://github.com/amnezia-vpn/amneziawg-go/blob/1b86b2ae0e493e7ea93f8c1a0f0cb6735b1551f1/device/send.go#L436), `SendStagedPackets()`, проверяет `time.Since(keypair.created)`.
4. По часам клиента старый ключ может ещё не достигнуть RejectAfterTime. По часам сервера он уже истёк; [receive.go L196](https://github.com/amnezia-vpn/amneziawg-go/blob/1b86b2ae0e493e7ea93f8c1a0f0cb6735b1551f1/device/receive.go#L196) отвергает такой keypair.
5. [send.go L291](https://github.com/amnezia-vpn/amneziawg-go/blob/1b86b2ae0e493e7ea93f8c1a0f0cb6735b1551f1/device/send.go#L291) использует тот же clock для rekey. [send.go L105](https://github.com/amnezia-vpn/amneziawg-go/blob/1b86b2ae0e493e7ea93f8c1a0f0cb6735b1551f1/device/send.go#L105) также ограничивает повторный handshake по `time.Since(lastSentHandshake)`.
6. Восстановление может ждать [timers.go L248](https://github.com/amnezia-vpn/amneziawg-go/blob/1b86b2ae0e493e7ea93f8c1a0f0cb6735b1551f1/device/timers.go#L248). При стандартных настройках newHandshakeTimeout = KeepaliveTimeout 10s + RekeyTimeout 5s, плюс jitter; настройки AWG могут менять значения.
7. Android Network ID/transport может вообще не измениться. `refreshNetworkPathAfterWake()` сравнивает существующий путь, а не возраст ключей; принудительного вмешательства не происходит.
8. `AmneziaWgTunnel.isReady` остаётся `handle >= 0`. UI CONNECTED не означает, что пришёл ответ handshake.

Конкретный пример: ключ создан, через 10 секунд телефон спит 20 минут. На сервере его возраст около 1210 секунд; у клиента с MONOTONIC может остаться около 10 секунд. С BOOTTIME обе стороны учитывают прошедшее время, и уже существующий путь `SendStagedPackets → SendHandshakeInitiation` выбирает новое рукопожатие. Для этого не нужно каждый раз пересоздавать Android TUN или перебирать профили.

WireGuard Android прямо решает этот класс проблемы в [goruntime-boottime-over-monotonic.diff](https://github.com/WireGuard/wireguard-android/blob/e7b3a3c118836e112620b1302a8ba1873ad4daac/tunnel/tools/libwg-go/goruntime-boottime-over-monotonic.diff#L4) и [Makefile](https://github.com/WireGuard/wireguard-android/blob/e7b3a3c118836e112620b1302a8ba1873ad4daac/tunnel/tools/libwg-go/Makefile#L40). Важно: комментарий старого upstream patch о Linux 4.17 не используется как доказательство, что MONOTONIC учитывает сон на современных ядрах. Проверяется фактический clock ID; семантика suspend описана в [Go time](https://pkg.go.dev/time#hdr-Monotonic_Clocks) и [Android SystemClock](https://developer.android.com/reference/android/os/SystemClock).

## 5. Xray, Mihomo и остальные конкурирующие причины

### Xray transport после idle

`XrayTunnelCore.start()` подтверждает локальный SOCKS listener; удалённый transport создаётся при пользовательском dial. `isReady` не является проверкой сервера. Xray generation имеет отдельный executor; при штатном stop закрываются core, DNS и pooled transports. Android socket controller защищает новые fd до dial; optional network bind не превращён в обязательное условие успешного protect.

В закреплённом Xray `52a412d9e2f5` XHTTP HTTP/2 использует [ReadIdleTimeout](https://github.com/XTLS/Xray-core/blob/52a412d9e2f5/transport/internet/splithttp/dialer.go), а [common/net/net.go](https://github.com/XTLS/Xray-core/blob/52a412d9e2f5/common/net/net.go#L14) задаёт ConnIdleTimeout 300s и ChromeH2KeepAlivePeriod 45s. gRPC keepalive зависит от параметров профиля; минимальный connect timeout в исследованной интеграции — 5s. Если runtime clock останавливается на suspend, остаток таких интервалов может отрабатываться уже после возвращения приложения. Этот механизм не доказывает, что у каждого VLESS/TCP-профиля задержка именно 45 секунд.

### Сетевые callbacks и полная пересборка

[IDrugVpnService L1800](/home/bykk/projects/iDrugConnections-website/ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:1800) регистрирует service-owned callback, не UI callback. `onAvailable/onLost/onCapabilitiesChanged` coalesce в 1s через main Handler и затем lifecycle executor. `NetworkInterruptionTracker` сохраняет suspension edge даже при быстром resume; это уже реализовано в текущей версии. Старую сентябрьскую ошибку счётчика failover нельзя выдавать за состояние этого checkout: текущая policy учитывает network generation и перед переключением проверяет резервные конфигурации.

**Подтверждённый избыточный путь:** `onCapabilitiesChanged(suspended→resumed)` → tracker → `handlePathUpdate()` → `notifyEnginePathChanged()` → `rebuildTunnelForSwitch()` → stop HEV/AWG/core → start + новый TUN. Service держит continuity FD, но это не сохранение состояния lwIP и не миграция транспортов. При частых handover такой путь объективно имеет больше работы и уничтожает больше сессий, чем transport-only recovery. Реальную долю задержки в конкретном эпизоде статически измерить нельзя.

**Подтверждённая неполнота LinkProperties:** fingerprint включает interfaceName/DNS/domains/private-DNS, но не linkAddresses и routes. После изменения адреса/маршрута на том же Network ID callback может вернуться как `unchanged`, не обновив transport. У Xray fd по возможности привязаны к конкретному Network; такая привязка не мигрирует уже установленный TCP stream на новый локальный адрес.

**Граница:** наличие именно такого LinkProperties-события на устройстве пользователя не установлено. Добавлять новый полный restart при каждом LP callback было бы неправильной компенсацией. Следующее отдельное архитектурное изменение — fingerprint адресов/маршрутов и serial native transport-reset API, сохраняющее TUN; оно требует собственного host integration test на активных TCP/UDP и stale callback generations. В этом исправлении новый путь restart не добавлен.

`setUnderlyingNetworks()` и `protect()` не взаимозаменяемы. В коде первая операция сообщает Android используемые каналы, вторая исключает transport socket из VPN. AWG сокеты сейчас защищаются, но явно к Network не bind-ятся; переносить на них правила pinned Xray TCP нельзя.

### Статус Connected и смерть native worker

- Xray CONNECTED выставляется после запуска local core + HEV, не после внешнего HTTPS.
- AWG CONNECTED выставляется после native handle и protect, не после успешного handshake.
- `HevTunnel.isReady` — cached boolean; native `hev-jni.c::thread_handler` сбрасывает атомарный `is_running` после выхода worker, но не отправляет это событие Kotlin. Возможен stale readiness, если native reader завершился неожиданно. Связь такого выхода именно со сном не доказана.
- Правильное отдельное исправление этой ветки — generation-tagged native completion event в service и публикация ERROR/восстановления; подмена этого механизма частым polling не требуется. Одной замены getter недостаточно: controller также отображает lifecycleState.

### Корутины, блокировки, FD и таймауты

Проверены Application scope, controller binder ownership, service serial executor, core executor, stop completion queue, runtime transition rollback, native worker/join, retained TUN FD и DnsCache generations.

Подтверждения Activity-owned cancellation, забытых UI unbind, постоянно захваченного mutex или запуска нескольких TUN readers одновременно в штатном happy path не найдено. `XrayRuntimeTransition` сначала останавливает packet consumer и generation-check не даёт старым finalizer остановить новый START. Это полезные гарантии, их нельзя удалить ради ускорения.

Точные места независимых ограничений: [LP callback, L1860](/home/bykk/projects/iDrugConnections-website/ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:1860), [wake path, L1993](/home/bykk/projects/iDrugConnections-website/ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:1993), [path decision, L2094](/home/bykk/projects/iDrugConnections-website/ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:2094), [rebuild dispatch, L2154](/home/bykk/projects/iDrugConnections-website/ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:2154), [ожидание packet transition, L321](/home/bykk/projects/iDrugConnections-website/ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:321), [проверка running, L2533](/home/bykk/projects/iDrugConnections-website/ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:2533).

Остался отдельный риск: `awaitPacketTransition()` делает неограниченный `latch.await()`; если native stop/reconfigure никогда не завершится, один lifecycle executor не обслужит следующие команды. В текущем исследовании нет доказательства native hang. Просто добавить timeout и запустить второго владельца HEV/TUN было бы опасно. Для устранения нужна схема quarantine/deferred cleanup либо изоляция аварийного native процесса, с проверкой единственного владельца FD.

### DNS и HEV

`DnsCache` network-generation scoped; старые async ответы не могут наполнить новый cache. Bootstrap Xray разрешается через Android physical Network с deadline 4s, без рекурсии в VPN. Bounded async resolution и ограниченные legacy workers не подтверждают гипотезу бесконечной очереди DNS после Activity recreation. На LP DNS change есть cache invalidation. Это, однако, не равно сбросу уже открытого DoH/HTTP2 connection внутри ядра.

HEV сохраняет TCP slow timer 500ms; fast timer отключается только без ACK/FIN/refused-data работы. Проверки реального lwIP подтвердили retransmission и TIME_WAIT. Его task timers используют CLOCK_MONOTONIC, а session timeout в Kotlin — TCP 300s / UDP 60s. Это может продлевать локальное время жизни сессий относительно wall-time, но переносить patch Go clock на все lwIP ticks без отдельного исследования нельзя. TCP clock и Noise key age выполняют разные функции. Нагрузочный timer rewrite в этой работе не делался.

## 6. Сравнение с открытыми клиентами

Источники зафиксированы, а не взяты с подвижного `main`:

- **W:** WireGuard Android `e7b3a3c118836e112620b1302a8ba1873ad4daac`; [GoBackend.java](https://github.com/WireGuard/wireguard-android/blob/e7b3a3c118836e112620b1302a8ba1873ad4daac/tunnel/src/main/java/com/wireguard/android/backend/GoBackend.java#L252), [JNI/backend](https://github.com/WireGuard/wireguard-android/blob/e7b3a3c118836e112620b1302a8ba1873ad4daac/tunnel/tools/libwg-go/api-android.go#L84), runtime patch/Makefile выше. Native module `wireguard-go f333402bd9cb`.
- **A:** AmneziaVPN `02838a94d5600bdc4ba9f898d8735cbe7d2f2cdc`; [service](https://github.com/amnezia-vpn/amnezia-client/blob/02838a94d5600bdc4ba9f898d8735cbe7d2f2cdc/client/android/src/org/amnezia/vpn/AmneziaVpnService.kt#L204), [NetworkState](https://github.com/amnezia-vpn/amnezia-client/blob/02838a94d5600bdc4ba9f898d8735cbe7d2f2cdc/client/android/utils/src/main/kotlin/net/NetworkState.kt#L43), [Wireguard protocol adapter](https://github.com/amnezia-vpn/amnezia-client/blob/02838a94d5600bdc4ba9f898d8735cbe7d2f2cdc/client/android/wireguard/src/main/kotlin/org/amnezia/vpn/protocol/wireguard/Wireguard.kt#L157), [manifest processes](https://github.com/amnezia-vpn/amnezia-client/blob/02838a94d5600bdc4ba9f898d8735cbe7d2f2cdc/client/android/AndroidManifest.xml#L153).
- **F:** FlClash 0.9.1 `8d4f9744948751f1273fe871e1d05276fac09b0e`; [service](https://github.com/chen08209/FlClash/blob/8d4f9744948751f1273fe871e1d05276fac09b0e/android/service/src/main/java/com/follow/clash/service/VpnService.kt#L112), [NetworkObserveModule](https://github.com/chen08209/FlClash/blob/8d4f9744948751f1273fe871e1d05276fac09b0e/android/service/src/main/java/com/follow/clash/service/modules/NetworkObserveModule.kt#L49), [controller](https://github.com/chen08209/FlClash/blob/8d4f9744948751f1273fe871e1d05276fac09b0e/android/app/src/main/kotlin/com/follow/clash/ServiceController.kt#L69), [native network reset](https://github.com/chen08209/FlClash/blob/8d4f9744948751f1273fe871e1d05276fac09b0e/core/connection.go#L35). Его Mihomo fork закреплён на `8380d0e7462f061a964323e9bf3129a236fcc5d5` и также прочитан: [tracker.Close](https://github.com/chen08209/Clash.Meta/blob/8380d0e7462f061a964323e9bf3129a236fcc5d5/tunnel/statistic/tracker.go#L111), [resolver.ResetConnection](https://github.com/chen08209/Clash.Meta/blob/8380d0e7462f061a964323e9bf3129a236fcc5d5/component/resolver/resolver.go#L240), [DoH reset](https://github.com/chen08209/Clash.Meta/blob/8380d0e7462f061a964323e9bf3129a236fcc5d5/dns/doh.go#L174).
- **V:** v2rayNG 2.3.13 `01b4630fdd8ba8cebd8aad74683584823942871c`; [CoreVpnService](https://github.com/2dust/v2rayNG/blob/01b4630fdd8ba8cebd8aad74683584823942871c/V2rayNG/app/src/main/java/com/v2ray/ang/service/CoreVpnService.kt#L92), [NetworkMonitor](https://github.com/2dust/v2rayNG/blob/01b4630fdd8ba8cebd8aad74683584823942871c/V2rayNG/app/src/main/java/com/v2ray/ang/service/NetworkMonitor.kt#L56), [reloadCore](https://github.com/2dust/v2rayNG/blob/01b4630fdd8ba8cebd8aad74683584823942871c/V2rayNG/app/src/main/java/com/v2ray/ang/core/CoreServiceManager.kt#L247), [manifest](https://github.com/2dust/v2rayNG/blob/01b4630fdd8ba8cebd8aad74683584823942871c/V2rayNG/app/src/main/AndroidManifest.xml#L218).

Таблица описывает только исследованные пути. «Не обнаружен» не означает доказанное отсутствие во всём продукте.

| Механизм | iDrug | WireGuard W | Amnezia A | FlClash F | v2rayNG V |
|---|---|---|---|---|---|
| VPN Service ownership | IDrugVpnService владеет TUN/native | GoBackend + owner во вложенном VpnService | AmneziaVpnService + protocol adapter | VpnService владеет TUN, ServiceController держит binding | CoreVpnService владеет TUN, CoreServiceManager ядром |
| Lifecycle handling | Serial generation; NOT_STICKY; revoke/destroy cleanup | onDestroy закрывает backend; always-on callback | REDELIVER_INTENT, service scopes, revoke/disconnect | State arbiter + Mutex controller; cleanup native/module | foreground; STICKY после успешного старта; stop on startup failure |
| Network callbacks | Service registerNetworkCallback; 1s coalesce | Не обнаружены в исследованных Java/backend путях | best-matching API31+, requestNetwork старше; validation edge | Service module, physical network list, LP/DNS | requestNetwork физического пути, 1s handover debounce |
| Background independence | Application/service, не viewModel; общий процесс с UI | Backend service не зависит от Activity | Отдельные protocol service processes; service-owned scopes | Native host/controller переживают detach FlutterEngine | Service/core в :daemon, вне UI процесса |
| Underlying network handling | Явное advertisement; Xray optional fd bind; AWG protect-only | setUnderlyingNetworks(null), UDP bind выбирает ОС | validated network вызывает protocol reconnect; явный bind не обнаружен в исследованных WG путях | Выбор preferred network; reset соединений на handover | setUnderlyingNetworks + in-place reload ядра |
| Socket protection | AWG fd и Xray/Mihomo pre-dial JNI hooks | protect V4/V6 после native Up | protect обоих AWG fd, ошибка завершает start | DefaultSocketHook → TunHandler → VpnService.protect | Core callback → ServiceControl.vpnProtect |
| Idle recovery | До исправления Go MONOTONIC; wake только сравнивает путь | Go BOOTTIME + штатные rekey/timers/roaming | Native WG timers; NetworkState reconnect; похожие idle issues открыты | 0.9.1 не усыпляет core в Doze; native connections остаются обслуживаемыми | screen events только notification; handover reload, не универсальный wake reset |
| Transport restart | Сейчас полный TUN/core rebuild на обнаруженный network change | Android restart на каждое network event не обнаружен | WG reconnect пересоздаёт backend/TUN | Close tracked TCP/UDP + DNS connections, TUN сохраняется | stopLoop/startLoop с существующим TUN |
| Race prevention | Request generation, serial executors, transition rollback | Откат config при неудаче setState; эквивалент поколения не обнаружен в GoBackend | connect/disconnect jobs; state gate RECONNECTING | State arbiter + Mutex; atomic native handler; отдельный HandlerThread | start AtomicBoolean, handover cancellation/debounce; reload guard |
| DNS recovery | Network generations Android bootstrap; native DNS заново при restart | Endpoint DNS при activation; event-driven re-resolution не обнаружен | Endpoint resolution при start/reconnect | UpdateSystemDNS + flush cache; ResetConnection закрывает DoH/DoT/DoQ clients | Config/domain resolution при reloadCore |

### Проверенные изменения FlClash в 2026

- 0.8.97 — `db0388057962e83958dd355bc41fc22bfa1e901a`.
- [ae29f38f6bdf1b991a3a004f7e8e91642ebda6f3](https://github.com/chen08209/FlClash/commit/ae29f38f6bdf1b991a3a004f7e8e91642ebda6f3), 5 сентября: переработаны Android lifecycle, arbitration и native build.
- В 0.8.97 реально существовал [SuspendModule L24](https://github.com/chen08209/FlClash/blob/db0388057962e83958dd355bc41fc22bfa1e901a/android/service/src/main/java/com/follow/clash/service/modules/SuspendModule.kt#L24), вызывавший core suspend при screen-off + Doze.
- [1e9955dec67a35f154f02d4000edfc8cb983a25a](https://github.com/chen08209/FlClash/commit/1e9955dec67a35f154f02d4000edfc8cb983a25a), 27 сентября: этот механизм удалён. Обоснование commit: core отклонял разрешённый в Doze трафик и мешал FCM reconnect; resume также запускал лишние проверки.
- [2201c199b8e97bd3a79016fd0323b2215fc846a1](https://github.com/chen08209/FlClash/commit/2201c199b8e97bd3a79016fd0323b2215fc846a1), 14 октября: native calls/events вынесены с main thread. В исследованной 0.9.1 NetworkObserveModule использует свой HandlerThread.

Поэтому копировать «sleep-mode» из 0.8.97 в iDrug было бы ошибкой. Наш Mihomo `tunnel.OnSuspend()` вызывается при shutdown, а не при выключении экрана. Такой же ошибки у iDrug в исследованных ветках не найдено.

### Что реально полезно перенять

1. У WireGuard — suspend-aware native clock и контроль того, какой compiler действительно собрал библиотеку. Это применено.
2. У FlClash — раздельные операции topology update, DNS reset и закрытия старых соединений при сохранении TUN. Это отдельный следующий патч Android/native integration, не подмена исправления clock.
3. У v2rayNG — сохранение VPN interface во время core reload. Его implementation не доказывает восстановление произвольного старого TCP stream или отсутствие idle bugs.
4. Отдельный процесс VPN у Amnezia/v2rayNG уменьшает связанность с UI process lifecycle. Он не исправляет выбор часов внутри Go, поэтому миграция всего iDrug в новый процесс не нужна для найденного root cause.

### Karing: честное ограничение доступа

Checkout Karing `60cfb75daaabd179305a1e6c5201c35c91a63cf2` исследован. Его [pubspec.yaml L176](https://github.com/KaringX/karing/blob/60cfb75daaabd179305a1e6c5201c35c91a63cf2/pubspec.yaml#L176) подключает `vpn_service` из соседнего `../vpn-service`. В репозитории самого Android backend нет; получить `https://github.com/KaringX/vpn-service.git` анонимно не удалось. Поэтому Karing не используется как доказательство конкретного native recovery механизма. Manifest/TileService и вызов внешнего VpnServiceImpl не заменяют чтения реализации.

## 7. Issues/PR: гипотезы, а не доказательства iDrug

- [Amnezia #3084](https://github.com/amnezia-vpn/amnezia-client/issues/3084): задержка Telegram после ожидания на AWG. Сопоставимый симптом; вывод о clock сделан по бинарнику и исходникам iDrug/AWG, не по этому сообщению.
- [Amnezia #3255](https://github.com/amnezia-vpn/amnezia-client/issues/3255) и [#3304](https://github.com/amnezia-vpn/amnezia-client/issues/3304): Connected без трафика после idle/split tunneling. Открытые сообщения показывают, что референсный клиент не следует считать безошибочным.
- [v2rayNG #6015](https://github.com/2dust/v2rayNG/issues/6015): длительные idle TCP-сессии и свежий работающий connectivity test. Новый HTTPS success не доказывает исправность всех старых потоков.
- [v2rayNG #6228](https://github.com/2dust/v2rayNG/issues/6228), [PR #6229](https://github.com/2dust/v2rayNG/pull/6229): WebView recovery с неверного thread ломал handover reload. У нас соответствующего WebView browser dialer не обнаружено; этот дефект не приписывается iDrug.
- [sing-box #3402](https://github.com/SagerNet/sing-box/issues/3402): обсуждается WireGuard clock patch. Использовано как указатель на первичный исходник WireGuard, не как доказательство нашего дефекта.
- [Go #24595](https://github.com/golang/go/issues/24595): контекст выбора suspend-aware clock. Не является обещанием, что upstream Go автоматически применяет нужный clock на нашем Android ABI.

## 8. Внесённые изменения

Минимальный production diff касается сборки native runtime; сетевые протоколы, параметры шифрования, keepalive интервалы и UI не менялись.

1. [scripts/prepare-android-go.sh](/home/bykk/projects/iDrugConnections-website/scripts/prepare-android-go.sh:1): создаёт отдельную копию закреплённого Go; применяет ARM64 BOOTTIME patch. Системный Go и общий module cache не патчатся. Дальнейшая сборка использует `GOTOOLCHAIN=local`, поэтому скрытый auto-upgrade невозможен.
2. [android-arm64-boottime.patch](/home/bykk/projects/iDrugConnections-website/scripts/go-runtime/android-arm64-boottime.patch:1): меняет только clock, используемый ARM64 `runtime.nanotime1`.
3. [build-awg-boottime.sh](/home/bykk/projects/iDrugConnections-website/scripts/build-awg-boottime.sh:1): пересобирает тот же AWG module/commit с Go 1.25.0; проверяет source archive и оригинальный AAR по SHA-256. Сохраняет original classes.jar/manifest/helper libraries, заменяет только libwg-go.so.
4. [build-patched-xray.sh](/home/bykk/projects/iDrugConnections-website/scripts/build-patched-xray.sh:9): тот же Xray/libXray и тот же Go 1.27.1, но с private patched runtime; проверка готового AAR перед публикацией build output.
5. [ui/build.gradle.kts](/home/bykk/projects/iDrugConnections-website/ui/build.gradle.kts:125): зависимости/inputs учитывают runtime patch и новый AWG build artifact.
6. [verify-boottime.go](/home/bykk/projects/iDrugConnections-website/scripts/go-runtime/verify-boottime.go:1): проверяет функцию в ELF, включая stripped библиотеки через pclntab + ELF RELA/moduledata. Читает также APK/AAB/AAR. Неизвестная инструкция/ABI и ненайденная функция завершают проверку ошибкой.
7. Та же защита добавлена в Play checkout и в эксперимент Mihomo. [build-mihomo.sh](/home/bykk/projects/iDrugConnections-mihomo/scripts/build-mihomo.sh:1) также закрепляет private runtime и проверяет собранную libidrugmihomo.so.

Смысл production diff:

```diff
- export GOTOOLCHAIN=go1.27.1
+ GOROOT=$(bash scripts/prepare-android-go.sh go1.27.1)
+ export GOTOOLCHAIN=local PATH="$GOROOT/bin:$PATH"

- #define CLOCK_MONOTONIC 1
+ #define CLOCK_BOOTTIME 7
- MOVW $CLOCK_MONOTONIC, R0
+ MOVW $CLOCK_BOOTTIME, R0

- implementation(files("libs/amneziawg-tunnel-3.1.20260814.aar"))
+ implementation(files(boottimeAwgAar).builtBy(buildBoottimeAwg))
```

При прогоне полного существующего Xray suite обнаружено отдельное устаревание **test harness**: экспортированный Kotlin config уже требует SOCKS password auth, а тестовые клиенты подключались без него. Ошибка воспроизведена и с исходным непропатченным Go на host. Исправлены только synthetic credentials в `routing_dns_test.go`/`runtime_test.go`; production authentication не отключалась. Это позволило действительно проверить DNS/routing/runtime generation suites, а не скрыть красные тесты.

Полный source diff основного website checkout: [BACKGROUND_RECOVERY_FIX_20261024.patch](/home/bykk/projects/iDrugConnections-website/docs/BACKGROUND_RECOVERY_FIX_20261024.patch). Проверен `git apply --reverse --check` на текущем дереве. Дополнительное изменение native build script экспериментального Mihomo: [BACKGROUND_RECOVERY_MIHOMO_EXTRA_20261024.patch](/home/bykk/projects/iDrugConnections-website/docs/BACKGROUND_RECOVERY_MIHOMO_EXTRA_20261024.patch). Последний файл показывает только Mihomo build script; это не самостоятельный полный патч всего экспериментального checkout.

Новый watchdog, wake lock, screen-on restart, автоматический перебор профилей или периодическая проверка всех серверов не добавлены.

## 9. Проверки и результаты

Выполненные на этой машине проверки:

| Проверка | Результат |
|---|---|
| Проверка старого AWG AAR | Ожидаемая ошибка: clock_id=1 |
| Clock verifier unit tests | PASS; известные ARM64 #1/#7 и отказ на неизвестном/неоднозначном коде |
| Новый AWG ELF/AAR | PASS; clock_id=7, runtime.nanotime1=0x1245f0 |
| Старый APK v124 против входного AWG | Совпадение SHA-256 libwg-go.so |
| classes.jar/JNI exports AWG до/после | Совпали |
| AWG ELF LOAD alignment | 0x4000; RELRO присутствует |
| AWG upstream device/conn, `go test -race` | PASS |
| HEV TCP ASan/UBSan host harness | PASS |
| Реальный lwIP timer harness | PASS: retransmission, ACK/FIN/refused data, TIME_WAIT, UDP admission |
| Release JVM tests website | 378 тестов, 74 suites; errors=0, failures=0, skipped=0; заново выполнены через `--rerun` |
| Xray native suites | PASS: wrapper, runtime/routing/DNS, controller, FakeDNS, gRPC/XHTTP; включая race-прогоны |
| `:ui:assembleDebug` website | BUILD SUCCESSFUL |
| Проверка окончательного debug APK после strip/packaging | AWG clock_id=7 и Xray clock_id=7 |
| Mihomo Android native build | PASS; clock_id=7, runtime.nanotime1=0x1819ea0 |
| Mihomo native race suite | PASS; lifecycle/protection/health + loopback AWG packet interoperability 0/2/3 |

Mihomo optional tests Android compiler fixtures и Xray/VLESS interoperability не запускались без их fixture inputs; device lab test был SKIP, устройство не использовалось. Host race suite не исполняет ARM64-код Android, поэтому отдельно необходима и выполнена проверка ARM64 ELF. Полная Play- и Mihomo-APK сборка этой работой пока не заявляется: основной собранный APK — website checkout; native Mihomo проверен отдельно.

Воспроизведение основных проверок:

```bash
cd /home/bykk/projects/iDrugConnections-website
go test scripts/go-runtime/verify-boottime.go scripts/go-runtime/verify-boottime_test.go
bash scripts/build-awg-boottime.sh
bash scripts/build-patched-xray.sh test
bash scripts/test-hev-tcp.sh
bash scripts/test-hev-lwip-timer.sh
./gradlew -I scripts/release-unit-tests.init.gradle :ui:testReleaseUnitTest --rerun :ui:assembleDebug --max-workers=2
go run scripts/go-runtime/verify-boottime.go ui/build/outputs/apk/debug/ui-debug.apk
```

Рабочая папка доказательств и полных build/test logs: `/tmp/idrug-background-rca-20261024.ATndqU`. Сравнение clocks выполняется также по извлечённым ранее поставленным библиотекам, а не только по новым исходникам.

## 10. Что можно заключить после исправления

В конкретном поставленном backend найден и исправлен реальный дефект clock integration, который объясняет AWG recovery после kernel suspend через проверяемую цепочку key age → старый ключ → ожидание handshake. На первой отправке после сна движок теперь получает корректный возраст ключей и может использовать штатное восстановление без нового Android TUN.

Это не гарантия восстановления любого старого TCP stream, доступности UDP у оператора, отсутствия NAT-смены без topology event или исправности remote server. Для Xray/Mihomo исправлены native clock semantics, но универсальная причинность всех VLESS-задержек не установлена. Полный TUN rebuild на topology change, пропущенные LP address/route updates и stale native readiness остаются отдельными описанными техническими задачами. Они не замаскированы общим watchdog и не объявлены устранёнными.
