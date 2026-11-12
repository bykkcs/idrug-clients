# Выпуск

Версия и versionCode задаются в `gradle.properties`. Идентификатор и подпись приложения
сохраняются. Для Play используйте AAB, для локальной проверки — APK.

```sh
bash scripts/verify-play-release.sh
```

Signing credentials: `IDRUG_KEYSTORE`, `IDRUG_KEYSTORE_PASSWORD`,
`IDRUG_KEY_ALIAS`, `IDRUG_KEY_PASSWORD`; передавайте их вне Git.
Артефакты Gradle находятся в `ui/build/outputs/`. Сохраняйте mapping и native symbols
в защищённом хранилище релиза, а не в исходниках.

Пройдите [платформенный checklist](../release/play/RELEASE_CHECKLIST.md), проверку
установки/обновления и реальных соединений на Android. Старые серверные пути в
исторических документах не используйте для deployment; Prague удалена.
Новая сборка не означает автоматическую публикацию в Google Play.
