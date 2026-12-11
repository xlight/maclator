#!/usr/bin/env python3
"""Run the 14 standard JIT selftests with deterministic mismatch checks."""
import os, subprocess, sys
BIN = os.environ.get("MACLATOR_BIN", "../target/release/maclator")
CLASSES = ["dpimm","dpreg","ldst","branch","fuse","fuse2","blocks","simd",
           "signal-budget","ir","irlower","irlowerseq","loopcache","memfwd",
           "fp-modes","cselchain","dc-zva","writeback","exclusive","fma"]
for cls in CLASSES:
    args = [BIN, "--selftest-jit", cls] + ([] if cls == "signal-budget" else ["100"])
    p = subprocess.run(args, capture_output=True, text=True, timeout=180)
    out = p.stdout + p.stderr
    assert p.returncode == 0 and ("mismatch=0" in out or "mismatches=0" in out), f"{cls}: rc={p.returncode} {out[-200:]}"
print(f"PASS: {len(CLASSES)} JIT selftests mismatch=0")