# Исправления восстановления VPN — 24 октября 2026

Продолжение [сравнительного исследования](ANDROID_BACKGROUND_RECOVERY_RCA_20261024.md). Изменения выполнены поверх website `846cae4` и Mihomo `d7ea163`, общие исправления перенесены в Play snapshot. Существующий чужой diff `MIHOMO_QA_RESULTS.md` сохранён. ADB, устройства, logcat и пользовательские логи не использовались.

## Что доказано и исправлено

### 1. Часы native Go не учитывали suspend Android

Старые упакованные AWG/Xray библиотеки использовали `CLOCK_MONOTONIC`. В AWG возраст Noise-ключей и handshake зависит от `time.Since`; после suspend клиент и сервер могли по-разному оценивать пригодность ключа. Новый private Go runtime использует `CLOCK_BOOTTIME`, как Android-сборка WireGuard. Номер часов проверяется в окончательном ELF, а не только в исходном patch. Протоколы и настройки шифрования не менялись.

Файлы: `scripts/prepare-android-go.sh`, `scripts/go-runtime/android-arm64-boottime.patch`, `scripts/go-runtime/verify-boottime.go`, `scripts/build-awg-boottime.sh`, `scripts/build-patched-xray.sh`; для экспериментального варианта также `scripts/build-mihomo.sh`.

Подтверждён дефект сборки и исправление бинарников. Вклад в каждый конкретный пользовательский эпизод требует испытаний на Android. Для Xray/Mihomo AWG-механизм истечения ключей не заявляется: там меняется отсчёт native deadlines/idle age.

### 2. StopXray не завершал принятые соединения

Новый интеграционный тест сначала воспроизвёл ошибку: после `StopXray()` ранее открытый SOCKS/TCP stream оставался заблокированным до deadline. Закрытие слушающего порта само по себе не закрывает уже принятые сокеты.

Цепочка: восстановление сети → stop старого core → listener закрыт, принятый stream жив → HEV/приложение ждут старый stream → новая сеть сама этот stream не оживляет.

В pinned Xray добавлено владение принятыми TCP, Unix и UDP inbound-сессиями: запрет новых регистраций после Close, отмена context, закрытие сокетов, ожидание выхода обработчиков перед передачей сетевого контроллера следующему поколению. UDP cancellation публикуется до начала обработки, удаление старой сессии не может удалить её замену.

Файлы: `scripts/xray-patches/inbound_runtime.go`, `inbound_runtime.patch`, `inbound_runtime_test.go`, `runtime_test.go`; upstream target `app/proxyman/inbound/worker.go`.

Тот же тест после исправления проходит три stop/start цикла: старый stream быстро завершается, новый передаёт данные через прежний аутентифицированный SOCKS-порт, прежний FakeDNS IP остаётся применимым. Это подтверждённый тестом дефект управления ресурсами; он не доказывает длительность задержки на телефоне.

### 3. Сетевые события теперь восстанавливают транспорт с сохранением TUN

`IDrugVpnService.notifyEnginePathChanged()` больше не запускает полное пересоздание Android VPN на обычное изменение физического пути.

- Xray: завершение старого core → публикация новой физической сети → новый core с той же конфигурацией, credentials, портами и FakeDNS. HEV и TUN сохраняются.
- Mihomo: остановка старых tracked streams → новая физическая сеть → тот же config/ports. Проверены сохранение FakeIP и закрытие старого stream.
- Native AWG: `Device.BindUpdate()` пересоздаёт UDP bind внутри прежнего Device; ключи, peers и TUN сохраняются. Endpoint обновляется без `replace_peers`. Нативный rate limit handshake сохранён.

Файлы: `IDrugVpnService.kt:2231`, `XrayTunnelCore.recoverNetwork`, `AmneziaWgTunnel.recoverNetwork`, `scripts/awg-patches/network_refresh.go`; в Mihomo также `ProxyTunnelCore.recoverNetwork`, `MihomoTunnelCore.recoverNetwork`.

Для VLESS/Mihomo старый TCP-поток через сменившийся транспорт не обещается сохранять: ему сообщается закрытие, чтобы приложение создало новый запрос. Для AWG host-тест действительно сохраняет один зашифрованный TCP stream через три смены server UDP endpoint и последующее восстановление после отказа socket protection.

