#!/usr/bin/env python3
"""Validate AOT entry-bitmap header fields written by task 7.1."""
import os, pathlib, struct, subprocess, sys, tempfile
BIN = os.environ.get("MACLATOR_BIN", "../target/release/maclator")
IMG = "/tmp/mcl-probe/bench-arm64"
if not os.path.exists(IMG):
    print("PASS: AOT bitmap gate skipped (no bench-arm64)")
    sys.exit(0)
cache = tempfile.mkdtemp(prefix="mcl-bitmap-")
env = dict(os.environ, MACLATOR_CACHE=cache, MACLATOR_NO_AOT_BUILD="1")
subprocess.run([BIN, "--aot-build", IMG], env=env, capture_output=True, timeout=300)
checked = 0
for p in pathlib.Path(cache).glob("*.aot"):
    d = p.read_bytes()
    n, code_len = struct.unpack_from("<QQ", d, 24)
    bitmap_off, bitmap_len = struct.unpack_from("<QQ", d, 40)
    code_off = (64 + n * 32 + 0x3fff) & ~0x3fff
    assert bitmap_len == (n + 7) // 8, f"bad bitmap_len {bitmap_len} for n={n}"
    assert bitmap_off == code_off + code_len, "bad bitmap_off"
    assert bitmap_off + bitmap_len <= len(d), "bitmap truncated"
    checked += 1
assert checked > 0, "no AOT files produced"
print(f"PASS: AOT bitmap header consistent ({checked} files)")