# Сборка

Команды выполняются из `apps/android/`. Используйте JDK 17+, SDK 37 и NDK
28.2.13676358 согласно Gradle-файлам; wrapper фиксирует версию Gradle.

Подготовьте `local.properties` с SDK path и `ui/google-services.json` на основе
`ui/google-services.json.example`. Рабочие конфигурации и ключи не коммитьте.

```sh
./gradlew :ui:assembleDebug
./gradlew :ui:testDebugUnitTest
```

Релизная проверка: `bash scripts/verify-play-release.sh`.
Она требует подготовленного окружения и внешних signing credentials.
[Старые сведения о Play](../README-PLAY.md) содержат исторические версии и серверные
пути; они не являются актуальным списком серверов. Версия — в `gradle.properties`.
