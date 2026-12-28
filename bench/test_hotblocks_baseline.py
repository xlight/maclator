#!/usr/bin/env python3
"""Fixture tests for bench/hotblocks_baseline.py (task 1.3).

All inputs are synthetic and live only in temporary directories; nothing is
written under bench/baseline/.
"""
import argparse
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("hbb", HERE / "hotblocks_baseline.py")
hbb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hbb)

ROLE_KEYS = hbb.ROLE_KEYS


def _roles(total):
    """Split total into the six roles (deterministic, sums to total)."""
    base = total // 6
    rem = total - base * 6
    return {ROLE_KEYS[i]: base + (1 if i < rem else 0) for i in range(6)}


def _block(guest, source, samples, host):
    return {"guest_pc": guest, "source": source, "image": "libX.dylib", "function": "_f" + guest[-3:],
            "samples": float(samples), "share_of_thread_total": 0.0, "share_of_thread_generated": 0.0,
            "host_insn": host, "guest_insn": 4, "role_counts": _roles(host)}


def _result(blocks, main_gen=None, main_total=1000, non_main_gen=0, valid=True):
    """Build a hotblocks.py-shaped result (main thread + one worker)."""
    gen = main_gen if main_gen is not None else sum(b["samples"] for b in blocks)
    # "active" windows have main generated = 80% of main samples; unattributed fills the rest
    if main_total < gen + 10.0:
        main_total = gen / 0.8
    main_counts = {"jit": gen * 0.7, "aot": gen * 0.3, "generated": float(gen), "helper": 10.0,
                   "unattributed": main_total - gen - 10.0, "gap": 0.0}
    main = {"total_samples": float(main_total), "counts": main_counts,
            "shares": {k: (v / main_total) for k, v in main_counts.items()}}
    worker_total = 200.0
    worker = {"label": "com.apple.worker", "total_samples": worker_total,
              "counts": {"jit": 0.0, "aot": 0.0, "generated": float(non_main_gen), "helper": 5.0,
                         "unattributed": worker_total - non_main_gen - 5.0, "gap": 0.0},
              "shares": {}}
    all_counts = {k: main_counts[k] + worker["counts"][k] for k in main_counts}
    all_total = main_total + worker_total
    overall = {"total_samples": all_total, "counts": all_counts,
               "shares": {k: v / all_total for k, v in all_counts.items()}}
    blocks_all = [dict(b) for b in blocks] + ([_block("0x9", "JIT", non_main_gen, 30)] if non_main_gen else [])
    return {"window_valid": valid, "invalid_reasons": [] if valid else ["generated-code gap"],
            "main": main, "overall": overall, "threads": [
                {"label": "DispatchQueue_1: com.apple.main-thread  (serial)", "is_main": True, "total_samples": main_total, "counts": main_counts, "shares": main["shares"]},
                dict(worker, is_main=False)],
            "top_blocks": blocks[:2], "all_blocks_main": blocks, "all_blocks_all_threads": blocks_all,
            "sampling": {"duration_s": 10, "interval_ms": 5}, "symbolization": {"resolved": len(blocks)},
            "snapshot": {"pid": 1, "seq": 1, "unit_count": len(blocks)}}


def _window(idx, blocks, status="accepted"):
    res = _result(blocks)
    return {"id": "w%02d" % idx, "status": status, "pid": 100 + idx, "launched_at": "t", "warmup": {"ok": True},
            "host_load": {"loadavg": [1.0, 1.2, 1.3], "cpu_count": 4}, "window": res,
            "binary": "/bin/maclator", "binary_sha256": "abc", "commit": "c" * 40, "dirty": False, "threshold_T": 96,
            "pinned_cache": {"path": "/p", "files": [{"name": "a.aot", "sha256": "h1", "size": 1}]},
            "workload": {"top_command": "top -l 0"}, "jit_switches": [{"id": "JIT-008", "default": "96"}],
            "env_sh_with_pinned": {"env_id": "e1", "translator_version": "39"}}


