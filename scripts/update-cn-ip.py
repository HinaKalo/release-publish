#!/usr/bin/env python3
"""Regenerates src/cn_ip.txt: the address ranges APNIC delegates to mainland
China, merged, which relhub uses to decide who gets the mainland mirror.

    python3 scripts/update-cn-ip.py
"""
import ipaddress
import pathlib
import urllib.request

URL = "https://ftp.apnic.net/stats/apnic/delegated-apnic-latest"
out = pathlib.Path(__file__).resolve().parent.parent / "src" / "cn_ip.txt"

v4, v6 = [], []
with urllib.request.urlopen(URL, timeout=120) as r:
    for raw in r.read().decode("utf-8", "ignore").splitlines():
        p = raw.strip().split("|")
        if len(p) < 7 or p[1] != "CN":
            continue
        if p[2] == "ipv4":
            start = int(ipaddress.IPv4Address(p[3]))
            v4.append((start, start + int(p[4]) - 1))
        elif p[2] == "ipv6":
            net = ipaddress.IPv6Network(p[3] + "/" + p[4])
            v6.append((int(net.network_address) >> 64, int(net.broadcast_address) >> 64))


def merge(ranges):
    ranges.sort()
    merged = []
    for a, b in ranges:
        if merged and a <= merged[-1][1] + 1:
            merged[-1] = (merged[-1][0], max(merged[-1][1], b))
        else:
            merged.append((a, b))
    return merged


v4, v6 = merge(v4), merge(v6)
with out.open("w", newline="\n") as f:
    f.write("# Mainland China address ranges (APNIC delegated-apnic-latest, CN), merged.\n")
    f.write("# IPv6 ranges are the upper 64 bits. Regenerate with scripts/update-cn-ip.py.\n")
    for a, b in v4:
        f.write("4 %08x %08x\n" % (a, b))
    for a, b in v6:
        f.write("6 %016x %016x\n" % (a, b))
print(f"{out}: {len(v4)} IPv4 and {len(v6)} IPv6 ranges")
