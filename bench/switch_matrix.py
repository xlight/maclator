#!/usr/bin/env python3
"""Batch A/B matrix for all optimization switches.

Usage:
  MACLATOR_BIN=... python3 bench/switch_matrix.py --list
  MACLATOR_BIN=... python3 bench/switch_matrix.py --only MACLATOR_JIT_DST
  MACLATOR_BIN=... python3 bench/switch_matrix.py --full
"""
import argparse, glob, os, re, subprocess, sys

BIN = os.environ.get("MACLATOR_BIN", "../target/release/maclator")
IMG = os.environ.get("MACLATOR_IMG", "/tmp/mcl-probe/bench-arm64")
HERE = os.path.dirname(os.path.abspath(__file__))

SWITCHES = {
    "MACLATOR_JIT_DEFERRED_FLAGS": "0",
    "MACLATOR_JIT_WRITE_BACK": "0",
    "MACLATOR_JIT_TBI_MASK": "0",
    "MACLATOR_JIT_RAS": "1",
    "MACLATOR_JIT_NAN_SCALAR": "0",
    "MACLATOR_JIT_NAN_VECTOR": "0",
    "MACLATOR_JIT_MEMFORWARD": "0",
    "MACLATOR_JIT_SHA": "off",
    "MACLATOR_JIT_FMA": "0",
    "MACLATOR_LIBFWD": "0",
    "MACLATOR_JIT_THRESHOLD": "1",
    "MACLATOR_AOT_FULL": "1",
    "MACLATOR_JIT_PACKED_FLAGS": "0",
    "MACLATOR_JIT_LOOP_CACHE": "0",
    "MACLATOR_JIT_REGISTER_BUDGET": "0",
    "MACLATOR_JIT_BUDGET_COLD": "0",
    "MACLATOR_JIT_OPERANDS": "0",
    "MACLATOR_JIT_CSEL_CHAIN": "0",
    "MACLATOR_JIT_IR": "1",
    "MACLATOR_JIT_IR_E": "1",
    "MACLATOR_JIT_IR_LOOPCACHE": "1",
    "MACLATOR_JIT_LAZY_CC": "1",
    "MACLATOR_JIT_PROFILE": "interp-first",
    "MACLATOR_JIT_INTERP_AFTER_SECS": "10",
    "MACLATOR_JIT_IR_FALLBACK": "1",
    "MACLATOR_JIT_IR_SEM": "1",
    "MACLATOR_JIT_IR_WB": "1",
    "MACLATOR_JIT_CC_OP": "1",
    "MACLATOR_JIT_DST": "0",
    "MACLATOR_JIT_VREG": "0",
    "MACLATOR_JIT_FP_HOIST": "0",
    "MACLATOR_JIT_CALLRET": "1",
    "MACLATOR_JIT_SUPERBLOCK": "1",
    "MACLATOR_JIT_FORWARD_GAP": "0",
    "MACLATOR_JIT_CLONE": "1",
    "MACLATOR_JIT_AOT_CHAIN": "1",
    "MACLATOR_JIT_IR_LOWER": "1",
    "MACLATOR_JIT_SUPERBLOCK_BOTH": "1",
    "MACLATOR_JIT_SUPERBLOCK_B": "1",
    "MACLATOR_JIT_B_GAP": "512",
    "MACLATOR_JIT_HANDOFF": "1",
    "MACLATOR_JIT_FALLTHROUGH": "0",
    "MACLATOR_JIT_ATOMIC_COLD": "0",
    "MACLATOR_JIT_EXIT_BUDGET": "0",
    "MACLATOR_JIT_LAZY_FLAGS": "0",
    "MACLATOR_JIT_SAFEFLAGS": "0",
    "MACLATOR_BG_TRANSLATE": "1",
    "MACLATOR_SHARED_CODE": "1",
    "MACLATOR_TRANSLATE_SHARDS": "1",
}

def sysroot():
    roots = sorted(glob.glob(os.path.expanduser("~/maclator-sysroot/*/")))
    return roots[0] if roots else None

def measure(env):
    p = subprocess.run([BIN, "--no-aot", "--sysroot", sysroot(), IMG],
                       env=env, capture_output=True, text=True, timeout=300)
    out = p.stdout + p.stderr
    m = re.search(r"inflation=([0-9.]+).*?host_insn_per_guest=([0-9.]+)", out)
    t = re.search(r"([0-9.]+) ms translating", out)
    if p.returncode != 0 or not m:
        return (p.returncode, "n/a", "n/a", t.group(1) if t else "n/a", out[-120:])
    return (0, m.group(1), m.group(2), t.group(1) if t else "n/a", "")

def full_checks(env):
    scripts = ["check_selftests.py", "check_jq_stress.py", "check_compat.py"]
    for s in scripts:
        p = subprocess.run([sys.executable, os.path.join(HERE, s)], env=env,
                           capture_output=True, text=True, timeout=1200)
        assert p.returncode == 0, (s, p.stdout[-400:], p.stderr[-400:])

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--only")
    ap.add_argument("--full", action="store_true")
    ap.add_argument("--output", help="write Markdown table to this file")
    args = ap.parse_args()
    if args.list:
        for k, v in SWITCHES.items(): print(f"{k}={v}")
        return
    if not os.path.exists(BIN) or not os.path.exists(IMG) or not sysroot():
        print("switch-matrix: missing binary/image/sysroot", file=sys.stderr)
        sys.exit(2)
    configs = [("default", None)]
    for k, v in SWITCHES.items():
        if args.only and k != args.only: continue
        configs.append((f"{k}={v}", (k, v)))
    rows = []
    for name, setting in configs:
        env = dict(os.environ, MACLATOR_STATS="1")
        if setting: env[setting[0]] = setting[1]
        rc, infl, hipg, ms, note = measure(env)
        if args.full and rc == 0: full_checks(env)
        rows.append((name, infl, hipg, ms, "ok" if rc == 0 else f"rc={rc}", note))
        print(f"[switch-matrix] {name}: inflation={infl} hipg={hipg} ms={ms}", file=sys.stderr)
    lines = ["| config | inflation | host_insn_per_guest | translating_ms | status |", "|---|---:|---:|---:|---|"]
    lines += ["| " + " | ".join(str(x) for x in r[:5]) + " |" for r in rows]
    text = "\n".join(lines) + "\n"
    if args.output:
        with open(args.output, "w") as f: f.write(text)
    print(text, end="")

if __name__ == "__main__":
    main()
