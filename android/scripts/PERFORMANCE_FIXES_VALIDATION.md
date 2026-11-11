# Five performance fixes: implementation and validation

## Ownership and update boundaries

`tcp_splice_b` uses the existing bounded HEV ring, not a second pending buffer.
Unread ring bytes are not overwritten while lwIP is backpressured. Each zero-copy
write is capped in `size_t` by pending length, send window, the 16-bit API limit,
and conservative pinned-lwIP pbuf queue space. Only `ERR_OK` advances the read
cursor; only ACKs release accepted storage. ACK/poll callbacks wake retries.
EOF waits for pending writes and FIN allocation; teardown detaches callbacks and
aborts the PCB before stack-backed storage expires. The reverse-direction
receive-credit/pbuf APIs are also split at their 16-bit boundary.

The service serializes lifecycle commands. A runtime core update borrows packet
ownership until replacement or rollback completes: stop HEV, stop old core,
start replacement with the retained FakeDNS owner, establish a fresh TUN, start
fresh HEV. Old queued TUN packets and HEV sessions are never admitted into the
replacement. A failed resume is quiesced before rollback; failed rollback leaves
the path failed rather than reporting readiness. Waiting happens on the lifecycle
worker, not Android's main thread, and does not expire while callbacks still own
the packet path.

The pinned Go bridge retains two bounded FakeDNS LRUs in-process. Both fixed
pools and FakeDNS reverse sniffing remain in every configuration, including when
new FakeDNS answers or new IPv6 answers are disabled. HEV and the TUN retain the
synthetic IPv6 route; disabling public IPv6 routing is otherwise unchanged.
Recreating TUN alone is not the continuity mechanism. Normal LRU eviction remains
unchanged, and process-death persistence is not implemented.

The wrapper also retires pinned gRPC/XHTTP process-global client pools at core
shutdown. It rejects retired owners, joins in-flight dial callbacks, cancels
detached XHTTP requests and closes owned TCP/UDP descriptors before the next
network generation. Concrete socket wrappers preserve TCP/QUIC optimization
interfaces. Two XHTTP ownership races exercised by cancellation are corrected:
upload byte counts are captured before buffer handoff, and late response-reader
publication is synchronized with close. Core running state is atomic.

Runtime update paths examined:

| Trigger | Ownership change |
| --- | --- |
| Routing rules / Smart-global mode | Serialized core and packet generation if effective JSON changes |
| Traffic sniffing / DNS hijacking / QUIC block / mux / XUDP | Same generation boundary |
| IPv6 DNS / DNS provider | Same boundary; TUN-only refresh if effective core config is unchanged |
| Profile switch | Same boundary; source outbound conversion reused only for identical profiles |
| Physical network loss/replacement | Full packet/core turnover, retained process-wide FakeDNS owner |
| ICMP bypass | HEV-only update; no Xray recreation |
| Installed-app routing refresh | TUN/HEV-only update; no Xray recreation |
| Repeated identical effective config and bootstrap DNS | No Xray restart |
| Cosmetic preferences / screen-only wake with unchanged path | No Xray restart |

## Socket policy and physical path

Candidate 119 updates the default idle/interval to 30/10 seconds for a Telegram
background-recovery field test; see `docs/telegram-idle-test-119.md`. The original
300/60 performance baseline and its historical verification below are retained.

`XraySocketPolicy` is used by both configuration entry points. TCP-capable VLESS,
Trojan, SOCKS, Shadowsocks and generated Freedom receive `tcpKeepAliveIdle=300`
seconds, `tcpKeepAliveInterval=60` seconds and `tcpUserTimeout=12000` milliseconds.
Positive explicit overrides are retained; zero keepalive fields are normalized
because the pinned dialer interprets them as its 45-second defaults. Negative
keepalive values disable the pair; conflicting signs are rejected. The pinned
JSON schema uses signed 32-bit fields; the selected defaults are within Android/
Linux TCP socket-option limits. A host getsockopt regression checks effective
300/60-second values, rather than relying on JSON alone.

