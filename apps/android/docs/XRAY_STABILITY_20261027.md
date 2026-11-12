# Xray stability candidate 133 — расследование 27 октября 2026

Рабочий проект: `iDrugConnections-mihomo` (историческое имя каталога). Mihomo исключён из приложения; Xray и AmneziaWG сохранены. Исходники удалённой интеграции сохранены в `archive/mihomo-20261027/`, поэтому её удаление обратимо. Это дополнение к `VPN_RECOVERY_REVIEW_20261027.md`, а не присвоение всех изменений большого исходного рабочего diff этой итерации.

Исследование выполнено без ADB, телефона, logcat и запросов на воспроизведение. Linux-тесты используют настоящие сокеты, TLS/QUIC, Go race detector и HEV/lwIP. В тесте пакетов только Android TUN заменён парой Unix datagram sockets. Серверы и продакшен не изменялись.

## Главный вывод

Единственной доказанной причины всех задержек Telegram не установлено. Найдены независимые дефекты на нескольких уровнях: время жизни DNS/транспортов, обработка выхода из idle, таймеры Xray и локальный путь HEV → SOCKS. Они объясняют конкретные способы получить «CONNECTED, но старые запросы ещё висят». Наиболее сильные доказательства — тесты, падающие на исходном коде и проходящие после исправления, а не совпадение симптомов с обсуждением на форуме.

Новый подход остаётся событийным. Исчезновение физической сети не считается отказом сервера. Восстановление сети меняет поколение транспорта с сохранением TUN; выход из Doze освобождает устаревшие пулы для новых запросов, сохраняя активные потоки. Постоянный дополнительный watchdog, wake lock и циклический рестарт VPN не добавлены.

## Фактическая цепочка владения

`ConnectionController → START/SWITCH intent с nonce → IDrugVpnService → последовательный lifecycleExecutor → XrayTunnelCore.executor → libXray API → Xray Instance → локальный SOCKS → HEV/lwIP → TUN`.

`IDrugVpnService` владеет TUN, HEV, выбором физического `Network` и передачей состояния. Activity/Compose не владеют сокетами. Смена сети: callback на HandlerThread → debounce 200 мс → выбор физической сети → проверка поколения запроса → остановка старого Xray runtime → смена socket/DNS generation → запуск нового runtime → проверка listeners → публикация состояния. `protect`, привязка сокета к Network и `setUnderlyingNetworks` выполняют разные функции и сохранены раздельно.

AWG имеет отдельный путь `AmneziaWgTunnel → AwgNetworkBridge → userspace Go backend`. К нему не применяются XHTTP/gRPC или SOCKS-особенности. Старое предпочтение движка `mihomo` мигрирует на Xray; протоколы, которые Xray не поддерживает, не объявлены поддерживаемыми автоматически.

Точный указатель файлов и строк: `XRAY_STABILITY_SOURCE_INDEX_20261027.md`.

## Подтверждённые проблемы и исправления

P1: потеря работы/зависание/неправильный маршрут. P2: дополнительные задержки или расход ресурсов. Сложность и риск оцениваются для конкретного исправления.

