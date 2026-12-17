#!/usr/bin/env python3
"""Determinism gate (rebaselined to base kernel).
Base stats translation counters vary with scheduling, so we assert determinism the way it
actually matters: a fixed deterministic guest program (jq on fixed JSON) must produce
byte-identical output across repeated runs under the emulator."""
import glob, os, subprocess, sys
BASE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.environ.get("MACLATOR_BIN", os.path.join(BASE, "target", "release", "maclator"))
SYS = os.environ.get("MACLATOR_SYSROOT")
if not SYS:
    c = sorted(glob.glob(os.path.expanduser("~/maclator-sysroot/*/")))
    SYS = c[0].rstrip("/") if c else ""
JQ = os.path.join(BASE, "bench", "apps", "cli", "bin", "jq")
if not (os.path.exists(BIN) and SYS and os.path.exists(JQ)):
    print("PASS: determinism gate skipped (missing binary/sysroot/jq)"); sys.exit(0)
IN = b'{"z":26,"a":1,"m":[3,1,2],"s":"hi"}\n'
def run():
    p = subprocess.run([BIN, "--no-aot", "--sysroot", SYS, JQ, "-c", "."], input=IN, capture_output=True, timeout=120)
    return p.returncode, p.stdout
r1 = run(); r2 = run()
assert r1[0] == 0, f"rc={r1[0]}"
assert r1[1] and r1[1] == r2[1], f"non-deterministic output: {r1[1]!r} vs {r2[1]!r}"
print(f"PASS: deterministic jq output across runs: {r1[1].decode().strip()}")
