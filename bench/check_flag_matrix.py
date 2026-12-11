#!/usr/bin/env python3
"""D3 interaction matrix for budget-flag switches (task 4.6)."""
import os, subprocess, sys
BIN = os.environ.get("MACLATOR_BIN", os.path.join(os.path.dirname(__file__), "..", "target", "release", "maclator"))
base = dict(os.environ)
for combo in ("00", "01", "10", "11"):
    b, l = combo[0], combo[1]
    env = dict(base); env["MACLATOR_JIT_EXIT_BUDGET"] = "1" if b == "1" else "0"; env["MACLATOR_JIT_LAZY_FLAGS"] = "1" if l == "1" else "0"
    for cls in ("budgetflags", "signal-budget"):
        p = subprocess.run([BIN, "--selftest-jit", cls], env=env, capture_output=True, text=True, timeout=120)
        out = p.stdout + p.stderr
        assert p.returncode == 0 and "mismatch=0" in out, f"{combo} {cls}: {out[-200:]}"
env = dict(base); env["MACLATOR_JIT_EXIT_BUDGET"] = "0"; env["MACLATOR_JIT_LAZY_FLAGS"] = "0"
dumps = [subprocess.run([BIN, "--jit-dump", "ca0a016a"], env=env, capture_output=True, text=True, timeout=60).stdout for _ in range(2)]
assert dumps[0] == dumps[1], "00 configuration dump is not deterministic"
print("PASS: 4 flag combinations green; 00 dump deterministic")