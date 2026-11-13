# iDRUG Connections for macOS

Нативный VPN-клиент iDRUG Connections для macOS. Стек: **Swift · SwiftUI**.

## Статус

Версия bundle — в `Sources/iDrug/Resources/Info.plist`; toolchain и зависимости — в `Package.swift`.
Наличие исходников и успешная сборка не подтверждают готовность релиза.
Работу VPN и платформенных интеграций нужно проверять на целевой ОС.

## Сборка

[Требования и команды](docs/BUILD.md). Все команды выполняются из `apps/macos/`.

## Выпуск

[Проверки и артефакты](docs/RELEASE.md). Секреты и пользовательские данные не входят в Git.

## Структура

`Sources/iDrug/` — приложение и ресурсы; `Scripts/` — упаковка; `Package.swift` — Swift Package Manager.

## Документация

- [Правила для агентов](AGENTS.md)
- [Предыдущий обзор проекта](OVERVIEW.md) — исторический документ, заявления о готовности требуют проверки.
- [Общий стандарт репозитория](../../docs/REPOSITORY.md)
