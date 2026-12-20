#!/usr/bin/env python3
"""JIT selftests (base kernel-supported classes + jit-glvm-simd-coverage SIMD classes).

Assert mismatch=0 for every class; for the SIMD classes also assert native>0
(i.e. the handler really is a native JIT path, not helper_interp).
"""
import os, re, subprocess, sys

BIN = os.environ.get("MACLATOR_BIN", "../target/release/maclator")
CLASSES = ["dpimm", "dpreg", "ldst", "branch"]

# jit-glvm-simd-coverage: class masks derived in design.md (all 100% native)
SIMD_CLASSES = [
    ("FFFFFC00:6EB0A800", "umaxv_4s"),
    ("FFFFFC00:6EB1A800", "uminv_4s"),
    ("FFFFFC00:6E70A800", "umaxv_8h"),
    ("FFFFFC00:6E71A800", "uminv_8h"),
    ("FFFFFC00:6E30A800", "umaxv_8b"),
    ("BFF8FC00:0E000000", "tbl_16b"),
]

for cls in CLASSES:
    p = subprocess.run([BIN, "--selftest-jit", cls, "100"], capture_output=True, text=True, timeout=180)
    out = p.stdout + p.stderr
    assert p.returncode == 0 and ("mismatch=0" in out or "mismatches=0" in out), f"{cls}: rc={p.returncode} {out[-200:]}"

for cls, name in SIMD_CLASSES:
    p = subprocess.run([BIN, "--selftest-jit", cls, "100"], capture_output=True, text=True, timeout=180)
    out = p.stdout + p.stderr
    m = re.search(r"native=(\d+)", out)
    assert p.returncode == 0 and "mismatch=0" in out and m and int(m.group(1)) > 0, f"{name}: rc={p.returncode} {out[-200:]}"

print(f"PASS: {len(CLASSES)} JIT selftests mismatch=0 (base-supported)")
print(f"PASS: {len(SIMD_CLASSES)} SIMD selftests mismatch=0 native>0 (glvm-simd-coverage)")
