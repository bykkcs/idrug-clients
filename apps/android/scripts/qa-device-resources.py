#!/usr/bin/env python3
"""Read-only ADB resource sampler. No secrets, process kills, settings or resets."""
import argparse
import datetime
import json
import re
import subprocess
import time

parser = argparse.ArgumentParser()
parser.add_argument('--adb', required=True)
parser.add_argument('--port', default='5039')
parser.add_argument('--serial', required=True)
parser.add_argument('--seconds', type=int, default=900)
parser.add_argument('--interval', type=int, default=30)
args = parser.parse_args()
if not 30 <= args.seconds <= 3600 or not 5 <= args.interval <= 60:
    parser.error('bounded duration/interval required')
adb = [args.adb, '-P', args.port, '-s', args.serial]

def shell(*command):
    return subprocess.check_output(adb + ['shell', *command], timeout=15).decode().strip()

ticks = int(shell('getconf', 'CLK_TCK'))
previous = None
begin = time.monotonic()
while time.monotonic() - begin <= args.seconds:
    row = {'timestamp': datetime.datetime.now().astimezone().isoformat()}
    try:
        pid = shell('pidof', 'pw.idrug.connections').split()[0]
        fields = shell('cat', '/proc/' + pid + '/stat').split(') ', 1)[1].split()
        cpu_ticks = int(fields[11]) + int(fields[12])
        row.update(pid=int(pid), threads=int(fields[17]))
        now = time.monotonic()
        if previous and previous[0] == pid:
            row['cpu_percent_one_core'] = round(100 * (cpu_ticks-previous[1]) / ticks / (now-previous[2]), 3)
        previous = (pid, cpu_ticks, now)
        memory = shell('dumpsys', 'meminfo', 'pw.idrug.connections')
        for key, pattern in {
            'pss_kb': r'TOTAL PSS:\s*(\d+)',
            'activities': r'Activities:\s*(\d+)',
            'app_contexts': r'AppContexts:\s*(\d+)',
            'openssl_sockets': r'OpenSSL Sockets:\s*(\d+)',
        }.items():
            match = re.search(pattern, memory)
            if match: row[key] = int(match[1])
        service = shell('dumpsys', 'activity', 'services', 'pw.idrug.connections')
        row['foreground_service'] = 'isForeground=true' in service
        power = shell('dumpsys', 'power')
        row['awake'] = 'mWakefulness=Awake' in power
        battery = shell('dumpsys', 'battery')
        for key in ('temperature', 'level'):
            match = re.search(r'^\s*' + key + r':\s*(\d+)', battery, re.M)
            if match: row['battery_' + key] = int(match[1])
    except Exception as error:
        row['sampler_error_type'] = type(error).__name__
    print(json.dumps(row), flush=True)
    time.sleep(args.interval)
