"""Loopback-only Xray HTTP routing smoke. Run: python3 tests/xray_lab.py AGENT XRAY.

Requires Linux with Bubblewrap and system Python 3. No config, subscriptions or
host network are shared with the lab. Each tag, including block, is a distinct
HTTP marker. This tests Xray rule selection, not packet drops or VPN transport.
"""

import argparse
import http.client
import json
import socket
import subprocess
import threading
import time
from contextlib import ExitStack, contextmanager
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from typing import NamedTuple

HOST = "127.0.0.1"
AGENT, PROXY = 9078, 19080
MAC = {i: f"02:00:00:00:00:{i}" for i in (11, 12, 13)}
LOOPBACK = {f"192.168.3.{i}": f"127.0.0.{i}" for i in MAC}
TAGS = {
    "vpn": "idrug-vpn", "smart": "idrug-smart", "direct": "direct", "block": "block",
}
CONFIG = {
    "default": "smart",
    "devices": {MAC[12]: "vpn", MAC[13]: "block"},
    "rules": [
        {"device": "*", "domain": "media.test", "route": "direct"},
        {"device": "*", "domain": "cdn.media.test", "route": "vpn"},
        {"device": MAC[12], "domain": "media.test", "route": "smart"},
        {"device": MAC[12], "domain": "img.cdn.media.test", "route": "direct"},
        {"device": MAC[13], "domain": "media.test", "route": "vpn"},
        {"device": "*", "domain": "ads.test", "route": "block"},
        {"device": "*", "domain": "music.youtube.com", "route": "block"},
        {"device": "*", "domain": "premium.music.youtube.com", "route": "direct"},
        {"device": MAC[12], "domain": "studio.youtube.com", "route": "block"},
        {"device": MAC[12], "domain": "live.studio.youtube.com", "route": "smart"},
    ],
    "services": [
        {"device": "*", "service": "youtube", "route": "vpn"},
        {"device": "*", "service": "steam", "route": "direct"},
        {"device": "*", "service": "discord", "route": "block"},
        {"device": MAC[12], "service": "youtube", "route": "direct"},
        {"device": MAC[12], "service": "discord", "route": "smart"},
        {"device": MAC[13], "service": "youtube", "route": "direct"},
    ],
}


class Case(NamedTuple):
    client: int
    host: str
    route: str
    source: str = ""
    service: str = ""
    suffix: str = ""


CASES = [
    Case(11, "other.test", "smart", "default"),
    Case(11, "notmedia.test", "smart", "default"),
    Case(11, "media.test", "direct", "global"),
    Case(11, "app.media.test", "direct", "global"),
    Case(11, "img.cdn.media.test", "vpn", "global"),
    Case(11, "pixel.ads.test", "block", "global"),
    Case(12, "other.test", "vpn", "device"),
    Case(12, "media.test", "smart", "rule"),
    Case(12, "cdn.media.test", "smart", "rule"),
    Case(12, "x.img.cdn.media.test", "direct", "rule"),
    Case(13, "other.test", "block", "device"),
    Case(13, "media.test", "block", "device"),
    Case(99, "media.test", "unmatched"),
    # These are HTTP proxy request targets only. Each outbound redirects to
    # a loopback marker, even for domains in the real service catalogue.
    Case(11, "youtube.com", "vpn", "global-service", "youtube"),
    Case(11, "youtu.be", "vpn", "global-service", "youtube"),
    Case(11, "r1.edge.googlevideo.com", "vpn", "global-service", "youtube"),
    Case(11, "i.ytimg.com", "vpn", "global-service", "youtube"),
    Case(11, "notyoutube.com", "smart", "default"),
    Case(11, "youtube.com.example.test", "smart", "default"),
    Case(11, "steampowered.com", "direct", "global-service", "steam"),
    Case(12, "cdn.steamcommunity.com", "direct", "global-service", "steam"),
    Case(11, "discord.gg", "block", "global-service", "discord"),
    Case(11, "app.discord.com", "block", "global-service", "discord"),
    Case(12, "discord.gg", "smart", "service", "discord"),
    Case(12, "r1.edge.googlevideo.com", "direct", "service", "youtube"),
    # A manual exception wins in its own scope. Device service preferences
    # also beat global manual rules, regardless of domain specificity.
    Case(11, "music.youtube.com", "block", "global"),
    Case(11, "x.premium.music.youtube.com", "direct", "global"),
    Case(12, "music.youtube.com", "direct", "service", "youtube"),
    Case(12, "studio.youtube.com", "block", "rule"),
    Case(12, "x.live.studio.youtube.com", "smart", "rule"),
    Case(13, "youtube.com", "block", "device"),
    Case(99, "youtube.com", "unmatched"),
]


