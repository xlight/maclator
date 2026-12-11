#!/usr/bin/env python3
"""Compare the direct emitter vs the IR_E block path for a guest block.

The 6.3 "IR default" track needs to know, block by block, whether the IR_E
pipeline emits semantically equivalent code to the monolithic direct emitter.
--jit-dump already routes a *fully liftable* block through the IR_E path when
MACLATOR_JIT_IR=1 MACLATOR_JIT_IR_E=1 (single-word blocks append an SVC the lift
rules reject and fall back to direct, so pass a block ending in a liftable
terminator such as `ret` 0xd65f03c0).

Usage:
  python3 bench/ir_e_diff.py 91000420 d65f03c0
  python3 bench/ir_e_diff.py --json 91000420 d65f03c0
"""
import json, os, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.environ.get("MACLATOR_BIN", os.path.join(ROOT, "target", "release", "maclator"))


def dump(words, ir_e):
    env = dict(os.environ)
    if ir_e:
        env["MACLATOR_JIT_IR"] = "1"
        env["MACLATOR_JIT_IR_E"] = "1"
    else:
        env["MACLATOR_JIT_IR"] = "0"
        env.pop("MACLATOR_JIT_IR_E", None)
    p = subprocess.run([BIN, "--jit-dump", *words], env=env, capture_output=True, text=True, timeout=60)
    out = p.stdout.strip()
    return {"rc": p.returncode, "hex": out, "len": len(out) // 2, "no_lift": out == ""}


def main():
    args = sys.argv[1:]
    as_json = False
    if args and args[0] == "--json":
        as_json = True
        args = args[1:]
    if not args:
        print("usage: ir_e_diff.py [--json] <hex-word>...", file=sys.stderr)
        return 2
    d = dump(args, ir_e=False)
    e = dump(args, ir_e=True)
    equal = d["hex"] == e["hex"] and d["rc"] == e["rc"] == 0
    if as_json:
        print(json.dumps({"words": args, "direct": d, "ir_e": e, "equal": equal}, indent=2))
    else:
        print(f"block   : {' '.join(args)}")
        print(f"direct  : rc={d['rc']} len={d['len']} {d['hex'][:80]}")
        print(f"IR_E    : rc={e['rc']} len={e['len']} {e['hex'][:80]}{'  (no-lift->direct)' if e['no_lift'] else ''}")
        print(f"verdict : {'IDENTICAL' if equal else 'DIFFERS (verify semantic equivalence)'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
