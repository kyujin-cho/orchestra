#!/usr/bin/env python3
"""Regenerate synthetic-diagnostics.jsonl, the fixture for test_analyze_memory.py.

A made-up 25 h export in the app's format (Library/Shared/MemoryDiagnostics.swift):
samples every 5 minutes at ~33 MiB with a 41 MiB netmap-update spike, one
extension restart after an app upgrade, and two Wi-Fi/cellular handoffs with
1 s samples and handoff probe results. It passes the ADR 0001 gate.
"""

import json
import os
import random

MIB = 1024 * 1024
START = 1_796_000_000_000  # 2026-11-30T00:53:20Z, arbitrary
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "synthetic-diagnostics.jsonl")


def endpoints(nb=True, ts=True, wg=True):
    return [
        {"tag": "nb", "type": "netbird", "state": "Connected", "connected": nb, "detail": "mgmt=%s signal=%s relays=1/1 peers=3/4 relayed=0" % (("up", "up") if nb else ("down", "down"))},
        {"tag": "ts", "type": "tailscale", "state": "Running", "connected": ts},
        {"tag": "wg", "type": "wireguard", "state": "Up", "connected": wg, "detail": "peers=1 handshake=%ds" % (20 if wg else 200)},
    ]


def sample(t, footprint, pid, rng, fast=False, eps=None, gc=0):
    record = {
        "v": 1, "kind": "sample", "t": t, "pid": pid,
        "footprint": footprint, "peakFootprint": footprint, "available": 50 * MIB - footprint,
        "heapInUse": footprint - 14 * MIB + rng.randint(0, MIB), "heapLive": 12 * MIB, "heapGoal": 24 * MIB,
        "goTotal": footprint - 6 * MIB, "stacks": 2 * MIB, "gcCycles": gc,
        "memoryLimit": 40 * MIB, "gcPercent": 50, "goroutines": 300 + rng.randint(0, 40),
        "endpoints": eps if eps is not None else endpoints(),
    }
    if fast:
        record["fast"] = True
    return record


def event(t, name, pid, **extra):
    record = {"v": 1, "kind": "event", "t": t, "pid": pid, "event": name}
    record.update(extra)
    return record


def main():
    rng = random.Random(22)
    records = [{"v": 1, "kind": "meta", "t": START + 25 * 3600 * 1000 + 60_000, "device": "iPhone14,5", "os": "iOS 26.1", "app": "1.15.0 (1)"}]
    pid, gc, peak = 501, 0, 0
    records.append(event(START, "start", pid, detail="recording on, app 1.15.0 (1)"))
    handoffs = {6 * 12: "en0 -> pdp_ip0", 6 * 12 + 2: "pdp_ip0 -> en0"}
    t = START
    for index in range(25 * 12 + 1):
        t = START + index * 300_000
        if index == 150:
            # Extension restarted after an app upgrade (not a jetsam).
            pid = 777
            records.append(event(t - 1000, "unclean_exit", pid, suspect="upgrade", lastT=t - 290_000, lastFootprint=33 * MIB, lastPeakFootprint=36 * MIB, lastAvailable=17 * MIB, detail="previous pid 501"))
            records.append(event(t - 900, "start", pid, detail="recording on, app 1.15.1 (2)"))
        footprint = int(33 * MIB + rng.gauss(0, 0.6 * MIB))
        if index == 100:
            footprint = 41 * MIB  # netmap update + concurrent transfers
        gc += rng.randint(8, 14)
        peak = max(peak, footprint)
        records.append(sample(t, footprint, pid, rng, gc=gc))
        if index in handoffs:
            path_t = t + 30_000
            records.append(event(path_t, "path", pid, detail="satisfied " + handoffs[index]))
            outage = 9 if index == 6 * 12 else 14
            for second in range(60):
                st = path_t + 1000 + second * 1000
                down = second < outage
                records.append(sample(st, int(34 * MIB + rng.gauss(0, 0.3 * MIB)), pid, rng, fast=True, eps=endpoints(nb=not down, ts=second >= 3, wg=True), gc=gc))
                for target in ("nb", "ts", "wg"):
                    ok = not ((target == "nb" and down) or (target == "ts" and second < 3) or (target == "wg" and second < 2))
                    records.append({"v": 1, "kind": "probe", "t": st + 300, "pid": 900, "target": target, "ok": ok, "ms": 40 if ok else 2000, **({} if ok else {"error": "URLError -1001"})})
    records.append(event(t + 1000, "stop", pid, detail="userInitiated"))
    records.sort(key=lambda record: record["t"])
    with open(OUT, "w", encoding="utf-8") as handle:
        for record in records:
            handle.write(json.dumps(record, sort_keys=True, separators=(",", ":")) + "\n")


if __name__ == "__main__":
    main()
