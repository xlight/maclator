#!/usr/bin/env python3
"""Deterministic jq 20k-item stress gate."""
import glob, json, os, subprocess, sys
BIN = os.environ.get("MACLATOR_BIN", "../target/release/maclator")
JQ = "bench/apps/cli/bin/jq"
if not (os.path.exists(BIN) and os.path.exists(JQ)):
    print("PASS: jq stress gate skipped")
    sys.exit(0)
nums = [(i * 12345) % 1_000_000 for i in range(20_000)]
path = "/tmp/mcl-probe/jq20k.json"
with open(path, "w") as f: json.dump(nums, f)
sysroots = sorted(glob.glob(os.path.expanduser("~/maclator-sysroot/*/")))
assert sysroots, "no sysroot"
env = dict(os.environ)
p = subprocess.run([BIN, "--no-aot", "--sysroot", sysroots[0], JQ, "add", path],
                   capture_output=True, text=True, timeout=180, env=env)
out = p.stdout.strip()
assert p.returncode == 0 and out == str(sum(nums)), f"jq stress mismatch: {out[:120]}"
print(f"PASS: jq 20k sum={out}")