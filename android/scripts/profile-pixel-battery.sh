#!/usr/bin/env bash
# Reproducible, non-root battery profiling for a physical Google Pixel.
# A real sampled or detached run resets the device's global batterystats.

set -Eeuo pipefail
umask 077

readonly SCRIPT_VERSION="2.0"
readonly DEFAULT_PACKAGE="pw.idrug.connections"
readonly VPN_SERVICE_CLASS="pw.idrug.connections.vpn.IDrugVpnService"

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd -P)
REPORT_ROOT="$REPO_ROOT/build/reports/battery"

ACTION="sampled"
ACTION_SET=0
MODE="sampled"
MODE_SET=0
RUN_ID=""
PACKAGE="$DEFAULT_PACKAGE"
PACKAGE_SET=0
SCENARIO="connected"
SCENARIO_SET=0
DURATION_MINUTES=20
DURATION_SET=0
INTERVAL_SECONDS=60
INTERVAL_SET=0
PERFETTO_SECONDS=30
SERIAL=""
ALLOW_CHARGING=0
WITH_BUGREPORT=0
WITH_PERFETTO=0
DRY_RUN=0
OUT_DIR=""
RUN_STATE="not-started"

usage() {
    cat <<'EOF'
Usage:
  scripts/profile-pixel-battery.sh [sampled options]
  scripts/profile-pixel-battery.sh --begin [options]
  scripts/profile-pixel-battery.sh --finish RUN_ID [options]

Modes:
  --mode sampled           sampled screen-off run over wireless ADB (default)
  --begin                  arm a detached cellular run, then exit with RUN_ID
  --finish RUN_ID          finish that run after reconnecting ADB

Scenario:
  --scenario connected     require foreground IDrugVpnService, Android VPN
                           network, and active VPN interface (default)
  --scenario disconnected  require no active Android VPN network/interface

Common options:
  --serial SERIAL          adb transport; never stored in reports
  --package PACKAGE        installed package (default: pw.idrug.connections)
  --allow-charging         allow external power (less reliable results)
  --perfetto               optional trace after primary measurement
  --perfetto-seconds N     trace duration, 5-60 (default: 30)
  --bugreport              optional local bugreport (may contain private data)
  --dry-run                validate arguments and print plan; do not call adb
  -h, --help               show this help

Sampled-only options:
  --duration-minutes N     idle duration, 15-30 (default: 20)
  --interval-seconds N     sampling interval, 15-60 (default: 60)

Detached cellular flow:
  1. Connect the intended VPN and run --begin.
  2. Note RUN_ID, disconnect wireless ADB and Wi-Fi, and leave cellular active.
  3. After the chosen idle window, reconnect ADB and run --finish RUN_ID.

Reports stay private under build/reports/battery/<RUN_ID>/.
EOF
}

log() { printf '[battery-profile] %s\n' "$*"; }
warn() { printf '[battery-profile] WARNING: %s\n' "$*" >&2; }
die() { printf '[battery-profile] ERROR: %s\n' "$*" >&2; exit 1; }
need_value() { (($# >= 2)) || die "$1 requires a value"; }
set_action() {
    local requested=$1
    if ((ACTION_SET)) && [[ "$ACTION" != "$requested" ]]; then
        die "choose only one of sampled, --begin, or --finish"
    fi
    ACTION=$requested
    ACTION_SET=1
}

while (($# > 0)); do
    case "$1" in
        --mode)
            need_value "$@"
            MODE=$2
            MODE_SET=1
            set_action sampled
            shift 2
            ;;
        --begin)
            set_action begin
            shift
            ;;
        --finish)
            need_value "$@"
            set_action finish
            RUN_ID=$2
            shift 2
            ;;
        --scenario)
            need_value "$@"
            SCENARIO=$2
            SCENARIO_SET=1
            shift 2
            ;;
        --serial)
            need_value "$@"
            SERIAL=$2
            shift 2
            ;;
        --package)
            need_value "$@"
            PACKAGE=$2
            PACKAGE_SET=1
            shift 2
            ;;
        --duration-minutes)
            need_value "$@"
            DURATION_MINUTES=$2
            DURATION_SET=1
            shift 2
            ;;
        --interval-seconds)
            need_value "$@"
            INTERVAL_SECONDS=$2
            INTERVAL_SET=1
            shift 2
            ;;
        --allow-charging)
            ALLOW_CHARGING=1
            shift
            ;;
        --perfetto)
            WITH_PERFETTO=1
            shift
            ;;
        --perfetto-seconds)
            need_value "$@"
            PERFETTO_SECONDS=$2
            shift 2
            ;;
        --bugreport)
            WITH_BUGREPORT=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown option: $1 (use --help)"
            ;;
    esac
done

