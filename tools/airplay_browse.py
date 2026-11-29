#!/usr/bin/env python3
"""Lists AirPlay receivers on the LAN (_airplay._tcp and _raop._tcp) with their TXT
records, as an iPhone's AirPlay picker would discover them.

  python tools/airplay_browse.py            # browse for 5 s
  python tools/airplay_browse.py -t 10 --name iBox

Needs `python -m pip install --user zeroconf`. Run it from Windows itself: mDNS
does not cross into WSL2 / Docker Desktop networks.
"""
import argparse
import time

from zeroconf import ServiceBrowser, ServiceListener, Zeroconf

TYPES = ["_airplay._tcp.local.", "_raop._tcp.local."]


class Collector(ServiceListener):
    def __init__(self):
        self.found = {}

    def add_service(self, zc, type_, name):
        info = zc.get_service_info(type_, name, timeout=3000)
        self.found[(type_, name)] = info

    def update_service(self, zc, type_, name):
        self.add_service(zc, type_, name)

    def remove_service(self, zc, type_, name):
        pass


def features_bits(value):
    parts = value.split(",")
    try:
        low = int(parts[0], 16)
        high = int(parts[1], 16) if len(parts) > 1 else 0
    except ValueError:
        return value
    f = low | (high << 32)
    return f"0x{f:X} bits " + ",".join(str(b) for b in range(64) if f >> b & 1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-t", "--time", type=float, default=5.0, help="seconds to listen")
    ap.add_argument("--name", help="only show instances whose name contains this")
    args = ap.parse_args()

    zc = Zeroconf()
    col = Collector()
    browsers = [ServiceBrowser(zc, t, col) for t in TYPES]
    time.sleep(args.time)
    for b in browsers:
        b.cancel()

    shown = 0
    for (type_, name), info in sorted(col.found.items()):
        if args.name and args.name.lower() not in name.lower():
            continue
        shown += 1
        print(f"== {name}")
        if not info:
            print("   (could not resolve)")
            continue
        addrs = ", ".join(info.parsed_addresses())
        print(f"   host {info.server}  addresses {addrs}  port {info.port}")
        for k, v in info.properties.items():
            key = k.decode("utf-8", "replace")
            val = v.decode("utf-8", "replace") if v is not None else ""
            extra = f"   ({features_bits(val)})" if key in ("features", "ft") else ""
            print(f"   {key}={val}{extra}")
    zc.close()
    if not shown:
        print("no AirPlay receiver found")
    return 0 if shown else 1


if __name__ == "__main__":
    raise SystemExit(main())
