# Исправления по аудиту 24.10.2026

Версия кандидата: **2.0.90-mihomo-test / 129**.

Исходная точка — рабочее дерево v128, исследованное в READ-ONLY отчёте. Все прежние изменения сохранены. Сервер и выдача production не изменялись. ADB, устройство и logcat не использовались.

## Реализованные изменения

| Аудит | Изменение | Основные исходники |
|---|---|---|
| F01 | Xray сначала помечает поколение retiring и отменяет транспорт, затем ждёт inbound drain. Барьер владения сокетами сохранён. | `scripts/xray-patches/{wrapper.patch,transports.patch,runtime_test.go}` |
| F02 | Публикация routing и проверка request generation выполняются под одним lock. Старый restart не может перезаписать новый запрос. | `vpn/LifecycleRequestOwner.kt`, `vpn/IDrugVpnService.kt` |
| F03 | Full Xray сохраняет обратное разрешение ранее выданных FakeDNS-адресов. Mihomo сохраняет reverse pools при переходе fake-ip → redir-host. | `engine/xray/FullProfileCompiler.kt`, `scripts/mihomo-native/api.go`, `scripts/mihomo-patches/fakeip-continuity.patch` |
| F04 | Metadata и полный payload подписки публикуются одним encrypted preferences commit. Fetch использует атомарный metadata/revision snapshot и проверяет revision при публикации,304 и блокировке лимита. | `connection/{ProfileSnapshotStorage,ConnectionProfileStore,ConnectionRepository}.kt` |
| F05 | Native auto group больше не отключает выбранные внешние резервы. Группе даётся окно45с после первого сбоя для собственного восстановления; затем подтверждённая недоступность может перевести на проверенный резерв. | `connection/AutoFailoverCoordinator.kt`, `AutoFailoverPolicy.kt` |
| F06 | Отклонённый START/SWITCH получает nonce-aware результат. Пустой foreground закрывается; чужой активный туннель сохраняется. При отказе восстанавливается владелец работающего профиля. | `vpn/IDrugVpnService.kt`, `connection/ConnectionController.kt` |
| F07 | Raw/envelope JSON проходит общий supported-profile contract; до записи проверяется совместимость выбранного backend. Непригодная revision не заменяет последнюю рабочую. | `engine/data/network/{SubscriptionProfileParser,FullProfileValidation}.kt`, `connection/ConnectionRepository.kt` |
| F08 | Идентичность login session отделена от JWT. Обновление токена того же principal сохраняет generation; logout и другой login инвалидируют её. Unlink cleanup гарантирован в finally. | `auth/{AccountSession,SecureTokenStore,NativeGoogleAuth}.kt`, `account/{AccountRepository,DeviceRemovalOperation}.kt`, `home/HomeViewModel.kt` |
| F09 | Обновление credential не сбрасывает поддержку. Guest expiry сохраняет неотправленный текст; неоднозначная отправка не повторяется автоматически. | `support/{SupportRepository,SupportViewModel,SupportStateTransitions}.kt` |
| F10 | Account sync фиксирует успешный checkpoint после сохранения. Временная ошибка допускает повтор на следующем подходящем событии с ограниченным backoff. | `account/AccountSyncCheckpoint.kt`, `home/HomeViewModel.kt` |
| F11 | Активный чат публикуется независимо от архива. Медленный/ошибочный архив не скрывает свежие ответы. | `support/SupportViewModel.kt` |
| F12 | Доступность оплаты различает VISIBLE/DENIED/UNAVAILABLE; временный lookup error повторно проверяется. Серверная авторизация не ослаблена. | `play/{PlayPaymentGateway,PaymentVisibilityRefreshPolicy}.kt`, `home/HomeViewModel.kt` |
| F13 | Sniff option применяется к full profile; необходимое FakeDNS decoding сохраняется отдельно. Управляемые provider DNS/transport настройки явно обозначены и недоступны для ложного изменения. | `engine/{xray/FullProfileCompiler,mihomo/MihomoFullProfileCompiler}.kt`, `home/{TrafficRulesUi,HomeActivity}.kt` |
| F14 | Full IDs различают одинаковые названия разных endpoints и namespace подписки. Выбор, резервы и latency references мигрируют; pending journal позволяет восстановить прерванную миграцию. | `engine/data/model/FullProfileIdentity.kt`, `connection/{ConnectionProfileStore,ProfileIdentityReferences}.kt` |
| F15 | Mihomo сохраняет нестандартный UDP DNS port и явно отвергает неподдерживаемую DNS-семантику вместо молчаливого изменения. | `engine/mihomo/MihomoFullProfileCompiler.kt` |
| F16 | Mihomo handover использует pause/drain → смену Android Network → resume, сохраняя listeners/providers/DNS/config. Старые physical TCP/UDP и pending dials закрываются до новой привязки. | `scripts/mihomo-native/`, `scripts/mihomo-patches/network_lifetime.go`, `engine/mihomo/MihomoTunnelCore.kt` |
| F17 | Проверка auto profile публикует первый успех сразу, затем улучшает измерение без ожидания всех timeout. | `engine/data/network/{ConfigurationProbeService,ConfigurationProbeClient,ProbeResultAccumulator}.kt` |
| F18 | Resource GC ограничивает старые snapshots, сохраняя live references, активные core pins и незавершённые импорты. | `engine/data/network/FullProfileResources.kt`, `connection/ConnectionProfileStore.kt`, оба core adapter |
| F19 | Referral/family/payment HTTP связан с отменой coroutine через существующий CancellableHttp. | `referral/ReferralRepository.kt`, `family/FamilyRepository.kt`, `play/PlayPaymentGateway.kt` |
| F20 | Временные пределы connect/stop используют elapsedRealtime вместо настенных часов. | `connection/ConnectionController.kt` |