[[ "$MODE" == sampled ]] || die "--mode currently supports only 'sampled'"
[[ "$SCENARIO" == connected || "$SCENARIO" == disconnected ]] ||
    die "--scenario must be connected or disconnected"
[[ "$PACKAGE" =~ ^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$ ]] ||
    die "invalid Android package name: $PACKAGE"
[[ "$DURATION_MINUTES" =~ ^[0-9]+$ ]] ||
    die "--duration-minutes must be an integer"
((DURATION_MINUTES >= 15 && DURATION_MINUTES <= 30)) ||
    die "--duration-minutes must be between 15 and 30"
[[ "$INTERVAL_SECONDS" =~ ^[0-9]+$ ]] ||
    die "--interval-seconds must be an integer"
((INTERVAL_SECONDS >= 15 && INTERVAL_SECONDS <= 60)) ||
    die "--interval-seconds must be between 15 and 60"
[[ "$PERFETTO_SECONDS" =~ ^[0-9]+$ ]] ||
    die "--perfetto-seconds must be an integer"
((PERFETTO_SECONDS >= 5 && PERFETTO_SECONDS <= 60)) ||
    die "--perfetto-seconds must be between 5 and 60"
if [[ "$ACTION" != sampled && ( "$DURATION_SET" == 1 || "$INTERVAL_SET" == 1 ) ]]; then
    die "duration and interval apply only to --mode sampled"
fi
if [[ "$ACTION" == begin && ( "$WITH_PERFETTO" == 1 || "$WITH_BUGREPORT" == 1 ) ]]; then
    die "Perfetto and bugreport can be requested with --finish, not --begin"
fi
if [[ "$ACTION" == finish ]]; then
    [[ "$RUN_ID" =~ ^[0-9]{8}T[0-9]{6}Z(-[0-9]+)?$ ]] ||
        die "invalid RUN_ID"
