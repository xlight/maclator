#!/usr/bin/env python3
"""Batch A/B matrix for all optimization switches.

Usage:
  MACLATOR_BIN=... python3 bench/switch_matrix.py --list
  MACLATOR_BIN=... python3 bench/switch_matrix.py --only <SWITCH_ENV>
  MACLATOR_BIN=... python3 bench/switch_matrix.py --full
"""
import argparse, glob, json, os, re, subprocess, sys

BIN = os.environ.get("MACLATOR_BIN", "../target/release/maclator")
IMG = os.environ.get("MACLATOR_IMG", "/tmp/mcl-probe/bench-arm64")
HERE = os.path.dirname(os.path.abspath(__file__))

def _load_switches():
    """Derive the A/B matrix from `maclator --list-jit-switches --json` (single source of truth).

    Replaces the stale fork-era hardcoded switch dict. A "flip" value is the value that
    differs from each switch default.
    """
    try:
        out = subprocess.check_output([BIN, "--list-jit-switches", "--json"], text=True)
        data = json.loads(out)
    except Exception as e:
        print(f"switch-matrix: cannot read --list-jit-switches from {BIN}: {e}", file=sys.stderr)
        return {}
    sw = {}
    for s in data:
        if s["kind"] == "bool":
            sw[s["env"]] = "0" if s["default"] == "on" else "1"
        elif s["kind"] in ("presence", "numeric"):
            sw[s["env"]] = "1"
        # list kind (e.g. MACLATOR_JIT_DISABLE) has no single flip value
    return sw

SWITCHES = _load_switches()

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
