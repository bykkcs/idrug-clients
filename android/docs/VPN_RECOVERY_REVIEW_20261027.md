# Восстановление VPN: Xray, Mihomo и Android-обвязка

Дата: 27 октября 2026. Проверенная сборка: **132 / 2.0.93-recovery-test**.

Область: текущий рабочий проект, а не только Mihomo. Проверены общий VpnService, контроллер соединения, выбор физической сети, DNS, Xray/libXray, Mihomo, HEV/TUN и AWG. ADB и устройство не использовались. Продакшен и настройки серверов не изменялись.

## Вывод и граница доказательств

Обнаружены несколько независимых дефектов. Два дефекта Mihomo воспроизведены настоящими локальными DNS/HTTP-запросами до исправления и устранены повторным прогоном тех же тестов. Для общей Android-обвязки подтверждены неправильные ветки lifecycle и время жизни DNS-задач; добавлены JVM-тесты на выделенные политики. Это не измерение задержки Telegram или батареи на телефоне.

Главное различие сценариев:

- При смене или возвращении физической сети сохраняем TUN и восстанавливаем транспорт. UI не является владельцем этого процесса.
- После уничтожения всего процесса никакие его сокеты и TCP-сессии сохранить нельзя. Нужен безопасный новый запуск сервиса по сохранённому намерению пользователя.
- Отсутствие радио/сети само по себе не означает поломку сервера. Проверки здоровья не должны помечать серверы нерабочими из-за локального офлайна.

## Фактические цепочки

**Обычное подключение обоих ядер:** `ConnectionController → START/SWITCH intent + nonce → IDrugVpnService.queueValidatedConfig → queueConfig → lifecycleExecutor → startVpnBlocking → ProxyTunnelCore.start → локальный SOCKS → HEV → Android TUN`. Native core и сервис имеют свои последовательные исполнители; они не находятся в Activity lifecycleScope. `onBind` предоставляет binder; отвязка интерфейса не является командой STOP.

**Смена сети:** `ConnectivityManager callback → HandlerThread → debounce 200 мс → handleBestPathUpdate → handlePathUpdate → notifyEnginePathChanged → core.recoverNetwork`. Подготовка нового пути проверяет актуальность запроса, выбирает Android Network и меняет DNS-поколение. Отмена/STOP не позволяет старому завершению опубликовать CONNECTED для нового запроса.

- **Xray:** `XrayTunnelCore.recoverNetwork` останавливает старый runtime, выполняет prepareNetwork, устанавливает Android DNS resolver, запускает runtime и проверяет SOCKS-listeners. Android TUN сохраняется. Это перезапуск Xray runtime, а не бесшовная миграция существующих TCP-сессий.
- **Mihomo:** `MihomoTunnelCore.recoverNetwork → PauseNetwork → drain защищённых физических сокетов + закрытие tracked connections + очистка forward DNS → prepareNetwork → ResumeNetwork`. Сохраняются listeners, providers, TUN и обратные fake-IP отображения. Удалённые соединения приложения открывают заново.
- **AWG:** отдельный `recoverNetwork` и переоткрытие его транспорта; особенности VLESS к нему не перенесены.

`protect(fd)` выводит сокет из VPN-маршрута; выбор/привязка Network задаёт физический путь; `setUnderlyingNetworks` сообщает Android о нижележащей сети. Эти операции не взаимозаменяемы. Сохранён существующий контроль поколения владельца сокетов.

**После убийства процесса:** `Android null-intent sticky restart → немедленный foreground → restoreAfterProcessDeath → claimRestart → проверка VPN permission/consent/доступа к профилю → загрузка актуальной конфигурации и маршрутов → queueConfig`. В журнале хранится только ID конфигурации. При отсутствии физической сети запуск ждёт callback; новое ядро в цикле не создаётся.

## Найденные проблемы и изменения

Строки относятся к состоянию исходников сборки 132. P1 — может блокировать/существенно задерживать восстановление; P2 — лишняя работа или менее частый сценарий.

