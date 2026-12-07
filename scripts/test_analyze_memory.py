#!/usr/bin/env python3
"""Tests for analyze-memory.py against the synthetic fixture.

Run: python3 -m unittest discover -s scripts -p 'test_*.py'
"""

import argparse
import contextlib
import copy
import importlib.util
import io
import os
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = importlib.util.spec_from_file_location("analyze_memory", os.path.join(HERE, "analyze-memory.py"))
analyze_memory = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(analyze_memory)
FIXTURE = os.path.join(HERE, "testdata", "synthetic-diagnostics.jsonl")
MIB = analyze_memory.MIB


def options(**overrides):
    values = {"since": None, "until": None, "warmup": 5, "min_hours": 24}
    values.update(overrides)
    return argparse.Namespace(**values)


class AnalyzeMemoryTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.fixture, bad = analyze_memory.load([FIXTURE])
        assert bad == 0

    def records(self):
        return copy.deepcopy(self.fixture)

    def test_fixture_passes(self):
        report = analyze_memory.analyze(self.records(), options())
        self.assertEqual(report["verdict"], "PASS: stay on Design 1")
        self.assertEqual({name: c["result"] for name, c in report["criteria"].items()}, {"steady": "pass", "peak": "pass", "jetsam": "pass", "handoff": "pass"})
        self.assertEqual(report["footprint"]["peak"], 41 * MIB)
        self.assertLess(report["footprint"]["steady"], 35 * MIB)
        self.assertEqual(report["inferred_limit"], 50 * MIB)
        self.assertEqual([round(o["seconds"]) for o in report["probe"]["outages"]], [9, 14])
        self.assertEqual(report["recoveries"][0]["endpoints"], {"nb": 10.0, "ts": 4.0, "wg": 0.0})

    def test_main_exit_status(self):
        with contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(analyze_memory.main([FIXTURE]), 0)
        self.assertIn("ADR 0001 memory gate: PASS", out.getvalue())

    def test_memory_jetsam_fails(self):
        records = self.records()
        records.append({"kind": "event", "t": records[-1]["t"], "event": "unclean_exit", "suspect": "jetsam_memory", "lastFootprint": 49 * MIB})
        report = analyze_memory.analyze(records, options())
        self.assertEqual(report["criteria"]["jetsam"]["result"], "fail")
        self.assertTrue(report["verdict"].startswith("FAIL"))

    def test_unknown_exit_is_incomplete(self):
        records = self.records()
        records.append({"kind": "event", "t": records[-1]["t"], "event": "unclean_exit", "suspect": "unknown"})
        report = analyze_memory.analyze(records, options())
        self.assertEqual(report["criteria"]["jetsam"]["result"], "incomplete")
        self.assertEqual(report["verdict"], "INCOMPLETE")

    def test_high_steady_state_fails(self):
        records = self.records()
        for record in records:
            if record["kind"] == "sample":
                record["footprint"] += 8 * MIB
        report = analyze_memory.analyze(records, options())
        self.assertEqual(report["criteria"]["steady"]["result"], "fail")
        self.assertEqual(report["criteria"]["peak"]["result"], "fail")

    def test_marginal_steady_state(self):
        records = self.records()
        for record in records:
            if record["kind"] == "sample" and record["footprint"] < 40 * MIB:
                record["footprint"] += 5 * MIB + MIB // 2
                record["peakFootprint"] = record["footprint"]
        report = analyze_memory.analyze(records, options())
        self.assertEqual(report["criteria"]["steady"]["result"], "marginal")
        self.assertEqual(report["verdict"], "PASS (marginal steady state)")

    def test_kernel_peak_counts(self):
        records = self.records()
        sample = next(record for record in records if record["kind"] == "sample")
        sample["peakFootprint"] = 44 * MIB
        report = analyze_memory.analyze(records, options())
        self.assertEqual(report["criteria"]["peak"]["result"], "fail")

    def test_short_window_needs_min_hours(self):
        window = options(since="1796021600", until="1796022500")
        report = analyze_memory.analyze(self.records(), window)
        self.assertEqual(report["criteria"]["jetsam"]["result"], "incomplete")
        report = analyze_memory.analyze(self.records(), options(since="1796021600", until="1796022500", min_hours=0))
        self.assertEqual(report["criteria"]["jetsam"]["result"], "pass")
        self.assertLess(report["range"]["hours"], 0.3)

    def test_slow_handoff_fails(self):
        records = [r for r in self.records() if not (r["kind"] == "probe" and r["target"] == "nb" and r["ok"])]
        report = analyze_memory.analyze(records, options())
        self.assertEqual(report["criteria"]["handoff"]["result"], "fail")


if __name__ == "__main__":
    unittest.main()
