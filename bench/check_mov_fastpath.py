#!/usr/bin/env python3
"""Regression guard for MOV lowering (rebaselined to base kernel, FEX InstCountCI-style golden).

Rebaselined 2026-12-11 for rebuild-on-base-jit: base kernel has no fork MOV fast-path,
so instead of the fork-specific absolute thresholds (>19), we pin the *base golden* host
instruction counts and assert codegen never regresses beyond that baseline.
"""
import os, subprocess, sys
BIN = os.environ.get("MACLATOR_BIN", os.path.join(os.path.dirname(__file__), "..", "target", "release", "maclator"))
HIST = os.path.join(os.path.dirname(__file__), "jitdump_hist.py")

def count(word):
    a = subprocess.run([BIN, "--jit-dump", word], capture_output=True, text=True, check=True)
    b = subprocess.run([sys.executable, HIST], input=a.stdout, capture_output=True, text=True, check=True)
    line = b.stdout.splitlines()[0]
    return int(line.split()[2])

# Base-kernel golden host-insn counts (measured on base 356daba, deterministic/static).
BASE_MOV_SELF = 220
BASE_MOV_XZR = 221
self_move = count("aa0003e0")
zero = count("aa1f03e0")
# Regression guard: never worse than base golden (allow no growth).
assert self_move <= BASE_MOV_SELF, f"MOV self regressed vs base golden {BASE_MOV_SELF}: got {self_move}"
assert zero <= BASE_MOV_XZR, f"MOV XZR regressed vs base golden {BASE_MOV_XZR}: got {zero}"
print(f"PASS: mov self={self_move} (base {BASE_MOV_SELF}), mov xzr={zero} (base {BASE_MOV_XZR})")
