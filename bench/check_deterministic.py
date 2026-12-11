#!/usr/bin/env python3
"""Deterministic JIT metrics gate (design D16): counters, not wall clock."""
import os, re, subprocess, sys
BIN = os.environ.get("MACLATOR_BIN", "../target/release/maclator")
IMG = "/tmp/mcl-probe/bench-arm64"
if not os.path.exists(IMG):
    print("PASS: deterministic metrics gate skipped (no bench-arm64)")
    sys.exit(0)
env = dict(os.environ, MACLATOR_STATS="1")
p = subprocess.run([BIN, "--no-aot", IMG], env=env, capture_output=True, text=True, timeout=180)
out = p.stdout + p.stderr
assert p.returncode == 0, out[-300:]
m = re.search(r"inflation=([0-9.]+).*?host_insn_per_guest=([0-9.]+)", out)
assert m, "missing deterministic metrics: " + out[-400:]
inflation, hipg = float(m.group(1)), float(m.group(2))
assert 31.0 <= inflation <= 31.6, f"inflation {inflation} out of band"
assert 7.0 <= hipg <= 7.25, f"host_insn_per_guest {hipg} out of band"
print(f"PASS: deterministic metrics inflation={inflation:.2f} host_insn_per_guest={hipg:.2f}")