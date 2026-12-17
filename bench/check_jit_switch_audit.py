#!/usr/bin/env python3
"""Audit the JIT optimization switch registry (jit-switch-registry change).

Four-way consistency:
  1. every MACLATOR_JIT_* read in crates/maclator/src is in the registry (and vice versa)
  2. every affects_codegen registry entry has a unique flag_bit < 32
  3. docs/PERFORMANCE.md mentions every registry id and no unregistered JIT switch name
  4. switch_matrix.py no longer carries a hardcoded switch table (reads --list-jit-switches --json)
"""
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.environ.get("MACLATOR_BIN", os.path.join(ROOT, "target", "release", "maclator"))
DOC = os.path.join(ROOT, "docs", "PERFORMANCE.md")


def fail(msg):
    print("FAIL: " + msg)
    sys.exit(1)


def code_switch_names():
    """Returns (env names still referenced in code, JIT ids referenced in code)."""
    src = os.path.join(ROOT, "crates", "maclator", "src")
    names = set()
    ids = set()
    for dirpath, _, files in os.walk(src):
        for fn in files:
            if not fn.endswith(".rs"):
                continue
            # the registry itself is the source of truth; selftest-only names are not switches
            if fn == "switch_registry.rs" or fn.endswith("_selftest.rs"):
                continue
            text = open(os.path.join(dirpath, fn), errors="ignore").read()
            names |= set(re.findall(r"MACLATOR_JIT_[A-Z0-9_]+", text))
            ids |= set(re.findall(r"JIT-\d{3}", text))
    return names, ids


def main():
    try:
        out = subprocess.check_output([BIN, "--list-jit-switches", "--json"], text=True)
        reg = json.loads(out)
    except Exception as e:  # noqa: BLE001
        fail(f"cannot run --list-jit-switches --json: {e}")

    if not isinstance(reg, list) or not reg:
        fail("--list-jit-switches --json is not a non-empty JSON array")

    by_env = {}
    for s in reg:
        for k in ("id", "env", "kind", "default", "affects_codegen", "flag_bit", "description"):
            if k not in s:
                fail(f"registry entry missing field {k}: {s}")
        if not re.fullmatch(r"JIT-\d{3}", s["id"]):
            fail(f"bad id {s['id']}")
        by_env[s["env"]] = s

    envs = set(by_env)

    # 1. every MACLATOR_JIT_* env name still in code must be registered, and every
    #    registry id must be referenced by code (reads now go through switch_registry ids).
    code, code_ids = code_switch_names()
    missing = sorted(code - envs)
    if missing:
        fail("MACLATOR_JIT_* read in code but not registered: " + ", ".join(missing))
    unread = sorted(set(s["id"] for s in reg) - code_ids)
    if unread:
        fail("registry ids never referenced in code: " + ", ".join(unread))

    # 2. flag bits: every affects_codegen entry has a unique bit < 32; non-codegen must not
    bits = {}
    for s in reg:
        ac = bool(s["affects_codegen"])
        fb = s["flag_bit"]
        if ac != (fb is not None):
            fail(f"{s['id']}: affects_codegen={ac} but flag_bit={fb}")
        if ac:
            if not isinstance(fb, int) or not (0 <= fb < 32):
                fail(f"{s['id']}: bad flag_bit {fb}")
            if fb in bits:
                fail(f"duplicate flag_bit {fb}: {bits[fb]} and {s['id']}")
            bits[fb] = s["id"]

    # 3. docs: every id appears, no unregistered MACLATOR_JIT_ names remain
    doc = open(DOC, errors="ignore").read()
    for s in reg:
        if s["id"] not in doc:
            fail(f"docs/PERFORMANCE.md does not mention registry id {s['id']}")
    docnames = set(re.findall(r"MACLATOR_JIT_[A-Z0-9_]+", doc))
    stale = sorted(docnames - envs)
    if stale:
        fail("docs/PERFORMANCE.md still mentions unregistered (stale) JIT switches: " + ", ".join(stale[:20]) + (" ..." if len(stale) > 20 else ""))

    # 4. switch_matrix.py must not contain a stale hardcoded switch dict
    sm = open(os.path.join(ROOT, "bench", "switch_matrix.py"), errors="ignore").read()
    if "MACLATOR_JIT_" in sm and "--list-jit-switches" not in sm:
        fail("switch_matrix.py still has a hardcoded switch list (not reading --list-jit-switches)")

    print(f"PASS: jit switch audit: {len(reg)} registry entries, {len(bits)} codegen flag bits, docs aligned")


if __name__ == "__main__":
    main()