Пути Kotlin в таблице относятся к `ui/src/main/java/pw/idrug/connections/`.

Дополнительно:

- Две ограниченные повторные попытки native recovery на стабильном физическом пути после ошибки:500мс и2с. У нового request/path своя квота; это не периодический watchdog.
- Собственная смена поколения привязки при auto switch не стирает историю резервов и не разрешает быстрый A→B→A. Реальное исчезновение/смена физического пути сбрасывает старый path cooldown, требуя свежего подтверждения ошибки.
- Callback, пришедший после завершения lifecycle executor, не вызывает необработанный RejectedExecutionException.
- В диагностическом журнале появились фиксированные события network recovery start/complete/failure и active tunnel health success/failure. Содержимое трафика, адреса и токены не экспортируются.

## Проверки

Настоящий host-side тест authenticated SOCKS→VLESS/XHTTP→TCP peer с незавершающимся TLS сначала воспроизвёл зависание StopXray; после изменения проходит и проверяет закрытие physical socket.

Native проверки включают:

- Xray/libxray integration suites с Go race detector и upstream gRPC/XHTTP tests.
- Реальный запрос по сохранённому fake IP после смены Mihomo DNS mode.
- Закрытие старых TCP/UDP, сохранение DNS mapper, новый SOCKS traffic после lightweight recovery.
- Ожидание заблокированного protect callback до смены native generation.
- Передачу данных после handover на том же адаптере WireGuard/AWG2/AWG3.
- Отдельный16-request HTTP2 blackholed TLS regression: upstream dial-amplification из issue6797 на текущей pinned stack не воспроизвёлся; неподтверждённая смена build tags/протокола не внесена.

Обе Android AAR пересобраны, suspend-aware Go clock проверен (`CLOCK_BOOTTIME`, clock_id7). Финальные результаты Android unit tests, APK/AAB signing/packaging и хеши записываются в сопровождающий `verification.json` рядом с артефактами.

## Границы проверки

Локальные проверки не измеряют работу модема, callbacks и vendor lifecycle на реальном Android. В архиве `idrug-diagnostics-1792847245196.zip` за24.10 видно падение UID network activity около16:06:54–16:07:08 МСК при connected/validated. Однако native transport counters в этом экспорте недоступны; установить причину именно того Telegram-эпизода по нему нельзя. Исправленный кандидат требует запланированной пользователем проверки на устройстве.

Смерть процесса/Always-on остаются отдельным ограничением продукта (`START_NOT_STICKY`, always-on отключён). Не добавлялся безусловный restart при SCREEN_ON, отключение энергосбережения или фоновый частый watchdog.
