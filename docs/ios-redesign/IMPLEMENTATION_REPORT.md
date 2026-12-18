# Результат локального редизайна iDrug Connections

## Ревью изменений после 1.1.2 (22)

Ветка `build/ios-jetsam-20`, HEAD `0e48627f3ccada309dd83c7cea8900e39ab39710`. Текущие изменения локальны. Номер сборки, контракты расширений, XcodeGen и CI сохранены. До публикации нужно включить новый [LinkedAccounts.swift](../../apps/ios/App/LinkedAccounts.swift) в список изменений Git. XcodeGen уже включает каталог App целиком.

**Последние доступные артефакты**. По журналу задачи [device №13](https://codemagic.io/app/6b23e48201a6a33c1b8247d4/build/6b252891b5bd1dcee16feb37) успешно прошёл 9 из 9 этапов, [simulator №3](https://codemagic.io/app/6b23e48201a6a33c1b8247d4/build/6b252b4718fd278f16230fea) также завершился успешно. Артефакты относятся к HEAD. Повторно проверены SHA-256 неподписанного IPA, CRC IPA и ZIP симулятора, версия 22, платформа SDK 26.2 и минимальные ОС 16.0 / 16.0 / 16.1 по Info.plist приложения, PacketTunnel и LiveVPN. В каталоге device есть IPA, SHA256SUMS, module.json и Tunnel.entitlements. Полнота предупреждений компилятора по артефактам не устанавливается. Новую сборку на этом этапе не запускали.

| Проход | Что проверили и исправили |
| --- | --- |
| Дизайн | По шести снимкам убрали дубли управления и отдельную вкладку настроек, переместили действия в панели VPN и профиля. Упростили статус, карточки, меню каталога, профиль, выбор тарифа и маршруты. Выровняли неполный ряд, перенесли задержку на отдельную строку, оставили выбор для VoiceOver и усиленную границу при различении без цвета. Сохранили NavigationStack, TabView, системное стекло управления, палитру и поддержку iOS 16. |
| Инженерное ревью | Изолировали публикации журнала и счётчиков. Перенесли работу с фото на временный файл, сократили временные данные при импорте и записи выбора. Ограничили автоматические загрузки и частоту опроса. Для сбоя при вставке изменили путь ввода на UITextView с TextKit 1 на MainActor. Для подтверждения исправления нужен повтор с исходным сценарием на iOS. |
| Регрессии | Проверили миграцию библиотеки без начального выбора, перенос избранного при смене ID, неоднозначные совпадения, фильтр Smart, завершение замера задержки, отмену Geo и сохранение максимума при reasserting. Добавили сценарий XCUITest с чтением реального показания после импорта. Сохранены управление VPN, платежи, доступ к поддержке и исходные проверки HWID. Привязка Google и Telegram требует проверки на тестовой учётной записи. |

**Проверки WSL**. Swift 6.2 разобрал 38 файлов iOS и три подключённых общих файла. Выполнены 45 XCTest без ошибок в переносимом пакете со Swift Crypto, повторно с Yams 6.3.0. Пройдены check-native-ui, check-repository, bash -n, git diff --check, проверка пяти целей, трёх plist-совместимых файлов, пяти JSON, 27 ссылок на изображения и ключей с параметрами в ru/en. Для приложения 464 пары Localizable.strings и одна пара InfoPlist.strings, для LiveVPN пять пар. В каталоге iOS нет статических project.pbxproj, Package.swift или Package.resolved. Проект и настройки пакетов задаёт [project.yml](../../apps/ios/project.yml).

Сравнения RSS и CPU приведены в [ревью производительности](PERFORMANCE_REVIEW.md). Проверка 60 МБ суммарно, компиляция с Apple SDK, визуальная оценка, запуск XCUITest и тесты на iPhone остаются открытыми. Сценарии перечислены в [QA](QA_CHECKLIST.md), порядок передачи в [инструкции внешней сборки](EXTERNAL_BUILD_CHECKLIST.md).

## Архив первого этапа до сборки 22

Ниже приведены исторические результаты, включая состояние Git на предыдущем этапе.

> Этот отчёт фиксирует этап редизайна. Последующие отдельные изменения Core, PacketTunnel и диагностики, результаты испытаний и ограничения описаны в [отчёте по стабильности](../../apps/ios/docs/STABILITY.md).

Состояние на 18 декабря 2026 года. Изменения в `/home/bykk/projects/idrug-ios-profile-344037e` подготовлены к ревью и следующей проверочной сборке по команде владельца. Сборка этого diff в Xcode и испытания на iPhone ещё не проводились. Репозиторий не переключался. Индекс пуст, коммитов и отправок со стороны исполнителя редизайна нет.

## База и работа параллельно с изменениями памяти

1. Исходная проверка Git показала `build/ios-jetsam-20` на `0af42282ea8013833ba5f7cfa81bc45590305ea5`, версия 1.1.2 (20). Были незакоммиченные правки в Core/bridge.go, Core/ipc.go и PacketTunnel/PacketTunnelProvider.swift. Просмотрены рабочие деревья, история, ветка, оба diff и действующие инструкции.
2. Во время исследования другой процесс изменил это же дерево, в том числе Client, IPC, Core, PacketTunnel и номер сборки. Появился `96fdb5a7a4265e7871445d0ca5aa9bad4203b1fc`, версия 1.1.2 (21). Работа продолжена поверх этой ревизии без отката. На момент проверки HEAD и локальная ссылка origin/build/ios-jetsam-20 совпадают. Другую ветку дизайна не трогали.
3. Текущие правки относятся к App, LiveVPN, Tests, UITests, инструкциям и документации. Сохранены исходники Core, Shared, PacketTunnel, механизмы компиляции профилей, API, хранилище, реализация сетевых измерений, проект XcodeGen, CI, настройки подписи и внешние платформы. В Client изменена координация команд **в процессе приложения**, что требует проверки на устройстве.
4. Из архива Downloads безопасно извлечены и прочитаны все девять файлов [Design Kit](../VPN-Design-Kit/README.md). Повторно проверены CRC и совпадение содержания с исходным архивом с учётом двух изменений форматирования. Для QA.csv окончания строк приведены к LF с сохранением BOM. В SOURCES.md удалена лишняя пустая строка в конце. Пример Swift остаётся вне XcodeGen. Рекомендации добавлены в [AGENTS.md](../../apps/ios/AGENTS.md).

## Существующие результаты Codemagic

Проверка только на чтение. В GitHub Checks проверены источник `codemagic-ci-cd`, SHA, итог и таблица этапов. Задание проекта — `ios-device-build`, приложение `6b23e48201a6a33c1b8247d4`. Сборка 21 появилась независимо от выполнения задачи.

| Версия и карточка | Коммит | Идентификатор GitHub Check | Итог, время UTC |
|---|---|---|---|
| [1.1.2 (20), 6b244dc8977f03779c125dc3](https://codemagic.io/app/6b23e48201a6a33c1b8247d4/build/6b244dc8977f03779c125dc3) | [0af4228](https://github.com/bykkcs/idrug-clients/commit/0af42282ea8013833ba5f7cfa81bc45590305ea5) | 154671233675 | completed, success, 17.12.2026 21:05:39 |
| [1.1.2 (21), 6b25135cb1b9a6fdb00f6a99](https://codemagic.io/app/6b23e48201a6a33c1b8247d4/build/6b25135cb1b9a6fdb00f6a99) | [96fdb5a](https://github.com/bykkcs/idrug-clients/commit/96fdb5a7a4265e7871445d0ca5aa9bad4203b1fc) | 155093931400 | completed, success, 18.12.2026 11:10:49 |

- В обоих результатах успешны установка Go и XcodeGen, проверка синтаксиса Swift и нативного UI, сборка Go, сборка и упаковка arm64 IPA, публикация артефактов. Блокирующих ошибок Swift, линковки или сборки NetworkExtension в этих этапах нет. По нулю аннотаций Codemagic. Запуск расширения и работа подписи по этим результатам не проверяются.
- Прямой запрос к API Codemagic для указанной сборки вернул HTTP 401. Ссылки на полные журналы открывают оболочку веб-приложения. Локальной копии журналов не найдено. Количество и содержание предупреждений Swift и линковщика неизвестны. Успех этапа упаковки подтверждает создание IPA по [скрипту](../../apps/ios/build.sh). В [конфигурации](../../codemagic.yaml) заявлены `iDrug-Connections-iOS-1.1.2-arm64-unsigned.ipa`, `SHA256SUMS`, `module.json`, `Tunnel.entitlements`. Фактически выданный список файлов, бинарники и хеши не были доступны для независимой сверки.
- Отдельный [GitHub Actions structure](https://github.com/bykkcs/idrug-clients/actions/runs/50282099858/job/155090711223) завершился failure. Аннотация сообщает, что задание не стартовало из-за состояния оплаты или лимита расходов аккаунта. Такой же результат отмечен для контрольного SHA. Локальная проверка структуры прошла. Настройки оплаты и workflow не менялись.

## Три прохода ревью

| Проход | Находки и принятые исправления |
|---|---|
| Дизайн, HIG и доступность | Сохранены нативные вкладки, стеки и слои Liquid Glass. Исправлены поиск, пустое состояние, различение выбора и соединения, привязка диалогов, переносы, доступные подписи, смена режима при крупном тексте, дубли версий ядер. Проверены литералы SF Symbols. Оптика и VoiceOver требуют устройства |
| Инженерный | Исправлены сигнатура уведомления, совместное ожидание восстановления менеджера, пересечение с возвратом из авторизации, блокировка отключения запросом профиля, повторная сверка сеанса, тайм-аут ожидания перехода, устаревшие снимки после очистки журнала. Ограничены параллелизм и публикация результатов замеров, чтение файла и размер изображения для Vision |
| Регрессии | Сверены сохранение статических ссылок, настроек, идентификаторов доступности и маршрутов. Исправлены обработка неудачного удаления системного профиля, промокода без подтверждённого расчёта, повторного нажатия оплаты, возврата из браузера, ошибки импорта и отправки сообщения. В сводку возвращены SmartGeo и типизированный замер после разрыва. Исправлены тестовые селекторы и закреплён язык сценария |

Отдельные проверки выполняли три независимых участника ревью, затем результаты проверены на объединённом рабочем дереве. Описания доступны в [аудите](DESIGN_AUDIT.md), [правилах интерфейса](DESIGN_SYSTEM.md), [карте экранов](SCREEN_INVENTORY.md), [списке изменений](CHANGELOG.md) и [обзоре производительности](PERFORMANCE_REVIEW.md).

## Что фактически проверено в WSL

| Проверка | Результат |
|---|---|
| Git | `git diff --check` и `git diff --cached --check` прошли. Для каждого нового файла отдельно проверены пробелы через `git diff --no-index --check`. Сканирование добавленных строк и новых файлов по шаблонам ключей, токенов, URL с учётными данными и конфликтов совпадений не выявило. Это не исчерпывающая проверка секретов |
| Структура | `python3 tools/check-repository.py` успешно проверил четыре приложения и 18 предусмотренных скриптом документов. Отдельно проверены относительные ссылки новых документов, соответствие всех 18 строк QA.csv и 14 критериев приёмки. Новые исходники не игнорируются Git |
| Оформление | `python3 apps/ios/Scripts/check-native-ui.py` прошёл. В App сохранены все 16 ключей AppStorage, 15 распознанных литералов HTTPS и 7 исходных AX-идентификаторов, всего стало 9. Уведомление NEVPNStatusDidChange регистрируется один раз в исходниках |
| Swift | Linux Swift 6.2. Команда синтаксической проверки Codemagic прошла. Разбор деревьев `swiftc -frontend -dump-parse` и синтаксиса каждой цели для arm64 iOS в режиме Swift 6 охватил 40 Swift-файлов с учётом общих исходников и скриптов. Проверены 26 условных блоков. Сопоставление объявлений по областям видимости не выявило конфликтов. Дополнительно проверены типы фрагментов Foundation для дат, объёмов и времени слияния результатов |
| XcodeGen и CI | [project.yml](../../apps/ios/project.yml) описывает iDrug, LiveVPN, PacketTunnel, ParserTests и ClientTests. По путям sources ожидаются соответственно 32, 5, 4, 14 и 1 Swift-файлов, включая повторное использование общих файлов. Проверены зависимости, пути, встраивание расширений, заголовки и параметры линковки. Команды workflow, build.sh, Core/build.sh и simulator.sh прошли `bash -n`. В iOS нет отслеживаемых project.pbxproj, Package.swift или Package.resolved. Проект и plist генерируются при сборке. Отдельный манифест macOS разобран синтаксически |
| Данные и ресурсы | plistlib прочитал три файла метаданных и проверил сериализацию трёх шаблонов Info.plist. Проверены шесть JSON, включая пять Contents.json, дополнительно сжатый источник Routing.json. Для 27 PNG проверены ссылки, структура, контрольные суммы и размеры, где они заданы. Разрешены ссылки на VPNMark, AppIcon, лицензию, Google plist и генерацию Routing.json. Проверены идентификаторы и отсутствие UI-кода в PacketTunnel |
| Совместимость | Для Xcode 26.3 с SDK iOS 26.2 и XcodeGen 2.49.0 сверены условия availability и варианты предыдущих ОС. Автопроверка охватила 17 мест из выбранных групп API и 91 распознанное имя символа по вспомогательной таблице. Дополнительно проведён ручной обзор по [официальной документации и матрице](API_COMPATIBILITY.md). API Xcode 27 не добавлялись |
| Локализация | Foundation прочитал все шесть файлов .strings. Совпадают ключи и параметры форматов в парах ru/en для 449 строк в App и пяти строк LiveVPN. По одной локализованной строке для камеры в InfoPlist.strings на язык. Проверка текста и переносов на экране остаётся открытой |
| XCTest | Временный пакет по [ios-portable.yml](../../.github/workflows/ios-portable.yml), Swift 6.2 Linux, Swift Crypto 3.12.3 вместо CryptoKit только во временной копии. До изменений прошли 27 тестов. После правок прошли **30 тестов без сбоев**, включая три новых теста сериализации и фильтрации диагностики. Проверены также парсеры, Smart, HWID, callback, счётчики и форматы ответа чата |
| Go | В изолированной временной копии из локального кеша при GOPROXY=off, Go 1.27.3 по переносимому workflow, успешно пройдены **10 верхнеуровневых тестов**. TestGeoTables, TestMobilePacketSizes, TestMobilePacketBatch, TestMobilePacketFull, TestMobilePacketClose, TestMobileRejectBrokenBinary, TestMobileCancelBackoff, TestMobileCompactGeoDNSIndices, TestMobileUDP и TestMobileDiagnostics. Проверен PacketPort в памяти, Linux TUN для этих тестов заменён штатной подстановкой из переносимого workflow. Для UDP стартовали два тестовых экземпляра Xray с перенаправлением на локальный эхо-сервер. Проверка IPC использовала временный localhost. Не было вмешательства в системный VPN, изменения интерфейсов, маршрутов, DNS или firewall |

## Ограничения и решение о передаче

- Статическая подготовка завершена. Отсутствие ошибок разбора Swift не заменяет проверку типов и конкурентности системных API, реальную генерацию XcodeGen, разрешение SwiftPM, сборку и линковку. Возможны предупреждения старых перегрузок onChange. Нужна следующая сборка по [инструкции](EXTERNAL_BUILD_CHECKLIST.md). Версии инструментов и установленные восемь навыков перечислены в [TOOLING.md](TOOLING.md).
- Ни iPhone, ни iOS Simulator не запускались. Не выполнялись XCUITest, проверка системных разрешений, фактическое подключение VPN, вход в аккаунт, оплата и отправка сообщений. Нагрузочные сценарии Smart, тесты DNS под нагрузкой, CPU, FPS, расход энергии и Jetsam остаются вне этого прогона. Проектная цель ниже 40 000 000 байт для PacketTunnel не подтверждена измерениями. Тесты на отдельном устройстве перечислены в [QA_CHECKLIST.md](QA_CHECKLIST.md).
- Необходимы повторные проверки при старте и возврате из фона, системном отключении, смене сети и профиля, авторизации через Google, оплате и выходе. Приоритеты по памяти — большие профили и фото в приложении и пик отдельного PacketTunnel на той же версии ядра. Разметка предназначена для семейства iPhone. На iPad применим доступный режим совместимости.

## Фактический вывод Git

В момент проверки изменено 17 отслеживаемых файлов и добавлено 30 неотслеживаемых. Обычная статистика diff относится только к первой группе. Индекс пуст. Полный список даёт status с параметром -uall.

### git diff --stat

~~~text
 apps/ios/App/AboutView.swift        |  70 +--
 apps/ios/App/Account.swift          | 665 ++++++++++++++++-------------
 apps/ios/App/Benefits.swift         | 345 +++++++--------
 apps/ios/App/Client.swift           | 544 +++++++++++++++++-------
 apps/ios/App/Contracts.swift        |  71 +++-
 apps/ios/App/Glass.swift            |  34 +-
 apps/ios/App/GoogleLogin.swift      |   4 +-
 apps/ios/App/LiveStatus.swift       |  16 +-
 apps/ios/App/Locations.swift        | 821 ++++++++++++++++++------------------
 apps/ios/App/QRImport.swift         | 450 +++++++++++---------
 apps/ios/App/RoutingView.swift      | 148 ++++---
 apps/ios/App/SiteSettings.swift     |  16 +-
 apps/ios/App/Support.swift          | 545 +++++++++++++-----------
 apps/ios/App/iDrugApp.swift         | 526 +----------------------
 apps/ios/LiveVPN/LiveVPN.swift      |  63 ++-
 apps/ios/Tests/ContractsTests.swift |  32 ++
 apps/ios/UITests/ClientTests.swift  |  18 +-
 17 files changed, 2216 insertions(+), 2152 deletions(-)
~~~

### git diff --cached --stat

Вывод пуст.

### git status --short --branch -uall

~~~text
## build/ios-jetsam-20...origin/build/ios-jetsam-20
 M apps/ios/App/AboutView.swift
 M apps/ios/App/Account.swift
 M apps/ios/App/Benefits.swift
 M apps/ios/App/Client.swift
 M apps/ios/App/Contracts.swift
 M apps/ios/App/Glass.swift
 M apps/ios/App/GoogleLogin.swift
 M apps/ios/App/LiveStatus.swift
 M apps/ios/App/Locations.swift
 M apps/ios/App/QRImport.swift
 M apps/ios/App/RoutingView.swift
 M apps/ios/App/SiteSettings.swift
 M apps/ios/App/Support.swift
 M apps/ios/App/iDrugApp.swift
 M apps/ios/LiveVPN/LiveVPN.swift
 M apps/ios/Tests/ContractsTests.swift
 M apps/ios/UITests/ClientTests.swift
?? apps/ios/AGENTS.md
?? apps/ios/App/RemoveLibraryButton.swift
?? apps/ios/App/SettingsScreen.swift
?? apps/ios/App/SubscriptionImporter.swift
?? apps/ios/App/TunnelLogView.swift
?? apps/ios/App/en.lproj/InfoPlist.strings
?? apps/ios/App/en.lproj/Localizable.strings
?? apps/ios/App/ru.lproj/InfoPlist.strings
?? apps/ios/App/ru.lproj/Localizable.strings
?? apps/ios/LiveVPN/en.lproj/Localizable.strings
?? apps/ios/LiveVPN/ru.lproj/Localizable.strings
?? docs/VPN-Design-Kit/AGENTS.md
?? docs/VPN-Design-Kit/COMPONENTS.md
?? docs/VPN-Design-Kit/Examples/VPNStatusSection.swift
?? docs/VPN-Design-Kit/IMPLEMENTATION_CHECKLIST.md
?? docs/VPN-Design-Kit/IOS_DESIGN_GUIDE.md
?? docs/VPN-Design-Kit/QA.csv
?? docs/VPN-Design-Kit/README.md
?? docs/VPN-Design-Kit/RESEARCH.md
?? docs/VPN-Design-Kit/SOURCES.md
?? docs/ios-redesign/API_COMPATIBILITY.md
?? docs/ios-redesign/CHANGELOG.md
?? docs/ios-redesign/DESIGN_AUDIT.md
?? docs/ios-redesign/DESIGN_SYSTEM.md
?? docs/ios-redesign/EXTERNAL_BUILD_CHECKLIST.md
?? docs/ios-redesign/IMPLEMENTATION_REPORT.md
?? docs/ios-redesign/PERFORMANCE_REVIEW.md
?? docs/ios-redesign/QA_CHECKLIST.md
?? docs/ios-redesign/SCREEN_INVENTORY.md
?? docs/ios-redesign/TOOLING.md
~~~
