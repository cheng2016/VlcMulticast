#!/usr/bin/env python3
"""UDP multicast relay: recv 127.0.0.1:localPort -> send group:port via interface IP."""
from __future__ import annotations

import argparse
import socket
import sys
import time
from datetime import datetime
from pathlib import Path


def log(path: Path, level: str, message: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    line = f"{datetime.now().strftime('%Y-%m-%d %H:%M:%S.%f')[:-3]} {level:<5} {message}\n"
    with path.open("a", encoding="utf-8") as f:
        f.write(line)


def local_ipv4_addresses() -> list[str]:
    addrs: list[str] = []
    for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
        ip = info[4][0]
        if ip not in addrs:
            addrs.append(ip)
    # Also probe via UDP connect for primary address.
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        ip = s.getsockname()[0]
        s.close()
        if ip not in addrs:
            addrs.append(ip)
    except OSError:
        pass
    return addrs


def run(group: str, port: int, local_port: int, interface_ip: str, ttl: int, log_path: Path) -> None:
    known = set(local_ipv4_addresses())
    # On macOS getaddrinfo(hostname) may miss some NICs; also accept if interface_ip binds.
    if interface_ip not in known:
        try:
            probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            probe.bind((interface_ip, 0))
            probe.close()
        except OSError as ex:
            log(log_path, "ERROR", f"发送网卡 IP 不可用 requested={interface_ip} known={','.join(sorted(known))} error={ex}")
            raise SystemExit(f"发送网卡 IP 不可用：{interface_ip}") from ex

    rx = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    tx = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        rx.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        rx.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 16 * 1024 * 1024)
        rx.settimeout(1.0)
        rx.bind(("127.0.0.1", local_port))

        tx.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 16 * 1024 * 1024)
        tx.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, ttl)
        tx.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(interface_ip))
        # Prefer not looping multicast back to self unless needed.
        try:
            tx.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_LOOP, 1)
        except OSError:
            pass

        log(
            log_path,
            "INFO",
            f"socket-ready rx=127.0.0.1:{local_port} tx={group}:{port} iface={interface_ip} ttl={ttl}",
        )

        remote = (group, port)
        window_packets = window_bytes = window_errors = 0
        total_packets = total_bytes = total_errors = 0
        last_error = ""
        window_start = time.monotonic()

        while True:
            try:
                data, _ = rx.recvfrom(65535)
                window_packets += 1
                window_bytes += len(data)
                total_packets += 1
                total_bytes += len(data)
                try:
                    tx.sendto(data, remote)
                except OSError as ex:
                    window_errors += 1
                    total_errors += 1
                    last_error = str(ex)
            except socket.timeout:
                pass
            except OSError as ex:
                window_errors += 1
                total_errors += 1
                last_error = f"recv {ex}"

            elapsed = time.monotonic() - window_start
            if elapsed >= 5.0:
                mbps = window_bytes * 8.0 / elapsed / 1_000_000.0
                level = "WARN" if (window_errors > 0 or window_packets == 0) else "RATE"
                log(
                    log_path,
                    level,
                    (
                        f"group={group} window_s={elapsed:.1f} pkts={window_packets} bytes={window_bytes} "
                        f"mbps={mbps:.2f} send_errors={window_errors} total_pkts={total_packets} "
                        f"total_mb={total_bytes / 1_000_000.0:.1f} total_errors={total_errors} "
                        f"last_error={last_error}"
                    ),
                )
                window_packets = window_bytes = window_errors = 0
                window_start = time.monotonic()
    finally:
        rx.close()
        tx.close()


def main() -> None:
    p = argparse.ArgumentParser(description="VLC UDP multicast relay")
    p.add_argument("--group", required=True)
    p.add_argument("--port", type=int, required=True)
    p.add_argument("--local-port", type=int, required=True)
    p.add_argument("--interface-ip", required=True)
    p.add_argument("--ttl", type=int, default=1)
    p.add_argument("--log-path", default="")
    args = p.parse_args()

    if not args.group.startswith("239."):
        raise SystemExit("组地址无效。")
    if not (1 <= args.port <= 65535 and 1 <= args.local_port <= 65535 and 1 <= args.ttl <= 255):
        raise SystemExit("端口或 TTL 无效。")

    log_path = Path(args.log_path) if args.log_path else Path(__file__).resolve().parent / "logs" / f"relay-{args.local_port}.log"
    log(log_path, "INFO", f"start pid={os_getpid()} group={args.group} port={args.port} local={args.local_port} iface={args.interface_ip} ttl={args.ttl}")
    try:
        run(args.group, args.port, args.local_port, args.interface_ip, args.ttl, log_path)
    except Exception as ex:  # noqa: BLE001
        log(log_path, "ERROR", f"fatal: {type(ex).__name__} {ex}")
        raise


def os_getpid() -> int:
    import os

    return os.getpid()


if __name__ == "__main__":
    main()