### 4. Сокеты AWG защищаются до первого использования

Защита только исходных FD после `awgTurnOn()` недостаточна для последующих `BindUpdate()`. Новый `protectedBind.Open()` вызывает Android protector для IPv4/IPv6 до возврата сокетов движку. Ошибка защиты закрывает bind. `protect()` и привязка к physical Network остаются разными действиями; optional bind выполняется существующим `SelectedNetworkBinding`, отказ обязательного protect запрещает соединение.

Добавлены `AwgNetworkBridge.kt`, native JNI bridge и блокировка handle map. Исправлены nil-dereference в upstream `PeekLookAtSocketFd4/6` после закрытия либо при отсутствии одного семейства адресов; обнаружено native-тестом. Удалено двойное закрытие detached TUN FD после отрицательного `awgTurnOn`, поскольку native уже владеет им. При отказе JNI initialization до native-вызова FD закрывает Kotlin.

### 5. Мониторинг не пропускает восстановление прежней Network

Сервис владеет отдельным `HandlerThread` сетевых событий; UI/main-thread не исполняет эту очередь. Callback и trailing refresh объединяются за 200 мс. Это debounce событий, не периодический сетевой опрос.

Отслеживаются interface, удаление адресов, маршруты, DNS/private DNS. Изменение bandwidth и добавление временного IPv6-адреса само по себе не перезапускает транспорт. Suspend/resume edge сохраняется даже внутри одного debounce. Потеря validation не считается падением VPN; подтверждённое восстановление ранее validated выбранной сети вызывает recovery, начальная validation — нет.

Каждое прерывание имеет revision: завершение текущего recovery не стирает событие, пришедшее во время него. Перед публикацией CONNECTED повторно проверяются существование, selected identity и NOT_SUSPENDED физического пути. При новом обрыве обрабатывается следующее событие.

Файлы: `NetworkLinkFingerprint.kt`, `NetworkInterruptionTracker.kt`, `IDrugVpnService.startNetworkMonitoring/onCapabilitiesChanged/onLinkPropertiesChanged/notifyEnginePathChanged`.

### 6. Неожиданный выход HEV больше не оставляет кэшированный READY

JNI сообщает код выхода и неизменяемый ID worker. `NativeWorkerEvents` отбрасывает события старого поколения. `HevTunnel.isReady` проверяет фактический native running flag. Неожиданный выход переводит сервис в ошибку; разрешена одна событийная попытка восстановить только HEV на существующем TUN, если core жив. Повторяющийся watchdog не добавлен.

Native stop ограничен пятью секундами. Timeout не отдаёт FD второму worker: владелец сохраняется до фактического выхода, после чего выполняется отложенная очистка. `onDestroy` не закрывает executor раньше завершающего callback.

Файлы: `hev-jni.c`, `TProxyService.kt`, `HevTunnel.kt`, `NativeWorkerEvents.kt`, `IDrugVpnService.newHevTunnel/stopVpnBlocking/onDestroy`.

### 7. Бесконечное ожидание reconfigure заменено безопасным завершением

Ожидание native transition ограничено 10 секундами. По timeout публикация старого результата запрещается, native-ресурсы изолируются до completion; новая команда не получает тот же TUN параллельно. После completion выполняются очистка и последняя актуальная команда. STOP и уничтожение сервиса имеют приоритет над восстановлением. Сам timeout не считается успешным закрытием native.

Файлы: `NativeTransitionCompletion.kt`, `IDrugVpnService.nativeTransitionCompletion/awaitPacketTransition`.

## Проверки

- Website release JVM: 392 теста, 0 failures/errors/skips.
- Mihomo release JVM: 411 тестов, 0 failures/errors/skips.
- Xray native: runtime/routing/DNS/controller/FakeDNS/inbound lifecycle/gRPC/XHTTP suites; race-прогоны проходят. Новый тест старых streams до patch падал, после patch проходит.
- AWG native: race-тест защиты FD и реальный encrypted TCP через пару AWG netstack devices; три изменения endpoint и восстановление после отказа protect проходят.
- Mihomo native: race suite проходит; новый тест трёх recovery поколений с authenticated TCP и FakeIP проходит. AWG interoperability 0/2/3 проходит. Android-device test и дополнительные fixture-dependent suites пропущены явно.
- HEV TCP: границы буферов, backpressure, EOF/FIN, частичные ошибки — PASS.
- HEV timers/lwIP: idle, retransmit, delayed ACK, FIN retry, TIME_WAIT — PASS; read failure backoff и UDP source pin — PASS.
- JNI lifecycle host harness с ASan/UBSan: 25 поколений, запрет второго worker, повторный stop, настоящий пятисекундный timeout с сохранением ownership, поздний callback и аварийный выход — PASS.
- Компиляция Android JNI выполняется NDK 28.2 в release build; host harness не заменяет выполнение на Android.

