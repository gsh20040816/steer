#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Build the offline IP registration index from an NRO delegated statistics report.

Source: https://ftp.ripe.net/pub/stats/ripencc/nro-stats/latest/nro-delegated-stats
Only the allocation ranges and country codes are retained. No ASNs or holder IDs.
"""
import gzip
import ipaddress
from pathlib import Path
import re
import sys


def generate(report: Path) -> bytes:
    ranges = []
    with report.open(encoding="utf-8") as stream:
        header = next(stream).strip().split("|")
        if header[:2] != ["2", "nro"] or not re.fullmatch(r"[0-9]{8}", header[2]):
            raise ValueError("expected an NRO extended allocation report")
        rows = 0
        for line in stream:
            fields = line.strip().split("|")
            if not fields[0] or line.startswith("#") or fields[-1] == "summary":
                continue
            rows += 1
            _, country, kind, start, value, _, status = fields[:7]
            if kind not in ("ipv4", "ipv6") or status not in ("allocated", "assigned"):
                continue
            if not re.fullmatch("[A-Z]{2}", country) or country in ("ZZ", "EU", "AP"):
                continue
            if kind == "ipv4":
                # IPv4 sizes are counts, not necessarily powers of two.
                first = ipaddress.IPv6Address("::ffff:" + str(ipaddress.IPv4Address(start)))
                last = first + int(value) - 1
                if not last.ipv4_mapped or first > last:
                    raise ValueError("invalid IPv4 allocation")
            else:
                block = ipaddress.IPv6Network((start, int(value)))
                first, last = block.network_address, block.broadcast_address
            ranges.append((first.packed, last.packed, country.encode("ascii")))
        if rows != int(header[3]) or not ranges:
            raise ValueError("incomplete allocation report")

    # Fixed-width sorted records allow binary search without a second index.
    data = bytearray(header[2], "ascii")
    for first, last, country in sorted(ranges):
        if len(data) > 8:
            prev = bytes(data[-18:-2])
            if first <= prev:
                raise ValueError("overlapping NRO allocations")
            if country == data[-2:] and int.from_bytes(prev, "big") + 1 == int.from_bytes(first, "big"):
                data[-18:-2] = last
                continue
        data.extend(first + last + country)
    return gzip.compress(bytes(data), compresslevel=9, mtime=0)


if __name__ == "__main__":
    output = Path(__file__).resolve().parents[2] / "go/internal/necore/ip-registration.gz"
    output.write_bytes(generate(Path(sys.argv[1])))
