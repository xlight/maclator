#!/usr/bin/env python3
"""Approximate IR lift coverage over a Mach-O __text section.

Samples instruction words in order, asks `maclator --ir-lift` how many it
lifts, and reports the ratio. This is a coverage probe, not a correctness test.
"""
import struct, subprocess, sys, os

def text_section(path):
    d = open(path, "rb").read()
    magic = struct.unpack_from("<I", d, 0)[0]
    off = 0
    if magic in (0xcafebabe, 0xbebafeca):
        off = 4096  # fat: crude, take first slice header offset
        nfat = struct.unpack_from(">I", d, 4)[0]
        off = struct.unpack_from(">I", d, 16)[2] if nfat else 4096
    ncmds = struct.unpack_from("<I", d, off + 16)[0]
    p = off + 32
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", d, p)
        if cmd == 0x19:
            nsects = struct.unpack_from("<I", d, p + 64)[0]
            s = p + 72
            for _ in range(nsects):
                name = d[s:s+16].rstrip(b"\x00")
                seg = d[s+16:s+32].rstrip(b"\x00")
                if name == b"__text" and seg == b"__TEXT":
                    fo = struct.unpack_from("<I", d, s + 48)[0]
                    sz = struct.unpack_from("<Q", d, s + 40)[0]
                    return d, off + fo, sz
                s += 80
        p += size
    return d, None, 0

def main():
    path = sys.argv[1]
    chunk = int(sys.argv[2]) if len(sys.argv) > 2 else 200
    d, off, sz = text_section(path)
    if off is None:
        print("no __text"); return 1
    n = sz // 4
    covered = total = 0
    lower_ok = chunks = 0
    for base in range(0, n, chunk):
        words = [struct.unpack_from("<I", d, off + 4*i)[0] for i in range(base, min(base+chunk, n))]
        hexes = [f"{w:08x}" for w in words]
        out = subprocess.run(["./target/release/maclator", "--ir-lift", *hexes],
                             capture_output=True, text=True).stdout
        for tok in out.split():
            if tok.startswith("covered="):
                c = int(tok.split("=")[1].split("/")[0]); t = int(tok.split("=")[1].split("/")[1])
                covered += c; total += t
        out2 = subprocess.run(["./target/release/maclator", "--ir-lower", *hexes],
                              capture_output=True, text=True).stdout
        chunks += 1
        if "ir-lower: ok" in out2:
            lower_ok += 1
    print(f"{path}: covered {covered}/{total} = {100.0*covered/max(total,1):.2f}% (lowerable {lower_ok}/{chunks} blocks)")
    return 0

if __name__ == "__main__":
    sys.exit(main())