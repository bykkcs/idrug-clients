# Android audit continuation — 2026-09-30

Scope: Redmi Note 5, Android 13, USB serial 63846d94, installed signed
118 / 2.0.85-alpha.21. No source implementation changes, data clearing,
subscription mutation or production fault injection in this pass.

## Physical lifecycle/resource checks

Six additional Xray VPN stop/start cycles were executed through semantic UI
controls. The foreground service was absent after every stop and present after
every start. Main process PID remained 5450 throughout. This establishes normal
service lifecycle, not forced native-crash recovery or payload delivery per cycle.

| Checkpoint | PSS KB | Threads | AppContexts | Activities | OpenSSL sockets |
| --- | ---: | ---: | ---: | ---: | ---: |
| Baseline 17:02:20 | 101477 | 71 | 6 | 1 | 3 |
| Stop 1 | 104102 | 70 | 7 | 1 | 2 |
| Start 1 | 111790 | 72 | 7 | 1 | 3 |
| Stop 2 | 102647 | 69 | 7 | 1 | 3 |
| Start 2 | 114451 | 73 | 8 | 1 | 4 |
| Stop 3 | 105411 | 69 | 8 | 1 | 4 |
| Start 3 | 116602 | 73 | 9 | 1 | 3 |
| Stop 4 | 109062 | 69 | 9 | 1 | 3 |
| Start 4 | 140914 | 73 | 10 | 1 | 3 |
| Stop 5 | 111649 | 69 | 10 | 1 | 3 |
| Start 5 | 145227 | 73 | 11 | 1 | 4 |
| Stop 6 | 115051 | 69 | 11 | 1 | 4 |
| Start 6 17:04:52 | 147258 | 73 | 12 | 1 | 4 |
| Foreground settled 17:06:05 | 117455 | 73 | 12 | 1 | 7 |
| Screen off 17:06:36 | 115351 | 72 | 12 | 1 | 4 |
| Screen off settled 17:07:07 | 114971 | 72 | 7 | 1 | 3 |

Thread counts return to 69 on stops and 72–73 on starts; no per-cycle accumulating
thread leak observed in this small sample. Context count returns from 12 to 7
after settling without requested GC, and PSS drops substantially. No retained
leak is demonstrated by this sample; long-duration retention still needs coverage.
FD enumeration under `/proc/5450/fd` is denied to ADB shell; FD coverage is N/A,
not zero. No heap dump or explicit GC was requested.

CPU was measured from process utime+stime deltas, device CLK_TCK=100, and host
monotonic elapsed time, not the historical `dumpsys cpuinfo` averaging window.
Each sample was about 30.2 seconds. Foreground idle: 1.13% of one CPU core;
first screen-off interval: 0.93%; second screen-off interval: 0.70%.
The screen was restored after the measurement. Device/app remain in the diagnostic session;
these are baseline measurements, not optimized-vs-original or battery results.

## New lifecycle findings

### A-01: possible duplicate Xray stop completion — high priority

`XrayTunnelCore.stop()` queues a callback under `stopCallbacks` lock, then
checks `stopped.get()` outside that lock. An already-running finalizer can drain
that callback and set stopped between these operations. The caller subsequently
observes stopped and invokes the same callback immediately. A controlled threaded
reproduction of this ownership algorithm yielded callback_count=2.

Interleaving: second stop queues C → first stop finalizer marks stopped and drains
C → second stop sees stopped and invokes C again. This is an algorithm-level
reproduction, not an injected native failure on Redmi. Existing service latch and
late-finalizer guards reduce its immediate effect, but the core completion
contract still permits double invocation. Fix should give each call exactly one
completion owner under the same lock, with concurrency regression coverage.

### A-02: native HEV stop has unbounded join — medium/high risk

`hev-jni.c:native_stop_service` requests quit and calls `pthread_join` without
a deadline while holding its native mutex. `HevTunnel.stop()` synchronously calls
this on the service lifecycle executor. If the native worker cannot exit, queued
STOP/SWITCH/recovery operations cannot progress. Normal six-cycle testing did
not reproduce a hang. Do not 'fix' this by closing an owned TUN early or letting
two native workers overlap; timeout/ownership behavior needs dedicated native
fault injection and a defined failure state.

### A-03: process uptime is device uptime — confirmed diagnostic bug

`DiagnosticExporter.kt` assigns `SystemClock.elapsedRealtime()` directly to
`processUptimeMs`. Exported `process_uptime_ms` therefore represents time since
device boot, including deep sleep, not process lifetime. Correct the name or
source before using it for process-restart/leak analysis.

### A-04: late cleanup after service destruction needs fault test

After `onDestroy()` shuts down the lifecycle executor, the Xray late-finalizer
branch closes the saved FD without running `finishStopVpn`. Timeout cleanup of
protector/advertisement/probe client/continuity ownership needs explicit
verification. This is an audit risk, not a demonstrated persistent leak.

## Existing unresolved blockers

- Pixel Telegram stall: see `telegram-network-recovery-20260930.md`; not signed off.
- DNS_FAILURE classifier includes `failed=false`; native telemetry counters are
  disconnected from the active Xray/HEV datapath. Neither is valid causal proof.
- System kill switch remains unsupported; manifest-only enabling is not safe.
- Real AWG↔Xray switching, failed reserve chain, exhausted recovery cancellation,
  split routing, DNS/IPv6 leaks and long sleep require physical integration checks.
- Redmi has no SIM; LTE handover and a physical 16-KB page device are not covered.

## Host checks

Release SelectedNetworkBindingTest: 16 tests; FailoverNetworkPathPolicyTest:
4 tests. All 20 passed with zero failures/errors. These prove helper policies,
not the service's best-effort Xray socket-protection integration. The actual
service does not directly call the strict protectAndBind helper.

The full release suite invocation initially reused a cached test result. A fresh
test execution was explicitly requested with `--rerun --no-build-cache`.
Fresh execution completed successfully in 52 seconds with test task EXECUTED,
not FROM-CACHE: 333 tests across 65 suites; zero failures, errors or skipped tests.

## Recommended order

1. Exactly-once stop completion and its concurrency regression.
2. Correct misleading diagnostics without collecting endpoints or user secrets.
3. Recovery readiness/generation integration plus Pixel-equivalent reproduction.
4. Native bounded cleanup design and controlled fault tests.
5. Long-duration memory retention and protocol/routing/leak matrix.

This audit is incomplete by design: unexecuted cases are not counted as passes.
