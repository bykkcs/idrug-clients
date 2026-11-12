# iDRUG Connections for macOS

> Сохранённый обзор до стандартизации репозитория. Актуальные инструкции —
> в [README.md](README.md), [docs/BUILD.md](docs/BUILD.md) и [docs/RELEASE.md](docs/RELEASE.md).
> Старые версии, пути и заявления о готовности требуют отдельной проверки.

Нативный клиент **iDRUG Connections** для macOS (13.0+), полностью воссоздающий функционал, архитектуру, криптографическую логику и Material 3 интерфейс оригинального клиента `desktop-rust` (Windows).

---

## Ключевые особенности

- **100% нативный стек Apple**: Swift 6, SwiftUI, Combine, Network.framework, CryptoKit, Security (Keychain), AppKit.
- **Никаких сторонних тяжелых зависимостей**: Без Electron, без WebView, без сторонних Pods/Carthage. Собирается стандартным `swift build` (Swift Package Manager).
- **Portable (переносимый)**: Собирается в полностью автономный самодостаточный `.app` бандл. Запускается из любой папки (Desktop, Загрузки, USB-накопитель, `/Applications`).
- **Material Design 3**: Полное совпадение дизайн-системы `desktop-rust`:
  - Тёмная и светлая темы Material 3 с аутентичными HEX-токенами (`#121318`, `#1A1B21`, `#303036`, `#D0BCFF` и др.).
  - Все 6 экранов: **Подключения**, **Игры (Gaming)**, **Приложения (Раздельное туннелирование)**, **Аккаунт**, **Поддержка**, **Настройки**.
  - Нативная анимация центральной кнопки включения с орбитальным спиннером и пульсацией.
  - Векторные карточки локаций с флагами стран, индикаторами задержки (ms), избранным и протоколами.
  - Модальные диалоги: ручной ввод подписки, выбор из списков, меню карточек, подтверждение выхода при активном соединении.
  - Строка состояния / Menu Bar в верхнем трее macOS.
- **Полная копия бизнес-логики**:
  - **SubscriptionParser**: Парсинг VLESS (Reality, XHTTP, gRPC, WebSocket, TCP), Trojan, Shadowsocks, SOCKS5, AmneziaWG (INI / `awg://`), JSON (`idrug-full-profiles`), Base64 батчи.
  - **Store**: Защищенное локальное хранилище с шифрованием **AES-GCM-256** и хранением мастер-ключа в системном **macOS Keychain**, защита от многократного запуска (file lock).
  - **AccountManager & OAuth**: Полный цикл авторизации с локальным loopback HTTP-сервером (`127.0.0.1:{port}/auth?state=...`), перенаправлением в браузер на `idrug.pw` и мгновенным получением профиля.
  - **ProfileLibrary**: Управление источниками (официальные, пользовательские, URL), параллельный замер задержки пинга до серверов через `NWConnection` (TCP ping probe).
  - **ConnectionManager**: Конечный автомат соединения (`disconnected`, `connecting`, `connected`, `reconnecting`, `disconnecting`), симуляция фаз, health check пинга и мониторинг белого IP.
  - **System Integration**: Сканирование запущенных процессов через `NSWorkspace` для сплит-туннелинга, автозапуск (Launch at Login), экспорт диагностики в JSON.

---

## Структура проекта

