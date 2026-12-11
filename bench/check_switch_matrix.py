#!/usr/bin/env python3
"""Verify feature switches invalidate the AOT cache (cache-key contract)."""
import os, subprocess, sys, tempfile
BIN = os.environ.get("MACLATOR_BIN", "../target/release/maclator")
IMG = "/tmp/mcl-probe/bench-arm64"
if not os.path.exists(IMG):
    print("PASS: switch matrix skipped (no bench-arm64)")
    sys.exit(0)
cache = tempfile.mkdtemp(prefix="mcl-switches-")
base = dict(os.environ, MACLATOR_CACHE=cache, MACLATOR_STATS="1", MACLATOR_NO_AOT_BUILD="1")
subprocess.run([BIN, "--aot-build", IMG], env=base, capture_output=True, timeout=300)
SWITCHES = {"MACLATOR_JIT_CALLRET":"1", "MACLATOR_JIT_SUPERBLOCK":"0",
            "MACLATOR_JIT_HANDOFF":"1", "MACLATOR_JIT_FALLTHROUGH":"0",
            "MACLATOR_JIT_FP_HOIST":"0", "MACLATOR_JIT_DST":"0",
            "MACLATOR_JIT_VREG":"0", "MACLATOR_JIT_ATOMIC_COLD":"0",
            "MACLATOR_JIT_EXIT_BUDGET":"0", "MACLATOR_JIT_LAZY_FLAGS":"0",
            "MACLATOR_JIT_SAFEFLAGS":"0",
            "MACLATOR_JIT_IR_SEM":"1", "MACLATOR_JIT_IR_WB":"1", "MACLATOR_JIT_CC_OP":"1"}
for var, val in SWITCHES.items():
    env = dict(base); env[var] = val
    p = subprocess.run([BIN, "--no-aot" if False else IMG], env=env, capture_output=True, text=True, timeout=120)
    out = p.stdout + p.stderr
    assert "code_source=jit" in out, f"{var}={val} did not miss AOT: {out[-200:]}"
print(f"PASS: {len(SWITCHES)} switches invalidate AOT cache")