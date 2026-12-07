#!/usr/bin/env python3
"""Summarize an orchestra diagnostics export into the ADR 0001 (D1) gate verdict.

Input: one or more JSONL files exported from the app (Tools > Debug > Memory
Diagnostics > Share Data). Each line is a record with "kind": "meta",
"sample", "event" or "probe" (see Library/Shared/MemoryDiagnostics.swift).

Gate (docs/design/adr/0001-design1-vs-design2.md, orchestra#22):
  * steady-state phys_footprint <= 38 MiB (pass), 38-40 MiB (marginal),
    > 40 MiB (fail). Steady state is the highest 15-minute rolling median
    of the footprint, after a warm-up after each extension start.
  * peak phys_footprint <= 43 MiB (the kernel's own peak is used when present).
  * zero per-process-limit jetsam kills over >= 24 h of data.
Handoff (08-test-plan.md M4): every overlay recovers within 30 s.

Exit status: 0 gate passed, 1 gate failed, 2 incomplete (not enough data to
decide), 3 bad input. Standard library only.

Examples:
  scripts/analyze-memory.py export.jsonl
  scripts/analyze-memory.py export.jsonl --since 2026-12-08T10:00 --until 2026-12-08T10:15 --min-hours 0
  scripts/analyze-memory.py export.jsonl --json report.json --csv samples.csv
"""

import argparse
import csv
import json
import statistics
import sys
from datetime import datetime, timezone

MIB = 1024 * 1024
STEADY_PASS = 38 * MIB
STEADY_FAIL = 40 * MIB
PEAK_LIMIT = 43 * MIB
NE_LIMIT = 50 * MIB
HANDOFF_LIMIT_S = 30.0
STEADY_WINDOW_MS = 15 * 60 * 1000
DISRUPTION_EVENTS = ("path", "wake")
# Recovery is attributed to a disruption only if the outage starts this soon
# after it.
ATTRIBUTION_MS = 30 * 1000


def mib(value):
    return "n/a" if value is None else "%.1f MiB" % (value / MIB)


def iso(ms):
    return datetime.fromtimestamp(ms / 1000, tz=timezone.utc).strftime("%Y-%m-%d %H:%M:%SZ")


def parse_time(value):
    if value is None:
        return None
    try:
        return int(float(value) * (1000 if float(value) < 1e11 else 1))
    except ValueError:
        pass
    parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if parsed.tzinfo is None:
        parsed = parsed.astimezone()
    return int(parsed.timestamp() * 1000)


