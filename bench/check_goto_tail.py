#!/usr/bin/env python3
"""task 4.2: goto to an external target must add exactly one tail jmp."""
import os, subprocess, sys
BIN = os.environ.get("MACLATOR_BIN", os.path.join(os.path.dirname(__file__), "..", "target", "release", "maclator"))
HIST = os.path.join(os.path.dirname(__file__), "jitdump_hist.py")

def jmps(word):
    env = dict(os.environ)
    for k in ("MACLATOR_JIT_SUPERBLOCK", "MACLATOR_JIT_SUPERBLOCK_B", "MACLATOR_JIT_SUPERBLOCK_BOTH"):
        env[k] = "0"
    a = subprocess.run([BIN, "--jit-dump", word], capture_output=True, text=True, check=True, env=env)
    b = subprocess.run([sys.executable, HIST], input=a.stdout, capture_output=True, text=True, check=True)
    for line in b.stdout.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0] == "jmp":
            return int(parts[1])
    return 0

nop = jmps("d503201f")   # nop-only block skeleton
branch = jmps("14000002") # b +8: one goto
assert branch - nop == 1, f"goto added {branch - nop} jmps, expected 1 (nop={nop}, b={branch})"
print(f"PASS: goto adds exactly one tail jmp (nop={nop}, b={branch})")
