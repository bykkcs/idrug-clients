# macOS

Сохраняйте Swift Package Manager, SwiftUI, Keychain, bundle ID и схемы авторизации.
Сборка и платформенные проверки требуют macOS. Не выдавайте проверку на Linux за
проверку AppKit, Network.framework, codesign или реального TUN.
Команды находятся в `docs/BUILD.md`. Изменения привилегированного helper требуют
отдельного анализа безопасности, а не только успешного `swift build`.
