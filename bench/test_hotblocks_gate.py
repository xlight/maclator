#!/usr/bin/env python3
"""Offline tests for bench/hotblocks_gate.py (task 1.4).  Synthetic inputs only."""
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("gate", HERE / "hotblocks_gate.py")
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)


class Subroles(unittest.TestCase):
    def test_subrole_matches_rust_roles_and_refines(self):
        cases = {
            "sub r14,3": "fixed_prologue_epilogue_budget",
            "mov rbx,[r15+48h]": "register_vector_cache",
            "mov rax,[r15+48h]": "cpu_xreg_via_scratch",
            "mov rax,[r15]": "cpu_xreg_via_scratch",          # x0 slot at 0x40? no: 0x0 is below X; falls to cpu_state_other
            "movdqu xmm0,[r15+110h]": "cpu_vreg_via_scratch",
            "mov [r15+108h],dx": "flags_nzcv_store",
            "mov [r15+0F0h],rax": "cpu_xreg_via_scratch",   # x30
            "jmp near 0000000101000374h": "boundary_jmp_direct",
            "jb near 0000000101000374h": "boundary_jcc",
            "sets dl": "guest_op_setcc",
            "add rax,10h": "guest_op_other",
            "push rbp": "fixed_prologue_epilogue_budget",
        }
        for text, want in cases.items():
            self.assertEqual(gate.subrole_of(text), want, text)
        # every sub-role maps back to one of the six roles and conservation holds
        for sr in gate.SUBROLES:
            self.assertIn(sr, gate.SUBROLE_OF_ROLE[gate.role_of_subrole(sr)])
        self.assertEqual(sorted(sum(gate.SUBROLE_OF_ROLE.values(), [])), sorted(gate.SUBROLES))

    def test_candidate_models_use_only_measured_roles(self):
        sub = {k: 0 for k in gate.SUBROLES}
        sub["register_vector_cache"] = 4
        ctx = {"exit_kind": "b", "repeated_xreg_loads": 3, "repeated_vreg_loads": 1, "fusable_flags_writes": 2}
        s = gate.candidate_savings(sub, ctx)
        self.assertEqual(s["C1_superblock_boundary"], 1)        # 2 exit insns - 1 rc reset
        self.assertEqual(s["C2_register_cache"], 3 + 1 + 2)     # repeated X loads + repeated V loads + half of role 1
        self.assertEqual(s["C3_fixed_cost"], 0)
        self.assertEqual(s["C4_flags_writeback"], 12)           # 2 groups x 6
        self.assertEqual(gate.candidate_savings(sub, dict(ctx, exit_kind="b.cond"))["C1_superblock_boundary"], 0)

    def test_repeated_xreg_loads_counts_only_repeated_loads(self):
        insns = [(0, 3, "mov rax,[r15+48h]"), (0, 3, "mov rcx,[r15+48h]"), (0, 3, "mov rdx,[r15+50h]"),
                 (0, 3, "mov [r15+58h],rax"), (0, 3, "mov rbx,[r15+60h]"), (0, 3, "mov rbx,[r15+60h]")]
        # 0x48 loaded twice via scratch -> 1; 0x60 via rbx is role 1 (cached) -> not a miss; store skipped
        self.assertEqual(gate.count_repeated_xreg_loads(insns), 1)

    def test_fusable_flags_groups(self):
        sub = ["guest_op_setcc"] * 4 + ["flags_nzcv_store"] * 2 + ["boundary_jcc"]
        sub += ["guest_op_setcc"] * 4 + ["flags_nzcv_store"] * 2 + ["guest_op_other"]
        self.assertEqual(gate.count_fusable_flags(sub), 1)


class Bootstrap(unittest.TestCase):
    def test_dW_bootstrap_reproducible_and_bracketing(self):
        rows = [{"key": "JIT:0x1", "savings": {c: 2 for c in gate.CANDIDATES}},
                {"key": "JIT:0x2", "savings": {c: 4 for c in gate.CANDIDATES}}]
        pw = [{"counts": {"JIT:0x1": 60.0, "JIT:0x2": 40.0}}, {"counts": {"JIT:0x1": 50.0, "JIT:0x2": 50.0}}]
        a = gate.bootstrap_dW(rows, pw, ["JIT:0x1", "JIT:0x2"], {}, 400, 3)
        b = gate.bootstrap_dW(rows, pw, ["JIT:0x1", "JIT:0x2"], {}, 400, 3)
        c = gate.bootstrap_dW(rows, pw, ["JIT:0x1", "JIT:0x2"], {}, 400, 4)
        self.assertEqual(a, b)
        self.assertNotEqual(a["C2_register_cache"]["ci95"], c["C2_register_cache"]["ci95"])
        lo, hi = a["C2_register_cache"]["ci95"]
        self.assertLess(lo, 3.0)
        self.assertGreater(hi, 3.0)


class Parsers(unittest.TestCase):
    def test_code_dump_and_snapshot_parsers(self):
        with tempfile.TemporaryDirectory() as d:
            cd = Path(d) / "code.txt"
            cd.write_text("code 0x6650e21c4 4 4983ee14\ncode 0x60042e3fc 2 9090\n")
            self.assertEqual(gate.load_code_dump(cd), {0x6650E21C4: bytes.fromhex("4983ee14"), 0x60042E3FC: bytes.fromhex("9090")})
            sn = Path(d) / "snap.txt"
            sn.write_text("MACLATOR-HOTBLOCKS 3\nunits 1\nunit 0x101000000 0x101000010 0x6650e21c4 JIT 0x10100000a 12 3 1 2 3 4 1 1\n")
            self.assertEqual(gate.load_snapshot_units(sn), {(0x6650E21C4, "JIT"): (0x10100000A, 0x101000000, 0x101000010)})

    def test_terminator_and_exit_kind(self):
        self.assertTrue(gate.is_terminator(0x14000001))     # b
        self.assertEqual(gate.exit_kind(0x14000001), "b")
        self.assertEqual(gate.exit_kind(0x54000001), "b.cond")
        self.assertEqual(gate.exit_kind(0x34000001), "cbz/tbz")
        self.assertEqual(gate.exit_kind(0xD65F03C0), "ret/br/blr")
        self.assertFalse(gate.is_terminator(0xB9001000))    # ldr w0


if __name__ == "__main__":
    unittest.main()
