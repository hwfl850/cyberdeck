"""CYBERDECK netwatch — live uplink monitor TUI (latency, throughput, connections, hex stream)."""

from __future__ import annotations

import os
import random
import re
import shutil
import signal
import subprocess
import sys
import time
from collections import deque

C, P, G, Y, D, W, RED, R = ("\x1b[96m", "\x1b[95m", "\x1b[92m", "\x1b[93m",
                            "\x1b[90m", "\x1b[1;97m", "\x1b[91m", "\x1b[0m")
BLOCKS = " ▁▂▃▄▅▆▇█"
TARGET = "1.1.1.1"


def run(cmd: list[str]) -> str:
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=2).stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def ping_ms() -> float | None:
    m = re.search(r"time=([\d.]+)", run(["/sbin/ping", "-c", "1", "-t", "1", TARGET]))
    return float(m.group(1)) if m else None


def counters() -> tuple[int, int]:
    rx = tx = 0
    seen: set[str] = set()
    for line in run(["/usr/sbin/netstat", "-ibn"]).splitlines()[1:]:
        c = line.split()
        if len(c) >= 10 and c[0].startswith("en") and "<Link" in c[2] and c[0] not in seen:
            seen.add(c[0])
            rx, tx = rx + int(c[6]), tx + int(c[9])
    return rx, tx


def conn_count() -> tuple[int, int]:
    out = run(["/usr/sbin/netstat", "-an", "-p", "tcp"])
    return out.count("ESTABLISHED"), out.count("LISTEN")


def spark(values: deque[float], width: int, color: str) -> str:
    vals = list(values)[-width:]
    if not vals:
        return ""
    top = max(vals) or 1
    return color + "".join(BLOCKS[min(8, int(v / top * 8))] for v in vals) + R


def human(b: float) -> str:
    for unit in ("B", "K", "M", "G"):
        if b < 1024:
            return f"{b:6.1f}{unit}"
        b /= 1024
    return f"{b:6.1f}T"


def main() -> None:
    signal.signal(signal.SIGINT, lambda *_: (sys.stdout.write("\x1b[?25h\x1b[0m\n"), sys.exit(0)))
    sys.stdout.write("\x1b[?25l\x1b[2J")
    lat: deque[float] = deque(maxlen=200)
    down: deque[float] = deque(maxlen=200)
    up: deque[float] = deque(maxlen=200)
    hexlog: deque[str] = deque(maxlen=60)
    prev, prev_t = counters(), time.time()
    tick = 0
    est = lis = 0
    while True:
        cols, rows = shutil.get_terminal_size((60, 20))
        width = max(10, cols - 14)
        ms = ping_ms()
        lat.append(ms or 0.0)
        cur, now = counters(), time.time()
        dt = max(0.01, now - prev_t)
        down.append(max(0, (cur[0] - prev[0]) / dt))
        up.append(max(0, (cur[1] - prev[1]) / dt))
        prev, prev_t = cur, now
        if tick % 3 == 0:
            est, lis = conn_count()
        for _ in range(2):
            hexlog.append(" ".join(f"{random.getrandbits(8):02x}" for _ in range(max(4, (cols - 12) // 3))))
        tick += 1

        status = f"{G}● LINK UP{R}" if ms is not None else f"{RED}● LINK DOWN{R}"
        lat_s = f"{ms:6.1f}ms" if ms is not None else "  ----  "
        out = ["\x1b[H",
               f"{P}▌{W} NETWATCH {D}{'// uplink monitor   ' if cols >= 46 else ''}{status}{R}\x1b[K",
               f"{D}{'─' * cols}{R}\x1b[K",
               f" {C}PING {TARGET:<9}{W}{lat_s}{R}\x1b[K",
               f"   {spark(lat, width, C)}\x1b[K",
               f" {G}▼ DOWN  {W}{human(down[-1])}/s{R}\x1b[K",
               f"   {spark(down, width, G)}\x1b[K",
               f" {P}▲ UP    {W}{human(up[-1])}/s{R}\x1b[K",
               f"   {spark(up, width, P)}\x1b[K",
               f" {Y}TCP {W}{est:>4}{D} {'established' if cols >= 38 else 'est'}  {W}{lis:>3}{D} {'listening' if cols >= 38 else 'lis'}{R}\x1b[K",
               f"{D}{'─' * cols}{R}\x1b[K"]
        remaining = max(0, rows - len(out) - 1)
        for line in list(hexlog)[-remaining:] if remaining else []:
            tag = random.choice((f"{G}RX{R}", f"{P}TX{R}", f"{C}<>{R}"))
            out.append(f" {tag} {D}{line[: cols - 6]}{R}\x1b[K")
        sys.stdout.write("\n".join(out) + "\x1b[J")
        sys.stdout.flush()
        time.sleep(max(0.0, 1.0 - (time.time() - now)))


if __name__ == "__main__":
    os.environ.setdefault("TERM", "xterm-256color")
    main()