fi
case "$REPORT_ROOT" in
    /mnt/c/*|/mnt/C/*)
        die "refusing to write reports to Windows C: $REPORT_ROOT"
        ;;
esac

if ((DRY_RUN)); then
    SERIAL_PLAN=auto-detect
    [[ -z "$SERIAL" ]] || SERIAL_PLAN=provided-not-recorded
    SCENARIO_PLAN=$SCENARIO
    if [[ "$ACTION" == finish && "$SCENARIO_SET" == 0 ]]; then
        SCENARIO_PLAN=from-run-metadata
    fi
    cat <<EOF
Battery profiling plan (no adb commands executed)
  repository:       $REPO_ROOT
  report root:      $REPORT_ROOT
  action:           $ACTION
  run id:           ${RUN_ID:-new timestamp}
  package:          $PACKAGE
  scenario:         $SCENARIO_PLAN
  adb transport:    $SERIAL_PLAN
  sampled duration: $DURATION_MINUTES minutes
  sample interval:  $INTERVAL_SECONDS seconds (no sleep exceeds 60s)
  allow charging:   $ALLOW_CHARGING
  perfetto:         $WITH_PERFETTO ($PERFETTO_SECONDS seconds)
  bugreport:        $WITH_BUGREPORT
EOF
    exit 0
fi

metadata_value() {
    local key=$1
    local file=$2
    awk -F= -v key="$key" '
        $1 == key {
            print substr($0, length(key) + 2)
            exit
        }
    ' "$file"
}

STORED_DEVICE_HASH=""
STORED_APK_HASH=""
STORED_VERSION_NAME=""
STORED_VERSION_CODE=""
STORED_START_EPOCH=""
if [[ "$ACTION" == finish ]]; then
    OUT_DIR="$REPORT_ROOT/$RUN_ID"
    [[ -d "$OUT_DIR" && ! -L "$OUT_DIR" ]] ||
        die "detached run does not exist or is unsafe: $RUN_ID"
    METADATA_FILE="$OUT_DIR/metadata.txt"
    STATUS_FILE="$OUT_DIR/status.txt"
    [[ -f "$METADATA_FILE" && -f "$STATUS_FILE" ]] ||
        die "detached run metadata is incomplete"
    [[ "$(metadata_value run_id "$METADATA_FILE")" == "$RUN_ID" ]] ||
        die "RUN_ID does not match run metadata"
    [[ "$(metadata_value protocol "$METADATA_FILE")" == detached ]] ||
        die "RUN_ID is not a detached cellular run"
    [[ "$(metadata_value harness_version "$METADATA_FILE")" == "$SCRIPT_VERSION" ]] ||
        die "detached run uses an incompatible harness version"
    STORED_STATE=$(metadata_value state "$STATUS_FILE")
    [[ "$STORED_STATE" == armed || "$STORED_STATE" == finish-failed ]] ||
        die "run is not armed or has already completed (state: $STORED_STATE)"
    STORED_PACKAGE=$(metadata_value package "$METADATA_FILE")
    [[ "$STORED_PACKAGE" =~ ^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$ ]] ||
        die "stored package is invalid"
    STORED_SCENARIO=$(metadata_value scenario "$METADATA_FILE")
    [[ "$STORED_SCENARIO" == connected || "$STORED_SCENARIO" == disconnected ]] ||
        die "stored scenario is invalid"
    if ((PACKAGE_SET)); then
        [[ "$PACKAGE" == "$STORED_PACKAGE" ]] ||
            die "package does not match detached run"
    else
        PACKAGE=$STORED_PACKAGE
    fi
    if ((SCENARIO_SET)); then
        [[ "$SCENARIO" == "$STORED_SCENARIO" ]] ||
            die "scenario does not match detached run"
    else
        SCENARIO=$STORED_SCENARIO
    fi
    STORED_DEVICE_HASH=$(metadata_value device_identity_sha256 "$METADATA_FILE")
    STORED_APK_HASH=$(metadata_value apk_sha256 "$METADATA_FILE")
    STORED_VERSION_NAME=$(metadata_value version_name "$METADATA_FILE")
    STORED_VERSION_CODE=$(metadata_value version_code "$METADATA_FILE")
    STORED_START_EPOCH=$(metadata_value started_epoch "$METADATA_FILE")
    [[ "$STORED_DEVICE_HASH" =~ ^[0-9a-f]{64}$ ]] ||
        die "stored device identity is invalid"
    [[ "$STORED_APK_HASH" =~ ^[0-9a-f]{64}$ ]] ||
        die "stored APK identity is invalid"
    [[ "$STORED_START_EPOCH" =~ ^[0-9]+$ ]] ||
        die "stored start time is invalid"
fi

ADB=${ADB:-adb}
command -v "$ADB" >/dev/null 2>&1 || die "adb is not available in PATH"
mapfile -t CONNECTED_DEVICES < <(
    "$ADB" devices | awk 'NR > 1 && $2 == "device" { print $1 }'
)
if [[ -z "$SERIAL" ]]; then
    ((${#CONNECTED_DEVICES[@]} == 1)) ||
        die "expected exactly one authorized adb device; pass --serial"
    SERIAL=${CONNECTED_DEVICES[0]}
elif ! printf '%s\n' "${CONNECTED_DEVICES[@]}" | grep -Fqx -- "$SERIAL"; then
    die "requested adb transport is not connected or authorized"
fi

adb_cmd() { "$ADB" -s "$SERIAL" "$@"; }
adb_text() { adb_cmd shell "$@" | tr -d '\r'; }
prop() { adb_text getprop "$1" 2>/dev/null | head -n 1; }

MODEL=$(prop ro.product.model)
MANUFACTURER=$(prop ro.product.manufacturer)
DEVICE=$(prop ro.product.device)
PRODUCT=$(prop ro.product.name)
HARDWARE=$(prop ro.hardware)
QEMU=$(prop ro.kernel.qemu)
BOOT_QEMU=$(prop ro.boot.qemu)
BUILD_TYPE=$(prop ro.build.type)
[[ "$QEMU" != 1 && "$BOOT_QEMU" != 1 &&
   "$HARDWARE" != ranchu && "$HARDWARE" != goldfish ]] ||
    die "emulators are unsupported; connect a physical Pixel"
[[ "$MANUFACTURER" =~ ^[Gg]oogle$ &&
   ("$MODEL" == *Pixel* || "$DEVICE" == *pixel* || "$PRODUCT" == *pixel*) ]] ||
    die "device is not recognized as a Google Pixel ($MANUFACTURER $MODEL)"
[[ "$BUILD_TYPE" == user ]] ||
    warn "device build type is '$BUILD_TYPE', not a production user build"

DEVICE_TOKEN=$(prop ro.serialno)
if [[ -z "$DEVICE_TOKEN" || "$DEVICE_TOKEN" == unknown ]]; then
    DEVICE_TOKEN=$(adb_text settings get secure android_id 2>/dev/null || true)
fi
[[ -n "$DEVICE_TOKEN" && "$DEVICE_TOKEN" != null && "$DEVICE_TOKEN" != unknown ]] ||
    die "cannot derive a stable device identity"
DEVICE_HASH=$(
    printf '%s\0%s\0%s' "$MANUFACTURER" "$MODEL" "$DEVICE_TOKEN" |
        sha256sum | awk '{ print $1 }'
)
unset DEVICE_TOKEN

PACKAGE_PATH=$(adb_text pm path "$PACKAGE" 2>/dev/null || true)
[[ "$PACKAGE_PATH" == package:* ]] || die "package is not installed: $PACKAGE"
BASE_APK_PATH=$(
    printf '%s\n' "$PACKAGE_PATH" |
        sed -n 's/^package://p' |
        head -n 1
)
APK_HASH=$(
    adb_text sha256sum "$BASE_APK_PATH" 2>/dev/null |
        awk '{ print $1 }' ||
        true
)
[[ "$APK_HASH" =~ ^[0-9a-f]{64}$ ]] ||
    die "cannot fingerprint installed APK"
PACKAGE_DUMP=$(adb_text dumpsys package "$PACKAGE" 2>/dev/null || true)
[[ -n "$PACKAGE_DUMP" ]] || die "cannot inspect package: $PACKAGE"
if printf '%s\n' "$PACKAGE_DUMP" |
    grep -Eiq '(^|[[:space:]])(pkgFlags|flags)=.*DEBUGGABLE|debuggable=true'; then
    die "installed APK is debuggable; install a signed release"
fi
VERSION_NAME=$(
    printf '%s\n' "$PACKAGE_DUMP" |
        sed -n 's/^[[:space:]]*versionName=//p' | head -n 1
)
VERSION_CODE=$(
    printf '%s\n' "$PACKAGE_DUMP" |
        sed -n 's/^[[:space:]]*versionCode=\([^[:space:]]*\).*/\1/p' | head -n 1
)
[[ -n "$VERSION_NAME" && -n "$VERSION_CODE" ]] ||
    die "installed package version metadata is incomplete"