def load(paths):
    records, seen, bad = [], set(), 0
    for path in paths:
        with open(path, encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if not line or line in seen:
                    continue
                seen.add(line)
                try:
                    record = json.loads(line)
                except json.JSONDecodeError:
                    bad += 1
                    continue
                if isinstance(record, dict) and "kind" in record and "t" in record:
                    records.append(record)
                else:
                    bad += 1
    records.sort(key=lambda record: record["t"])
    return records, bad


def percentile(values, fraction):
    if not values:
        return None
    ordered = sorted(values)
    index = min(len(ordered) - 1, max(0, int(round(fraction * (len(ordered) - 1)))))
    return ordered[index]


def steady_state(samples, starts, warmup_ms):
    """Highest median over any 15-minute window of post-warm-up samples. The
    1 s samples after a path change or wake are left out: they would weigh
    a one-minute stretch as much as hours of 10 s samples."""
    eligible = []
    for sample in samples:
        if sample.get("fast"):
            continue
        last_start = max((start for start in starts if start <= sample["t"]), default=None)
        if last_start is not None and sample["t"] - last_start < warmup_ms:
            continue
        eligible.append(sample)
    if not eligible:
        return None, None, 0
    worst, worst_at = None, None
    left = 0
    for right in range(len(eligible)):
        while eligible[right]["t"] - eligible[left]["t"] > STEADY_WINDOW_MS:
            left += 1
        if eligible[right]["t"] - eligible[0]["t"] < STEADY_WINDOW_MS * 0.9:
            continue
        window = [sample["footprint"] for sample in eligible[left : right + 1]]
        if len(window) < 3:
            continue
        median = statistics.median(window)
        if worst is None or median > worst:
            worst, worst_at = median, eligible[right]["t"]
    if worst is None:
        # Less than a full window of data: fall back to the overall median.
        worst = statistics.median(sample["footprint"] for sample in eligible)
        worst_at = eligible[-1]["t"]
    return worst, worst_at, len(eligible)


def endpoint_recoveries(samples, events):
    """For each path/wake event, how long until every endpoint reported
    connected again (from the 1 s samples that follow the event). Endpoints
    that were not connected just before the event are skipped: a WireGuard
    peer without keepalive or traffic has no fresh handshake to lose."""
    results = []
    disruptions = [event for event in events if event.get("event") in DISRUPTION_EVENTS]
    for index, event in enumerate(disruptions):
        start = event["t"]
        before = next((s for s in reversed(samples) if s["t"] < start and s.get("endpoints")), None)
        connected_before = {e["tag"] for e in (before or {}).get("endpoints", []) if e.get("connected")}
        end = disruptions[index + 1]["t"] if index + 1 < len(disruptions) else None
        window = [s for s in samples if s["t"] >= start and (end is None or s["t"] < end) and s.get("endpoints")]
        if not window:
            results.append({"t": start, "event": event.get("event"), "detail": event.get("detail"), "endpoints": {}, "note": "no samples after event"})
            continue
        per_endpoint = {}
        tags = sorted({endpoint["tag"] for s in window for endpoint in s["endpoints"]})
        for tag in tags:
            if before is not None and tag not in connected_before:
                continue
            went_down, recovered_at = False, None
            for s in window:
                state = next((e for e in s["endpoints"] if e["tag"] == tag), None)
                if state is None:
                    continue
                if not state.get("connected"):
                    went_down, recovered_at = True, None
                elif went_down and recovered_at is None:
                    recovered_at = s["t"]
            if not went_down:
                per_endpoint[tag] = 0.0
            elif recovered_at is None:
                per_endpoint[tag] = None
            else:
                per_endpoint[tag] = (recovered_at - start) / 1000
        results.append({"t": start, "event": event.get("event"), "detail": event.get("detail"), "endpoints": per_endpoint})
    return results


def probe_outages(probes, events):
    """Outages seen by the in-app handoff probe: from the first failed request
    while all targets were reachable until every target answered again."""
    outages = []
    status = {}
    outage_start, failed = None, set()
    targets = sorted({probe["target"] for probe in probes})
    disruptions = [event for event in events if event.get("event") in DISRUPTION_EVENTS + ("app_active",)]
    for probe in probes:
        status[probe["target"]] = probe.get("ok", False)
        if not probe.get("ok", False):
            failed.add(probe["target"])
            if outage_start is None:
                outage_start = probe["t"]
        elif outage_start is not None and all(status.get(target) for target in targets):
            cause = max((d for d in disruptions if outage_start - ATTRIBUTION_MS <= d["t"] <= outage_start), key=lambda d: d["t"], default=None)
            outages.append({
                "start": outage_start,
                "end": probe["t"],
                "seconds": (probe["t"] - outage_start) / 1000,
                "targets": sorted(failed),
                "cause": None if cause is None else cause.get("event"),
                "cause_detail": None if cause is None else cause.get("detail"),
            })
            outage_start, failed = None, set()
    open_outage = None
    if outage_start is not None:
        open_outage = {"start": outage_start, "targets": sorted(failed)}
    return outages, open_outage, targets


def analyze(records, args):
    since, until = parse_time(args.since), parse_time(args.until)
    meta = [record for record in records if record["kind"] == "meta"]
    records = [record for record in records if record["kind"] != "meta"]
    if since is not None:
        records = [record for record in records if record["t"] >= since]
    if until is not None:
        records = [record for record in records if record["t"] <= until]
    samples = [record for record in records if record["kind"] == "sample" and record.get("footprint")]
    events = [record for record in records if record["kind"] == "event"]
    probes = [record for record in records if record["kind"] == "probe" and "target" in record]
    report = {"meta": meta[-1] if meta else None, "samples": len(samples), "events": len(events), "probes": len(probes)}
    if not samples:
        report["error"] = "no samples in range"
        return report

    first, last = samples[0]["t"], samples[-1]["t"]
    hours = (last - first) / 3_600_000
    gaps = sorted(((b["t"] - a["t"]) / 1000 for a, b in zip(samples, samples[1:])), reverse=True)[:3]
    footprints = [sample["footprint"] for sample in samples]
    kernel_peak = max((sample.get("peakFootprint") or 0 for sample in samples), default=0)
    peak = max(max(footprints), kernel_peak)
    peak_sample = max(samples, key=lambda sample: sample["footprint"])
    limits = [sample["footprint"] + sample["available"] for sample in samples if sample.get("available")]
    available = [sample["available"] for sample in samples if sample.get("available")]
    starts = [event["t"] for event in events if event.get("event") == "start"]
    steady, steady_at, steady_n = steady_state(samples, starts, args.warmup * 60_000)

    unclean = [event for event in events if event.get("event") == "unclean_exit"]
    jetsam = [event for event in unclean if event.get("suspect") == "jetsam_memory"]
    unknown = [event for event in unclean if event.get("suspect") == "unknown"]
    crashes = [event for event in unclean if event.get("suspect") == "go_crash"]

    endpoint_stats = {}
    for sample in samples:
        for endpoint in sample.get("endpoints") or []:
            stats = endpoint_stats.setdefault(endpoint["tag"], {"type": endpoint.get("type"), "samples": 0, "connected": 0, "states": {}})
            stats["samples"] += 1
            stats["connected"] += 1 if endpoint.get("connected") else 0
            stats["states"][endpoint.get("state", "")] = stats["states"].get(endpoint.get("state", ""), 0) + 1

    recoveries = endpoint_recoveries(samples, events)
    outages, open_outage, probe_targets = probe_outages(probes, events)

    def last_value(key):
        values = [sample.get(key) for sample in samples if sample.get(key) is not None]
        return values[-1] if values else None

    report.update({
        "range": {"first": iso(first), "last": iso(last), "hours": round(hours, 2), "largest_gaps_s": gaps},
        "footprint": {
            "min": min(footprints), "median": statistics.median(footprints), "p95": percentile(footprints, 0.95),
            "max_sampled": max(footprints), "max_sampled_at": iso(peak_sample["t"]), "kernel_peak": kernel_peak or None,
            "peak": peak, "steady": steady, "steady_window_end": iso(steady_at) if steady_at else None, "steady_samples": steady_n,
        },
        "available": {"min": min(available) if available else None, "median": statistics.median(available) if available else None},
        "inferred_limit": statistics.median(limits) if limits else None,
        "go": {
            "gomemlimit": last_value("memoryLimit"), "gogc": last_value("gcPercent"),
            "heap_in_use_max": max((sample.get("heapInUse") or 0 for sample in samples), default=0),
            "go_total_max": max((sample.get("goTotal") or 0 for sample in samples), default=0),
            "goroutines_max": max((sample.get("goroutines") or 0 for sample in samples), default=0),
            "gc_cycles": (samples[-1].get("gcCycles") or 0) - (samples[0].get("gcCycles") or 0),
            "non_go_median": statistics.median([sample["footprint"] - sample["goTotal"] for sample in samples if sample.get("goTotal")]) if any(sample.get("goTotal") for sample in samples) else None,
        },
        "unclean_exits": [{"t": iso(event["t"]), "suspect": event.get("suspect"), "last_footprint": event.get("lastFootprint"), "last_peak": event.get("lastPeakFootprint"), "last_available": event.get("lastAvailable")} for event in unclean],
        "endpoints": endpoint_stats,
        "recoveries": recoveries,
        "probe": {"targets": probe_targets, "outages": outages, "open_outage": open_outage},
    })

    criteria = {}
    if steady is None:
        criteria["steady"] = ("incomplete", "no post-warm-up samples")
    elif steady <= STEADY_PASS:
        criteria["steady"] = ("pass", "%s <= 38 MiB" % mib(steady))
    elif steady <= STEADY_FAIL:
        criteria["steady"] = ("marginal", "%s is between 38 and 40 MiB (less than 24%% headroom)" % mib(steady))
    else:
        criteria["steady"] = ("fail", "%s > 40 MiB" % mib(steady))
    criteria["peak"] = ("pass", "%s <= 43 MiB" % mib(peak)) if peak <= PEAK_LIMIT else ("fail", "%s > 43 MiB" % mib(peak))
    if jetsam:
        criteria["jetsam"] = ("fail", "%d unclean exit(s) at the memory limit" % len(jetsam))
    elif hours < args.min_hours:
        criteria["jetsam"] = ("incomplete", "%.1f h of data, %.0f h needed" % (hours, args.min_hours))
    elif unknown:
        criteria["jetsam"] = ("incomplete", "%d unclean exit(s) of unknown cause: check JetsamEvent-*.ips for per-process-limit" % len(unknown))
    else:
        criteria["jetsam"] = ("pass", "no memory-limit exits in %.1f h (confirm no JetsamEvent-*.ips with per-process-limit)" % hours)
    slow = [outage for outage in outages if outage["seconds"] > HANDOFF_LIMIT_S]
    slow_endpoints = [(r, tag) for r in recoveries for tag, seconds in r["endpoints"].items() if seconds is None or seconds > HANDOFF_LIMIT_S]
    if not outages and not recoveries:
        criteria["handoff"] = ("incomplete", "no handoff data (no path/wake events or probe outages)")
    elif slow or slow_endpoints or open_outage:
        criteria["handoff"] = ("fail", "%d probe outage(s) and %d endpoint recovery(ies) over 30 s%s" % (len(slow), len(slow_endpoints), ", probe still failing at end" if open_outage else ""))
    else:
        criteria["handoff"] = ("pass", "%d probe outage(s) and %d path/wake event(s), all recovered within 30 s" % (len(outages), len(recoveries)))
    if report["inferred_limit"] and abs(report["inferred_limit"] - NE_LIMIT) > 2 * MIB:
        report["warning"] = "inferred process limit %s differs from the 50 MiB the gate assumes" % mib(report["inferred_limit"])

    gate = [criteria[name][0] for name in ("steady", "peak", "jetsam")]
    if "fail" in gate:
        verdict = "FAIL: move to Design 2 (Phase 5)"
    elif "incomplete" in gate:
        verdict = "INCOMPLETE"
    elif "marginal" in gate:
        verdict = "PASS (marginal steady state)"
    else:
        verdict = "PASS: stay on Design 1"
    report["criteria"] = {name: {"result": result, "detail": detail} for name, (result, detail) in criteria.items()}
    report["verdict"] = verdict
    return report


def print_report(report, out):
    meta = report.get("meta") or {}
    print("orchestra memory diagnostics", file=out)
    if meta:
        print("  device %s, %s, app %s" % (meta.get("device"), meta.get("os"), meta.get("app")), file=out)
    if "error" in report:
        print("  error: %s" % report["error"], file=out)
        return
    span = report["range"]
    print("  range %s .. %s (%.2f h), %d samples, %d events, %d probe results" % (span["first"], span["last"], span["hours"], report["samples"], report["events"], report["probes"]), file=out)
    print("  largest sample gaps: %s" % ", ".join("%.0f s" % gap for gap in span["largest_gaps_s"]), file=out)
    footprint = report["footprint"]
    print("\nphys_footprint", file=out)
    print("  min %s, median %s, p95 %s" % (mib(footprint["min"]), mib(footprint["median"]), mib(footprint["p95"])), file=out)
    print("  steady (max 15-min median after warm-up) %s, window ending %s" % (mib(footprint["steady"]), footprint["steady_window_end"]), file=out)
    print("  peak %s (sampled max %s at %s, kernel peak %s)" % (mib(footprint["peak"]), mib(footprint["max_sampled"]), footprint["max_sampled_at"], mib(footprint["kernel_peak"])), file=out)
    print("  available min %s, median %s; inferred limit %s" % (mib(report["available"]["min"]), mib(report["available"]["median"]), mib(report["inferred_limit"])), file=out)
    go = report["go"]
    print("\nGo runtime", file=out)
    print("  GOMEMLIMIT %s, GOGC %s, heap in use max %s, Go total max %s, non-Go median %s" % (mib(go["gomemlimit"]), go["gogc"], mib(go["heap_in_use_max"]), mib(go["go_total_max"]), mib(go["non_go_median"])), file=out)
    print("  %d GC cycles, goroutines max %d" % (go["gc_cycles"], go["goroutines_max"]), file=out)
    if report["endpoints"]:
        print("\nendpoints (share of samples connected)", file=out)
        for tag, stats in sorted(report["endpoints"].items()):
            states = ", ".join("%s %d" % item for item in sorted(stats["states"].items()))
            print("  %-8s %-10s %5.1f%%  (%s)" % (tag, stats["type"], 100 * stats["connected"] / stats["samples"], states), file=out)
    if report["unclean_exits"]:
        print("\nunclean exits", file=out)
        for event in report["unclean_exits"]:
            print("  %s suspect=%s last footprint %s, peak %s, available %s" % (event["t"], event["suspect"], mib(event["last_footprint"]), mib(event["last_peak"]), mib(event["last_available"])), file=out)
    if report["recoveries"]:
        print("\npath/wake events: seconds until each endpoint reported connected (0 = stayed connected)", file=out)
        for recovery in report["recoveries"]:
            parts = ", ".join("%s %s" % (tag, "never" if seconds is None else "%.0f" % seconds) for tag, seconds in sorted(recovery["endpoints"].items()))
            print("  %s %-5s %s  [%s]" % (iso(recovery["t"]), recovery["event"], parts or recovery.get("note", ""), (recovery.get("detail") or "")[:60]), file=out)
    probe = report["probe"]
    if probe["targets"]:
        print("\nhandoff probe (targets %s)" % ", ".join(probe["targets"]), file=out)
        for outage in probe["outages"]:
            print("  %s outage %.1f s, failed %s, after %s" % (iso(outage["start"]), outage["seconds"], ",".join(outage["targets"]), outage["cause"] or "no recorded event"), file=out)
        if probe["open_outage"]:
            print("  %s outage still open at end of data (%s)" % (iso(probe["open_outage"]["start"]), ",".join(probe["open_outage"]["targets"])), file=out)
        if not probe["outages"] and not probe["open_outage"]:
            print("  no outages", file=out)
    print("\ncriteria", file=out)
    for name, criterion in report["criteria"].items():
        print("  %-8s %-10s %s" % (name, criterion["result"].upper(), criterion["detail"]), file=out)
    if "warning" in report:
        print("\nwarning: %s" % report["warning"], file=out)
    print("\nADR 0001 memory gate: %s" % report["verdict"], file=out)


def write_csv(records, path):
    with open(path, "w", newline="", encoding="utf-8") as handle:
        writer = csv.writer(handle)
        writer.writerow(["time_utc", "footprint_mib", "peak_mib", "available_mib", "heap_in_use_mib", "go_total_mib", "gc_cycles", "goroutines", "endpoints"])
        for record in records:
            if record["kind"] != "sample":
                continue
            endpoints = " ".join("%s=%s%s" % (e["tag"], e.get("state", ""), "" if e.get("connected") else "(down)") for e in record.get("endpoints") or [])
            writer.writerow([
                iso(record["t"]),
                "%.2f" % ((record.get("footprint") or 0) / MIB),
                "%.2f" % ((record.get("peakFootprint") or 0) / MIB),
                "%.2f" % ((record.get("available") or 0) / MIB),
                "%.2f" % ((record.get("heapInUse") or 0) / MIB),
                "%.2f" % ((record.get("goTotal") or 0) / MIB),
                record.get("gcCycles", ""),
                record.get("goroutines", ""),
                endpoints,
            ])


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("files", nargs="+", help="exported JSONL file(s)")
    parser.add_argument("--since", help="ignore records before this time (ISO 8601, local time unless zoned, or Unix seconds)")
    parser.add_argument("--until", help="ignore records after this time")
    parser.add_argument("--warmup", type=float, default=5, help="minutes after each extension start excluded from the steady state (default 5)")
    parser.add_argument("--min-hours", type=float, default=24, help="hours of data the jetsam criterion needs (default 24; 0 for short checkpoints)")
    parser.add_argument("--json", metavar="PATH", help="also write the report as JSON")
    parser.add_argument("--csv", metavar="PATH", help="also write the samples as CSV")
    args = parser.parse_args(argv)
    try:
        records, bad = load(args.files)
    except OSError as error:
        print("error: %s" % error, file=sys.stderr)
        return 3
    if bad:
        print("warning: skipped %d unreadable line(s)" % bad, file=sys.stderr)
    report = analyze(records, args)
    print_report(report, sys.stdout)
    if args.json:
        with open(args.json, "w", encoding="utf-8") as handle:
            json.dump(report, handle, indent=2, default=str)
    if args.csv:
        write_csv(records, args.csv)
    if "error" in report:
        return 3
    if report["verdict"].startswith("FAIL"):
        return 1
    if report["verdict"] == "INCOMPLETE":
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
