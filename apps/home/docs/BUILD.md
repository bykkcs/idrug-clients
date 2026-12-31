# Сборка iDrug Home

Выполняйте команды из `apps/home/`. Модуль роутера находится в этом каталоге, модуль для связи Android с роутером — в `android/bridge/`. У каждого свой `go.mod`.

## Локальная панель и служба

Для Linux x86-64 подготовьте Go 1.24 или новее и Python 3. Сценарий собирает исполняемые файлы для Linux arm64 и amd64, ресурсы Smart и автономную демонстрацию в `build/`.

```sh
scripts/build.sh
./build/idrug-home-amd64 -port 9078 -state ./build/demo.local.json
```

Откройте [локальную панель](http://127.0.0.1:9078/). В этом режиме используются тестовые данные. Завершите процесс с помощью Ctrl+C.

## Клиент Android

На стенде использовались JDK 21, Gradle 9.6.1, Android SDK 37, NDK 26.1.10909125 и Go 1.27.5. Задайте `ANDROID_HOME` и `ANDROID_NDK_HOME`. Если Gradle отсутствует в PATH, укажите путь к исполняемому файлу в `GRADLE`.

```sh
export GOTOOLCHAIN=go1.27.5
go install golang.org/x/mobile/cmd/{gomobile,gobind}@v0.0.0-20261210021432-8278c22f72ca
export PATH="$(go env GOPATH)/bin:$PATH"
android/build-bridge.sh
(cd android && "${GRADLE:-gradle}" :app:assembleDebug :app:testDebugUnitTest)
```

Команды рассчитаны на Bash. AAR создаётся локально. Файл `android/app/src/main/assets/release.pin` содержит публичную контрольную сумму манифеста этой версии. Благодаря ему сборка для разработки использует те же проверенные пакеты OpenWrt. Для неё не требуются ключ подписи выпуска, доступ к роутеру и образы прошивки.

APK для разработки находится в `android/app/build/outputs/apk/debug/`. У него другая подпись. Для тестов используйте отдельное устройство или эмулятор, чтобы сохранить данные установленного приложения.

## Проверки

```sh
go vet ./...
go test -race ./...
(cd android/bridge && go vet ./... && go test -race ./...)
npm ci
npx playwright install chromium webkit
npm test
```

Для веб-тестов нужен Node.js 20 или новее. Тесты на изолированных системах OpenWrt, настройка WebKit и генерация снимков Compose описаны в [расширенной инструкции](android-build.md). Для сборки пакетов и подписанного приложения см. [порядок выпуска](RELEASE.md).