# Keep the original plan intact. The second revision replaces only routes
# selected as Smart, including exceptions to otherwise concrete service routes.
SMART_CONFIG = {
    **CONFIG,
    "rules": [*CONFIG["rules"], {"device": "*", "domain": "googleapis.com", "route": "smart"}],
    "services": [*CONFIG["services"], {"device": "*", "service": "netflix", "route": "smart"}],
    "smart": {
        "name": "Дом",
        "fallback": "direct",
        "services": {"youtube": "vpn", "telegram": "vpn", "discord": "direct", "netflix": "block"},
    },
}

SMART_CASES = [
    Case(11, "other.test", "direct", "smart-default"),
    Case(11, "nottelegram.org", "direct", "smart-default"),
    Case(11, "telegram.org", "vpn", "smart-service", "telegram", "telegram.org"),
    Case(11, "x.t.me", "vpn", "smart-service", "telegram", "t.me"),
    Case(11, "www.netflix.com", "block", "smart-service", "netflix", "netflix.com"),
    Case(11, "youtube.com", "vpn", "global-service", "youtube"),
    Case(11, "music.youtube.com", "block", "global"),
    Case(11, "discord.gg", "block", "global-service", "discord"),
    # A specific profile suffix is nested inside a broader manual Smart rule.
    Case(11, "youtubei.googleapis.com", "vpn", "smart-service", "youtube", "youtubei.googleapis.com"),
    Case(11, "unrelated.googleapis.com", "direct", "smart-default"),
    Case(12, "discord.gg", "direct", "smart-service", "discord", "discord.gg"),
    Case(12, "studio.youtube.com", "block", "rule"),
    # A manual Smart subtree reopens one branch of a blocked subtree.
    Case(12, "x.live.studio.youtube.com", "vpn", "smart-service", "youtube", "youtube.com"),
    Case(12, "youtube.com", "direct", "service", "youtube"),
    Case(12, "cdn.media.test", "direct", "smart-default"),
    Case(12, "other.test", "vpn", "device"),
    Case(13, "telegram.org", "block", "device"),
    Case(99, "telegram.org", "unmatched"),
]


# A single shared suffix can be assigned different routes for the home and
# individual devices. An unassigned copy cannot influence either scope.
LIST_CONFIG = {
    **SMART_CONFIG,
    "rules": [*CONFIG["rules"], {"device": "*", "domain": "work.office.test", "route": "block"}],
    "lists": [
        {"name": "Дом", "domains": ["office.test", "img.media.test"], "route": "vpn"},
        {"name": "YouTube", "domains": ["youtube.com"], "route": "direct"},
        {"name": "Видео", "domains": ["cdn.office.test"], "route": "block",
         "devices": {MAC[12]: "vpn", MAC[13]: "direct"}},
        {"name": "Личное", "domains": ["office.test"], "devices": {MAC[12]: "direct"}},
        {"name": "Запрет", "domains": ["youtube.com"], "devices": {MAC[12]: "block"}},
        {"name": "Профиль", "domains": ["googleapis.com", "list.test"], "route": "smart",
         "devices": {MAC[12]: "smart"}},
        {"name": "Общение", "domains": ["discord.gg"], "devices": {MAC[12]: "smart"}},
        {"name": "Копия", "domains": ["office.test", "archive.test"]},
    ],
}
LIST_CASES = [
    Case(11, "office.test", "vpn", "global-list", suffix="office.test"),
    Case(11, "x.cdn.office.test", "block", "global-list", suffix="cdn.office.test"),
    Case(11, "work.office.test", "block", "global"),
    Case(11, "img.media.test", "direct", "global"),
    Case(11, "youtube.com", "direct", "global-list", suffix="youtube.com"),
    Case(11, "music.youtube.com", "block", "global"),
    Case(11, "youtubei.googleapis.com", "vpn", "smart-service", "youtube", "youtubei.googleapis.com"),
    Case(11, "archive.test", "direct", "smart-default"),
    Case(12, "work.office.test", "direct", "list", suffix="office.test"),
    Case(12, "x.cdn.office.test", "vpn", "list", suffix="cdn.office.test"),
    Case(12, "youtube.com", "block", "list", suffix="youtube.com"),
    Case(12, "live.studio.youtube.com", "vpn", "smart-service", "youtube", "youtube.com"),
    Case(12, "discord.gg", "direct", "smart-service", "discord", "discord.gg"),
    Case(12, "list.test", "direct", "smart-default"),
    Case(12, "notoffice.test", "vpn", "device"),
    Case(13, "cdn.office.test", "block", "device"),
    Case(99, "office.test", "unmatched"),
]