| Приоритет | Проблема | Подтверждение | Сложность / риск регрессии |
|---|---|---|---|
| P1 | Нет восстановления сервиса после уничтожения процесса | Исходная ветка null intent вызывала stopSelf, возвращался START_NOT_STICKY | Средняя / средний: новый путь lifecycle |
| P1 | Старое DNS-поколение занимало лимит запросов после ухода сети | Код независимого process scope и лимита 32; тест отмены всех владельцев | Средняя / низкий–средний |
| P1 | Mihomo продолжал выдавать forward DNS прежней сети | Реальный DNS regression: до исправления возвращался старый IP | Низкая / средний: очистка DNS при handover |
| P1 | Проверка Mihomo после handover использовала закэшированный предыдущий раунд | Реальный HTTP regression: новый запрос не отправлялся | Средняя / средний: конкуренция раундов |
| P1 | Потеря offline/online события во время health check | Анализ порядка подписки на событие; контролируемый concurrent test | Средняя / средний |
| P2 | Resume мог открыть health gate по устаревшему значению доступности | Допустимое межпоточное чередование atomic Load/Store | Низкая / низкий |
| P2 | Wake-проверка пропускала сервис с живыми ресурсами в ERROR | Условие `!isRunning` до исправления | Низкая / низкий |
| P2 | Внешний failover просыпался каждые 12 с при определённом офлайне | Цикл coordinator; теперь ожидание события | Низкая / низкий–средний |
| P2 | Восстановление могло использовать effective routing от незавершённого переключения | Чтение общей сохранённой proxyMode вместо вычисления для текущего config | Низкая / низкий |

### 1. Уничтожение процесса: общий фикс Xray/Mihomo/AWG

Файлы: `ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:431`, `:442`, `:651`, `:730`, `:909`; новые `VpnRestartJournal.kt` и `VpnRestartStore.kt` в том же каталоге.

До изменения Android не получал запрос на sticky-восстановление, а null-intent путь явно завершал сервис. Сохранение состояния экраном или native keepalive не могло исправить уничтожение процесса.

Добавлен START_STICKY с журналом принятого START/SWITCH. STOP и revoke очищают намерение; другой boot, удалённый/заблокированный профиль, отсутствие VPN-разрешения или consent запрещают восстановление. Применяется актуальная сохранённая конфигурация, очищаются временные resolvedIP, перечитываются правила приложений. Не сохраняется дубликат ключей/подписки в журнале.

Ограничение — не более трёх системных восстановлений за десятиминутное окно. Бюджет расходуется **до** запуска native, поэтому падение native не создаёт неограниченный crash loop. Автоматическое переключение не обнуляет бюджет; ручной новый START обнуляет. Ошибка записи журнала не даёт разрешения на запуск. Сетевой офлайн обрабатывается callback, а не повторными запусками ядра.

Тесты: `VpnRestartJournalTest.kt:10` — шесть сценариев, включая STOP между процессами, другой boot, crash loop и отказ durable write. Они проверяют политику, не фактический LMK Android. Android может задержать sticky restart; force-stop и перезагрузка намеренно не обходятся. Always-on этим изменением не включается.

### 2. DNS Android: особенно важно для Xray и AWG

Файлы: `ui/src/main/java/pw/idrug/connections/engine/vpn/util/DnsCache.kt:154`, `:294`, `:412`; новый `DnsQueryGeneration.kt`; вызовы из `IDrugVpnService.kt:2353`, `:2433`.

Цепочка дефекта: `пачка DNS старого Network → detached CoroutineScope → networkGeneration меняется → результаты больше не кэшируются, но сами запросы живут до 16 с → общий semaphore на 32 запроса занят → DNS нового Network получает отказ/задержку`. Отбрасывать только результат было недостаточно.

