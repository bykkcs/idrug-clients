"""Reproduce the domestic Smart rules from pinned iDrug incy-direct Xray assets."""

import argparse
import hashlib
import ipaddress as ip
import re
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
# https://idrug.pw/api/v1/routing/incy-direct/{geosite,geoip}.dat
PINS = {
    "geosite.dat": "7f09a7c5b972bfe6352487e8248a59a7012b7cb1b9efdd90d9ac17a3d22de782",
    "geoip.dat": "a023413e96282c2064738566f5bbafcf085210cf393137b3383c16ed8f0e13e3",
}
LABEL = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")


def varint(data, pos):
    value = 0
    for shift in range(0, 64, 7):
        if pos >= len(data):
            break
        byte = data[pos]
        pos += 1
        value |= (byte & 127) << shift
        if byte < 128:
            return value, pos
    raise ValueError("Invalid protobuf varint")


def fields(data):
    pos = 0
    while pos < len(data):
        tag, pos = varint(data, pos)
        value, pos = varint(data, pos)
        if tag & 7 == 2:
            end = pos + value
            if end > len(data):
                raise ValueError("Truncated protobuf field")
            value = data[pos:end]
            pos = end
        elif tag & 7:
            raise ValueError("Unexpected protobuf wire type")
        yield tag >> 3, value


def categories(directory, name):
    data = (directory / name).read_bytes()
    if hashlib.sha256(data).hexdigest() != PINS[name]:
        raise ValueError(f"{name}: unexpected SHA-256")
    for number, group in fields(data):
        if number != 1:
            raise ValueError("Expected Xray GeoIPList or GeoSiteList")
        entries = fields(group)
        key, code = next(entries)
        if key != 1:
            raise ValueError("Expected country_code")
        yield code.decode("ascii").lower(), (dict(fields(v)) for n, v in entries if n == 2)


def domains(directory):
    suffixes = {"ru", "su", "xn--p1ai", "2ip.ru", "2ip.io"}
    exact = set()
    for name, entries in categories(directory, "geosite.dat"):
        if name not in ("private", "ru-direct"):
            continue
        for record in entries:
            kind, value = record[1], record[2].decode("ascii")
            # This private regexp covers only unqualified local names.
            if name == "private" and kind == 1 and value == "^[a-z]([a-z0-9-]{0,61}[a-z0-9])?$":
                continue
            if kind not in (2, 3) or len(value) > 253 or not all(LABEL.fullmatch(s) for s in value.split(".")):
                raise ValueError(f"Unexpected {name} domain")
            (suffixes if kind == 2 else exact).add(value)
    return sorted(suffixes), sorted(exact)


def v4(entries):
    for record in entries:
        net = ip.ip_network((record[1], record.get(2, 0)), strict=False)
        if net.version == 4:
            yield net
        elif net.prefixlen >= 96 and net.network_address.ipv4_mapped is not None:
            yield ip.IPv4Network((net.network_address.ipv4_mapped, net.prefixlen - 96))


def ipv4(directory):
    # Sweep range endpoints once instead of a quadratic per-CIDR subtraction.
    # A country match wins even for blocked IPs. Other direct ranges lose to proxy.
    order = ("ru-country", "ru-proxy", "ru-direct", "private")
    events = []
    for name, entries in categories(directory, "geoip.dat"):
        group = order.index(name)
        for network in ip.collapse_addresses(v4(entries)):
            events.append((int(network.network_address), group, 1))
            events.append((int(network.broadcast_address) + 1, group, -1))
    active = [0] * len(order)
    start = None
    result = []
    for point, group, delta in sorted(events):
        active[group] += delta
        country, proxy, direct, private = active
        if country or (not proxy and (direct or private)):
            if start is None:
                start = point
        elif start is not None:
            if point > start:
                result.extend(ip.summarize_address_range(ip.IPv4Address(start), ip.IPv4Address(point - 1)))
            start = None
    return [str(net) for net in ip.collapse_addresses(result)]


def compile_assets(source, output, check):
    suffixes, exact = domains(source)
    for name, lines in (("suffixes", suffixes), ("exact", exact), ("ipv4", ipv4(source))):
        target = output / f"geo_{name}.txt"
        if not lines:
            raise ValueError(f"Empty {name}")
        blob = ("\n".join(lines) + "\n").encode("ascii")
        if check:
            if target.read_bytes() != blob:
                raise ValueError(f"{target}: stale data")
        else:
            target.write_bytes(blob)
        print(f"{target.name}: {len(lines)} entries, {len(blob)} bytes")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=ROOT / "build/smart")
    parser.add_argument("--output", type=Path, default=ROOT / "internal/policy")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    try:
        compile_assets(args.source, args.output, args.check)
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")