class LoadPolicy(unittest.TestCase):
    def test_v2_policy_1m_below_5_accepted_drift_ignored(self):
        # 4 CPUs: 1m < 5.0 accepted regardless of 5m/15m drift (user-relaxed v2)
        self.assertEqual(hbb.load_window_ok([4.9, 12.0, 15.0], 4), (True, []))
        self.assertEqual(hbb.load_window_ok([3.4, 12.19, 15.79], 4), (True, []))
        ok, reasons = hbb.load_window_ok([5.01, 4.0, 4.0], 4)
        self.assertFalse(ok)
        self.assertEqual(reasons, ["load_1m=5.01 > 5.00"])
        # extreme 15m guard (>= 4x CPUs) still rejects
        ok, reasons = hbb.load_window_ok([1.0, 10.0, 16.5], 4)
        self.assertFalse(ok)
        self.assertTrue(any("load_15m" in r for r in reasons))
        self.assertEqual(hbb.load_window_ok(["x", 1, 1], 4)[0], False)
        self.assertEqual(hbb.load_window_ok([28.67, 81.55, 90.76], 4)[0], False)
        # drift rule is explicitly disabled in v2 and recorded as such
        self.assertIsNone(hbb.POLICY["load_drift_max"])
        self.assertEqual(hbb.POLICY["policy_version"], 2)

    def test_v1_drift_rule_applies_when_configured(self):
        with mock.patch.dict(hbb.POLICY, {"load_max_1m_per_cpu": 0.5, "load_max_15m_per_cpu": 1.0, "load_drift_max": 0.5}):
            ok, reasons = hbb.load_window_ok([2.5, 1.0, 1.0], 4)
            self.assertFalse(ok)
            self.assertTrue(any("drift |1m-5m|" in r for r in reasons))
            ok, reasons = hbb.load_window_ok([0.3, 0.3, 1.2], 4)
            self.assertFalse(ok)
            self.assertTrue(any("5m-15m" in r for r in reasons))
            self.assertEqual(hbb.load_window_ok([0.5, 0.6, 0.7], 4), (True, []))


class Aggregate(unittest.TestCase):
    def _windows(self, n=3):
        ws = []
        for i in range(n):
            blocks = [_block("0x1000", "JIT", 60 + i, 40), _block("0x2000", "AOT", 30 - i, 20),
                      _block("0x3000", "JIT", 10, 100), _block("0x4000", "JIT", 5, 10)]
            ws.append(_window(i + 1, blocks))
        return ws

    def test_refuses_fewer_than_three_accepted(self):
        with self.assertRaises(hbb.BaselineError):
            hbb.aggregate_windows(self._windows(2))
        ws = self._windows(3)
        ws[2]["status"] = "discarded"
        with self.assertRaises(hbb.BaselineError):
            hbb.aggregate_windows(ws)

    def test_H_weights_and_W(self):
        m = hbb.aggregate_windows(self._windows(3), resamples=1000, seed=1)
        # aggregated samples: 0x1000 -> 183, 0x2000 -> 87, 0x3000 -> 30, 0x4000 -> 15
        w = m["weights"]
        self.assertAlmostEqual(w["JIT:0x1000"], 183 / 315, places=6)
        self.assertAlmostEqual(w["AOT:0x2000"], 87 / 315, places=6)
        self.assertAlmostEqual(sum(w.values()), 1.0, places=6)
        self.assertEqual(m["H_size"], 4)
        self.assertEqual(m["H"][0]["key"], "JIT:0x1000")
        expected_W = (183 * 40 + 87 * 20 + 30 * 100 + 15 * 10) / 315
        self.assertAlmostEqual(m["W"], expected_W, places=6)
        # weighted role ledger sums back to W
        self.assertAlmostEqual(sum(m["role_weighted_host_insn"].values()), m["W"], places=3)
        self.assertEqual(m["H_coverage_of_main_generated"], 1.0)
        self.assertTrue(m["W_window_variation_within_threshold"])

    def test_bootstrap_reproducible_and_bracketing(self):
        a = hbb.aggregate_windows(self._windows(3), resamples=1000, seed=7)["bootstrap"]
        b = hbb.aggregate_windows(self._windows(3), resamples=1000, seed=7)["bootstrap"]
        c = hbb.aggregate_windows(self._windows(3), resamples=1000, seed=8)["bootstrap"]
        self.assertEqual(a, b)
        self.assertNotEqual(a["ci95"], c["ci95"])
        self.assertEqual(a["resamples"], 1000)
        self.assertLess(a["ci95"][0], a["ci95"][1])
        self.assertGreater(a["ci95_half_width"], 0)
        self.assertEqual(a["windows_resampled"], 3)

    def test_unknown_static_cost_rejected(self):
        ws = self._windows(3)
        for w in ws:
            w["window"]["all_blocks_main"][0].pop("host_insn")
        with self.assertRaises(hbb.BaselineError):
            hbb.aggregate_windows(ws, resamples=1000)

    def test_membership_stability(self):
        m = hbb.aggregate_windows(self._windows(3), resamples=1000)
        ms = m["h_membership_stability"]
        self.assertEqual(ms["mean_jaccard"], 1.0)
        self.assertEqual(len(ms["pairwise"]), 3)

    def test_resamples_below_minimum_rejected(self):
        with mock.patch("sys.stderr"):
            rc = hbb.main(["aggregate", "--collection", "/nonexistent", "--resamples", "10"])
        self.assertEqual(rc, 2)


