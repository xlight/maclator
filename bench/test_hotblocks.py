#!/usr/bin/env python3
"""Offline parser/fixture tests for bench/hotblocks.py (task 1.1)."""
import tempfile
import unittest
from pathlib import Path
from unittest import mock
import importlib.util

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("hotblocks", HERE / "hotblocks.py")
hotblocks = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hotblocks)

MAC = "MACLATOR-HOTBLOCKS 1"
META = [
    MAC, "pid 4242", "seq 7", "timestamp_ns 123456789", "exe_size 0",
    "exe_mtime_ns 0", "exe_path /bin/sh", "code_cache_base 0x10000",
    "code_cache_cursor 0x10030", "units 2",
]
UNITS = [
    "unit 0x10000 0x10010 0x1000 JIT 0x0",
    "unit 0x10010 0x10020 0x2000 AOT 0x0",
]
SAMPLE_OK = """Call graph:
    5 Thread_1 DispatchQueue_1: com.apple.main-thread (serial)
    + 4 ???  (in <unknown binary>)  [0x10004]
    + 1 ???  (in <unknown binary>)  [0x10014]
    5 Thread_2: PTY reader
    + 5 ???  (in <unknown binary>)  [0x10008]
    5 Thread_3
    + 3 maclator_core::interp::simd::permute  (in maclator)  [0x20000]
    + 2 ???  (in <unknown binary>)  [0x20010]

Total number in stack (recursive counted multiple, when >= 5):
"""
SAMPLE_GAP = SAMPLE_OK.replace("[0x10004]", "[0x10024]")
SAMPLE_HELPER = """Call graph:
    5 Thread_1 DispatchQueue_1: com.apple.main-thread (serial)
    + 4 ???  (in <unknown binary>)  [0x20000]
    + 1 maclator_core::interp::simd::permute  (in maclator)  [0x20010]

Total number in stack (recursive counted multiple, when >= 5):
"""


class HotblocksTests(unittest.TestCase):
    def snap(self, lines=None):
        return hotblocks.parse_snapshot("\n".join((lines or META + UNITS)) + "\n", verify_exe=False)

    def test_main_jit_aot_and_threads(self):
        d = hotblocks.analyze_snapshot(self.snap(), SAMPLE_OK)
        self.assertTrue(d["window_valid"])
        self.assertEqual(d["main"]["counts"]["jit"], 4.0)
        self.assertEqual(d["main"]["counts"]["aot"], 1.0)
        self.assertEqual(d["main"]["total_samples"], 5.0)
        self.assertEqual(len(d["threads"]), 3)
        self.assertEqual(d["threads"][1]["counts"]["jit"], 5.0)
        self.assertEqual(d["threads"][2]["counts"]["helper"], 3.0)
        self.assertEqual(d["threads"][2]["counts"]["unattributed"], 2.0)
        sources = {b["source"] for b in d["top_blocks"]}
        self.assertEqual(sources, {"JIT", "AOT"})

    def test_gap_invalidates_window(self):
        d = hotblocks.analyze_snapshot(self.snap(), SAMPLE_GAP)
        self.assertFalse(d["window_valid"])
        self.assertGreater(d["overall"]["counts"]["gap"], 0)
        self.assertEqual(d["top_blocks"], [])
        self.assertTrue(any("generated-code gap" in r for r in d["invalid_reasons"]))

    def test_inactive_window(self):
        d = hotblocks.analyze_snapshot(self.snap(), SAMPLE_HELPER)
        self.assertFalse(d["window_valid"])
        self.assertTrue(any("no generated-code samples" in r for r in d["invalid_reasons"]))

    def test_overflow_and_overlap_rejected(self):
        with self.assertRaises(hotblocks.HotblocksError):
            self.snap(META[:-1] + ["units 3"] + UNITS)
        bad = META[:-1] + ["units 2", "unit 0x10000 0x10020 0x1000 JIT 0x0", "unit 0x10010 0x10030 0x2000 AOT 0x0"]
        with self.assertRaises(hotblocks.HotblocksError):
            self.snap(bad)

    def test_stale_build_rejected(self):
        lines = META[:]
        text = "\n".join(lines + UNITS) + "\n"
        with self.assertRaises(hotblocks.HotblocksError):
            hotblocks.parse_snapshot(text, verify_exe=True)  # exe_size 0 != /bin/sh

    def test_v2_static_counts_and_aot_unknown(self):
        meta = [MAC if False else "MACLATOR-HOTBLOCKS 2"] + META[1:]
        units = [
            "unit 0x10000 0x10010 0x1000 JIT 0x10008 12 3",
            "unit 0x10010 0x10020 0x2000 AOT unknown unknown unknown",
        ]
        snap = hotblocks.parse_snapshot("\n".join(meta + units) + "\n", verify_exe=False)
        d = hotblocks.analyze_snapshot(snap, SAMPLE_OK)
        jit = next(b for b in d["top_blocks"] if b["source"] == "JIT")
        aot = next(b for b in d["top_blocks"] if b["source"] == "AOT")
        self.assertEqual((jit["host_insn"], jit["guest_insn"]), (12, 3))
        self.assertNotIn("host_insn", aot)
        self.assertNotIn("guest_insn", aot)

    def test_v3_roles_and_global_cost(self):
        meta = ["MACLATOR-HOTBLOCKS 3"] + META[1:]
        units = [
            "unit 0x10000 0x10010 0x1000 JIT 0x10008 12 3 1 2 3 4 1 1",
            "unit 0x10010 0x10020 0x2000 AOT unknown unknown unknown unknown unknown unknown unknown unknown unknown",
        ]
        snap = hotblocks.parse_snapshot("\n".join(meta + units) + "\n", verify_exe=False)
        d = hotblocks.analyze_snapshot(snap, SAMPLE_OK)
        jit = next(b for b in d["top_blocks"] if b["source"] == "JIT")
        self.assertEqual(jit["role_counts"]["fixed_prologue_epilogue_budget"], 1)
        g = d["global_static_cost"]
        self.assertEqual((g["host_insn"], g["guest_insn"]), (12, 3))
        self.assertEqual(g["unknown_units"], 1)
        self.assertEqual(g["known_units"], 1)
        self.assertEqual(sum(g["role_counts"].values()), 12)

    def test_missing_snapshot_times_out(self):
        with tempfile.TemporaryDirectory() as d:
            missing = Path(d) / "absent"
            with mock.patch.object(hotblocks, "snapshot_path", return_value=missing):
                with self.assertRaises(hotblocks.HotblocksError):
                    hotblocks._wait_fresh(4242, 0, 0.1)

    def test_seq_wrong_pid_ignored(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "snap"
            p.write_text("\n".join(META + UNITS) + "\n")
            self.assertEqual(hotblocks.read_snapshot_seq(p, 4242), 7)
            self.assertEqual(hotblocks.read_snapshot_seq(p, 1), 0)
            p.write_text("garbage\n")
            self.assertEqual(hotblocks.read_snapshot_seq(p, 4242), 0)


if __name__ == "__main__":
    unittest.main()