XHTTP independent download stream settings receive their own policy, including
the `extra` form. TCP transports (TCP, WebSocket, HTTP upgrade, gRPC, HTTP/2 XHTTP)
use the common dialer even with mux. Application-level HTTP/2/gRPC/XHTTP ping
timers are distinct and remain unchanged. UDP-only mKCP, QUIC, Hysteria, and
HTTP/3-only XHTTP do not receive newly injected TCP options. Blackhole opens no
socket. The DNS outbound delegates DNS/dispatch instead of owning a TCP stream;
its resulting direct/proxy TCP connections receive those outbounds' policy.
Native AmneziaWG is not an Xray TCP outbound.

`SelectedNetworkBinding` owns selection, generation, publication and pre-connect
setup under one lock. Startup and callback scans use the same ranked physical
network candidates; equal-rank selected paths stay stable. Every Xray controller
callback protects the fd, then binds its opaque Android network handle using
`android_setsocknetwork`, then allows connect/send. The API is available since
23, below this project's minimum 24. The JNI function never owns or closes the fd.
Pinned TCP/UDP controller failures now abort dialing; the wrapper bootstrap DNS
path already propagates rejection. No-selected-network and stale generations
fail closed. The initial VPN Builder and later `setUnderlyingNetworks` calls use
the same selection lock. Retired Android callbacks cannot invalidate a successor.
Network changes turn over existing sessions instead of silently redirecting them.

## Timer deadlines

The paragraph below describes the 2.0.72 baseline. In 2.0.74 idle TCP fast-timer
work is also suppressed while slow TCP/fragment/ND6 deadlines are preserved.
See [the new power revision and before/after host checks](../docs/POWER_OPTIMIZATION_PLAN.md).

The HEV event loop arms TCP's 250 ms timer only for active/TIME_WAIT PCBs,
including half-open/closing TCP work not represented by application sessions.
Packet input and completed session destruction refresh deadlines under the lwIP
mutex. IPv4/IPv6 reassembly and actual IPv6 neighbor/DAD/lifetime maintenance
have independent 1,000 ms deadlines only while work exists. UDP expiry remains
its existing per-session I/O timeout (60,000 ms), not a TCP timer responsibility.
No work leaves the timer asleep; shutdown wakes and disarms it.

## Repeatable host checks

Run from the project root:

```sh
bash scripts/test-hev-tcp.sh
bash scripts/test-hev-timer.sh
./gradlew :ui:testDebugUnitTest :ui:externalNativeBuildRelease --console=plain
bash scripts/build-patched-xray.sh test
bash scripts/build-patched-xray.sh validate "$PWD"/ui/build/generated-xray-configs/*.json
./gradlew :ui:assembleRelease --console=plain
./gradlew :ui:lintRelease --console=plain
git diff --check
git status --short
```

The TCP host test includes the production forwarding function and actual ring
implementation (extended from the audit reproducer), real socket input, and
16-bit lwIP test doubles. It covers 65,534/65,535/65,536/65,537/131,072 bytes,
zero send capacity, queue capacity, one and consecutive `ERR_MEM` retries,
wrapped storage, EOF/output/FIN retries, teardown and byte-exact output. Both
native scripts run AddressSanitizer and UndefinedBehaviorSanitizer. The timer
test executes the production coroutine with a fake clock; 60 seconds of idle
UDP-only activity produce zero TCP callbacks. Separate checks exercise real UDP
expiry and warning-clean affected native translation units.

JVM tests cover parsed builder outputs, nested transports/mux, stable FakeDNS
pools/sniffing, core transition failure/rollback/concurrency, protection/binding
failure, stale/reentrant/concurrent network replacement, advertisement agreement,
ranking consistency and successor selection. The JVM suite exports 30 actual
builder configurations under `ui/build/generated-xray-configs`.

