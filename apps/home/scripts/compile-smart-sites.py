"""Compile canonical DNS suffixes into the Xray ext:idrug-smart.dat:blocked asset."""

import argparse
import re
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
LABEL = re.compile(rb"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")


def varint(value):
    encoded = bytearray()
    while value >= 128:
        encoded.append((value & 127) | 128)
        value >>= 7
    encoded.append(value)
    return encoded


def append_field(message, number, value):
    # All strings and nested messages in this schema have wire type 2.
    message.append((number << 3) | 2)
    message.extend(varint(len(value)))
    message.extend(value)


def compile_sites(source, output):
    # Xray common/geodata/geodat.proto: GeoSiteList.entry[0] is a GeoSite.
    # Put code first so Xray can find the category before reading its body.
    site = bytearray()
    append_field(site, 1, b"BLOCKED")
    previous = b""
    count = 0
    with source.open("rb") as lines:
        for count, line in enumerate(lines, 1):
            name = line.removesuffix(b"\n")
            labels = name.split(b".")
            if (
                len(name) > 253
                or len(labels) < 2
                or labels[-1].isdigit()
                or not all(LABEL.fullmatch(label) for label in labels)
            ):
                raise ValueError(f"{source}:{count}: expected a canonical ASCII domain")
            if name <= previous:
                raise ValueError(f"{source}:{count}: expected unique domains in ascending order")
            previous = name
            domain = bytearray(b"\x08\x02")  # Domain.type = Domain (2), including subdomains.
            append_field(domain, 2, name)
            append_field(site, 2, domain)
    if not count:
        raise ValueError(f"{source}: empty domain list")

    output.parent.mkdir(parents=True, exist_ok=True)
    with output.open("wb") as stream:
        stream.write(b"\x0a")  # GeoSiteList.entry = 1, wire type 2
        stream.write(varint(len(site)))
        stream.write(site)
    return count


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=ROOT / "internal/policy/blocked.txt")
    parser.add_argument("--output", type=Path, default=ROOT / "build/idrug-smart.dat")
    args = parser.parse_args()
    try:
        count = compile_sites(args.source, args.output)
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")
    print(f"{args.output}: {count} domains in BLOCKED")
