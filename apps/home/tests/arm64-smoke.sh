#!/bin/sh
# Linux, Bubblewrap, Python 3, qemu-user-static. No binfmt or sudo required.
# Only the agent runs under AArch64 emulation. This is not a router VM.
set -eu
if [ "$#" -ne 2 ]; then
    echo "Usage: $0 /path/to/qemu-aarch64-static /path/to/idrug-home-arm64" >&2
    exit 2
fi
exec timeout 30 bwrap --unshare-all --unshare-net --die-with-parent --clearenv \
    --ro-bind /usr /usr --symlink usr/lib /lib --symlink usr/lib64 /lib64 \
    --dev /dev --proc /proc --tmpfs /tmp --chdir /tmp \
    --ro-bind "$(realpath "$1")" /qemu --ro-bind "$(realpath "$2")" /agent \
    /usr/bin/python3 -I - <<'PY'
import http.client
import ipaddress
import json
import socket
import subprocess
import time
from pathlib import Path

assert [name for _, name in socket.if_nameindex()] == ["lo"]
with open("/agent", "rb") as binary:
    header = binary.read(20)
assert header[:6] == b"\x7fELF\x02\x01" and int.from_bytes(header[18:20], "little") == 183
subprocess.run(["/qemu", "--version"], check=True)

leases = Path("/tmp/dhcp.leases")
leases.write_text("0 02:00:00:00:aa:11 192.168.3.8 TV *\n1 02:00:00:00:aa:22 192.168.3.9 Old *\n")
device = "02:00:00:00:AA:11"


def request(path, method="GET", body=None):
    conn = http.client.HTTPConnection("127.0.0.1", 9078, timeout=4)
    try:
        data = json.dumps(body) if body is not None else None
        headers = {"Content-Type": "application/json"} if data else {}
        conn.request(method, "/api/v1/" + path if path else "/", data, headers)
        res = conn.getresponse()
        payload = res.read()
        assert res.status == 200, (path, res.status, payload)
        if path == "smart-sites.txt":
            return payload.decode("ascii").splitlines()
        return json.loads(payload) if path else payload
    finally:
        conn.close()