Website APK `2.0.88 (126)` собран с R8 и lintVital: `BUILD SUCCESSFUL`.
Подпись APK v2 проверена; сертификат совпадает с ранее выданным website v124:
`a48e879e4249dbe2f572dd88ed9527f022241c0f38358071fdee016855cd8d3e`.
Проверены zipalign 16 KB, LOAD/GNU_RELRO всех шести библиотек и отсутствие W+X-сегментов.
В окончательном APK после stripping: AWG и Xray `runtime.nanotime1` используют clock ID 7.
Дизассемблированный DEX содержит точные JNI-контракты:
`AwgNetworkBridge.initialize0()Z`, `refresh0(ILjava/lang/String;)I`, `protectFd(I)Z`,
`TProxyStartService(Ljava/lang/String;IJ)Z`, `onNativeStopped(JI)V`.

Файл: `/mnt/c/Users/bykk/Downloads/iDRUG-2.0.88-v126-recovery.apk`.
SHA-256: `61b3801129ac585ae382ce3a0af1aa37be570d67b72df99a31d9adc3fd3865a1`.

Play snapshot содержит идентичные изменённые service/Xray/HEV/JNI исходники, но отдельная Play AAB-сборка этим этапом не заявляется.

Mihomo APK `2.0.88-mihomo-test (127)` также собран: `BUILD SUCCESSFUL`, release unit tests и lintVital проходят. В настройках сохранён выбор **Xray / Mihomo**; AWG backend присутствует. APK содержит семь native-библиотек, включая `libidrugmihomo.so`. APK v2 подписан тем же сертификатом; zipalign 16 KB и ELF LOAD/RELRO проверки проходят. В окончательных AWG, Xray и Mihomo ELF подтверждён clock ID 7.

Файл: `/mnt/c/Users/bykk/Downloads/iDRUG-2.0.88-v127-mihomo-recovery.apk` (99.6 MiB).
SHA-256: `f9d732b0eae0f226d0a95e59b704852e6ac736ad306aa52abcb2d5c6dd5f4510`.
Для продолжения испытаний варианта с выбором Mihomo следует использовать **127**; сборка **126** происходит из отдельного website checkout, в котором выбора Mihomo нет.

## Что остаётся проверить на Android

1. Фактические задержки после suspend, звонка, потери LTE и Wi-Fi/LTE handover. Host-тесты не воспроизводят модем/OEM Connectivity Framework.
2. Восстановление на том же Android Network без observable suspend/validation/link event при смене NAT у оператора. Исправленные часы помогают protocol timers, но гарантировать обнаружение скрытого NAT-события без трафика нельзя.
3. CONNECTED означает готовность локального core/TUN, а не непрерывную гарантию доступности любого удалённого сервера. Существующие traffic/failover проверки не подменяются такой гарантией.
4. Полная смерть процесса приложения остаётся отдельным сценарием: сервис сохраняет прежний `START_NOT_STICKY`, always-on не добавлен. Исчезновение Activity и полная смерть процесса — разные события; эти исправления направлены на живой VPN с нарушенным транспортом. Автоматический запуск после process death требует отдельного корректного протокола восстановления разрешений, профиля и пользовательского STOP, а не изменения одного флага.
5. Неисправный native worker, который вообще никогда не завершается, остаётся изолированным до смерти процесса. Безопасно насильно отдать его FD другому worker внутри того же процесса нельзя. Новая схема предотвращает гонку и бесконечную блокировку ожидания, но не обещает восстановить произвольно зависший native код.

Настройки энергосбережения, сетевые протоколы, серверы и интерфейс приложения этой работой не менялись.
