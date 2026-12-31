# Проверка API в OpenWrt x86/64

Для стенда использовали [официальный rootfs OpenWrt 24.10.5](https://downloads.openwrt.org/releases/24.10.5/targets/x86/64/) и сверили SHA-256. Внутри Bubblewrap система сообщила ревизию `r29087-d9c5716d1d`. Работал только интерфейс `lo`, эффективные привилегии процесса равнялись нулю. Корневая файловая система доступна только для чтения. Агент и клиент запущены внутри одного изолированного сетевого пространства.

В первом ответе `snapshot` пришли `demo=false`, одна действующая аренда TV с адресом `192.168.3.8` и MAC `02:00:00:00:AA:11`. Истёкшая аренда отсутствовала. Версия плана равнялась 1, списки устройств и правил пустые. Для `example.org` метод `resolve` вернул `{"route":"smart","source":"default"}`. Счётчики приёма и передачи на `lo` выросли с 566 до 5281 байт каждый. Точные значения зависят от HTTP-клиента и сборки.

Проверены запуск агента и API в пользовательской среде OpenWrt на ядре WSL2. Файл аренд тестовый. Ядро OpenWrt, DHCP-сервер, реальный WAN, Wi-Fi, VPN и применение правил на железе остаются за пределами проверки.

## Повторный запуск

Запуск из `apps/home/` в Linux x86_64 с Go, Bubblewrap, curl и доступными пользовательскими пространствами имён. Все файлы стенда создаются во временной папке. Гостю доступен только loopback.

```sh
(
set -eu
d=$(mktemp -d)
trap 'rm -r -- "$d"' EXIT
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags="-s -w" -o "$d/agent" .
cd "$d"
file=openwrt-24.10.5-x86-64-rootfs.tar.gz
curl --proto '=https' -fSs --max-time 40 "https://downloads.openwrt.org/releases/24.10.5/targets/x86/64/$file" -o "$file"
echo "fb3245bce37575f1fc9cc467909c37c5b12e49bf7993a34cd19893511bccf40e  $file" | sha256sum -c -
mkdir rootfs
tar -xzf "$file" --no-same-owner -C rootfs
touch rootfs/agent rootfs/guest.sh
cat >guest.sh <<'EOF'
set -eu
cat /etc/openwrt_release
ip link show
grep ^CapEff /proc/self/status
echo '0 02:00:00:00:aa:11 192.168.3.8 TV *' >/tmp/dhcp.leases
echo '1 02:00:00:00:aa:22 192.168.3.9 Old *' >>/tmp/dhcp.leases
/agent -iface lo &
pid=$!
trap 'kill "$pid"' EXIT
sleep 1
api=http://127.0.0.1:9078/api/v1
wget -q -O - "$api/snapshot"
wget -q -O - "$api/plan"
wget -q -O - --header='Content-Type: application/json' --post-data='{"version":1,"device":"02:00:00:00:AA:11","domain":"example.org"}' "$api/resolve"
wget -q -O - "$api/snapshot"
EOF
timeout 15 bwrap --unshare-all --die-with-parent --clearenv \
  --setenv PATH /bin:/usr/bin:/sbin:/usr/sbin --ro-bind "$d/rootfs" / \
  --dev /dev --proc /proc --tmpfs /tmp --ro-bind "$d/agent" /agent \
  --ro-bind "$d/guest.sh" /guest.sh /bin/sh /guest.sh
)
```
