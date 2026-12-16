# Android power profiling

## Two snapshots without a statistics reset

Use `android_power_window.py` on a physical Android device with iDrug connected.
It reads the app's Android counters at the endpoints only. No polling, radio
changes, new connections or global statistics reset occur during the window.
The Pixel harness below resets system battery statistics.

Run the following commands from `android/`. In WSL with the Windows USB driver,
set `ADB=/mnt/c/android/platform-tools/adb.exe` in the environment if needed.

```bash
mkdir -p build/reports/battery
python3 scripts/android_power_window.py --begin build/reports/battery/idle150.json
# Unplug USB. Leave the screen off on cellular for 30 minutes. Reconnect USB.
python3 scripts/android_power_window.py --finish build/reports/battery/idle150.json
```

Record the output separately for idle and a repeatable transfer of fixed size.
Use a fresh filename for each run. Keep the device, signal, protocol, server
and workload comparable across versions. Check LTE on the device. Mobile
counters include all cellular generations and Android may attribute forwarded
VPN traffic to its originating apps.

Compare **CPU milliseconds per hour on battery** and **packets per hour**.
Use `screen_off_ms` and Wi-Fi counters to spot non-comparable idle runs.
The two PSS readings are snapshots in KiB. They cannot establish peak RAM,
a memory leak or modem power. A missing counter means unavailable. A process
change, a battery statistics reset or no time off charger invalidates a run.
For a regression test of the parser, run `python3 scripts/test_android_power_window.py`.

## Pixel battery profiling

The harness supports two reproducible protocols for a signed, non-debuggable
release on a physical Google Pixel. Reports are written only to
`build/reports/battery/<RUN_ID>/`; the ADB address is never stored and the
stable device identifier is stored only as SHA-256.

### Pixel cellular protocol

This removes wireless ADB and Wi-Fi from the actual measurement window.

1. Connect the required VPN/location. Keep the phone unplugged and thermally
   stable.
2. Arm the run:

   ```bash
   scripts/profile-pixel-battery.sh \
     --begin \
     --scenario connected \
     --serial ADB_SERIAL
   ```

3. Copy the printed `RUN_ID`. Disconnect wireless ADB and disable Wi-Fi, leave
   cellular enabled, and do not interact with the screen.
4. After the desired idle interval, reconnect wireless ADB and finish:

   ```bash
   scripts/profile-pixel-battery.sh \
     --finish RUN_ID \
     --serial NEW_ADB_SERIAL
   ```

The finish step reads the stored scenario automatically and rejects a different
Pixel, package, APK SHA-256/app version, already-completed run, or changed VPN
state.
Use `--scenario disconnected` at begin to profile without any active VPN.

`--begin` resets batterystats, captures battery/current/thermal baseline, checks
the scenario, and turns the screen off. `--finish` captures final batterystats,
battery/current/thermal, CPU/proc information, and available app threads.

### Sampled protocol

```bash
scripts/profile-pixel-battery.sh \
  --mode sampled \
  --scenario connected \
  --duration-minutes 20 \
  --interval-seconds 60 \
  --serial ADB_SERIAL
```

Sampled mode retains the previous 15–30 minute polling workflow. It is useful
for repeatable Wi-Fi idle checks, but wireless ADB and Wi-Fi remain active, so
it cannot measure a cellular-only Samsung modem path. Use the detached protocol
for cellular power work.

### Scenario checks

- `connected` requires the app's `IDrugVpnService` to be running as a
  foreground service, an active Android VPN network, and an UP VPN interface.
- `disconnected` requires no foreground iDrug VPN, Android VPN network, or
  active VPN interface. Another VPN client therefore fails this preflight.

Check options without touching ADB or resetting statistics:

```bash
scripts/profile-pixel-battery.sh --help
scripts/profile-pixel-battery.sh --begin --scenario connected --dry-run
scripts/profile-pixel-battery.sh --finish 20260714T120000Z --dry-run
```

### Limits and privacy

- `dumpsys batterystats --reset` clears global device battery history.
- `current_now` is instantaneous; its sign and exact units are device-defined.
- Reconnecting ADB adds a few seconds of overhead before the final snapshot.
- Non-root Android may deny some `/proc` or Perfetto captures; these are marked
  unavailable without invalidating primary battery data.
- Perfetto and bugreport are disabled by default and run only after the primary
  final snapshot. Bugreports can contain personal data and must be reviewed and
  redacted before sharing.
- Compare runs only with the same release, scenario, duration, radio signal,
  battery state, and thermal conditions.

### 2.0.73 comparison matrix

Use paired runs on the same phone and server, repeated at least three times per
scenario. Record the subscription interval, low-battery deferral, failover and
diagnostic state with each run; do not infer an app improvement from radio signal
or screen-brightness changes.

1. Screen-off idle: diagnostics off, failover off; compare 2.0.72 and 2.0.73.
2. Screen-off idle: approved failover enabled in 2.0.73; verify no health checks
   continue after screen-off. The radio/traffic baseline should stay comparable.
3. Screen-on failure recovery: approved failover off/on; measure recovery time
   and extra requests separately from screen-off battery drain.
4. Diagnostics: start a session and verify sampling stops at five minutes while
   its report remains exportable. Do not leave this enabled during baseline runs.
5. Repeated app openings: verify fresh subscriptions are not downloaded again;
   separately test a due subscription and an explicit manual refresh.

Useful outputs are discharge/charge delta over equal durations, CPU time, wakeups
where available, request count and reconnect latency. Instantaneous current alone
is not a battery-life measurement. The five-minute diagnostic deadline uses a
non-waking process timer: during deep sleep it may be delivered on resume; no
wake alarm is scheduled solely to stop logging.
