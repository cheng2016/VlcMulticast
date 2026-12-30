#!/usr/bin/env python3
"""Join a multicast group on a specific interface and count packets for N seconds."""
from __future__ import annotations

import argparse
import socket
import struct
import time


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--group", default="239.10.10.2")
    p.add_argument("--port", type=int, default=5000)
    p.add_argument("--interface-ip", required=True)
    p.add_argument("--seconds", type=int, default=8)
    args = p.parse_args()

    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
    except (AttributeError, OSError):
        pass
    s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 16 * 1024 * 1024)
    s.settimeout(1.0)
    s.bind(("", args.port))
    mreq = struct.pack("4s4s", socket.inet_aton(args.group), socket.inet_aton(args.interface_ip))
    s.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, mreq)

    pkts = bytes_ = timeouts = 0
    start = time.monotonic()
    while time.monotonic() - start < args.seconds:
        try:
            data, _ = s.recvfrom(65535)
            pkts += 1
            bytes_ += len(data)
        except socket.timeout:
            timeouts += 1
    s.close()
    sec = time.monotonic() - start
    mbps = bytes_ * 8.0 / sec / 1_000_000.0 if sec > 0 else 0.0
    print(
        f"iface={args.interface_ip} group={args.group}:{args.port} "
        f"sec={sec:.1f} pkts={pkts} bytes={bytes_} mbps={mbps:.2f} timeouts={timeouts}"
    )


if __name__ == "__main__":
    main()