Теперь каждый Network generation владеет отдельным scope. Handover/offline отменяет старые задачи, платформенные CancellationSignal и освобождает permits. Cleanup находится в `invokeOnCompletion`, поэтому работает даже при отмене до выполнения тела корутины. Старый wait получает пустой результат, а не IP ушедшей сети. Refresh активного proxy-domain также переведён с блокирующего отдельного executor на отменяемый async resolver. TTL измеряется elapsedRealtime вместо wall clock.

Тесты: `DnsQueryGenerationTest.kt:12`, `:30` — отмена 32 старых задач и cleanup; stale captured generation не начинает новый DNS. Реальная доставка CancellationSignal на Android 15/16 ещё требует устройства. Legacy синхронный resolver не объявлен магически прерываемым; используемые Xray/AWG пути вызывают async API.

### 3. Mihomo: forward DNS после смены сети

Файл: `scripts/mihomo-native/api.go:218`, `:232`, `:265`.

Раньше Pause/Resume вызывали асинхронный `resolver.ResetConnection()`. Закрытие pooled DNS connections не очищает кэш ответов. При доступном новом Network домен продолжал указывать на адрес прежней сети; отдельный async reset мог также пересечься с новым поколением DNS-сокетов.

Теперь ResetConnection и ClearCache выполняются синхронно в Pause, пока новые физические dial запрещены. DefaultResolver в закреплённом Mihomo — композиция default/proxy/direct resolver; очищаются эти forward-кэши и SystemResolver. Fake-IP reverse mapping не очищается: приложения могут продолжать обращаться к уже выданным синтетическим адресам.

За основу взят механизм FlClash `handleResetNetwork`: закрыть старые соединения и сбросить DNS. API адаптирован к нашему закреплённому core, где нет идентичного `dns.ClearAll()`.

Доказательство: `scripts/mihomo-native/dns_handover_test.go:17`. Локальный UDP DNS выдаёт адрес A с TTL 3600, после Pause/Resume начинает выдавать B. До фикса default/proxy/direct возвращали A; после фикса получают B, mapper сохраняется. Лог исходного падения: `dns-before.log`.

### 4. Mihomo: health checks при быстром обрыве и восстановлении

Файлы: `scripts/mihomo-patches/physical-network.patch` (патч `adapter/provider/healthcheck.go:44`, `:110` в собранном core), новые `scripts/native-path/health.go:11`, `scripts/mihomo-patches/provider_health_test.go:13`.

Две разные причины задержки:

1. После обрыва и возврата сети cached single-flight раунд мог считаться уже выполненным до истечения своей секунды. Повторный вызов check не означал новый запрос. При отменённом старом раунде оценка серверов оставалась неактуальной до следующей проверки.
2. Если event channel захватывать после длительной проверки, offline/online внутри неё теряется. Следующий запуск ждёт обычный интервал.

Исправление: отдельный single-flight объект на поколение физической сети, без сброса объекта, которым ещё пользуется старый раунд. Event channel захватывается до проверки. Offline ветка ждёт event/context без ticker и сетевых проб; online запускает свежую проверку. Обычный lazy режим сохранён. Старое поколение не может записать здоровье нового через `Gate.Commit`.

Доказательства: локальный HTTP regression первоначально падал с `recovery reused cached pre-handover health round`, затем прошёл. `TestHealthRecoveryDuringCheckIsNotLost` моделирует событие внутри заблокированной проверки; `TestOfflineHealthDoesNotPollOrProbe` проверяет отсутствие проб и вычислений eligibility в офлайне. Прогоны с Go race detector прошли.

Дополнительно `api.go:246` и `:255` сериализуют callback доступности и Pause/Resume одним коротким mutex. Это предотвращает запись stale true после более нового offline. Специальный Android runtime stress test этой гонки не проводился.

### 5. Wake, внешний failover и routing