The pinned Go race suite resolves a domain once, then connects through its cached
synthetic IPv4/IPv6 addresses after repeated updates and failed-start rollback.
Only a rule for the original domain can reach the local echo backend. It tests
18 direct runtime updates and 18 actual-builder updates; the latter substitute
a test listener port and add a domain-only local echo route, leaving production
FakeDNS/sniffing behavior intact. The parser separately validates all 30 original,
unmodified builder configurations. These are host tests, not an Android TUN run.

## Device-only acceptance procedure (not executed)

No Android device was attached (`adb devices -l` returned no devices).

1. Attach a test phone with working Wi-Fi and cellular; enable USB debugging and
   verify it appears in `adb devices -l`. Install a freshly built debug APK with
   `adb install -r ui/build/outputs/apk/debug/ui-debug.apk` after running
   `./gradlew :ui:assembleDebug`. Grant the VPN permission and use a test profile.
2. With the VPN active, run `adb shell dumpsys connectivity` and
   `adb shell dumpsys netd` before and after each transition. Correlate the VPN's
   underlying network ID with the selected physical network. On a rooted test
   device, capture both physical interfaces with tcpdump, using their names from
   `adb shell ip link`. Verify new proxy, direct, TCP/UDP and DNS sockets leave
   through the selected interface, not merely the Android default. Repeat while
   toggling Wi-Fi rapidly (`adb shell svc wifi disable` / `enable`), unplugging
   the AP, and returning to Wi-Fi. Do not use real customer destinations in logs.
3. In a VPN-included test app/Termux, resolve a controlled echo-server hostname
   once using `dig @1.1.1.1 +short A <test-host>` and
   `dig @1.1.1.1 +short AAAA <test-host>`; record
   its synthetic addresses. Keep one TCP session active. Toggle each setting in
   the table above and switch test profiles, without resolving that hostname
   again. Use `curl --resolve '<test-host>:443:<cached-ip>' https://<test-host>/`
   (IPv6 address bracketed in `--resolve`) or a socket test client to reuse each
   cached IP. Confirm correct original-host backend and byte content, including
   after DNS hijacking/IPv6 issuance are disabled. Old sessions should close,
   while fresh cached-IP connections succeed. Repeat updates in bursts.
4. Exercise no-network, protect/bind rejection and replacement-start failure on
   a debug/instrumented device. Check failed dials do not escape through another
   interface, a successful rollback resumes cached-IP traffic, and terminal
   failure is not shown as CONNECTED. Verify no retired gRPC/XHTTP transport
   continues dialing after generation turnover.
5. Capture Perfetto scheduling and controlled battery/radio measurements for
   UDP-only idle, TCP idle and mixed workloads with identical signal conditions.
   Compare callback/CPU scheduling independently from modem energy/deep sleep.
   The host timer counter proves removal of unnecessary scheduling only; it does
   not establish a battery or modem improvement.

## Workspace caveat

This supplied directory has no `.git` metadata. Normal `git status`/`git diff`
cannot report its index or pre-existing uncommitted state. Source and build-input
files were copied before editing to `/tmp/idrug-five-fixes-baseline.HRPfwS` for
no-index diff/whitespace validation. Existing audit/Graphify outputs and the
original bundled Xray AAR are preserved. No commit, publish or dependency upgrade
is part of these fixes.

## Observed checks on 2026-09-05

Commands below are validation invocations actually executed, not device results.
The Android unit-testing/lifecycle guidance informed the deterministic seams,
fake clock and failure-path coverage; the audit and pinned source drove changes.

