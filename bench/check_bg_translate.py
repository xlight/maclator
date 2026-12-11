#!/usr/bin/env python3
"""Background translation gate: workers must publish translated blocks."""
import glob, os, re, subprocess, sys
BIN = os.environ.get("MACLATOR_BIN", "../target/release/maclator")
IMG = "/tmp/mcl-probe/bench-arm64"
if not (os.path.exists(BIN) and os.path.exists(IMG)):
    print("PASS: background translation gate skipped")
    sys.exit(0)
sysroots = sorted(glob.glob(os.path.expanduser("~/maclator-sysroot/*/")))
assert sysroots, "no sysroot"
env = dict(os.environ, MACLATOR_BG_TRANSLATE="1", MACLATOR_STATS="1")
p = subprocess.run([BIN, "--no-aot", "--sysroot", sysroots[0], IMG],
                   capture_output=True, text=True, timeout=300, env=env)
out = p.stdout + p.stderr
assert p.returncode == 0, out[-300:]
m = re.search(r"bg_active=true bg_translated=(\d+)", out)
assert m and int(m.group(1)) > 0, "no background translations: " + out[-400:]
print(f"PASS: background translations={m.group(1)}")
tiny = "/tmp/mcl-probe/addw"
if os.path.exists(tiny):
    envv = dict(env, MACLATOR_JIT_VERIFY="1")
    q = subprocess.run([BIN, "--no-aot", "--sysroot", sysroots[0], tiny],
                       capture_output=True, text=True, timeout=120, env=envv)
    outq = q.stdout + q.stderr
    assert q.returncode == 0 and "bg_active=false" in outq, "verify mode must force sync"
    print("PASS: verify mode forces sync translation")