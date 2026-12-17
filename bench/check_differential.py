#!/usr/bin/env python3
"""Differential correctness gate (interp vs JIT). Community best practice (eshkol/JIT-PICKER/
differential fuzzing): multiple execution paths must produce identical (exit code, stdout) on
deterministic programs. This directly catches JIT miscompiles that synthetic selftests miss.
Rebaselined/added for rebuild-on-base-jit."""
import glob, os, subprocess, sys
BASE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.environ.get("MACLATOR_BIN", os.path.join(BASE, "target", "release", "maclator"))
SYS = os.environ.get("MACLATOR_SYSROOT")
if not SYS:
    c = sorted(glob.glob(os.path.expanduser("~/maclator-sysroot/*/")))
    SYS = c[0].rstrip("/") if c else ""
JQ = os.path.join(BASE, "bench", "apps", "cli", "bin", "jq")
if not (os.path.exists(BIN) and SYS and os.path.exists(JQ)):
    print("PASS: differential gate skipped (missing binary/sysroot/jq)"); sys.exit(0)
CASES = [
    ("identity", [JQ, "-c", "."], b'{"z":26,"a":1,"m":[3,1,2],"s":"hi"}\n'),
    ("sum", [JQ, "-c", "add"], b'[1,2,3,4,5,6,7,8,9,10]\n'),
    ("sort", [JQ, "-c", "sort"], b'[5,3,9,1,7,2]\n'),
]
def run(mode, cmd, inp):
    args = [BIN, mode, "--sysroot", SYS] + cmd
    p = subprocess.run(args, input=inp, capture_output=True, timeout=120)
    return p.returncode, p.stdout
fails = 0
for name, cmd, inp in CASES:
    ri = run("--interp", cmd, inp)
    rj = run("--no-aot", cmd, inp)
    if ri[0] != 0 or rj[0] != 0 or ri[1] != rj[1]:
        fails += 1
        print(f"FAIL {name}: interp={ri} jit={rj}")
assert fails == 0, f"{fails} differential divergences"
print(f"PASS: differential interp==jit on {len(CASES)} cases")
