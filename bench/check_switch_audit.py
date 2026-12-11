#!/usr/bin/env python3
"""Audit that every JIT optimization env switch is recorded in switch_matrix.py."""
import os, re, subprocess, sys
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

ALLOW = {
    "MACLATOR_JIT_FIXED_LHS", "MACLATOR_JIT_COUNTS", "MACLATOR_JIT_THRESHOLD",
    "MACLATOR_JIT_DISABLE", "MACLATOR_JIT_VERIFY", "MACLATOR_JIT_IR_VERIFY",
    "MACLATOR_JIT_IR_CODE", "MACLATOR_DISAS", "MACLATOR_TRACE", "MACLATOR_TRACE_FILE",
    "MACLATOR_SPIN_DEBUG", "MACLATOR_STATS", "MACLATOR_FALLBACK_HIST",
    "MACLATOR_SELFTEST_MEM", "MACLATOR_SELFTEST_SIMDMEM", "MACLATOR_SELFTEST_SIMD_SEQ",
    "MACLATOR_WL_LOG", "MACLATOR_WL_NO_OWNER", "MACLATOR_AOT_MAX_CODE", "MACLATOR_AOT_SYNC",
    "MACLATOR_AOT_FULL", "MACLATOR_NO_AOT_BUILD", "MACLATOR_CACHE", "MACLATOR_SYSROOT",
    "MACLATOR_NO_COMMPAGE", "MACLATOR_GPU", "MACLATOR_GPU_BRIDGE", "MACLATOR_GPU_DIR",
    "MACLATOR_GPU_ONLY", "MACLATOR_GPU_SPIN",
}

code = subprocess.check_output(["bash", "-lc", f"grep -rhoE 'MACLATOR_[A-Z0-9_]+' {ROOT}/crates/maclator/src --include=*.rs | sort -u"], text=True).split()
matrix_text = open(os.path.join(ROOT, "bench", "switch_matrix.py")).read()
matrix = set(re.findall(r"MACLATOR_[A-Z0-9_]+", matrix_text))
# JIT codegen optimization switches: MACLATOR_JIT_* plus shared/background knobs
expected = {v for v in code if v.startswith("MACLATOR_JIT_") or v in {"MACLATOR_BG_TRANSLATE", "MACLATOR_SHARED_CODE", "MACLATOR_TRANSLATE_SHARDS", "MACLATOR_LIBFWD", "MACLATOR_AOT_FULL"}}
missing = sorted(expected - matrix - ALLOW)
# Every matrix switch must also be present in the performance document.
perf_text = open(os.path.join(ROOT, "docs", "PERFORMANCE.md")).read()
perf = set(re.findall(r"MACLATOR_[A-Z0-9_]+", perf_text))
undocumented = sorted((matrix - perf) - {"MACLATOR_BIN", "MACLATOR_IMG"})
if undocumented:
    print("FAIL: switch_matrix entries missing from docs/PERFORMANCE.md:")
    for v in undocumented: print(" ", v)
    sys.exit(1)
if missing:
    print("FAIL: optimization switches missing from switch_matrix.py:")
    for v in missing: print(" ", v)
    sys.exit(1)
print(f"PASS: {len(expected)} JIT switches accounted for ({len(missing)} missing)")