| Приоритет | Дефект и цепочка | Исправление / доказательство | Сложность; риск |
|---|---|---|---|
| P1 | Старый DNS TCP-запрос переживает отмену; shutdown ждёт сетевой timeout | Закрытие реального сокета по отмене, освобождение буферов; `dns-tcp-cancellation.patch`, реальные TCP fixtures | Низкая; низкий |
| P1 | Закрытие DNS feature не завершает её cache/refresh/UDP/DoQ владельцев | Owner context, закрытие dispatchers, запрет поздней публикации и повторного запуска cleanup; `dns-owner-lifetime.patch`, `dns_owner_lifetime.go` | Средняя; средний |
| P1 | DoQ создаёт UDP вне Android socket controller | `internet.DialSystem`, owned QUIC transport, cancellable gate; `dns-quic-lifetime.patch`; реальная TLS/QUIC проверка и отказ controller | Средняя; средний |
| P1 | Установка Android DNS меняет только один alias resolver; часть core продолжает системный DNS | Обновляются Go resolver, Xray alias и local-DNS hook; корректное восстановление обоих; `platform-dns.patch`, `wrapper-platform-dns.patch` | Средняя; средний |
| P1 | UDP endpoint DNS теряет caller context через `ResolveUDPAddr` | Разрешение адресов с исходным context и общим верхним пределом 16 с; `udp-dial-cancellation.patch`, `udp_dial_context.go` | Низкая; низкий |
| P1 | Истощённый XMUX client удалён из текущего pool, но остаётся жив после stop | Реестр всех живых клиентов независимо от membership; `xhttp_runtime.go`, `transports.patch` | Средняя; средний |
| P1 | Закрытие gRPC потока не отменяет RPC; retired pool не учитывает detached clients | Owned cancel, reservation перед публикацией потока, drain и окончательное закрытие всех поколений; `grpc_runtime.go`, `grpc-drain.patch` | Средняя; средний |
| P1 | Hysteria handshake/transport переживает владельца, старый core может вновь заполнить manager | Owner lifetime, отмена handshake, gate retired context, cleanup по событию соединения; `hysteria-lifetime.patch` | Средняя; средний |
| P1 | Старый Service завершает асинхронную очистку после создания нового | Process-wide lease `ProcessVpnOwnership`, request generation внутри каждого сервиса | Средняя; средний |
| P1 | Сеть исчезла во время initial startup, приложение осталось в ошибке | `pendingNetworkStart` и ожидание callback вместо бесконечных startup retries; также AWG DNS failure при смене пути | Средняя; средний |
| P1 | В HEV null upstream address разыменовывается, error path теряет allocation | Проверки и освобождение на всех ветках; `hev-socks5-client.c`; ASAN/UBSAN, по 1000 повторов режимов отказа | Низкая; низкий |
| P1 | Фрагментированный UDP передаётся только до `pbuf.len`, остальная цепочка потеряна | Coalesce только реальных chains, явный отказ при OOM; `hev-socks5-session-udp.c`; до: 792 из 1124 байт, после: полный payload | Низкая; низкий |
| P1 | IPv6 extension/fragment не проходит PRETEND path lwIP | Точный upstream commit `2a9d7f538f1089767ee869e348407223cc43e973`; IPv6 ordinary/destination-options/hop-by-hop/fragment fixtures | Низкая; средний |
| P1 | Временные UDP listeners создаются с SO_REUSEPORT: bind(:0) выбирает уже занятый порт, kernel отправляет датаграмму другой SOCKS-ассоциации, её source filter молча отбрасывает пакет | Эксклюзивное резервирование port=0; фиксированные server ports сохраняют reuse. `udp-listener-exclusive.patch`; до: коллизия на 33-м/81-м сокете, после: exclusive bind и 256 одновременно живых endpoints | Низкая; низкий |
| P1 | ActivityTimer вызывает синхронный `Periodic.Start → check → finish` под своим mutex; гонка со старой проверкой блокирует тот же mutex | Generation ownership у periodic checks, Start и callback вне mutex, закрытый timer не возрождается; `activity-timer-lifetime.patch`; сохранён deadlock stack до изменения | Средняя; средний |
| P1 | HEV parser возвращает NULL address для короткой датаграммы и не отклоняет MSG_TRUNC; adapter ожидает валидный адрес | Проверка заголовка до чтения полей, отбрасывание malformed/fragmented/truncated datagrams, сохранение корректных пакетов batch; `hev-socks5-udp.c`, ASAN/UBSAN regression | Низкая; низкий |
| P2 | Light Doze exit не учитывался, новые запросы могли взять давно простаивавший pool | Объединённое состояние deep/light idle, drain retirement XHTTP/gRPC; `DeviceIdleTransition.kt`, `IDrugVpnService.kt`, `idle_wrapper.go` | Средняя; средний |
| P2 | DNS singleflight waiter игнорирует свой deadline | `DoChan` + выбор caller/owner cancellation; `dns-waiter-cancellation.patch` | Низкая; низкий |
| P2 | DNS публикация уведомляет waiter раньше записи cache → лишний запрос | Commit-before-publish; `dns-cache-publication.patch`, regression query count | Низкая; низкий |
| P2 | XHTTP response/Close гоняются за reader | Синхронизация публикации и закрытия; `xhttp-reader-lifetime.patch`, race test | Низкая; средний |
| P2 | UDP dispatcher гоняется на closed flag и теряет payload при failed dispatch | Atomic transition и освобождение буфера; `udp-dispatcher-lifetime.patch` | Низкая; низкий |
| P2 | DNS-only LinkProperties update перезапускает рабочий транспорт | Отдельный fingerprint; меняется DNS generation, core restart только для изменения реального пути | Низкая; низкий |
| P2 | SOCKS handshake ждёт 300 с как established TCP, а standard mode добавляет задержки MSG_MORE | Setup deadline 10 с; pipeline для обоих контролируемых local endpoints; blackhole fixture 200 мс завершается за ~201 мс | Низкая; средний |
| P2 | EINTR при записи stop signal оставляет shutdown помеченным отправленным | Повтор записи при EINTR; pending flag сбрасывается при реальном отказе; `hev-socks5-tunnel.c` | Низкая; низкий |
| P2 | Burst observatory не учитывает offline/epoch и оставляет HTTP/tagged dial после отмены | Physical gate, отмена полного раунда и его dials, запрет stale health, protected connectivity dial; `burst-network-lifetime.patch` | Средняя; средний |
| P2 | Isolated traffic probe вернул timeout, но outbound продолжает работать | Общий owned timeout для HTTP и `core.Dial`; `traffic_probe.go`, regression с заблокированным outbound | Низкая; низкий |
| P2 | Малый JSON размножает большие geodata lists; burst sampling/interval дают чрезмерную работу/overflow | Cumulative expanded-entry budget 250000, outbound cap 64, sampling cap 64 и проверка duration overflow | Низкая; низкий |

