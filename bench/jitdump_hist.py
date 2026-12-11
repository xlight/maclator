#!/usr/bin/env python3
"""Histogram the host instructions emitted by `maclator --jit-dump`."""
import subprocess, sys, collections

def main():
    hexstr = sys.argv[1] if len(sys.argv) > 1 else sys.stdin.read().strip()
    data = bytes.fromhex(hexstr.strip())
    # --jit-dump appends a slot table / const pool after the code, whose absolute
    # (ASLR-dependent) pointer bytes ndisasm would decode as bogus "instructions"
    # -> non-deterministic counts. Slot padding is 0xCC (int3); cut there so only
    # real code is counted (best-effort; may mis-cut if a slot byte is 0xCC).
    cut = data.find(bytes([0xCC]))
    if cut > 0:
        data = data[:cut]
    open("/tmp/mcl-probe/dump.bin", "wb").write(data)
    out = subprocess.run(["ndisasm", "-b", "64", "/tmp/mcl-probe/dump.bin"],
                         capture_output=True, text=True).stdout
    hist = collections.Counter()
    total = 0
    for line in out.splitlines():
        parts = line.split(None, 2)
        if len(parts) < 3:
            continue
        mn = parts[2].split()[0]
        hist[mn] += 1
        total += 1
    print(f"host instructions: {total} bytes: {len(data)}")
    for mn, c in hist.most_common(18):
        print(f"  {mn:<10} {c:>5}  {100*c/total:5.1f}%")

if __name__ == "__main__":
    main()