cmd = ["/qemu", "-cpu", "cortex-a53", "/agent", "-iface", "lo", "-leases", str(leases)]
with subprocess.Popen(cmd) as child:
    try:
        for _ in range(100):
            if child.poll() is not None:
                raise RuntimeError(f"agent exited with {child.returncode}")
            try:
                assert b"iDrug Home" in request("")
                break
            except ConnectionRefusedError:
                time.sleep(0.05)
        else:
            raise TimeoutError("agent did not start")

        first = request("snapshot")
        assert first["demo"] is False and first["iface"] == "lo"
        assert [(c["mac"], c["ip"]) for c in first["clients"]] == [(device, "192.168.3.8")]
        plan = request("plan")
        assert plan["version"] == 1 and plan["config"]["default"] == "smart"
        builtin = next(p["profile"] for p in request("presets?builtin=1")["presets"] if p["id"] == "smart")
        assert plan["config"]["smart"] == builtin and builtin["name"] == "iDrug Smart"
        probe = {"version": 1, "device": device, "domain": "cdn.media.test"}
        assert request("resolve", "POST", probe) == {"route": "direct", "source": "smart-default"}
        assert request("resolve", "POST", dict(probe, domain="youtube.com")) == {
            "route": "vpn", "source": "smart-service", "service": "youtube", "domain": "youtube.com"}

        plan["config"]["rules"].append({"device": device, "domain": "media.test", "route": "vpn"})
        plan = request("plan", "PUT", plan)
        assert plan["version"] == 2
        probe["version"] = 2
        assert request("resolve", "POST", probe)["route"] == "vpn"
        preview = request("xray-preview")
        assert preview["version"] == 2
        external = "ext:idrug-smart.dat:blocked"
        for pattern in ("domain:media.test", "domain:youtube.com", external):
            matching = [r["outboundTag"] for r in preview["rules"] if pattern in r.get("domain", [])]
            assert matching == ["idrug-vpn"], (pattern, matching)
        default = preview["rules"][-1]
        # Built-in Smart routes remaining global destinations through iDrug.
        # Reserved .test and Russian hosts go straight through the preceding
        # rules. Xray requires separate domain and IP matches (logical OR).
        assert "domain" not in default and "ip" not in default and default["outboundTag"] == "idrug-vpn"
        domestic, local_ips = preview["rules"][-3:-1]
        assert domestic["outboundTag"] == local_ips["outboundTag"] == "direct"
        assert {"domain:ru", "domain:test"} <= set(domestic["domain"]) and "ip" not in domestic
        assert "domain" not in local_ips
        assert any(ipaddress.ip_address("192.168.53.11") in ipaddress.ip_network(v) for v in local_ips["ip"])
        for rule in preview["rules"]:
            assert rule["sourceIP"] == ["192.168.3.8"] and rule["inboundTag"] == ["idrug-lan"]
        last = request("snapshot")
        for counter in ("rxBytes", "txBytes"):
            assert last[counter] > first[counter], counter
            print(f"{counter}: {first[counter]} -> {last[counter]}")
        print("PASS: Cortex-A53, UI, 1 active lease, iDrug Smart, plan 1 -> 2, direct -> vpn, Xray preview")

        catalog = request("services")
        assert isinstance(catalog, list) and len({s["id"] for s in catalog}) == len(catalog)
        youtube = next(s for s in catalog if s["id"] == "youtube")
        assert youtube["name"] and {"youtube.com", "googlevideo.com", "youtu.be"} <= set(youtube["domains"])
        services = [{"device": "*", "service": "youtube", "route": "block"}]
        plan["config"]["services"] = services
        plan["config"]["rules"].append({"device": device, "domain": "youtube.com", "route": "direct"})
        plan = request("plan", "PUT", plan)
        assert plan["version"] == 3 and request("plan")["config"]["services"] == services
        preview = request("xray-preview")
        assert preview["version"] == 3
        # The first matching Xray rule must agree with the resolver, including
        # grouped domains and the device-specific override of the global list.
        sites = request("smart-sites.txt")
        assert len(sites) == next(s["count"] for s in catalog if s["id"] == "blocked")
        sample = "cdn." + next(domain for domain in sites if len(domain) < 180)
        sites = set(sites)
        checks = {domain: "block" for domain in youtube["domains"]}
        checks.update({"cdn.googlevideo.com": "block", "youtube.com": "direct", "www.youtube.com": "direct",
                       "notyoutube.com": "vpn", "cdn.media.test": "vpn", sample: "vpn",
                       "home.example.test": "direct", "cdn.example.ru": "direct",
                       "unlisted-website.example.org": "vpn"})
        for host, expected in checks.items():
            probe.update(version=3, domain=host)
            decision = request("resolve", "POST", probe)
            assert decision["route"] == expected, (host, decision)
            tag = None
            for rule in preview["rules"]:
                assert rule["sourceIP"] == ["192.168.3.8"] and rule["inboundTag"] == ["idrug-lan"]
                # This lookup has no resolved IP. An address-only rule
                # cannot be treated as an unconditional default.
                if "ip" in rule:
                    continue
                domains = rule.get("domain", [])
                if domains == [external]:
                    labels = host.split(".")
                    matches = any(".".join(labels[i:]) in sites for i in range(len(labels)))
                else:
                    assert all(d.startswith(("domain:", "full:")) for d in domains)
                    matches = not domains or any(
                        host == d[5:] if d.startswith("full:") else host == d[7:] or host.endswith("." + d[7:])
                        for d in domains
                    )
                if matches:
                    tag = rule["outboundTag"]
                    break
            assert tag == {"vpn": "idrug-vpn", "direct": "direct", "block": "block"}[expected], (host, tag)
        print(f"PASS: {len(catalog)} services, YouTube and device exception, {len(checks)} resolver/preview checks")
    finally:
        if child.poll() is None:
            child.terminate()
PY