### Отложенный старт: контроллер отменял правильное ожидание сети

Дополнительная проверка полной цепочки нашла несогласованность между Service и controller. `IDrugVpnService.awaitPhysicalNetwork` уже сохранял профиль и ожидал callback. Но `ConnectionController.waitUntilRunning` считал успехом только готовый core. Через 40 с он возвращал false; `connectCommand → requestDisconnectIfCurrent → ACTION_STOP` удалял pending start. Поэтому одного исправления Service было недостаточно.

Теперь `waitForStartAcknowledgement` различает готовность и **принятое ожидание физической сети**. `isAwaitingPhysicalNetwork` проверяет nonce, configuration ID, lifecycle generation, состояние CONNECTING и живого владельца. В этом случае блокирующий waiter сразу отпускается, состояние остаётся CONNECTING, Service возобновляет запуск по network callback. Deadline 40 с сохраняется для неподтверждённого/зависшего native startup. STOP, permission rejection, устаревшая команда и реальный ERROR не превращаются в ожидание сети.

`HomeViewModel` после завершения вызова читает фактическое состояние controller; он не публикует Connected по самому факту возврата. Его существующий путь отмены CONNECTING вызывает `requestDisconnect`, даже если coroutine запуска уже завершена. Binding сохраняется до terminal IDLE. Дополнительного polling или wake lock на время ожидания нет.

В выделенной политике до изменения воспроизводились 2 failures из 10 тестов: принятие offline start и достижение deadline при ожидании radio. После исправления проходят также STOP, смена nonce, rejection, ERROR/IDLE/STOPPING и настоящий startup timeout. Это host unit tests переходов плюс анализ Android call chain, не выполненный Android instrumentation test. Применённый diff: `docs/patches/android-pending-network-start.diff`; логи `pending-start-before.log`, `pending-start-after.log`.

### ActivityTimer: конкретный доказанный deadlock

Исходный `common/signal/timer.go`: `SetTimeout` держит `t.mu`; создаёт новый `Periodic`; `Start()` сразу вызывает `checkedExecute()` и `check()`. Проверка старого periodic может забрать новый activity token. Новая синхронная `check()` не находит token и вызывает `finish()`, который пытается взять уже занятый тем же вызовом `t.mu`. Другие изменения deadline тоже ждут его. Нативный stack до фикса содержит именно `SetTimeout → Periodic.Start → checkedExecute → ActivityTimer.check → finish → RWMutex.Lock`.

Исправление сохраняет периодическую модель и существующие интервалы. Каждый callback проверяет, что он ещё владеет текущим timer. Callback старого поколения не трогает новый token. `Start`, `Close` и пользовательский `onTimeout` выполняются вне mutex. Проверены concurrent deadline replacement, reentrant close, отказ от resurrection после close и штатные upstream tests. Это доказанный дефект таймера; связь с конкретным прошлым зависанием Telegram без runtime не доказана.

