# Сборка для iPhone

Рабочий каталог `apps/ios` в полном дереве репозитория. Нужны Mac, Xcode 26.3, Go 1.27.3 и XcodeGen 2.49.0.

```sh
sudo xcode-select -s /Applications/Xcode_26.3.app
bash build.sh
```

Проект генерируется из `project.yml`. Для локального открытия в Xcode выполните `bash Core/build.sh`, распакуйте `../android/ui/src/main/resources/idrug/incy-routing.json.gz` в `App/Routing.json` и запустите `xcodegen generate`. Signing Team задайте обоим targets (`iDrug` и `PacketTunnel`). В репозитории нет сертификатов.

Автоматическая сборка запускается при push в `feature/ios-client`. На странице Actions откройте `iOS device build` и скачайте `iDrug-iOS-arm64`. Перед установкой распакуйте архив и проверьте `shasum -a 256 -c SHA256SUMS`.

## Архитектура и бюджет памяти 50 MiB

- **Ядро VPN:** Xray-core `26.10.21` (`1b1647cd9ddf`, MPL 2.0) с клиентским набором модулей + AmneziaWG `3.1.20260814` в едином Go `c-archive` (`libDrug.a`).
- **Бюджет NetworkExtension (50 MiB Jetsam):** перенесены все платформонезависимые патчи жизненного цикла DNS/DoH, транспортов (`xhttp`, `grpc`, `hysteria`, `udp`), `observatory` и `idrugpath`, отключено дублирование правил `DynamicMatcher`, настроены `GOMAXPROCS(2)`, `SetGCPercent(40)`, `SetMemoryLimit(24 MiB)`, пул пакетных буферов `sync.Pool` и батчевое чтение `DrugReadBatch` без блокировок очереди в `PacketTunnelProvider`. Полный Smart-профиль (`🧠`) с ~50 тыс. правил потребляет ~6.3 MiB Go heap.
- **Сетевая устойчивость:** `PacketTunnelProvider` отслеживает смену маршрута через `NWPathMonitor` (`Wi-Fi ↔ LTE`), обновляет сокеты AmneziaWG (`BindUpdate`) и сбрасывает устаревшие пулы XHTTP/gRPC, а в `sleep()` приостанавливает фоновые пробы `observatory` для экономии батареи.
- **Хранение и системный запуск:** в Keychain хранятся только короткие секреты (`jwt`, `installation`, `guest`, 256-битный ключ шифрования), а библиотека профилей сжата (LZFSE) и зашифрована AES-GCM в `Application Support`. Direct сохраняется в `providerConfiguration` (LZFSE), Smart в защищённом файле расширения с SHA-256 в `providerConfiguration`, поэтому VPN запускается как из приложения, так и системным переключателем в Настройках iOS.

## Конфигурация Firebase и Google Sign-In

Сборка без `GoogleService-Info.plist` предназначена для CI. Перед подписью добавьте локальный файл из Firebase и URL-схему возврата:

```sh
python3 Scripts/configure.py dist/iDrug-Connections-iOS-1.0.0-arm64-unsigned.ipa /path/to/GoogleService-Info.plist configured.ipa
```

Сохраните `pw.idrug.connections` и `pw.idrug.connections.PacketTunnel` при подписи.


### Smart с версии 1.1.2 (16)

Приложение и PacketTunnel требуют право packet-tunnel-provider. Общая App Group не требуется. После обновления запустите Smart один раз из приложения. Клиент передаёт сжатый профиль в параметрах запуска NETunnelProviderSession. PacketTunnel проверяет SHA-256 и сохраняет файл в собственном Application Support. Для повторного запуска из настроек iOS нужен сохранённый файл с совпадающим хешем.

Для диагностики откройте «Настройки → Журнал VPN». Дождитесь событий PacketTunnel с номером последней попытки. В «Поделиться диагностикой» попадут последние 40 событий расширения. Последняя отметка обозначает пройденный этап и сама по себе не доказывает причину остановки.