class CacheTools(unittest.TestCase):
    def test_scan_equal_and_pending(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)
            (p / "main-1.aot").write_bytes(b"MCLAOT04" + bytes(24))
            (p / "main-1.hotblocks").write_text("MACLATOR-AOT-HOTBLOCKS 2\n")
            (p / "main-1.profile").write_bytes(bytes(8))
            (p / "stray.txt").write_text("ignored")
            a = hbb.scan_cache(p)
            self.assertEqual([f["name"] for f in a["files"]], ["main-1.aot", "main-1.hotblocks", "main-1.profile"])
            self.assertTrue(hbb.cache_sets_equal(a, hbb.scan_cache(p)))
            (p / "main-1.aot.tmp").write_bytes(b"x")
            self.assertEqual(hbb.cache_writes_pending(p), ["main-1.aot.tmp"])
            self.assertFalse(hbb.cache_sets_equal(a, hbb.scan_cache(p)))
            self.assertFalse(hbb.cache_sets_equal(a, None))

    def test_wait_builder_quiet_requires_stable_interval(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)
            (p / "x.aot.tmp").write_bytes(b"x")
            t = {"now": 0.0}
            def fake_sleep(s):
                t["now"] += s
                if t["now"] >= 1.5:
                    (p / "x.aot.tmp").unlink(missing_ok=True)
            with mock.patch.object(hbb.time, "monotonic", lambda: t["now"]), \
                 mock.patch.object(hbb.time, "sleep", fake_sleep):
                ok, waited = hbb.wait_builder_quiet(p, quiet_s=3.0, timeout=30)
            self.assertTrue(ok)
            self.assertGreaterEqual(waited, 3.0)

    def test_wait_builder_quiet_times_out_when_never_quiet(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)
            (p / "x.aot.tmp").write_bytes(b"x")
            t = {"now": 0.0}
            with mock.patch.object(hbb.time, "monotonic", lambda: t["now"]), \
                 mock.patch.object(hbb.time, "sleep", lambda s: t.__setitem__("now", t["now"] + s)):
                ok, _ = hbb.wait_builder_quiet(p, quiet_s=3.0, timeout=5)
            self.assertFalse(ok)


