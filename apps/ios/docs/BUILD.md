# Сборка для iPhone

Рабочий каталог apps/ios в полном дереве репозитория. Нужны Mac arm64, Xcode 26.3 с установленным симулятором iPhone, Go 1.27.3 и XcodeGen 2.49.0.

```sh
sudo xcode-select -s /Applications/Xcode_26.3.app
bash build.sh
```

Проект генерируется из project.yml. Для локального запуска в Xcode сначала выполните bash Core/build.sh и xcodegen generate. При изменении BASE_ID в project.yml пересоберите приложение. Signing Team задайте обоим targets. В репозитории нет сертификатов.

Автоматическая сборка запускается при push в feature/ios-client с изменениями iOS. На странице Actions откройте iOS device build и скачайте iDrug-iOS-arm64. Ручной workflow_dispatch через интерфейс GitHub станет доступен после включения workflow в основную ветку. Перед установкой распакуйте ZIP и проверьте shasum -a 256 -c SHA256SUMS.

## Зависимости и границы

Используется Xray-core 1b1647cd9ddf (MPL 2.0) как статический Go c-archive. Исходная версия совпадает с Android build-patched-xray.sh. Суммы проверяет Go module mirror/checksum database. module.json попадает в артефакт. Сборка меняет только рабочую копию. Патчи activity-timer-lifetime, xhttp-drain и xhttp-reader-lifetime общие. Патчи, связанные с Android wrapper, системным DNS и наблюдением за сетью, не перенесены. Полный аудит лицензий не завершён.

Вместо извлечения закрытого дескриптора utun интеграция использует NEPacketTunnelFlow и реализацию интерфейса tun.Tun. Ограниченные очереди сбрасывают пакет при перегрузке. Тест ICMP проверяет внутренний стек, внешний трафик требует отдельной приёмки. Секреты передаются на старте через options. Запуск из системных настроек без выбора профиля в приложении и On Demand не поддерживаются.

## 0.3.0

Swift Package Manager подключает FirebaseCore, FirebaseAuth, FirebaseAnalytics, GoogleSignIn и Yams. Сборка без GoogleService-Info.plist предназначена для CI. Перед подписью добавьте локальный файл из Firebase и URL-схему возврата.

~~~sh
python3 Scripts/configure.py dist/iDrug-Connections-iOS-0.3.0-arm64-unsigned.ipa /path/to/GoogleService-Info.plist configured.ipa
~~~

Сохраните pw.idrug.connections и pw.idrug.connections.PacketTunnel при подписи. Аналитика включается в настройках по выбору пользователя. Конфигурация Firebase не хранится в Git. При смене Bundle ID проверьте доступные места в подписке. iOS может выдать новой установке отдельный Keychain.
