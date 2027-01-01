"""Measure one or more Linux agent binaries in a private loopback namespace.

python3 tests/footprint.py build/bench/previous-amd64 build/idrug-home-amd64

Requires Bubblewrap and Linux /proc/PID/smaps_rollup. No device, TLS, browser,
Xray process or installed service is exercised. RSS includes file-backed pages.
Request time uses one HTTP/1.1 connection and includes the local round trip.
"""
import argparse
import http.client
import json
import platform
import socket
import statistics
import subprocess
import time
from pathlib import Path


MACS = [f"02:00:00:00:00:{i:02X}" for i in range(1, 65)]
ROUTES = ("vpn", "direct", "block")
CONFIG = {
    "default": "smart",
    "devices": {mac: ROUTES[i % 3] for i, mac in enumerate(MACS[:10])},
    "rules": [
        {"device": "*", "domain": f"site{i:03}.test", "route": ROUTES[i % 3]}
        for i in range(512)
    ],
}


def encode(data):
    return json.dumps(data, separators=(",", ":")).encode()


def queries(count):
    for i in range(count):
        mac = MACS[i % len(MACS)]
        rule = CONFIG["rules"][(i * 197) % 512]
        # One out of four probes uses the device preference or the default.
        match = i % 4 != 0
        domain = "cdn." + rule["domain"] if match else "unlisted.test"
        route = CONFIG["devices"].get(mac, CONFIG["default"])
        if match and route != "block":
            route = rule["route"]
        yield encode({"version": 2, "device": mac, "domain": domain}), route


def call(conn, path, body=None, method="GET"):
    headers = {"Content-Type": "application/json"} if body else {}
    conn.request(method, "/api/v1/" + path, body, headers)
    response = conn.getresponse()
    raw = response.read()
    if response.status != 200:
        raise RuntimeError(f"{path}: HTTP {response.status} {raw[:250]!r}")
    return raw


def rss(pid):
    # The kernel documents VmRSS as approximate. Read the page-table rollup.
    with open(f"/proc/{pid}/smaps_rollup") as f:
        for line in f:
            if line.startswith("Rss:"):
                return int(line.split()[1])
    raise RuntimeError("RSS missing in smaps_rollup")


def measure(child, conn, count):
    for _ in range(100):
        if child.poll() is not None:
            raise RuntimeError(f"agent exited with {child.returncode}")
        try:
            snapshot = json.loads(call(conn, "snapshot"))
            break
        except ConnectionRefusedError:
            conn.close()
            time.sleep(0.03)
    else:
        raise TimeoutError("agent startup")
    if snapshot["demo"] or len(snapshot["clients"]) != len(MACS):
        raise RuntimeError("incorrect lease fixture")
    if json.loads(call(conn, "plan"))["version"] != 1:
        raise RuntimeError("unexpected initial plan")
    time.sleep(0.05)
    result = {"idle_rss_kib": rss(child.pid)}
    call(conn, "plan", encode({"version": 1, "config": CONFIG}), "PUT")
    raw = call(conn, "plan")
    plan = json.loads(raw)
    if plan["version"] != 2:
        raise RuntimeError("plan did not update")
    result["plan_response_bytes"] = len(raw)
    result["config_json_bytes"] = len(encode(plan["config"]))
    result["loaded_rss_kib"] = rss(child.pid)

    samples, times = [], []
    for i, (body, expected) in enumerate(queries(count), 1):
        start = time.perf_counter_ns()
        raw = call(conn, "resolve", body, "POST")
        times.append((time.perf_counter_ns() - start) / 1000)
        if json.loads(raw)["route"] != expected:
            raise RuntimeError(f"wrong route for query {i}")
        if i % 10 == 0 or i == count:
            samples.append(rss(child.pid))
    result["resolve_median_us"] = round(statistics.median(times), 1)
    result["resolve_sample_max_rss_kib"] = max(samples)
    result["resolved_rss_kib"] = samples[-1]

    raw = call(conn, "xray-preview")
    preview = json.loads(raw)
    if preview["version"] != 2 or not preview["rules"]:
        raise RuntimeError("no Xray rules for current plan")
    result["preview_response_bytes"] = len(raw)
    result["preview_rules"] = len(preview["rules"])
    result["preview_rss_kib"] = rss(child.pid)
    return result


def run_lab(rounds, count, names):
    if [name for _, name in socket.if_nameindex()] != ["lo"]:
        raise RuntimeError("requires isolated loopback")
    leases = Path("/tmp/dhcp.leases")
    leases.write_text("".join(
        f"0 {mac} 192.168.3.{i} Client{i} *\n" for i, mac in enumerate(MACS, 1)
    ))
    results = [[] for _ in names]
    for n in range(rounds):
        # Alternate order to distribute effects of host load across candidates.
        for i in list(range(len(names)))[::1 if n % 2 == 0 else -1]:
            cmd = [f"/agent{i}", "-iface", "lo", "-leases", str(leases)]
            with subprocess.Popen(cmd, stderr=subprocess.PIPE) as child:
                conn = http.client.HTTPConnection("127.0.0.1", 9078, timeout=5)
                try:
                    results[i].append(measure(child, conn, count))
                except Exception:
                    if child.poll() is not None:
                        print(child.stderr.read().decode(), flush=True)
                    raise
                finally:
                    conn.close()
                    if child.poll() is None:
                        child.terminate()

    report = {
        "host": f"{platform.system()} {platform.release()} {platform.machine()}",
        "python": platform.python_version(),
        "transport": "isolated HTTP/1.1 loopback, sequential keep-alive",
        "go_max_procs": 2,
        "rounds": rounds,
        "leases": len(MACS),
        "device_preferences": len(CONFIG["devices"]),
        "global_rules": len(CONFIG["rules"]),
        "resolves_per_round": count,
        "rss": "smaps_rollup Rss, sampled every 10 resolves and after each phase",
        "results": [],
    }
    for i, rows in enumerate(results):
        medians = {k: statistics.median(row[k] for row in rows) for k in rows[0]}
        report["results"].append({"path": names[i], "binary_bytes": Path(f"/agent{i}").stat().st_size,
                                  "medians": medians, "runs": rows})
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("agents", nargs="+", type=Path)
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--requests", type=int, default=200)
    args = parser.parse_args()
    if args.runs < 1 or args.requests < 1:
        parser.error("runs and requests must be positive")
    command = [
        "bwrap", "--unshare-all", "--unshare-net", "--die-with-parent", "--clearenv",
        "--setenv", "GOMAXPROCS", "2", "--ro-bind", "/usr", "/usr",
        "--symlink", "usr/lib", "/lib", "--symlink", "usr/lib64", "/lib64",
        "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp", "--chdir", "/tmp",
        "--ro-bind", str(Path(__file__).resolve()), "/bench.py",
    ]
    for i, path in enumerate(args.agents):
        command.extend(["--ro-bind", str(path.resolve(strict=True)), f"/agent{i}"])
    subprocess.run(command + [
        "/usr/bin/python3", "-I", "-c",
        "import runpy,sys; runpy.run_path('/bench.py')['run_lab'](int(sys.argv[1]), int(sys.argv[2]), sys.argv[3:])",
        str(args.runs), str(args.requests), *map(str, args.agents),
    ], check=True, timeout=120)