[[ "$VERSION_NAME" != *-debug* ]] ||
    die "installed versionName is debug-like: $VERSION_NAME"
if [[ "$ACTION" == finish ]]; then
    [[ "$DEVICE_HASH" == "$STORED_DEVICE_HASH" ]] ||
        die "connected Pixel does not match detached run"
    [[ "$APK_HASH" == "$STORED_APK_HASH" ]] ||
        die "installed APK changed since --begin"
    [[ "$VERSION_NAME" == "$STORED_VERSION_NAME" &&
       "$VERSION_CODE" == "$STORED_VERSION_CODE" ]] ||
        die "installed release changed since --begin"
fi

EXPECTED_PACKAGE=$(
    sed -n 's/^idrugconnectionsPackageName=//p' "$REPO_ROOT/gradle.properties" |
        head -n 1
)
EXPECTED_VERSION=$(
    sed -n 's/^idrugconnectionsVersionName=//p' "$REPO_ROOT/gradle.properties" |
        head -n 1
)
[[ -z "$EXPECTED_PACKAGE" || "$PACKAGE" == "$EXPECTED_PACKAGE" ]] ||
    warn "package '$PACKAGE' differs from repository '$EXPECTED_PACKAGE'"
[[ -z "$EXPECTED_VERSION" || "$VERSION_NAME" == "$EXPECTED_VERSION" ]] ||
    warn "installed version '$VERSION_NAME' differs from repository '$EXPECTED_VERSION'"

INITIAL_BATTERY=$(adb_text dumpsys battery 2>/dev/null) ||
    die "cannot read battery service"
POWERED=$(
    printf '%s\n' "$INITIAL_BATTERY" |
        awk -F: '
            /^[[:space:]]*(AC|USB|Wireless|Dock) powered:/ {
                gsub(/[[:space:]]/, "", $2)
                if ($2 == "true") powered=1
            }
            END { print powered+0 }
        '
)
if ((POWERED && !ALLOW_CHARGING)); then
    die "device reports external power; unplug it or pass --allow-charging"
fi