| Command | Observed result |
| --- | --- |
| `./gradlew :ui:tasks --all --console=plain` | Pass; discovered existing tasks |
| `bash scripts/test-hev-tcp.sh` | Pass; 18 sanitizer-backed scenarios |
| `bash scripts/test-hev-timer.sh` | Pass; nine groups and native syntax checks |
| `./gradlew :ui:testDebugUnitTest :ui:externalNativeBuildRelease --console=plain` | Pass; JVM suite and arm64 NDK compilation |
| `bash scripts/build-patched-xray.sh test` | Final pass; FakeDNS/controller/client lifetime race checks and complete normal transport suites |
| `bash scripts/build-patched-xray.sh android` | Pass; patched arm64 API-24 AAR built |
| `bash scripts/build-patched-xray.sh validate /home/bykk/projects/iDrugConnections-git-clean/ui/build/generated-xray-configs/*.json` | Pass; 30 final generated configurations |
| `./gradlew :ui:testDebugUnitTest :ui:assembleRelease :ui:lintRelease --console=plain` | Initial combined run failed inside lint: `No fir element was found for KtParameter` in `SelectedNetworkBinding.kt`; compilation and JVM tests had passed |
| `./gradlew :ui:lintRelease --no-parallel --max-workers=1 --console=plain` | Pass on stable sources; zero errors, 195 warnings |
| `./gradlew :ui:testDebugUnitTest :ui:assembleRelease --no-parallel --max-workers=1 --console=plain` | Final pass in 7m12s: 89 tasks, arm64 native build, R8, vital lint and fresh APK packaging |
| `bash -n scripts/test-hev-tcp.sh scripts/test-hev-timer.sh scripts/build-patched-xray.sh` | Pass |
| `adb devices -l` | Pass; empty device list, checked twice |
| `git status --short` | Unavailable: `fatal: not a git repository (or any of the parent directories): .git` |
| `git diff --check` | Unavailable: `Not a git repository. Use --no-index to compare two paths outside a working tree` |
| `git diff --no-index --check /tmp/idrug-five-fixes-baseline.HRPfwS /tmp/idrug-five-fixes-current.d54NxB` | No whitespace diagnostics; no-index exit 1 denotes the intended source differences |
| `git diff --no-index --stat /tmp/idrug-five-fixes-baseline.HRPfwS /tmp/idrug-five-fixes-current.d54NxB` | Completed; full diff reviewed against the pre-edit snapshot |

Strict production forwarding compilation also passed:

```sh
cc -O2 -Wall -Werror -Wconversion -Wno-unused-parameter -fsyntax-only \
  -I ui/src/main/jni/hev-socks5-tunnel/src \
  -I ui/src/main/jni/hev-socks5-tunnel/src/misc \
  -I ui/src/main/jni/hev-socks5-tunnel/src/core/include \
  -I ui/src/main/jni/hev-socks5-tunnel/third-part/hev-task-system/include \
  -I ui/src/main/jni/hev-socks5-tunnel/third-part/lwip/src/include \
  -I ui/src/main/jni/hev-socks5-tunnel/third-part/lwip/src/ports/include \
  ui/src/main/jni/hev-socks5-tunnel/src/hev-socks5-session-tcp.c
```

`llvm-nm -D` from NDK 25.1.8937393 against
`ui/build/intermediates/cxx/Release/45x1o4u3/obj/local/arm64-v8a/libidrug.so`
confirmed exported `nativeBindSocket` and linked `android_setsocknetwork`.
An initial probe used a nonexistent build-hash path; resolving the actual path
with `rg --files` corrected that probe. Standalone Kotlin 2.3.20/JUnit 4.13.2
runs also passed all 22 network/lifecycle cases before integrated Gradle testing.

The final integrated JVM results contain 40 suites / 214 tests: 211 passed,
zero failures/errors, and three existing release-only diagnostics tests skipped
by their debug-build assumptions. All 30 added configuration/network/lifecycle
tests passed (8 + 15 + 7). The fresh release artifact is
`ui/build/outputs/apk/release/ui-release-unsigned.apk` (release signing credentials
are not configured). An initial artifact probe used the previous signed filename;
the final Gradle output metadata identifies this unsigned file. The vendor native version probe
prints the missing-Git diagnostic, but the native build and release tasks pass.

During bridge development, missing `gobind` was corrected by building the pinned
tool locally. Broad `go test -race ./transport/internet/grpc
./transport/internet/splithttp` exposed upstream server-only races; the untouched
pinned-source reproduction and exact failure frames are in
[`xray-patches/README.md`](xray-patches/README.md). They are not hidden as a pass:
the final script runs all new transport regressions under race and the complete
upstream transport suites normally. No device power/path measurements were made.
