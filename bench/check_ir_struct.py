#!/usr/bin/env python3
"""Guard the structural IR unit path (Round 214): must engage and stay correct."""
import os, subprocess, sys, re
BIN = os.environ.get("MACLATOR_BIN", os.path.join(os.path.dirname(__file__), "..", "target", "release", "maclator"))
SYS = os.environ.get("MACLATOR_SYSROOT")
if not SYS:
    import glob
    c = glob.glob(os.path.expanduser("~/maclator-sysroot/*/"))
    SYS = c[0].rstrip("/") if c else ""
BENCH = os.environ.get("BENCH_ARM64", "/tmp/mcl-probe/bench-arm64")
if not os.path.exists(BENCH): print("SKIP: bench binary missing"); sys.exit(0)
env = dict(os.environ); env["MACLATOR_JIT_IR"]="1"; env["MACLATOR_JIT_IR_E"]="1"; env["MACLATOR_STATS"]="1"
p = subprocess.run([BIN,"--no-aot","--sysroot",SYS,BENCH],env=env,capture_output=True,text=True,timeout=300)
assert p.returncode == 0, f"rc={p.returncode}"
m = re.search(r"ir-e blocks used=(\d+)", p.stderr)
assert m and int(m.group(1)) > 0, "IR structural path never engaged"
assert "TOTAL" in p.stdout and "mismatch" not in (p.stdout+p.stderr).lower()
print(f"PASS: IR structural path engaged on {m.group(1)} blocks, output OK")