VPN_SERVICE_COMPONENT="$PACKAGE/$VPN_SERVICE_CLASS"
VPN_SERVICE_RUNNING=0
VPN_SERVICE_FOREGROUND=0
VPN_NETWORK_ACTIVE=0
VPN_INTERFACE_NAMES=""
assert_vpn_scenario() {
    local service_dump connectivity vpn_management links
    service_dump=$(
        adb_text dumpsys activity services "$VPN_SERVICE_COMPONENT" 2>/dev/null ||
            true
    )
    connectivity=$(adb_text dumpsys connectivity 2>/dev/null || true)
    vpn_management=$(adb_text dumpsys vpn_management 2>/dev/null || true)
    links=$(adb_text ip -o link show up 2>/dev/null || true)

    VPN_SERVICE_RUNNING=0
    VPN_SERVICE_FOREGROUND=0
    VPN_NETWORK_ACTIVE=0
    VPN_INTERFACE_NAMES=""
    printf '%s\n' "$service_dump" | grep -Fq "$VPN_SERVICE_CLASS" &&
        VPN_SERVICE_RUNNING=1
    printf '%s\n' "$service_dump" |
        grep -Eq 'isForeground=true|foregroundId=[1-9][0-9]*' &&
        VPN_SERVICE_FOREGROUND=1
    if printf '%s\n' "$connectivity" |
           grep -Eiq 'VPN[[:space:]]+CONNECTED|InterfaceName:[[:space:]]*(tun|tap|ppp|wg|ipsec)' ||
       printf '%s\n' "$vpn_management" |
           grep -Eiq 'state[=:][[:space:]]*CONNECTED|VPN[[:space:]]+CONNECTED'; then
        VPN_NETWORK_ACTIVE=1
    fi
    VPN_INTERFACE_NAMES=$(
        printf '%s\n' "$links" |
            awk -F': ' '
                $2 ~ /^(tun|tap|ppp|wg|ipsec)[[:alnum:]_.-]*(@.*)?$/ {
                    name=$2
                    sub(/@.*/, "", name)
                    print name
                }
            ' |
            sort -u |
            paste -sd, -
    )

    if [[ "$SCENARIO" == connected ]]; then
        ((VPN_SERVICE_RUNNING && VPN_SERVICE_FOREGROUND && VPN_NETWORK_ACTIVE)) &&
            [[ -n "$VPN_INTERFACE_NAMES" ]] ||
            die "connected scenario failed: service=$VPN_SERVICE_RUNNING foreground=$VPN_SERVICE_FOREGROUND vpn_network=$VPN_NETWORK_ACTIVE interface=${VPN_INTERFACE_NAMES:-none}"
    else
        ((!VPN_SERVICE_FOREGROUND && !VPN_NETWORK_ACTIVE)) &&
            [[ -z "$VPN_INTERFACE_NAMES" ]] ||
            die "disconnected scenario failed: foreground=$VPN_SERVICE_FOREGROUND vpn_network=$VPN_NETWORK_ACTIVE interface=${VPN_INTERFACE_NAMES:-none}"
    fi
}

assert_vpn_scenario

if [[ "$ACTION" != finish ]]; then
    RUN_ID=$(date -u '+%Y%m%dT%H%M%SZ')
    OUT_DIR="$REPORT_ROOT/$RUN_ID"
    if [[ -e "$OUT_DIR" ]]; then
        RUN_ID="$RUN_ID-$$"
        OUT_DIR="$REPORT_ROOT/$RUN_ID"
    fi
    mkdir -p "$OUT_DIR"/{baseline,final,optional}
else
    mkdir -p "$OUT_DIR"/{final,optional}
fi
chmod 700 "$OUT_DIR"

on_exit() {
    local code=$?
    local state=$RUN_STATE
    if [[ "$ACTION" == finish && "$code" != 0 ]]; then
        state=finish-failed
    fi
    {
        printf 'state=%s\n' "$state"
        printf 'action=%s\n' "$ACTION"
        printf 'exit_code=%s\n' "$code"
        printf 'updated_utc=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    } >"$OUT_DIR/status.txt"
}
trap on_exit EXIT
trap 'RUN_STATE=interrupted; exit 130' INT
trap 'RUN_STATE=terminated; exit 143' TERM
exec > >(tee -a "$OUT_DIR/run.log") 2>&1
RUN_STATE=preparing

SCRIPT_HASH=$(sha256sum "$0" | awk '{ print $1 }')
REPO_COMMIT=$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || printf unavailable)
if git -C "$REPO_ROOT" diff --quiet --ignore-submodules HEAD -- 2>/dev/null; then
    REPO_DIRTY=false
else
    REPO_DIRTY=true
fi

write_vpn_summary() {
    local destination=$1
    {
        printf 'scenario=%s\n' "$SCENARIO"
        printf 'idrug_service_running=%s\n' "$VPN_SERVICE_RUNNING"
        printf 'idrug_service_foreground=%s\n' "$VPN_SERVICE_FOREGROUND"
        printf 'android_vpn_network_active=%s\n' "$VPN_NETWORK_ACTIVE"
        printf 'vpn_interfaces=%s\n' "${VPN_INTERFACE_NAMES:-none}"
    } >"$destination"
}

