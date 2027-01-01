"""Audit the local release snapshot against iDrug's published rules and compact GeoSite."""
import argparse
import hashlib
import json
from pathlib import Path
import runpy

ROOT = Path(__file__).resolve().parents[1]
fields = runpy.run_path(str(ROOT / "tests/smart-sites.py"))["fields"]


def suffixes(name):
    yield name
    while "." in name:
        name = name.split(".", 1)[1]
        yield name


def verified(path, digest):
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f"{path.name} differs from the release manifest")
    return data


def verify(rules, geosite):
    release = json.loads((ROOT / "docs/smart-snapshot.json").read_text())
    payload = json.loads(verified(rules, release["sha256"]))
    assert payload["version"] == release["version"]
    proxy = set(payload["proxyCurrent"]["domainSuffixes"])
    assert len(proxy) == release["suffixes"]
    direct = {"2ip.ru", "2ip.io"}
    exact = set()
    for _, body in fields(verified(geosite, release["directSHA256"])):
        site = fields(body)
        if next(site)[1].lower() not in (b"ru-direct", b"private"):
            continue
        for number, entry in site:
            if number != 2:
                continue
            domain = dict(fields(entry))
            if domain[1] == 2:
                direct.add(domain[2].decode("ascii"))
            elif domain[1] == 3:
                exact.add(domain[2].decode("ascii"))

    # Exclude an entire ambiguous rule instead of sending a protected child to VPN.
    protected = {ancestor for host in direct | exact for ancestor in suffixes(host)}
    def excluded(host):
        return host in protected or not direct.isdisjoint(suffixes(host))

    selected = {host for host in proxy if not excluded(host)}
    catalog = json.loads((ROOT / "internal/policy/catalog.json").read_text())
    named = {d for s in catalog for d in s["domains"]}
    assert not any(excluded(host) for host in named)
    other = sorted(host for host in selected if named.isdisjoint(suffixes(host)))
    assert other == (ROOT / "internal/policy/blocked.txt").read_text().splitlines()
    assert len(proxy) - len(selected) == release["directExclusions"]
    assert len(selected) - len(other) == release["namedMatches"]
    assert len(other) == release["otherDomains"] == next(s["count"] for s in catalog if s["id"] == "blocked")
    assert len(named) == release["namedDomains"]
    assert len(catalog) == release["namedServices"] + 1
    sets = json.loads((ROOT / "presets.json").read_text())["presets"]
    smart = next(s["profile"] for s in sets if s["id"] == "smart")
    assert smart["services"]["blocked"] == "vpn"
    for service in catalog:
        if not proxy.isdisjoint(service["domains"]):
            assert smart["services"][service["id"]] == "vpn", service["name"]
    print(f"PASS {len(proxy)} suffixes, {len(selected)} selected, {len(other)} in external group")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("rules", type=Path)
    parser.add_argument("geosite", type=Path)
    args = parser.parse_args()
    verify(args.rules, args.geosite)