- `IDrugVpnService.kt:2237`: wake snapshot допускается при живом core или pending start; ERROR больше не отсекается проверкой isRunning. Здоровый неизменившийся путь не перезапускается из-за включения экрана. Проверка после сна короче 30 с обычно пропускается, ERROR — исключение.
- `connection/AutoFailoverCoordinator.kt:80`: при подтверждённом WAITING_NETWORK coordinator ждёт broadcast вместо повторного 12-секундного polling. Conflated channel сохраняет событие, пришедшее перед receive. Captive portal/неопределённые состояния не переведены на бесконечное ожидание без источника события.
- `IDrugVpnService.kt:2711`: globalProxy пересчитывается для запускаемой конфигурации из user mode и server-managed routing. Это закрывает окно, когда другой, ещё не законченный switch уже записал effective proxyMode.

## Сопоставление с открытыми клиентами

Исходники скачаны и прочитаны по закреплённым commit. Это сравнение механизмов, а не утверждение о превосходстве клиента по замерам батареи.

| Механизм | iDrug после изменений | v2rayNG | FlClash |
|---|---|---|---|
| Владелец VPN | VpnService, собственный lifecycle executor; Activity не владеет native | CoreVpnService + CoreServiceManager; отдельный `:daemon` | VpnService + managed modules; ServiceController держит binding/runtime |
| Системное восстановление | Sticky + durable ID, проверки доступа, ограничение crash loop | Foreground до setup; null/system start, START_STICKY после успешного setup | onStartCommand передаёт запрос через notifyVpnStartRequested; детали политики не приравниваются к нашему журналу |
| Физическая сеть | Пассивный callback, 200 мс debounce; fingerprint, suspension и link-properties | NetworkMonitor.requestNetwork; handover на новый upstream, debounce 1 с | NetworkObserver.registerNetworkCallback; 200 мс debounce, ранжирование интерфейсов и DNS |
| Действие при handover | Xray runtime restart с сохранением TUN; Mihomo pause/drain/resume | reloadCore: stopLoop, rebuild config, launchCore; currentVpnInterface сохраняется | resetNetwork закрывает tracked connections и очищает DNS |
| DNS нового пути | Android cancellation generation; Mihomo forward-cache clear; reverse fake-IP сохранён | Пересборка конфига заново разрешает outbound server domains | updateDNS при изменении списка; resetNetwork → dns.ClearAll |
| Сериализация | Lifecycle request generation + последовательные core executors; native gate epochs | Atomic startup gate, isReloading guard; debounce job | ServiceController Mutex, service modules scope, native configMu |
| Здоровый wake | Snapshot, без обязательного restart и polling watchdog | В исследованных файлах отдельный screen-on watchdog не обнаружен | В исследованных файлах отдельный screen-on watchdog не обнаружен |

**v2rayNG commit `0f961c54c8c9f85c5271778653340025d33772cc`:**

