# Подписанный пакет OpenWrt 25.12

Сборка предназначена для `aarch64_cortex-a53`. Файл APK содержит программу, скрипт запуска и SHA-256 случайного кода владельца. Пакет персональный. Держите его и код вне публичных репозиториев и общих архивов.

## Что поддерживает LuCI

В [LuCI 25.12](https://github.com/openwrt/luci/blob/openwrt-25.12/applications/luci-app-package-manager/root/usr/libexec/package-manager-call) загрузка файла вызывает обычный `apk add`. В чистом OpenWrt 25.12.7 проверка частного пакета даёт `UNTRUSTED signature`. Одна загрузка через «Система → Программное обеспечение» сработает только при уже настроенном доверии к открытому ключу сборщика.

Для поставляемого устройства изготовитель может включить проверенный публичный ключ в собственный образ. Такой ключ даёт право подписывать и другие пакеты, поэтому его отпечаток проверяют через независимый канал. На чужих устройствах этот проект не меняет доверенные ключи. Без доверия к сборщику установку нужно остановить. Скрипт проверки ниже подставляет ключ только внутри изолированной временной среды.

## Воспроизведение

Для Linux x86-64 нужны bash, стандартные утилиты GNU, OpenSSL, curl и CMake с поддержкой zstd. Для изолированной проверки нужны ещё Bubblewrap и пользовательские пространства имён. Используем [официальный ImageBuilder 25.12.7 и rootfs](https://downloads.openwrt.org/releases/25.12.7/targets/x86/64/). Контрольные суммы сверены с [таблицей релиза](https://downloads.openwrt.org/releases/25.12.7/targets/x86/64/sha256sums). В ImageBuilder используется только набор инструментов для ПК. Пакет получает архитектуру целевого роутера, проверенную по ARM64 ELF.

Из каталога `apps/home/` после сборки агента и создания `build/private/owner.sha256` выполните команды ниже. Папка `build/private/keys` хранит локальный **закрытый** ключ выпуска. Для повторной подписи нужен тот же ключ. Удаление папки `build` без резервной копии закроет возможность выпускать обновления с прежней подписью.

```sh
(
set -eu
d=$(mktemp -d)
trap 'rm -r -- "$d"' EXIT
base=https://downloads.openwrt.org/releases/25.12.7/targets/x86/64
ib=openwrt-imagebuilder-25.12.7-x86-64.Linux-x86_64
(
cd "$d"
curl --proto '=https' -fSs --max-time 180 "$base/$ib.tar.zst" -o builder.tar.zst
echo '84464235e60b2da69131508881e353946ec9d4d9c2003cd5bad32094c69e271c  builder.tar.zst' | sha256sum -c -
cmake -E tar xf builder.tar.zst "$ib/staging_dir/host"
curl --proto '=https' -fSs --max-time 90 "$base/openwrt-25.12.7-x86-64-rootfs.tar.gz" -o rootfs.tar.gz
echo 'abfb7f4c6d9bd0be7da610ae4eff3918a64c8c4373e9128d653adc27535e8651  rootfs.tar.gz' | sha256sum -c -
mkdir rootfs
tar --no-same-owner -xzf rootfs.tar.gz -C rootfs
)
APK_BIN="$d/$ib/staging_dir/host/bin/apk" packaging/build-apk.sh
packaging/apk/check.sh "$d/rootfs" build/idrug-home-0.12.1-r1.apk build/idrug-home.pem
sha256sum build/idrug-home-0.12.1-r1.apk build/idrug-home.pem
APK_BIN="$d/$ib/staging_dir/host/bin/apk" packaging/test-ipk.sh --apk "$d/rootfs"
)
```

Сборка использует `apk mkpkg` и `fakeroot` из одного комплекта, проверяет подпись, владельца каждого файла и содержимое после распаковки. При первой сборке создаётся выделенный ключ ECDSA P-256. В выходную папку попадает только его открытая часть `idrug-home.pem`. Сборка не меняет настройки роутера.

Проверка на синтетических данных в OpenWrt 25.12.7 с apk-tools 3.0.5 подтвердила отказ штатного хранилища и успешную проверку с тестовым ключом. Вызов `apk add --simulate` на пустой базе A53 прошёл. В логах симуляции есть слово Installing, хотя файлы и запись в базе отсутствуют после теста. Скрипты запуска, обновления и удаления на реальном роутере ещё не проверены.

Отдельный прогон `packaging/test-ipk.sh --apk` установил и удалил тестовый пакет в одноразовой копии rootfs 25.12.7. В этой среде база ARM64 и доверенный тестовый ключ существовали только во временной файловой системе. Выполнились post-install и pre-deinstall. Проверены автозапуск, команды procd, контрольные суммы файлов UCI и сохранность конфигурации других служб. ARM64-программа в госте x86/64 не запускалась, данные ubus тестовые.