```
idrug-macos/
├── Package.swift                    # Конфигурация Swift Package Manager (macOS 13+)
├── Scripts/
│   └── build_app.sh                 # Скрипт сборки, упаковки .app, codesign и .zip
├── Sources/
│   └── iDrug/
│       ├── Core/
│       │   ├── Models.swift         # Модели данных, Engine, Status, Profile, Evidence
│       │   ├── Presentation.swift   # Маппинг стран (nl, de, fi...), группировка локаций
│       │   ├── SubscriptionParser.swift # Парсер форматов VLESS, AWG, SS, Trojan, JSON
│       │   ├── ConfigParser.swift   # Определение xray/singbox конфигураций и SHA-256 ID
│       │   ├── Store.swift          # Зашифрованное AES-GCM Keychain хранилище
│       │   ├── ApiClient.swift      # Клиент к idrug.pw (авторизация, устройства, промо, тикеты)
│       │   ├── AccountManager.swift # Управление аккаунтом и локальный OAuth loopback
│       │   ├── ProfileLibrary.swift # Библиотека профилей, замер пинга, избранное
│       │   ├── ConnectionManager.swift # Диспетчер подключения и мониторинг состояния
│       │   └── SystemIntegration.swift # Системные процессы macOS, автозапуск, диагностика
│       ├── UI/
│       │   ├── Theme/
│       │   │   ├── MaterialTheme.swift  # Палитра Material Design 3 (Dark & Light)
│       │   │   ├── Icons.swift          # Векторные иконки Lucide / Material
│       │   │   └── FlagView.swift       # Векторные флаги стран мира
│       │   ├── Components/
│       │   │   ├── MaterialButton.swift # Стилизованные кнопки, переключатели, текстовые поля
│       │   │   ├── PowerButton.swift    # Главная кнопка подключения со спиннером
│       │   │   ├── CardView.swift       # Карточки серверов и локаций
│       │   │   └── Modals.swift         # Модальные окна импорта, списков, меню
│       │   └── Views/
│       │       ├── ConnectionsView.swift # Главный дашборд с карточками серверов
│       │       ├── GamingView.swift      # Экран оптимизации для игр (AmneziaWG)
│       │       ├── AppsView.swift        # Раздельное туннелирование сайтов и приложений
│       │       ├── AccountView.swift     # Профиль, подписка, дни, промокоды, оплата, устройства
│       │       ├── SupportView.swift     # Чат поддержки с категориями тикетов
│       │       ├── SettingsView.swift    # Настройки автозапуска, темы, сети, логов
│       │       └── MainWindowView.swift  # Общая разметка, навигация rail, тосты
│       ├── App/
│       │   ├── AppState.swift           # Центральное состояние приложения
│       │   ├── MenuBarController.swift  # Иконка в Menu Bar macOS
│       │   └── App.swift                # Точка входа SwiftUI (@main)
│       └── Resources/
│           ├── Info.plist               # Метаданные бандла, URL scheme idrug://
│           ├── AppIcon.icns             # Векторная retina-иконка приложения
│           └── assets/                  # Флаги, шрифты, векторные логотипы
└── dist/                                # Готовые собранные бандлы (.app и .zip)
```

---

## Сборка и запуск

### 1. Быстрая сборка автономного приложения (.app)
Для сборки переносимого приложения запустите готовый скрипт:

```bash
cd idrug-macos
./Scripts/build_app.sh
```

Скрипт автоматически:
1. Выполняет `swift build -c release` с оптимизацией под архитектуру вашего Mac (Apple Silicon / Intel).
2. Формирует правильную структуру бандла `iDRUG Connections.app`:
   - `Contents/MacOS/iDRUG Connections` (бинарный файл)
   - `Contents/Info.plist` (метаданные, схемы deep-link `idrug://`)
   - `Contents/PkgInfo`
   - `Contents/Resources/AppIcon.icns` (иконка высокого разрешения)
   - `Contents/Resources/assets` (ресурсы)
3. Выполняет ad-hoc подписание (`codesign -s - --force --deep`) для беспрепятственного запуска на любой версии macOS.
4. Создает переносимый архив `dist/iDRUG-Connections-macOS-portable.zip`.

### 2. Запуск Portable версии
После сборки приложение сразу готово к работе:

```bash
open "dist/iDRUG Connections.app"
```

Вы также можете переместить `iDRUG Connections.app` в любое удобное место (например, на Рабочий стол, в папку «Загрузки», на флешку или в `/Applications`).

### 3. Запуск в режиме разработки из терминала
```bash
cd idrug-macos
swift run
```

---

## Безопасность и хранение данных
- Конфигурации и токены сессий сохраняются в `~/Library/Application Support/idrug-connections/store.enc`.
- Файл защищен шифрованием **AES-GCM-256**.
- Ключ шифрования безопасно генерируется и сохраняется в **macOS Keychain (Связка ключей)** под сервисом `iDRUG`.
- При выходе из аккаунта все токены, временные конфиги и кэш удаляются.