if [[ "$ACTION" != finish ]]; then
    PROTOCOL=sampled
    [[ "$ACTION" == begin ]] && PROTOCOL=detached
    STARTED_EPOCH=$(date +%s)
    {
        printf 'harness_version=%s\nprotocol=%s\nrun_id=%s\n' \
            "$SCRIPT_VERSION" "$PROTOCOL" "$RUN_ID"
        printf 'started_utc=%s\nstarted_epoch=%s\n' \
            "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$STARTED_EPOCH"
        printf 'repository_commit=%s\nrepository_dirty=%s\nscript_sha256=%s\n' \
            "$REPO_COMMIT" "$REPO_DIRTY" "$SCRIPT_HASH"
        printf 'device_identity_sha256=%s\n' "$DEVICE_HASH"
        printf 'apk_sha256=%s\n' "$APK_HASH"
        printf 'manufacturer=%s\nmodel=%s\ndevice=%s\nproduct=%s\n' \
            "$MANUFACTURER" "$MODEL" "$DEVICE" "$PRODUCT"
        printf 'android_release=%s\nsdk=%s\nbuild_id=%s\nsecurity_patch=%s\n' \
            "$(prop ro.build.version.release)" "$(prop ro.build.version.sdk)" \
            "$(prop ro.build.id)" "$(prop ro.build.version.security_patch)"
        printf 'build_fingerprint=%s\nbuild_type=%s\n' \
            "$(prop ro.build.fingerprint)" "$BUILD_TYPE"
        printf 'package=%s\nversion_name=%s\nversion_code=%s\nscenario=%s\n' \
            "$PACKAGE" "$VERSION_NAME" "$VERSION_CODE" "$SCENARIO"
        printf 'external_power_at_start=%s\nduration_minutes=%s\ninterval_seconds=%s\n' \
            "$POWERED" "$DURATION_MINUTES" "$INTERVAL_SECONDS"
        printf 'perfetto_enabled=%s\nbugreport_enabled=%s\n' \
            "$WITH_PERFETTO" "$WITH_BUGREPORT"
    } >"$OUT_DIR/metadata.txt"
    printf '%s\n' "$PACKAGE_DUMP" |
        grep -E '^[[:space:]]*(versionCode=|versionName=|firstInstallTime=|lastUpdateTime=|installerPackageName=|flags=|pkgFlags=)' \
        >"$OUT_DIR/package.txt" || true
    write_vpn_summary "$OUT_DIR/baseline/vpn-assertion.txt"
fi

capture_required() {
    local destination=$1
    local temporary
    shift
    temporary="$destination.tmp.$$"
    if adb_cmd shell "$@" >"$temporary" 2>/dev/null; then
        mv -f "$temporary" "$destination"
    else
        rm -f "$temporary"
        printf '# required adb capture failed\n' >"$destination"
        die "required adb capture failed: $(basename "$destination")"
    fi
}
capture_optional() {
    local destination=$1
    local temporary
    shift
    temporary="$destination.tmp.$$"
    if adb_cmd shell "$@" >"$temporary" 2>/dev/null; then
        mv -f "$temporary" "$destination"
    else
        rm -f "$temporary"
        printf '# unavailable or denied on this non-root device\n' >"$destination"
        return 1
    fi
}
readonly POWER_SUPPLY_COMMAND='
for f in \
  /sys/class/power_supply/battery/capacity \
  /sys/class/power_supply/battery/status \
  /sys/class/power_supply/battery/current_now \
  /sys/class/power_supply/battery/current_avg \
  /sys/class/power_supply/battery/charge_counter \
  /sys/class/power_supply/battery/voltage_now \
  /sys/class/power_supply/battery/temp \
  /sys/class/power_supply/battery/cycle_count; do
    if [ -r "$f" ]; then
        name=$(basename "$f")
        printf "%s=" "$name"
        cat "$f"
    fi
done
'
capture_snapshot() {
    local directory=$1
    capture_required "$directory/battery.txt" dumpsys battery
    capture_optional "$directory/power_supply.txt" "$POWER_SUPPLY_COMMAND" || true
    capture_optional "$directory/batteryproperties.txt" dumpsys batteryproperties || true
    capture_optional "$directory/thermalservice.txt" dumpsys thermalservice || true
    capture_optional "$directory/power.txt" dumpsys power || true
    capture_optional "$directory/deviceidle.txt" dumpsys deviceidle || true
}
turn_screen_off() {
    local directory=$1
    capture_required "$directory/screen-off-command.txt" input keyevent KEYCODE_SLEEP
    sleep 2
    local power
    power=$(adb_text dumpsys power 2>/dev/null || true)
    printf '%s\n' "$power" >"$directory/power-after-screen-off.txt"
    if printf '%s\n' "$power" | grep -q 'Display Power: state=ON' &&
       printf '%s\n' "$power" | grep -q 'mWakefulness=Awake'; then
        die "screen remained on"
    fi
}