class FreezeVerify(unittest.TestCase):
    def test_env_sh_verification_fields(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)
            (p / "a.aot").write_bytes(b"x")
            es = {"aot_dir": str(p.resolve()), "aot_files": "2", "translator_version": "39"}
            with mock.patch.object(hbb, "run_env_sh", return_value=es):
                checks, _ = hbb.verify_pinned_env_sh("/usr/bin/true", p)
            self.assertEqual(checks, {"aot_dir_is_pinned": True, "aot_files_match": False, "translator_version_expected": True})
            es["aot_files"] = "1"
            es["aot_dir"] = str(p / "elsewhere")
            with mock.patch.object(hbb, "run_env_sh", return_value=es):
                checks, _ = hbb.verify_pinned_env_sh("/usr/bin/true", p)
            self.assertEqual(checks, {"aot_dir_is_pinned": False, "aot_files_match": True, "translator_version_expected": True})
            es["aot_dir"] = str(p.resolve())
            es["translator_version"] = "unknown"
            with mock.patch.object(hbb, "run_env_sh", return_value=es):
                checks, _ = hbb.verify_pinned_env_sh("/usr/bin/true", p)
            self.assertEqual(checks, {"aot_dir_is_pinned": True, "aot_files_match": True, "translator_version_expected": False})

    def test_freeze_copies_and_pins(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            src, pinned = root / "src", root / "pinned"
            src.mkdir()
            for name, body in (("main-1.aot", b"MCLAOT04" + bytes([39, 0, 0, 0]) + bytes(20)),
                               ("main-1.hotblocks", b"MACLATOR-AOT-HOTBLOCKS 2\n"),
                               ("main-1.profile", bytes(8))):
                (src / name).write_bytes(body)
            es = {"aot_dir": str(pinned.resolve()), "aot_files": "1", "translator_version": "39"}
            with mock.patch.object(hbb, "run_env_sh", return_value=es), \
                 mock.patch.object(hbb, "_git", return_value=("c" * 40, False)), \
                 mock.patch.object(hbb, "_acquire_lock", return_value=mock.Mock()), \
                 mock.patch.object(hbb, "_release_lock"):
                rc = hbb.cmd_freeze(argparse.Namespace(cache_dir=str(src), pinned=str(pinned), binary="/usr/bin/true",
                                                          quiet_s=0.0, timeout=10, expected_translator=39))
            self.assertEqual(rc, 0)
            self.assertEqual(sorted(f.name for f in pinned.iterdir()), ["PINNED.json", "main-1.aot", "main-1.hotblocks", "main-1.profile"])
            rec = json.loads((pinned / "PINNED.json").read_text())
            self.assertEqual(rec["env_sh_checks"], {"aot_dir_is_pinned": True, "aot_files_match": True, "translator_version_expected": True})
            self.assertEqual(rec["pinned_cache"]["files"][0]["sha256"], hbb._sha256_file(src / "main-1.aot"))
            # frozen: files read-only, a second freeze refuses to overwrite
            self.assertEqual((pinned / "main-1.aot").stat().st_mode & 0o222, 0)
            pinned.chmod(0o755)
            with self.assertRaises(hbb.BaselineError):
                hbb.cmd_freeze(argparse.Namespace(cache_dir=str(src), pinned=str(pinned), binary="/usr/bin/true",
                                                      quiet_s=0.0, timeout=10, expected_translator=39))

    def test_freeze_rejects_aot_without_sidecar(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            src, pinned = root / "src", root / "pinned"
            src.mkdir()
            (src / "main-1.aot").write_bytes(b"MCLAOT04" + bytes(24))
            with mock.patch.object(hbb, "_acquire_lock", return_value=mock.Mock()), mock.patch.object(hbb, "_release_lock"):
                with self.assertRaises(hbb.BaselineError):
                    hbb.cmd_freeze(argparse.Namespace(cache_dir=str(src), pinned=str(pinned), binary="/usr/bin/true",
                                                          quiet_s=0.0, timeout=10, expected_translator=39))


class Summaries(unittest.TestCase):
    def test_window_summary_and_material_threshold(self):
        blocks = [_block("0x1000", "JIT", 80, 40), _block("0x2000", "AOT", 20, 20)]
        res = _result(blocks, main_total=200)
        s = hbb.summarize_window(res)
        self.assertEqual(s["main_generated_samples"], 100.0)
        self.assertEqual(s["non_main_generated_share"], 0.0)
        self.assertEqual(s["h_coverage_in_window"], 1.0)
        res2 = _result(blocks, main_total=200, non_main_gen=50)
        self.assertAlmostEqual(hbb.summarize_window(res2)["non_main_generated_share"], 50 / 150, places=6)

    def test_acceptance_reasons(self):
        blocks = [_block("0x1000", "JIT", 80, 40)]
        res = _result(blocks, main_total=100)
        self.assertEqual(hbb._acceptance_reasons(dict(res, cache_set_stable_during_window=True, pinned_dir_untouched=True), hbb.summarize_window(res)), [])
        res["window_valid"] = False
        res["invalid_reasons"] = ["generated-code gap"]
        r = hbb._acceptance_reasons(dict(res, cache_set_stable_during_window=False, pinned_dir_untouched=True), hbb.summarize_window(res))
        self.assertEqual(len(r), 2)
        idle = _result([], main_total=200)  # generated=0 -> not active
        self.assertTrue(any("not active" in x for x in hbb._acceptance_reasons(dict(idle, cache_set_stable_during_window=True, pinned_dir_untouched=True), hbb.summarize_window(idle))))

    def test_aggregate_recomputes_summary_from_raw_window(self):
        ws = []
        for i in range(3):
            blocks = [_block("0x1000", "JIT", 60, 40), _block("0x2000", "AOT", 30, 20)]
            w = _window(i + 1, blocks)
            w["summary"] = {"stale": True}  # deliberately stale snapshot
            ws.append(w)
        with tempfile.TemporaryDirectory() as d:
            c = Path(d) / "c.json"
            hbb._save_collection(c, {"version": 1, "windows": ws})
            out = Path(d) / "b.json"
            rc = hbb.cmd_aggregate(argparse.Namespace(collection=str(c), out=str(out), env_id="e1",
                                                         top_h=100, resamples=1000, seed=1, ipsw="ipsw", no_symbolize=True))
            data = json.loads(out.read_text())
            self.assertEqual(data["windows"][0]["summary"]["main_generated_samples"], 90.0)
            self.assertNotIn("stale", data["windows"][0]["summary"])
            self.assertIn(rc, (0, 3))

    def test_collect_rejects_mixed_binary_in_collection(self):
        # Simulated: an accepted window with a different binary sha must make the
        # consistency pre-check fail before anything is launched.
        ws = [_window(1, [_block("0x1000", "JIT", 10, 4)])]
        ws[0]["binary_sha256"] = "different"
        with tempfile.TemporaryDirectory() as d:
            c = Path(d) / "c.json"
            hbb._save_collection(c, {"version": 1, "windows": ws})
            pinned = Path(d) / "pinned"
            pinned.mkdir()
            (pinned / "a.aot").write_bytes(b"x")
            (pinned / "a.hotblocks").write_bytes(b"y")
            pc = hbb.scan_cache(pinned)
            (pinned / "PINNED.json").write_text(json.dumps({"pinned_cache": pc}))
            ws[0]["pinned_cache"] = pc
            hbb._save_collection(c, {"version": 1, "windows": ws})
            # prev window claims a different binary than /usr/bin/true -> rejected before launch
            with self.assertRaises(hbb.BaselineError) as cm:
                hbb.cmd_collect(argparse.Namespace(binary="/usr/bin/true", pinned=str(pinned), expected_translator=39,
                                                   collection=str(c), alacritty="/usr/bin/true", sysroot="/", top_cmd="true",
                                                   geometry="80x24", threshold=96, warmup_s=1.0, load_override=False))
            self.assertIn("binary", str(cm.exception))

    def test_collection_roundtrip(self):
        with tempfile.TemporaryDirectory() as d:
            c = Path(d) / "c.json"
            data = hbb._load_collection(c)
            data["windows"].append({"id": "w01", "status": "accepted"})
            hbb._save_collection(c, data)
            self.assertEqual(len(hbb._load_collection(c)["windows"]), 1)


if __name__ == "__main__":
    unittest.main()
