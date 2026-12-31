# iDRUG Connections

В этом приватном репозитории находятся нативные клиенты iDRUG Connections для Android, Windows и macOS, а также iDrug Home для управления роутером с телефона.

| Приложение | Технологии | Исходники | Сборка | Выпуск |
|---|---|---|---|---|
| Android | Kotlin · Jetpack Compose | [apps/android](apps/android) | [Инструкция](apps/android/docs/BUILD.md) | [Проверки](apps/android/docs/RELEASE.md) |
| Windows | Rust · Iced | [apps/windows](apps/windows) | [Инструкция](apps/windows/docs/BUILD.md) | [Проверки](apps/windows/docs/RELEASE.md) |
| macOS | Swift · SwiftUI | [apps/macos](apps/macos) | [Инструкция](apps/macos/docs/BUILD.md) | [Проверки](apps/macos/docs/RELEASE.md) |
| iDrug Home | Android · Jetpack Compose · OpenWrt · Go | [apps/home](apps/home) | [Инструкция](apps/home/docs/BUILD.md) | [Проверки](apps/home/docs/RELEASE.md) |

## Начало работы

1. Выберите платформу и прочитайте её README и инструкцию сборки.
2. Подготовьте локальный SDK и конфигурацию. Ключи подписи и токены в Git не добавляйте.
3. Выполняйте команды из каталога соответствующего приложения.

Версии берутся из файлов проектов, а не из этой таблицы. Публикация исходников не означает
проверенный релиз: платформенные и VPN-проверки фиксируются отдельно.

## Организация

```text
apps/
  android/                 Android-приложение
  windows/                 Windows-приложение
  macos/                   macOS-приложение
  home/                    Android-приложение, служба OpenWrt и веб-панель
  manifest.json            Каталог приложений
docs/                     Общие правила и карта переноса
tools/                    Проверки структуры
.github/                  Шаблон pull request и CI
```

[Стандарт репозитория](docs/REPOSITORY.md) · [Разработка](CONTRIBUTING.md) ·
[Безопасность](SECURITY.md) · [Карта старых путей](docs/MIGRATION.md)

## Проверка структуры

```sh
python3 tools/check-repository.py
```

Проверка не запускает VPN, не меняет сеть и не требует ключей.
Лицензии платформ и сторонних компонентов сохранены рядом с исходниками;
приватность репозитория не отменяет их условия.
