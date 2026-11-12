# Сборка

Требуются macOS 13+, Swift 6 и установленный toolchain Apple с `codesign`.
Команды выполняются из `apps/macos/`.

```sh
swift build -c release
bash Scripts/build_app.sh
```

`Package.swift` определяет executable и ресурсы. Ядро должно быть доступно в
`Sources/iDrug/Resources/cores/` для включения в bundle. Проверьте его происхождение,
архитектуру и лицензию отдельно. Скрипт создаёт `.app` и ZIP в `dist/`.

Linux/WSL не заменяет сборку и тесты AppKit/SwiftUI на macOS.