При повторной проверке upstream найден опубликованный в тот же день [PR #7270](https://github.com/XTLS/Xray-core/pull/7270) с тем же механизмом deadlock. PR закрыт; не представляется принятой исправленной версией. Также исследован commit [8ec957cc72a7d8e0c3314e04b00d2a09eec18e3b](https://github.com/XTLS/Xray-core/commit/8ec957cc72a7d8e0c3314e04b00d2a09eec18e3b): в отдельном неизменённом checkout zero-timeout stress с `-race` обнаруживает гонку публикации `checker` и panic в `time.Timer.Stop` (nil). Этот refactor не перенесён. Наш тест немедленного истечения проверяет 100 000 созданий, ровно один callback и невозможность повторного старта. Логи обоих вариантов сохранены. Последний опубликованный release по GitHub API на момент финальной проверки — v26.10.21, а не эта экспериментальная ветка.

### Локальный handshake и пакеты

Сравнение с одинаковыми локальными echo fixtures: standard SOCKS handshake делал два ожидания при незавершённом `MSG_MORE`; включение штатного HEV pipeline устранило задержку Linux cork. На 100 core replacements прежний fixture занял около 134.8 с, pipeline — около 6.4 с. Это измерение Linux local path, не обещание аналогичного ускорения Android или удалённого RTT. Аутентификация сохранена.

IPv6 fix взят из [heiher/lwip PR #6](https://github.com/heiher/lwip/pull/6), commit [2a9d7f538f1089767ee869e348407223cc43e973](https://github.com/heiher/lwip/commit/2a9d7f538f1089767ee869e348407223cc43e973). Сопутствующий PR #7 исследован, но не включён: его checksum branch не используется нашей конфигурацией. Это не считается выполненным исправлением.

### UDP при замене локального core — дополнительное расследование

Длительные packet-path прогоны выявили редкую потерю пакета при сохранённом HEV/TUN и замене Xray. Контролируемый native regression подтверждает отдельную неправильную ветку: очередь отправлялась в старую UDP-ассоциацию до проверки EOF control stream. Добавлена проверка перед отправкой и однократная повторная локальная аутентификация только для ещё не отправленных frames. Idle association отсоединяет PCB под lwIP lock; STOP не начинает reconnect. Отправленные UDP-пакеты не повторяются.

Эта правка сама по себе не устранила все сбои: повторный сбой фиксировался при открытом control stream. Два независимых packet fixtures остановились в одну секунду, что привело к проверке владения UDP-портами. В `proxy/socks/protocol.go → internet.ListenSystemPacket → DefaultListener.ListenPacket → getControlFunc` даже `Port: 0` включал `SO_REUSEPORT`. На реальных Linux sockets два живых listeners получили один endpoint уже на 33-м/81-м bind. Это не исчерпание портов: новый bind успешно возвращает чужой адрес, а не ошибку.

Каждая SOCKS-ассоциация принимает только свой authenticated source IP/port. Kernel reuseport hash выбирает один listener без знания этого ограничения. Попадание в другой listener приводит к silent drop в `TempUDPConn.Read`; control TCP остаётся открытым. Для нового временного порта reuse теперь отключён. Поведение намеренно общих фиксированных server ports сохранено. Отдельные regression tests проверяют SO_REUSEPORT=0, отказ второго bind, 256 уникальных одновременно живых endpoints и сохранённый fixed-port reuse. Десять повторов с race detector проходят.

Это доказанный механизм blackhole при одновременных UDP-ассоциациях. Связь каждого исторического timeout с ним не утверждается без соответствующего capture. Итог длительного packet-path прогона после этой правки приведён ниже.

## Сравнение с открытыми клиентами

Исходники закреплены commit, а не выводы по названию функций. Полная предыдущая таблица находится в `VPN_RECOVERY_REVIEW_20261027.md`.

| Клиент / commit | Проверенный механизм | Что применимо к iDrug |
|---|---|---|
| v2rayNG `0f961c54c8c9f85c5271778653340025d33772cc` | `CoreVpnService` START_STICKY; сервис в `:daemon`; `NetworkMonitor` отслеживает физические сети и debounce handover; перезапуск core при сохранённом интерфейсе | Событийное восстановление, сохранение TUN, независимость lifecycle от экрана. IPC-модель не копировалась одной строкой |
| FlClash `7fd417fb9a9a277c6a9339a8ac87f907df7c25f7` | `NetworkObserver`: DNS update отдельно от network identity, `Core.resetNetwork()` для привязанных к старой сети сокетов; сервисные переходы сериализованы | Разделение DNS и transport changes; отмена старого поколения. Mihomo runtime API неприменим напрямую к Xray |
| WireGuard Android `e7b3a3c118836e112620b1302a8ba1873ad4daac` | `GoBackend`: VpnService/TUN и защита native sockets, backend state отдельно от Activity | Владение сервисом и socket protection; WG roaming не переносится на VLESS TCP |
| Amnezia `95501dba350fa5ee05417b33030e0d66dc5a5b99` | `NetworkState` выбирает usable physical network; отдельные protocol backends | AWG восстановление через собственный backend. Исследованный Xray `reconnectVpn` обновляет статус; это не доказательство очистки transport pool |
| NekoBox `5768494d8ae3c74a057bb6d46c0f8dc071b0d821`, libneko `1c47a3af71990a7b2192e03292b4d246c308ef0b` | Conntrack close при selector reset; изученный interface monitor содержит stub | Закрывать реальные соединения, а не только менять выбранный профиль. Ненайденная функция не приписывается проекту |

Ссылки на конкретные реализации:

- [v2rayNG NetworkMonitor](https://github.com/2dust/v2rayNG/blob/0f961c54c8c9f85c5271778653340025d33772cc/V2rayNG/app/src/main/java/com/v2ray/ang/service/NetworkMonitor.kt#L40), [CoreVpnService](https://github.com/2dust/v2rayNG/blob/0f961c54c8c9f85c5271778653340025d33772cc/V2rayNG/app/src/main/java/com/v2ray/ang/service/CoreVpnService.kt#L80).
- [FlClash NetworkObserver](https://github.com/chen08209/FlClash/blob/7fd417fb9a9a277c6a9339a8ac87f907df7c25f7/android/service/src/main/java/com/follow/clash/service/NetworkObserver.kt#L54), [network reset](https://github.com/chen08209/FlClash/blob/7fd417fb9a9a277c6a9339a8ac87f907df7c25f7/android/service/src/main/java/com/follow/clash/service/NetworkObserver.kt#L130).
- [WireGuard GoBackend](https://github.com/WireGuard/wireguard-android/blob/e7b3a3c118836e112620b1302a8ba1873ad4daac/tunnel/src/main/java/com/wireguard/android/backend/GoBackend.java).
- Для drain-on-idle исследован [Xray fork commit 1d7cd181bfd28cbf6a267f294d5fb307de7eed09](https://github.com/eliotcougar/Xray-core/commit/1d7cd181bfd28cbf6a267f294d5fb307de7eed09). В iDrug дополнительно учтены активные потоки и detached pools; это не безусловное закрытие всех соединений при SCREEN_ON.

Issues о stalled connection, H2 idle и CDN timeout использовались для гипотез, не как доказательство нашего дефекта. Не приняты blanket requestNetwork, forceGC, дополнительные keepalive каждую секунду и отключение энергосбережения.

## Отдельный серверный дефект XHTTP

В дополнительном тесте клиент и TUN не перезапускались, менялся только удалённый сервер. Перезапуск **процесса** сервера прошёл 20 раз для каждого RAW/WS/gRPC/XHTTP. Горячая замена XHTTP runtime внутри того же серверного процесса дала HTTP 500 (`packet queue closed`).

Причина в `transport/internet/splithttp/hub.go`, `Listener.Close`: для H1/H2 закрывался только listening socket. Уже принятые HTTP connections оставались у прежнего handler; клиентский pool мог использовать их после перезапуска inbound. Это отдельная серверная цепочка: `server Instance.Close → inbound Close → Listener.Close → listener.Close → accepted connection остаётся → следующий XHTTP request попадает в старый handler`.

Минимальный patch заменяет `ln.listener.Close()` на `ln.server.Close()` в этой ветке. В изолированной копии исходников он прошёл **100 горячих замен XHTTP runtime**, сохраняя неизменными клиентский runtime и TUN. Файл: `docs/patches/xray-xhttp-server-close.patch`. Он **не включён в приложение и не развёрнут на серверах**. Android использует local SOCKS inbound; автоматически приписывать этот серверный дефект Android integration было бы неверно. Повтор запросов после HTTP 500 в клиент не добавлен: отправленный payload нельзя безусловно повторять.

## Ограничение стенда, установленное трассировкой

Стенд — WSL2, kernel `5.15.167.4-microsoft-standard`, networking mode `mirrored`. В нескольких endurance runs с жёсткими пределами времени появились редкие failures. Они сохранены как failures.

В DNS trace системный `bind()` занял **1.589233 с**, ещё до начала проверяемого TLS/QUIC handshake (`dns-exclusive-syscalls.log`). В двух packet-path failures stack находился в `syscall.bind → net.ListenPacket → DefaultSystemDialer.Dial → freedom`. Отдельный Python control вообще без Xray сделал 14650 UDP binds за 15 минут: максимум **0.885357595 с**. В отдельном Linux network namespace: 15130 binds, максимум **0.984235329 с**. Настройки WSL, Windows firewall и sysctl не менялись.

[Документация Microsoft](https://github.com/microsoft/WSL/blob/master/doc/docs/technical-documentation/localhost.md) подтверждает перехват bind через BPF и передачу вызова Windows в mirrored mode. [Issue #41470](https://github.com/microsoft/WSL/issues/41470) описывает задержки bind и в отдельном namespace; это дополнительная гипотеза механизма среды, а не доказательство каждого нашего timeout. Общая задержка планировщика по независимому monitor не объясняет все выбросы.

Для последних DNS/Hysteria fixtures разделены две проверки: на подготовку loopback sockets/handshake даётся до 10 с; на завершение **уже начавшегося** запроса после отмены остаётся 1 с. Production timeouts не увеличивались. Положительные DNS/stream I/O assertions также имеют собственные deadlines. Отдельно проверяются отказ недоверенному сертификату и несовпадение имени сервера. Старые прогоны с прежним setup timeout не переименованы в успешные.

Сетевые тесты на этом стенде подтверждают алгоритмы, владение ресурсами и сохранность пакетов. Числа локального восстановления нельзя выдавать за гарантированный RTT или время пробуждения Android LTE.

## Неразрешённые редкие результаты endurance

Два результата нельзя объявить исправленными только на основании последующего успешного повтора:

- В раннем `grpc-soak.log` после 10095.87 с тест `cycle22314-case1` не увидел server-side cancellation за 200 мс. Лог не содержит снимка в момент задержки; он не различает поздний HTTP/2 RST и действительно оставшийся stream. В отдельной диагностической копии production Go sources побайтно совпадают с финальными (804 файла), добавлены только тестовые stack dumps. **45 минут и 80082 закрытия прошли с исходным пределом 200 мс** (`grpc-close-investigation.log`). Предыдущий failure от этого не становится PASS; универсальное принудительное закрытие всей HTTP/2 connection не добавлялось.
- В `dns-setup-separated.log` на `cycle5650-case0` положительный DoQ query превысил собственный deadline 3 с после успешно завершившегося setup (общая длительность прогона 2871.82 с). Это **не** прежний timeout подготовки сокета. Точного trace этой попытки нет; причинную связь с WSL bind нельзя утверждать. Отдельный прогон `dns-query-investigation` сохраняет тот же query deadline, снимает network syscalls и при отказе записывает goroutine stacks, число принятых сервером запросов и состояние cache/connection. Его результат приведён в итоговой таблице ниже.

Эти два наблюдения остаются ограничением доказательств. Подтверждённые регрессиями fixes не выдаются за доказательство устранения любой возможной задержки запросов.

## Проверки и конечные артефакты

Версия `133`, `2.0.94-xray-stability-test`; Xray `v26.10.21`, AmneziaWG сохранён. Финальная сборка `release-v133-complete.log`: **BUILD SUCCESSFUL, 9m9s**, задачи release unit tests / APK / AAB. JVM: **505 тестов, 98 suites, 0 failures/errors/skipped**. Выполнен предусмотренный сборкой `lintVitalAnalyzeRelease`; полный Android lint отдельно не заявляется.

Подписи APK и всех payload entries AAB проверены; SHA-256 сертификата: `a48e879e4249dbe2f572dd88ed9527f022241c0f38358071fdee016855cd8d3e`. Проверены target SDK 36, 16-KB ELF LOAD/RELRO, 16-KB zipalign, BOOTTIME в реально упакованном Go runtime и совпадение native payload между APK/AAB. Mihomo native library и классы отсутствуют. Существующий self-update режим сохранён; это проверка технической целостности сборки, не сертификация правил Play.

Изменений production inputs после заморозки исходников нет. Повторная сборка после уточнения **только тестов** поменяла ELF build IDs и `.gopclntab`; `.text`, `.rodata` и остальные содержательные секции `libgojni.so` остались побайтно одинаковыми. Поэтому test-only поправки не представляются дополнительным исправлением приложения. Записаны исходные и финальные hashes. После этого отдельной Kotlin-правкой исправлен controller ожидания сети и вновь собран release; native sources при этой правке не менялись.

| Проверка | Фактический результат / evidence |
|---|---|
| Controller pending network start | 2 воспроизводившихся failures до исправления; после — PASS, `pending-start-after.log`; затем все 505 JVM tests в финальной сборке |
| Финальная native regression suite | PASS: `native-regression-final.log`; race detector для изменённых DNS, transport, timer, ownership/probe paths; отдельные обычные upstream gRPC/XHTTP tests |
| HEV ASAN/UBSAN | PASS: 10 scripts, `hev-all-final.log`; packet lifetime, failed handshake, malformed UDP, reassociation, shutdown |
| Реальный HEV/lwIP → SOCKS → Xray packet path | **20000 core replacements**, exact TCP/UDP payload, старые TCP закрыты, HEV/TUN сохранены; `packet-path/exclusive-fast/result.log` |
| RAW/WS/gRPC/XHTTP + проверяемый TLS | Каждый: 50 idle-exit/client replacements; active stream сохраняется при drain; `transport-packet-tests-final.log` |
| Удалённый process restart | Каждый RAW/WS/gRPC/XHTTP: 20 перезапусков при неизменном клиенте; `remote-process-tests.log` |
| XUDP deferred cleanup | Для всех четырёх VLESS transports после 50 replacements и 130 с idle сервер вернулся к 9 FD; логи `packet-path/expiry-*` и `expiry-recheck-*` |
| ActivityTimer | Upstream tests и 100000 immediate timeouts; race regression concurrent deadline changes; `timer-final-all.log` |
| Уникальные UDP endpoints | 10 повторов race tests, `udp-exclusive-after.log` |
| DNS в отдельном namespace, исходные setup deadlines | PASS 25 минут / 2826 циклов; `dns-netns.log` |
| Новые DNS/Hysteria TLS fixtures | По 5 повторов с race detector; `fixture-setup-tests-final.log` |
| Server-only XHTTP patch | PASS 100 hot runtime reloads; эксперимент отдельно от APK, `server-close-fixed.log` |

В packet run после 20000 replacements HEV имел 11 FD и 1 thread, Xray вернулся к 15 FD / 11 goroutines. Во время выборок встречались временные 18 FD / 12 goroutines. HEV RSS 3.1–3.7 MiB, Xray RSS примерно 33.5–38.7 MiB, Go heap 1.70–1.95 MiB. Это процессы Linux fixture с race instrumentation, **не память Android-приложения**. Максимальный local recovery в этом прогоне — 1.6402 с; он включает создание локальных sockets и не является пингом сервера.

У долгих `testing.T.Run` прогонов есть собственный источник роста heap: уникальные имена `cycleN-caseM` остаются в `testing.matcher.subNames`. Контроль без Xray: 100000 пустых уникальных subtests дали +8.31 MB; повторяемое имя — +13 KB. Heap profile относит удержанную память к `testing.(*matcher).unique` (`testing-unique-profile.log`). Это подтверждает конкретную примесь измерения; автоматически списывать любую память core на test runner нельзя.

**Длительные прогоны:**

| Прогон | Результат | Какие исходники / предел доказательства |
|---|---|---|
| Native packet path, быстрый | PASS, 20000 replacements / 2142.5 с | Финальные native production inputs; `exclusive-fast` |
| Native packet path, syscall trace | PASS, 70 минут / 7936 replacements | Те же финальные native inputs; TCP/UDP exact bytes, HEV/TUN сохранены; `final-traced` |
| Hysteria lifecycle | PASS, 1 час / 6579 циклов | Финальный core; setup до 10 с, cancellation остаётся 1 с |
| DNS lifecycle, отдельный namespace | PASS, 25 минут / 2826 циклов | Финальный core, исходные setup deadlines |
| DNS lifecycle, setup отделён от query | **FAIL**, 2871.82 с, `cycle5650-case0` | Финальный core; реальный query превысил 3 с; причина не установлена |
| DNS query, диагностический повтор | PASS, 12 минут, более 11000 повторов | Production sources совпадают с финальными; deadline 3 с не менялся; не отменяет предыдущий FAIL |
| gRPC cancellation, диагностический повтор | PASS, 45 минут / 80082 закрытия | Production sources совпадают с финальными; предел 200 мс сохранён |
| XHTTP lifecycle | PASS, 3,5 часа / 28696 циклов | Более ранний бинарник: до ActivityTimer/UDP-exclusive; не доказательство поздних fixes |
| Wrapper recovery | PASS, 2,5 часа | Более ранний бинарник; финальные 4 goroutines / 13 FD после закрытия fixture |
| Packet path после timer fix | PASS, 7800 с / 15712 replacements | Промежуточный бинарник: до UDP-exclusive/malformed-parser |
| gRPC long soak | **FAIL**, 10095.87 с, `cycle22314-case1` | Ранний бинарник; server cancellation не подтверждён за 200 мс, точная причина не захвачена |
| Strict packet runs `exclusive-soak` / `netns-soak` | **FAIL**, UDP deadline 2 с | Финальные native inputs; stack в `syscall.bind`, отдельный namespace не устранил задержку |
| DNS/Hysteria ранние strict setup runs | **FAIL**, сохранены отдельно | В одном DNS trace `bind` занял 1.589233 с; это не объяснение всех failures |

Полный выбранный реестр с hashes, provenance и концом каждого лога: `test-run-summary.json` в evidence archive. Неудачные и промежуточные прогоны сохранены; отменённый монитор не объявлен завершившимся endurance test. В финальном traced packet run HEV имел 11 FD / 1 thread, Xray — 15 FD / 11 goroutines в конечных выборках; transient FD максимум 18. Локальный maximum recovery 0.4867 с относится только к этому стенду.

После последней сборки проверены 964 замороженных source/build inputs: изменений нет. В архиве native sources проверены hashes всех 2134 исходных файлов. Изменения сравниваются с начальным snapshot сессии, а не со всем накопленным dirty diff Git (`session-source-changes.json`).

APK: `iDrugConnections-2.0.94-v133.apk`, 48544488 байт, SHA-256 `46ffa93fb2d4fd81eee9c4353fa8d44cc8a8f92298bda3653de624dc35629b05`.

AAB: `iDrugConnections-2.0.94-v133.aab`, 41525979 байт, SHA-256 `dfd92a112d51b21f846719c370c6b953ecffd2fb9327e29756352cb5f7a94d47`.

Подписанные файлы, `verification.json`, checksums, отчёт и corresponding native sources находятся в `Downloads/iDrug-Xray-stability-v133`. Это кандидат для проверки на устройствах; в Google Play и на серверы ничего не отправлено.

## Проверенные конкурирующие объяснения

- `memory.InitForceFree()` выглядит как фоновый GC loop, но build tags дают Android пустую реализацию `memory_other.go` (`!ios`). Секундный loop с `SetGCPercent(10)` есть только в `memory_ios.go`. На Android остаётся одиночный `debug.FreeOSMemory()` после запуска core; без измерения его вреда он не удалялся.
- FakeDNS при **замене core в том же процессе** сохраняет два bounded LRU через `EnablePersistentFakeDNS`, `retainedHolder`, `Holder.Start`. Полный JSON и обычные профили используют одинаковые pools и размеры. Это не запись на диск: после смерти процесса mappings теряются. Android network identity и собственные DNS caches приложений делают последствия зависимыми от runtime; это не объявлено доказанной причиной прошлой задержки Telegram.
- Обычный observatory уже закрывает idle HTTP connections. Ошибки burst observatory доказаны отдельно; исправление не приписывается обоим механизмам автоматически.
- `setUnderlyingNetworks` само по себе не перемещает созданный transport socket. iDrug отдельно выбирает физический Network, защищает/привязывает сокеты и завершает старое поколение. Утверждение «достаточно добавить setUnderlyingNetworks» отвергнуто.
- Изменение DNS servers без утраты адреса/маршрута не требует уничтожать рабочую transport session. Именно этот случай отделён fingerprint policy; утрата прежнего адреса, interface/route change остаются поводом для recovery.

## Границы доказательств

1. Нет измерения Android LTE, modem wakeups, батареи, OEM Doze или LMK. Host regression подтверждает конкретный алгоритм/ресурсную ошибку, а не поведение всех телефонов.
2. CONNECTED означает готовность core/TUN/listeners. Ответ любого сайта определяется также сервером, маршрутом, TLS и сетью. Старые TCP streams после runtime replacement должны открываться приложением заново.
3. Drain-on-idle сохраняет активные streams. Молча потерянная активная сессия без Android network event всё ещё зависит от transport timeouts и включённых пользователем data-plane checks.
4. UI и VPN остаются в одном процессе. Process lease и sticky recovery предотвращают ошибки владения, но не сохраняют сокеты после убийства процесса.
5. Удаление Mihomo не расширяет набор протоколов Xray. Full JSON compiler поддерживает проверенный контракт приложения, а не произвольную конфигурацию всех серверных модулей Xray.
6. Долгие тесты запускаются из неизменяемых бинарников; для каждого сохранён provenance. Ранние прогоны не доказывают исправность патчей, добавленных позже.
7. Редкие failures DNS query и gRPC cancellation из endurance не имеют доказанной причины. Они сохранены и не скрыты успешными повторными проверками.