def request(port, path, source=HOST, method="GET", body=None):
    conn = http.client.HTTPConnection(HOST, port, timeout=4, source_address=(source, 0))
    try:
        data = json.dumps(body) if body is not None else None
        headers = {"Content-Type": "application/json"} if data else {}
        conn.request(method, path, data, headers)
        res = conn.getresponse()
        text = res.read().decode()
        if res.status != 200:
            raise RuntimeError(f"{path}: HTTP {res.status} {text}")
        return text
    finally:
        conn.close()


def api(path, method="GET", body=None):
    return json.loads(request(AGENT, "/api/v1/" + path, method=method, body=body))


@contextmanager
def process(port, *command):
    with subprocess.Popen(command) as child:
        try:
            for _ in range(100):
                if child.poll() is not None:
                    raise RuntimeError(f"{command[0]} exited with code {child.returncode}")
                try:
                    with socket.create_connection((HOST, port), timeout=0.1):
                        break
                except ConnectionRefusedError:
                    time.sleep(0.05)
            else:
                raise TimeoutError(f"{command[0]} did not start")
            yield
        finally:
            if child.poll() is None:
                child.terminate()


class Marker(BaseHTTPRequestHandler):
    def do_GET(self):
        data = self.server.tag.encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


def marker(stack, tag):
    server = stack.enter_context(HTTPServer((HOST, 0), Marker))
    server.tag = tag
    threading.Thread(target=server.serve_forever, args=(0.02,), daemon=True).start()
    stack.callback(server.shutdown)
    return {"protocol": "freedom", "tag": tag, "settings": {"redirect": f"{HOST}:{server.server_port}"}}


def run_lab():
    if [name for _, name in socket.if_nameindex()] != ["lo"]:
        raise RuntimeError("expected an isolated loopback network")
    subprocess.run(["/xray", "version"], check=True)
    leases = Path("/tmp/dhcp.leases")
    leases.write_text("".join(f"0 {mac} 192.168.3.{i} Device{i} *\n" for i, mac in MAC.items()))
    with ExitStack() as stack:
        stack.enter_context(process(AGENT, "/agent", "-iface", "lo", "-leases", str(leases)))
        run_scenario(1, CONFIG, CASES)
        run_scenario(2, SMART_CONFIG, SMART_CASES)
        run_scenario(3, LIST_CONFIG, LIST_CASES)
        preset = next(row["profile"] for row in api("presets")["presets"] if row["id"] == "smart")
        catalog_config = {
            "default": "smart", "smart": preset, "devices": {MAC[13]: "block"},
            "rules": [{"device": "*", "domain": "api.musicbrainz.org", "route": "block"}],
            "services": [{"device": MAC[12], "service": "blocked", "route": "direct"},
                         {"device": MAC[12], "service": "instagram", "route": "direct"}],
            "lists": [{"name": "Исключения", "domains": ["docs.musicbrainz.org"], "devices": {MAC[12]: "vpn"}}],
        }
        catalog_cases = [
            Case(11,"musicbrainz.org","vpn","smart-service","blocked","musicbrainz.org"),
            Case(11,"www.musicbrainz.org","vpn","smart-service","blocked","musicbrainz.org"),
            Case(11,"api.musicbrainz.org","block","global"),
            Case(11,"www.instagram.com","vpn","smart-service","instagram","instagram.com"),
            Case(11,"chatgpt.com","vpn","smart-service","openai","chatgpt.com"),
            Case(11,"gemini.google.com","vpn","smart-service","gemini","gemini.google.com"),
            Case(11,"yandex.ru","direct","smart-default"),
            Case(11,"sberbank.com","direct","smart-default"),
            Case(11,"playstation.com","direct","smart-default"),
            Case(12,"instagram.com","direct","service","instagram","instagram.com"),
            Case(12,"api.musicbrainz.org","direct","service","blocked","musicbrainz.org"),
            Case(12,"docs.musicbrainz.org","vpn","list",suffix="docs.musicbrainz.org"),
            Case(13,"musicbrainz.org","block","device"),
            Case(99,"musicbrainz.org","unmatched"),
        ]
        run_scenario(4, catalog_config, catalog_cases)
        restored_config = {
            **catalog_config,
            "devices": {**catalog_config["devices"], MAC[12]: "vpn"},
            "rules": [*catalog_config["rules"], {"device": MAC[12], "domain": "private.test", "route": "block"}],
        }
        bypass_config = {**restored_config, "bypass": {MAC[12]: True, MAC[13]: True}}
        bypass_cases = [
            Case(11, "www.musicbrainz.org", "vpn", "smart-service", "blocked", "musicbrainz.org"),
            Case(11, "api.musicbrainz.org", "block", "global"),
            Case(12, "ordinary.test", "direct", "bypass"),
            Case(12, "private.test", "direct", "bypass"),
            Case(12, "docs.musicbrainz.org", "direct", "bypass"),
            Case(12, "api.musicbrainz.org", "direct", "bypass"),
            Case(12, "instagram.com", "direct", "bypass"),
            Case(12, "chatgpt.com", "direct", "bypass"),
            Case(13, "youtube.com", "block", "device"),
            Case(99, "musicbrainz.org", "unmatched"),
        ]
        run_scenario(5, bypass_config, bypass_cases)
        restored_cases = [
            Case(12, "ordinary.test", "vpn", "device"),
            Case(12, "private.test", "block", "rule"),
            Case(12, "docs.musicbrainz.org", "vpn", "list", suffix="docs.musicbrainz.org"),
            Case(12, "instagram.com", "direct", "service", "instagram", "instagram.com"),
        ]
        run_scenario(6, restored_config, restored_cases)
        cases = (CASES, SMART_CASES, LIST_CASES, catalog_cases, bypass_cases, restored_cases)
        print(f"PASS: {sum(map(len, cases))} routes across {len(cases)} plan revisions")