capture_process_details() {
    local final_dir=$1
    local pids process_tmp thread_tmp pid proc_dir
    pids=$(adb_text pidof "$PACKAGE" 2>/dev/null || true)
    if [[ -z "$pids" ]]; then
        printf '# app process not running at final snapshot\n' \
            >"$final_dir/processes-package.txt"
        printf '# app process not running at final snapshot\n' \
            >"$final_dir/threads-package.txt"
        return
    fi
    process_tmp="$final_dir/.processes-all.tmp"
    thread_tmp="$final_dir/.threads-all.tmp"
    if adb_cmd shell ps -A >"$process_tmp" 2>/dev/null; then
        awk -v ids="$pids" '
            BEGIN { n=split(ids,v," "); for(i=1;i<=n;i++) wanted[v[i]]=1 }
            NR==1 { for(i=1;i<=NF;i++) if($i=="PID") p=i; print; next }
            p && ($p in wanted) { print }
        ' "$process_tmp" >"$final_dir/processes-package.txt"
    fi
    if adb_cmd shell ps -A -T >"$thread_tmp" 2>/dev/null; then
        awk -v ids="$pids" '
            BEGIN { n=split(ids,v," "); for(i=1;i<=n;i++) wanted[v[i]]=1 }
            NR==1 { for(i=1;i<=NF;i++) if($i=="PID") p=i; print; next }
            p && ($p in wanted) { print }
        ' "$thread_tmp" >"$final_dir/threads-package.txt"
    else
        printf '# ps thread listing unavailable\n' >"$final_dir/threads-package.txt"
    fi
    rm -f "$process_tmp" "$thread_tmp"
    for pid in $pids; do
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        proc_dir="$final_dir/proc/$pid"
        mkdir -p "$proc_dir"
        capture_optional "$proc_dir/status.txt" cat "/proc/$pid/status" || true
        capture_optional "$proc_dir/stat.txt" cat "/proc/$pid/stat" || true
        capture_optional "$proc_dir/sched.txt" cat "/proc/$pid/sched" || true
        capture_optional "$proc_dir/thread-stats.txt" \
            "for task in /proc/$pid/task/[0-9][0-9]*; do [ -r \"\$task/stat\" ] && cat \"\$task/stat\"; done" || true
    done
}

capture_final() {
    local final_dir="$OUT_DIR/final"
    capture_snapshot "$final_dir"
    capture_required "$final_dir/batterystats.txt" dumpsys batterystats
    capture_optional "$final_dir/batterystats-package.txt" dumpsys batterystats "$PACKAGE" || true
    capture_optional "$final_dir/cpuinfo.txt" dumpsys cpuinfo || true
    capture_optional "$final_dir/procstats.txt" dumpsys procstats --hours 1 || true
    capture_optional "$final_dir/activity-processes.txt" dumpsys activity processes "$PACKAGE" || true
    capture_optional "$final_dir/meminfo-package.txt" dumpsys meminfo "$PACKAGE" || true
    capture_process_details "$final_dir"
}

capture_extras() {
    if ((WITH_PERFETTO)); then
        log "Capturing optional $PERFETTO_SECONDS-second Perfetto trace"
        local remote_trace="/data/misc/perfetto-traces/idrug-battery-$RUN_ID.perfetto-trace"
        if adb_text 'command -v perfetto' >/dev/null 2>&1 &&
           adb_cmd shell perfetto -o "$remote_trace" -t "${PERFETTO_SECONDS}s" \
               sched freq idle am wm power >/dev/null 2>&1 &&
           adb_cmd pull "$remote_trace" "$OUT_DIR/optional/perfetto-trace" >/dev/null 2>&1; then
            adb_cmd shell rm -f "$remote_trace" >/dev/null 2>&1 || true
        else
            printf '%s\n' 'Perfetto unavailable or denied; primary data is intact.' \
                >"$OUT_DIR/optional/perfetto-unavailable.txt"
            adb_cmd shell rm -f "$remote_trace" >/dev/null 2>&1 || true
        fi
    fi
    if ((WITH_BUGREPORT)); then
        log "Capturing optional bugreport; review and redact before sharing"
        printf '%s\n' \
            'Bugreports may contain personal device data. Review and redact before sharing.' \
            >"$OUT_DIR/optional/BUGREPORT-SENSITIVE.txt"
        adb_cmd bugreport "$OUT_DIR/optional/bugreport.zip" >/dev/null 2>&1 ||
            printf '%s\n' 'adb bugreport failed.' \
                >"$OUT_DIR/optional/bugreport-unavailable.txt"
    fi
}

if [[ "$ACTION" == begin ]]; then
    log "Device: $MANUFACTURER $MODEL; release $VERSION_NAME ($VERSION_CODE)"
    log "Arming detached cellular run: $RUN_ID"
    capture_required "$OUT_DIR/batterystats-reset.txt" dumpsys batterystats --reset
    capture_snapshot "$OUT_DIR/baseline"
    turn_screen_off "$OUT_DIR/baseline"
    RUN_STATE=armed
    log "RUN_ID=$RUN_ID"
    log "Disconnect wireless ADB and Wi-Fi now; keep cellular and the selected scenario unchanged."
    log "Finish later with: scripts/profile-pixel-battery.sh --finish $RUN_ID"
    exit 0
fi

