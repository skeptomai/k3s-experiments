#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["python-kasa", "tzdata"]
# ///
"""Sweep the LAN for Kasa smart devices via unicast probes.

Broadcast discovery (kasa.Discover.discover()) doesn't reliably cross
container bridge networking (NAT typically drops broadcast/multicast), so
this probes every host in the given subnet individually instead --
kasa.Discover.discover_single() is a plain unicast UDP request/response,
which routes fine through pelagos's bridge network the same way the
existing cluster-kasa-outlet.py already reaches 192.168.88.31.

Usage:
  kasa-discover.py [subnet]   # default: 192.168.88.0/24
"""

import asyncio
import ipaddress
import sys

from kasa import Discover


async def probe(ip: str):
    try:
        dev = await Discover.discover_single(ip, timeout=2)
        await dev.update()
        children = ""
        if dev.children:
            names = ", ".join(f"{c.alias!r}={'on' if c.is_on else 'off'}" for c in dev.children)
            children = f"  children: [{names}]"
        state = ""
        if hasattr(dev, "is_on"):
            state = "on" if dev.is_on else "off"
        return f"{ip:<16} {dev.alias!r:<30} {dev.model:<12} {state:<4}{children}"
    except Exception:
        return None


async def main():
    subnet = sys.argv[1] if len(sys.argv) > 1 else "192.168.88.0/24"
    net = ipaddress.ip_network(subnet, strict=False)
    print(f"Sweeping {subnet} ({net.num_addresses} addresses)...", file=sys.stderr)

    sem = asyncio.Semaphore(64)

    async def bounded_probe(ip):
        async with sem:
            return await probe(str(ip))

    results = await asyncio.gather(*(bounded_probe(ip) for ip in net.hosts()))
    found = [r for r in results if r]

    if not found:
        print("No Kasa devices found.")
        return

    print(f"{'IP':<16} {'Alias':<30} {'Model':<12} {'State'}")
    print("-" * 90)
    for line in found:
        print(line)


asyncio.run(main())
