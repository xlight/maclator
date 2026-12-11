#!/usr/bin/env python3
"""JIT selftests (rebaselined to base kernel-supported classes).
Base supports dpimm/dpreg/ldst/branch; assert mismatch=0 for each."""
import os, subprocess, sys
BIN = os.environ.get("MACLATOR_BIN", "../target/release/maclator")
CLASSES = ["dpimm", "dpreg", "ldst", "branch"]
for cls in CLASSES:
    p = subprocess.run([BIN, "--selftest-jit", cls, "100"], capture_output=True, text=True, timeout=180)
    out = p.stdout + p.stderr
    assert p.returncode == 0 and ("mismatch=0" in out or "mismatches=0" in out), f"{cls}: rc={p.returncode} {out[-200:]}"
print(f"PASS: {len(CLASSES)} JIT selftests mismatch=0 (base-supported)")