if [[ "$ACTION" == finish ]]; then
    RUN_STATE=finishing
    log "Finishing detached cellular run: $RUN_ID"
    write_vpn_summary "$OUT_DIR/final/vpn-assertion.txt"
    capture_final
    FINISHED_EPOCH=$(date +%s)
    {
        printf 'finished_utc=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        printf 'finished_epoch=%s\n' "$FINISHED_EPOCH"
        printf 'elapsed_seconds=%s\n' "$((FINISHED_EPOCH - STORED_START_EPOCH))"
        printf 'scenario=%s\n' "$SCENARIO"
        printf 'finish_script_sha256=%s\n' "$SCRIPT_HASH"
    } >"$OUT_DIR/completion.txt"
    capture_extras
    RUN_STATE=complete
    log "Complete: $OUT_DIR"
    exit 0
fi

warn "Sampled mode keeps wireless ADB/Wi-Fi active and cannot measure a cellular-only Samsung modem path. Use --begin/--finish for cellular."
log "Device: $MANUFACTURER $MODEL; release $VERSION_NAME ($VERSION_CODE)"
log "Sampled output: $OUT_DIR"
capture_required "$OUT_DIR/batterystats-reset.txt" dumpsys batterystats --reset
capture_snapshot "$OUT_DIR/baseline"
turn_screen_off "$OUT_DIR/baseline"

battery_field() {
    awk -F: -v field="$1" '
        {
            key=$1
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
            if (key == field) {
                value=substr($0, index($0, ":")+1)
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
                print value
                exit
            }
        }
    '
}
snapshot_value() { awk -F= -v field="$1" '$1 == field { print $2; exit }'; }
screen_state() {
    if grep -q 'Display Power: state=OFF'; then printf off
    elif grep -q 'mWakefulness=Asleep'; then printf asleep
    elif grep -q 'mWakefulness=Dozing'; then printf dozing
    elif grep -q 'Display Power: state=ON'; then printf on
    else printf unknown
    fi
}
printf '%s\n' \
    $'elapsed_s\tutc\tlevel_pct\ttemp_deci_c\tvoltage_mv\tstatus\tcurrent_now_ua\tcurrent_avg_ua\tcharge_counter_uah\tthermal_status\tscreen_state\tapp_pids' \
    >"$OUT_DIR/samples.tsv"
collect_sample() {
    local elapsed=$1 battery supply thermal power pids
    local level temp voltage status current_now current_avg charge_counter
    local thermal_status display
    battery=$(adb_text dumpsys battery 2>/dev/null || true)
    supply=$(adb_text "$POWER_SUPPLY_COMMAND" 2>/dev/null || true)
    thermal=$(adb_text dumpsys thermalservice 2>/dev/null || true)
    power=$(adb_text dumpsys power 2>/dev/null || true)
    pids=$(adb_text pidof "$PACKAGE" 2>/dev/null || true)
    level=$(printf '%s\n' "$battery" | battery_field level)
    temp=$(printf '%s\n' "$battery" | battery_field temperature)
    voltage=$(printf '%s\n' "$battery" | battery_field voltage)
    status=$(printf '%s\n' "$battery" | battery_field status)
    current_now=$(printf '%s\n' "$supply" | snapshot_value current_now)
    current_avg=$(printf '%s\n' "$supply" | snapshot_value current_avg)
    charge_counter=$(printf '%s\n' "$supply" | snapshot_value charge_counter)
    thermal_status=$(
        printf '%s\n' "$thermal" |
            sed -n 's/^[[:space:]]*\(Current \)\?Thermal Status:[[:space:]]*//p' |
            head -n 1
    )
    display=$(printf '%s\n' "$power" | screen_state)
    pids=${pids// /,}
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$elapsed" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
        "${level:-NA}" "${temp:-NA}" "${voltage:-NA}" "${status:-NA}" \
        "${current_now:-NA}" "${current_avg:-NA}" "${charge_counter:-NA}" \
        "${thermal_status:-NA}" "$display" "${pids:-none}" \
        >>"$OUT_DIR/samples.tsv"
    log "sample ${elapsed}s: battery=${level:-NA}% current=${current_now:-NA}uA screen=$display"
}

RUN_STATE=sampling
START_EPOCH=$(date +%s)
DEADLINE_EPOCH=$((START_EPOCH + DURATION_MINUTES * 60))
log "Starting $DURATION_MINUTES-minute screen-off sampled window"
while :; do
    NOW_EPOCH=$(date +%s)
    collect_sample "$((NOW_EPOCH - START_EPOCH))"
    NOW_EPOCH=$(date +%s)
    REMAINING=$((DEADLINE_EPOCH - NOW_EPOCH))
    ((REMAINING > 0)) || break
    NAP=$INTERVAL_SECONDS
    ((NAP <= REMAINING)) || NAP=$REMAINING
    ((NAP <= 60)) || NAP=60
    sleep "$NAP"
done

RUN_STATE=collecting
assert_vpn_scenario
write_vpn_summary "$OUT_DIR/final/vpn-assertion.txt"
capture_final
capture_extras
RUN_STATE=complete
log "Complete: $OUT_DIR"
