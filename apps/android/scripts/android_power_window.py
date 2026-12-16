#!/usr/bin/env python3
"""Read two Android battery snapshots without resetting stats, polling or controlling the VPN.

    python3 scripts/android_power_window.py --begin idle.json
    # Unplug USB. Run one screen-off or traffic workload. Reconnect USB.
    python3 scripts/android_power_window.py --finish idle.json

Use ADB to select adb.exe in WSL and ANDROID_SERIAL for a specific device.
Counters are attributed by Android to the app UID while on battery. Mobile
traffic includes every cellular generation. This does not measure modem power.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess

APP = 'pw.idrug.connections'
NET = ('mobile_rx_bytes', 'mobile_tx_bytes', 'wifi_rx_bytes', 'wifi_tx_bytes',
       'mobile_rx_packets', 'mobile_tx_packets', 'wifi_rx_packets', 'wifi_tx_packets')


def shell(*args):
    return subprocess.run([os.environ.get('ADB', 'adb'), 'shell', *args], check=True,
                          capture_output=True, timeout=30, encoding='utf-8', errors='replace').stdout


def counters(text, uid):
    """Android BatteryStats.dumpCheckinLocked. Skip unavailable counters."""
    result = {}
    epoch = None
    for line in text.splitlines():
        row = line.split(',')
        if len(row) < 5 or row[2] not in ('l', 'c'):
            continue
        if row[1] == '0' and row[3] == 'bt' and len(row) >= 11:
            if epoch is not None:
                raise ValueError('Несколько периодов статистики')
            epoch = (int(row[4]), int(row[9]))
            result.update(on_battery_ms=int(row[5]), screen_off_ms=int(row[10]))
        elif row[1] == uid and row[3] == 'cpu' and len(row) >= 6:
            result['cpu_ms'] = int(row[4]) + int(row[5])
        elif row[1] == uid and row[3] == 'nt' and len(row) >= 12:
            result.update(zip(NET, map(int, row[4:12])))
    if epoch is None or 'cpu_ms' not in result:
        raise ValueError('Android не вернул статистику CPU приложения за период работы от батареи')
    return list(epoch), result


def snapshot():
    listing = shell('pm', 'list', 'packages', '-U', '--user', 'current', APP)
    uid = re.search(r'^package:' + re.escape(APP) + r'\s+uid:(\d+)\b', listing, re.M)
    version = re.search(r'\bversionCode=(\d+)', shell('dumpsys', 'package', APP))
    pid = shell('pidof', APP).strip()
    if not uid or not version or not pid.isdigit():
        raise ValueError('Нужен запущенный iDrug в текущем профиле Android')
    if 'IDrugVpnService' not in shell('dumpsys', 'activity', 'services', APP):
        raise ValueError('Служба iDrug VPN не обнаружена')
    # -c formats the current counters. Never use --checkin or --reset here.
    epoch, data = counters(shell('dumpsys', 'batterystats', '-c', '--charged', APP), uid[1])
    memory = shell('dumpsys', 'meminfo', '-s', APP)
    pss = re.search(r'(?:TOTAL PSS:|^\s*TOTAL\s+)\s*(\d+)\b', memory, re.M)
    if shell('pidof', APP).strip() != pid:
        raise ValueError('Процесс сменился во время измерения')
    return dict(period=epoch, pid=int(pid), version=int(version[1]), counters=data,
                pss_kib=int(pss[1]) if pss else None)


def compare(a, b):
    if any(a[k] != b[k] for k in ('period', 'pid', 'version')):
        raise ValueError('Сменились процесс, версия приложения или период статистики Android')
    old, new = a['counters'], b['counters']
    delta = {key: new[key] - old[key] for key in new if key in old}
    if min(delta.values()) < 0 or delta['on_battery_ms'] <= 0:
        raise ValueError('Счётчики сброшены либо телефон оставался на зарядке')
    return dict(version=b['version'], delta=delta,
                pss_kib_start=a['pss_kib'], pss_kib_end=b['pss_kib'])


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument('--begin', type=Path)
    action.add_argument('--finish', type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    try:
        if args.begin:
            data = snapshot()
            with args.begin.open('x') as out:
                json.dump(data, out)
            print('Начальные показания сохранены. Отключите USB на время замера.')
        else:
            print(json.dumps(compare(json.loads(args.finish.read_text()), snapshot()), indent=2))
    except subprocess.SubprocessError:
        parser.error('Проверьте доступ ADB к одному авторизованному телефону и работающему iDrug')
    except (OSError, ValueError, KeyError, TypeError) as error:
        parser.error(str(error))
