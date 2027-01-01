"""Measure LAN-mode Go process RSS. Requires Linux unprivileged user namespaces and ip.

python3 tests/https_footprint.py build/bench/previous-amd64 build/idrug-home-amd64

Each run starts a fresh process in an isolated network with a generated TLS
identity, a disposable owner key and a persisted plan inside a temporary folder.
Downloads bundled assets via HTTPS. Does not execute a browser, Xray or OpenWrt.
"""

import argparse
import base64
import hashlib
import http.client
import json
import os
import platform
import re
import secrets
import socket
import ssl
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.dont_write_bytecode = True
from footprint import CONFIG, MACS, encode, measure

IP = "192.168.53.1"
PORT = 9443


class Panel(http.client.HTTPSConnection):
    cookie = None

    def putrequest(self, *args, **kwargs):
        super().putrequest(*args, **kwargs)
        self.putheader("Origin", f"https://{IP}:{PORT}")
        if self.cookie:
            self.putheader("Cookie", self.cookie)

    def fetch(self, path, key=None):
        if key is None:
            self.request("GET", path)
        else:
            self.request("POST", path, encode({"key": key}), {"Content-Type": "application/json"})
        response = self.getresponse()
        data = response.read()
        if response.status != 200:
            raise RuntimeError(f"{path}: HTTP {response.status}")
        if key is not None:
            self.cookie = response.getheader("Set-Cookie").split(";", 1)[0]
        return data


def sample(binary, root):
    key = base64.b32encode(secrets.token_bytes(20)).decode()
    (root / "owner.sha256").write_text(hashlib.sha256(key.encode()).hexdigest() + "\n")
    (root / "dhcp.leases").write_text("".join(
        f"0 {mac} 192.168.53.{i} Client{i} *\n" for i, mac in enumerate(MACS, 2)
    ))
    args = [binary, "-lan", IP + "/24", "-lan-device", "lo", "-port", str(PORT),
            "-iface", "lo", "-owner", "owner.sha256", "-tls-dir", ".",
            "-leases", "dhcp.leases", "-state", "plan.json"]
    with subprocess.Popen(args, cwd=root, env={"GOMAXPROCS": "2"},
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as child:
        try:
            cert = root / "local-tls.pem"
            for _ in range(150):
                if child.poll() is not None:
                    raise RuntimeError(f"agent exited with {child.returncode}")
                if cert.is_file():
                    break
                time.sleep(0.02)
            context = ssl.create_default_context(cafile=str(cert))
            client = Panel(IP, PORT, context=context, timeout=5)
            try:
                html = client.fetch("/")
                files = set(re.findall(r'(?:src|href)="([\w.-]+)"', html.decode()))
                files.update(("cyrillic.woff2", "latin.woff2", "router.svg"))
                size = len(html) + sum(len(client.fetch("/" + f)) for f in sorted(files))
                client.fetch("/api/v1/session", key)
                if "services.js" in files:
                    content = json.loads(client.fetch("/api/v1/services"))
                    if any(s["id"] == "blocked" for s in content):
                        size += len(client.fetch("/api/v1/smart-sites.txt"))
                result = measure(child, client, 200)
                result["page_rss_kib"] = result.pop("idle_rss_kib")
                result["web_bytes"] = size
                result["plan_file_bytes"] = (root / "plan.json").stat().st_size
                return result
            finally:
                client.close()
        finally:
            if child.poll() is None:
                child.terminate()


def isolated(paths):
    if [name for _, name in socket.if_nameindex()] != ["lo"]:
        raise RuntimeError("expected an isolated network namespace")
    os.umask(0o077)
    runs = {path: [] for path in paths}
    for i in range(3):
        for path in (reversed(paths) if i % 2 else paths):
            with tempfile.TemporaryDirectory() as tmp:
                runs[path].append(sample(path, Path(tmp)))
    results = []
    for path, rows in runs.items():
        medians = {k: statistics.median(row[k] for row in rows) for k in rows[0]}
        results.append({"agent": Path(path).name, "medians": medians, "runs": rows})
    print(json.dumps({
        "host": f"{platform.system()} {platform.release()} {platform.machine()}",
        "transport": "isolated HTTPS, HTTP/1.1 keep-alive, sequential",
        "go_max_procs": 2, "leases": len(MACS), "global_rules": len(CONFIG["rules"]),
        "device_preferences": len(CONFIG["devices"]), "resolves_per_round": 200,
        "rounds": 3, "results": results,
    }, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("agents", nargs="+", type=Path)
    args = parser.parse_args()
    subprocess.run([
        "unshare", "--user", "--map-root-user", "--net", "sh", "-ec",
        'ip link set lo up; ip addr add 192.168.53.1/24 dev lo; exec "$@"',
        "sh", sys.executable, "-B", "-c",
        "import sys, https_footprint; https_footprint.isolated(sys.argv[1:])",
        *(str(path.resolve(strict=True)) for path in args.agents),
    ], cwd=Path(__file__).resolve().parent, check=True, timeout=120)