- [CoreVpnService: lifecycle и START_STICKY](https://github.com/2dust/v2rayNG/blob/0f961c54c8c9f85c5271778653340025d33772cc/V2rayNG/app/src/main/java/com/v2ray/ang/service/CoreVpnService.kt#L55).
- [NetworkMonitor: callbacks и handover](https://github.com/2dust/v2rayNG/blob/0f961c54c8c9f85c5271778653340025d33772cc/V2rayNG/app/src/main/java/com/v2ray/ang/service/NetworkMonitor.kt#L56).
- [CoreServiceManager: полный reloadCore](https://github.com/2dust/v2rayNG/blob/0f961c54c8c9f85c5271778653340025d33772cc/V2rayNG/app/src/main/java/com/v2ray/ang/core/CoreServiceManager.kt#L235).
- [Manifest: процесс сервиса](https://github.com/2dust/v2rayNG/blob/0f961c54c8c9f85c5271778653340025d33772cc/V2rayNG/app/src/main/AndroidManifest.xml#L217).

**FlClash commit `7fd417fb9a9a277c6a9339a8ac87f907df7c25f7`:**

- [NetworkObserver: выбранный путь, DNS и resetNetwork](https://github.com/chen08209/FlClash/blob/7fd417fb9a9a277c6a9339a8ac87f907df7c25f7/android/service/src/main/java/com/follow/clash/service/NetworkObserver.kt#L120).
- [Core: JNI/mobile bridge](https://github.com/chen08209/FlClash/blob/7fd417fb9a9a277c6a9339a8ac87f907df7c25f7/android/core/src/main/java/com/follow/clash/core/Core.kt#L17).
- [Go: close connections и DNS clear](https://github.com/chen08209/FlClash/blob/7fd417fb9a9a277c6a9339a8ac87f907df7c25f7/core/connection.go#L35).
- [ServiceController: binding, mutex, teardown](https://github.com/chen08209/FlClash/blob/7fd417fb9a9a277c6a9339a8ac87f907df7c25f7/android/app/src/main/kotlin/com/follow/clash/ServiceController.kt#L31).
- [VpnService: start и TUN ownership](https://github.com/chen08209/FlClash/blob/7fd417fb9a9a277c6a9339a8ac87f907df7c25f7/android/service/src/main/java/com/follow/clash/service/VpnService.kt#L113).

Дополнительно проверен [WireGuard GoBackend](https://github.com/WireGuard/wireguard-android/blob/e7b3a3c118836e112620b1302a8ba1873ad4daac/tunnel/src/main/java/com/wireguard/android/backend/GoBackend.java): отдельное владение TUN, передача FD native и защита UDP sockets. Это референс для AWG lifecycle, а не рецепт восстановления VLESS. Более раннее исследование остальных клиентов и истории FlClash находится в `ANDROID_BACKGROUND_RECOVERY_RCA_20261024.md`; текущее сравнение не выдаёт повторно нечитанные head Amnezia/Karing за новую проверку.

Перенесён именно принцип FlClash сброса соединений/DNS и использован референс sticky/native recovery v2rayNG. Сервисы не копировались целиком: модели владения TUN, fake-IP, конфигами и UI различаются. RequestNetwork ради поддержания сети, безусловный forceGC, sleep на основном потоке и постоянный watchdog не добавлялись.

Документация Android: [sticky service semantics](https://developer.android.com/reference/android/app/Service#START_STICKY), [сетевые callback и состояние сети](https://developer.android.com/develop/connectivity/network-ops/reading-network-state), [Doze и ограничения фоновой работы](https://developer.android.com/training/monitoring-device-state/doze-standby). Doze не объявлен единственной причиной наших дефектов.

## Что уже было корректным и сохранено

- Фильтрация VPN Network при выборе физического пути, контроль NOT_SUSPENDED, смены DNS/маршрутов, generation токены и ограниченные retry после ошибки native transition.
- Тесты Xray на закрытие старых streams и сохранение proxy-контракта, gRPC/XHTTP cleanup, fake-DNS continuity; это предшествующие исправления, а не новые изменения Xray native в этой итерации.
- Поправка Go CLOCK_BOOTTIME и таймеров HEV/lwIP. Она проверена в **упакованном** APK, а не только в исходниках.
- Предыдущее исправление Mihomo route-only/TLS: домен, определённый sniffing, используется для маршрута без подмены целевого адреса подключения. Негативные TLS-проверки не отключены.
- Разрешённое подмножество Xray JSON для Mihomo проверяется compiler/fixture тестами. Произвольный Xray JSON не объявляется полностью совместимым с Mihomo.

## Проверки и артефакты

Финальный Gradle запуск: `:ui:testReleaseUnitTest :ui:assembleRelease :ui:bundleRelease`, существующий release variant, init script для release unit tests. **BUILD SUCCESSFUL**, 6 мин 35 с. **510 тестов, 96 suites, 0 failures/errors/skipped**.

Нативные проверки:

- `scripts/build-mihomo.sh test`: Go race suite; реальные SOCKS/VLESS/REALITY/XHTTP и TLS запросы, normal/full JSON fixtures, DNS isolation, fake-IP continuity, физические socket generations, AWG packet interoperability 0/2/3. Новые DNS и provider-health regression прошли.
- `scripts/build-patched-xray.sh test`: libXray wrapper, controller/DNS, observatory, inbound, fakeDNS, internet transport, gRPC, splitHTTP; race проверки и предусмотренные скриптом обычные upstream transport suites прошли. Это выбранные релевантные suites, не абсолютно все upstream тесты.
- AWG recovery race tests; HEV lifecycle и таймеры, lwIP read retry/UDP budget/TIME_WAIT — прошли.
- Один opt-in `TestRedmiTemporaryAwgServer` пропущен: внешний тестовый телефон/сервер не включался. Это не входит в число 510 JVM-тестов.
- JNI Linux test build имеет предупреждение о типе аргумента AttachCurrentThread; прогон завершился успешно. Оно не скрывается как доказательство отсутствия всех native проблем.

Проверены release signature APK, подпись всех содержательных entries AAB, package/version, ARM64 native alignment и ZIP alignment 16 KB, CLOCK_BOOTTIME в упакованных Go библиотеках. Packaged Mihomo совпадает с текущим stripped build output. 1114 зафиксированных файлов исходников не менялись во время финальной сборки. Отчёт добавлен после сборки и не влияет на бинарник.

Артефакты в Downloads:

- `iDRUG-2.0.93-v132.apk`, SHA-256 `08c5c5ef0d4490533e303620003ed5565a323639cdd55ade1a541326d2d63ec6`.
- `iDrugConnections-2.0.93-v132.aab`, SHA-256 `e98380acba7a818a05951d1274695d4bcef35c032caddfbc4ff44a8cdea5cbfc`.
- `iDrug-vpn-recovery-v132/verification.json` и журналы проверок. Сертификат SHA-256 `a48e879e4249dbe2f572dd88ed9527f022241c0f38358071fdee016855cd8d3e`.

Это кандидат для тестирования с сохранённой текущей конфигурацией распространения и self-update. Наличие подписанного AAB не означает отдельной проверки всех требований Google Play.

`current-changes.patch` содержит сравнение пяти файлов, сохранённых перед этой итерацией; это **не полный патч от чистого git HEAD**. Рядом сохранены новые файлы и актуальные native patches. Большой существовавший рабочий diff не сброшен и не присвоен этой итерации.

## Реальные оставшиеся ограничения

1. Без Android runtime не доказаны доставка callback при OEM sleep, задержка sticky restart, LMK и миллиамперы расхода батареи. Для них потребуется проверка уже собранного APK на устройствах.
2. CONNECTED обозначает готовность native/TUN/listeners, а не гарантию ответа любого сайта. Отдельная проверка трафика и opt-in failover оценивают data plane. Для конкретного сервера/домена возможны свои DNS/TLS/маршрутные ошибки.
3. Если Android не сообщает никакого изменения пути, а удалённый NAT молча забывает сессию, только callback не узнает об этом. Действуют протокольные таймауты и включённые пользователем проверки; постоянный дополнительный probe/watchdog не добавлен.
4. Старые TCP-сессии после перезапуска runtime должны переподключиться средствами приложения. После уничтожения всего процесса in-memory fake-IP state также не может считаться сохранённым. Журнал восстанавливает профиль, не сетевые сессии.
5. Общий процесс UI/VPN сохранён. Полный перенос сервиса в отдельный процесс потребует IPC и переработки состояния, это не безопасная однострочная оптимизация.
6. Обычные native health checks и включённый внешний failover продолжают потреблять трафик согласно своим интервалам. В этой итерации устранена лишняя работа при определённом офлайне; снижение энергии в процентах не измерено.
7. Гонка исчезновения физической сети во время первоначального native startup и другие ошибки самого старта по-прежнему могут завершить попытку с ошибкой. Исправление sticky restart не является безусловным бесконечным retry каждого startup failure.

Утверждение этой проверки: перечисленные воспроизводимые и подтверждённые кодом дефекты исправлены, релевантные автоматические проверки и подписанная сборка прошли. Утверждение «все возможные зависания VPN устранены» эти данные не подтверждают.
