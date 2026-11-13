# Указатель исходников для candidate 133

Номера строк соответствуют финальному дереву 27 октября 2026. `ui/build/patched-xray-26.10.21` — развёрнутый результат воспроизводимых patch recipes; он также включён в архив native sources. В APK не включён экспериментальный server-only patch.

| Механизм | Файл и строка |
|---|---|
| Controller start acknowledgement | `ui/src/main/java/pw/idrug/connections/connection/ConnectionController.kt:726` |
| Policy pending start против timeout | `ui/src/main/java/pw/idrug/connections/connection/ConnectionStartWaitPolicy.kt:8` |
| Service pending identity | `ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:94` |
| Lifecycle и process ownership | `ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:927` |
| Очистка Service | `ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:1492` |
| Отложенный старт без физической сети | `ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:1139` |
| Возобновление отложенного старта | `ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:2188` |
| Все network callbacks | `ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:2055` |
| Deep/light idle exit | `ui/src/main/java/pw/idrug/connections/vpn/IDrugVpnService.kt:2241` |
| Process lease | `ui/src/main/java/pw/idrug/connections/vpn/ProcessVpnOwnership.kt:9` |
| Deep/light idle reducer | `ui/src/main/java/pw/idrug/connections/vpn/DeviceIdleTransition.kt:4` |
| DNS-only update не означает restart | `ui/src/main/java/pw/idrug/connections/vpn/NetworkLinkFingerprint.kt:16` |
| Передача idle retirement в native | `ui/src/main/java/pw/idrug/connections/engine/xray/XrayTunnelCore.kt:246` |
| Отмена DNS TCP закрывает socket | `ui/build/patched-xray-26.10.21/xray-core/app/dns/nameserver_tcp.go:178` |
| DNS feature закрывает владельцев | `ui/build/patched-xray-26.10.21/xray-core/app/dns/dns.go:211` |
| Владение DNS cache/TCP/UDP | `scripts/xray-patches/dns_owner_lifetime.go:8` |
| Владение DoH | `scripts/xray-patches/dns_runtime.go:65` |
| Защищённый DoQ и отмена dial | `ui/build/patched-xray-26.10.21/xray-core/app/dns/nameserver_quic.go:263` |
| Commit DNS cache до уведомления | `ui/build/patched-xray-26.10.21/xray-core/app/dns/cache_controller.go:253` |
| Независимая отмена DNS waiter | `ui/build/patched-xray-26.10.21/xray-core/app/dns/nameserver_cached.go:75` |
| Установка всех resolver aliases | `scripts/xray-patches/network_dns_android.go:4` |
| Caller context при UDP endpoint lookup | `scripts/xray-patches/udp_dial_context.go:11` |
| Реестр всех XHTTP clients | `scripts/xray-patches/xhttp_runtime.go:31` |
| XHTTP idle drain | `scripts/xray-patches/xhttp_runtime.go:53` |
| gRPC logical stream ownership | `ui/build/patched-xray-26.10.21/xray-core/transport/internet/grpc/dial.go:52` |
| gRPC detached clients и drain | `scripts/xray-patches/grpc_runtime.go:68` |
| Hysteria owner cancellation | `ui/build/patched-xray-26.10.21/xray-core/transport/internet/hysteria/dialer.go:70` |
| Hysteria pool shutdown | `scripts/xray-patches/hysteria_runtime.go:5` |
| ActivityTimer lock/generation | `ui/build/patched-xray-26.10.21/xray-core/common/signal/timer.go:69` |
| Уникальный ephemeral UDP port | `ui/build/patched-xray-26.10.21/xray-core/transport/internet/system_listener.go:178` |
| HEV UDP reassociation | `ui/src/main/jni/hev-socks5-tunnel/src/hev-socks5-session-udp.c:75` |
| HEV pbuf chain | `ui/src/main/jni/hev-socks5-tunnel/src/hev-socks5-session-udp.c:227` |
| HEV SOCKS UDP validation | `ui/src/main/jni/hev-socks5-tunnel/src/core/src/hev-socks5-udp.c:235` |
| HEV null upstream | `ui/src/main/jni/hev-socks5-tunnel/src/core/src/hev-socks5-client.c:129` |
| HEV stop EINTR | `ui/src/main/jni/hev-socks5-tunnel/src/hev-socks5-tunnel.c:956` |
| Локальный pipeline / setup deadline | `ui/src/main/java/pw/idrug/connections/engine/xray/HevTunnel.kt:107` |
| Burst round epoch и lifetime | `ui/build/patched-xray-26.10.21/xray-core/app/observatory/burst/healthping.go:158` |
| Burst owned HTTP dial | `ui/build/patched-xray-26.10.21/xray-core/app/observatory/burst/ping.go:55` |
| JSON expansion budget | `ui/src/main/java/pw/idrug/connections/engine/xray/FullProfileCompiler.kt:11` |
| Legacy Mihomo preference | `ui/src/main/java/pw/idrug/connections/engine/vpn/ProxyCoreChoice.kt:8` |
| Предложенный server-only XHTTP fix | `ui/build/patched-xray-26.10.21/xray-core/transport/internet/splithttp/hub.go:588` |
