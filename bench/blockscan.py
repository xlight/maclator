#!/usr/bin/env python3
"""Format the JSON from `maclator --blockscan <binary>` into a readable report.

Reads JSON from stdin or a file argument. Rejects unknown schema versions
instead of silently ignoring fields the formatter does not understand.
"""
import json
import sys

SCHEMA = 1


def main():
    args = sys.argv[1:]
    if len(args) > 1:
        print("usage: blockscan.py [report.json]", file=sys.stderr)
        return 2
    src = open(args[0], encoding="utf-8").read() if args else sys.stdin.read()
    try:
        d = json.loads(src)
    except json.JSONDecodeError as e:
        print(f"blockscan: invalid JSON: {e}", file=sys.stderr)
        return 1
    schema = d.get("schema")
    if schema != SCHEMA:
        print(f"blockscan: unsupported schema {schema!r} (expected {SCHEMA})", file=sys.stderr)
        return 1
    print(f"file: {d['file']}")
    ins = d["instructions"]
    blocks = d["blocks"]
    avg = d["avg_block_len"]
    print(f"instructions={ins} blocks={blocks} avg_block_len={avg:.2f}")
    one = d["one_insn_blocks"]
    short = d["two_or_fewer_blocks"]
    lea = d["lea_candidates"]
    print(f"1-insn blocks={one} <=2-insn blocks={short} lea candidates={lea}")
    hist = d.get("block_len_hist", {})
    if hist:
        keys = sorted(hist, key=int)[:16]
        print("block length (len:count):", " ".join(f"{k}:{hist[k]}" for k in keys))
    # `ic` is the catch-all terminator bucket (IC IVAU, PAC, ...), not a fallback class.
    for title, key in (("terminators (ic = other)", "terminators"), ("instruction classes", "classes")):
        h = d.get(key, {})
        if h:
            total = sum(h.values()) or 1
            items = sorted(h.items(), key=lambda kv: -kv[1])[:10]
            print(title + ":", " ".join(f"{k}={v}({100*v/total:.0f}%)" for k, v in items))
    return 0


if __name__ == "__main__":
    sys.exit(main())