def run_scenario(version, plan_config, cases):
    with ExitStack() as stack:
        plan = api("plan", "PUT", {"version": version, "config": plan_config})
        preview = api("xray-preview")
        if plan["version"] != version + 1 or preview["version"] != version + 1:
            raise RuntimeError("unexpected plan version")
        rules = preview["rules"]
        if "smart" in plan_config and any(rule["outboundTag"] == TAGS["smart"] for rule in rules):
            raise RuntimeError("unresolved Smart outbound in a personal profile")
        # Real leases must be unicast LAN addresses. Remap just the source
        # filters for this test so every client remains inside loopback.
        print("Fixture sourceIP mapping:", LOOPBACK, flush=True)
        for rule in rules:
            if rule["inboundTag"] != ["idrug-lan"] or not rule["sourceIP"]:
                raise RuntimeError(f"unscoped rule: {rule}")
            rule["sourceIP"] = [LOOPBACK[ip] for ip in rule["sourceIP"]]
        config = {
            "log": {"loglevel": "warning"},
            "inbounds": [{"tag": "idrug-lan", "listen": HOST, "port": PROXY, "protocol": "http"}],
            # Unmatched traffic uses the first outbound, distinct from all policy tags.
            "outbounds": [marker(stack, tag) for tag in ["unmatched", *TAGS.values()]],
            "routing": {"domainStrategy": "AsIs", "rules": rules},
        }
        Path("lab.json").write_text(json.dumps(config))
        stack.enter_context(process(PROXY, "/xray", "run", "-config", "lab.json"))
        for i, host, route, source, service, suffix in cases:
            if i in MAC:
                decision = api("resolve", "POST", {"version": version + 1, "device": MAC[i], "domain": host})
                expected = (route, source, service)
                if (decision["route"], decision["source"], decision.get("service", "")) != expected:
                    raise RuntimeError(f"{i} {host}: expected {expected}, got policy {decision}")
                if (suffix or source.startswith("smart-")) and decision.get("domain", "") != suffix:
                    raise RuntimeError(f"{i} {host}: expected suffix {suffix!r}, got {decision}")
            actual = request(PROXY, f"http://{host}/", f"127.0.0.{i}")
            if actual != TAGS.get(route, route):
                raise RuntimeError(f"{i} {host}: expected {route}, got {actual}")
            print(f"{i} {host} -> {actual}")
        print(f"PASS: revision {version + 1}, {len(cases)} routes, {len(rules)} Xray rules")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("agent", type=Path)
    parser.add_argument("xray", type=Path)
    args = parser.parse_args()
    subprocess.run([
        "bwrap", "--unshare-all", "--unshare-net", "--die-with-parent", "--clearenv",
        "--ro-bind", "/usr", "/usr", "--symlink", "usr/lib", "/lib", "--symlink", "usr/lib64", "/lib64",
        "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp", "--chdir", "/tmp",
        "--ro-bind", str(args.agent.resolve(strict=True)), "/agent",
        "--ro-bind", str(args.xray.resolve(strict=True)), "/xray",
        "--ro-bind", str((args.agent.parent / "idrug-smart.dat").resolve(strict=True)), "/idrug-smart.dat",
        "--setenv", "XRAY_LOCATION_ASSET", "/",
        "--ro-bind", str(Path(__file__).resolve()), "/lab.py",
        "/usr/bin/python3", "-I", "-c", "import runpy; runpy.run_path('/lab.py')['run_lab']()",
    ], check=True, timeout=45)
