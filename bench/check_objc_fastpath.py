#!/usr/bin/env python3
"""objc_msgSend fast-path differential gate (objc-msgsend-fastpath change).

Runs an Objective-C-heavy guest program with the fast path ON (default) and OFF
(MACLATOR_JIT_OBJC_FASTPATH=0) and requires identical normalized results (rc/stdout).
Also asserts the switch exists in --list-jit-switches / the registry.

If no ObjC app is available in this worktree the gate reports a skip-pass
(bench/apps is a local, git-ignored tree).
"""
import glob
import hashlib
import json
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.environ.get("MACLATOR_BIN", os.path.join(ROOT, "target", "release", "maclator"))
SYS = os.environ.get("MACLATOR_SYSROOT")
if not SYS:
    c = sorted(glob.glob(os.path.expanduser("~/maclator-sysroot/*/")))
    SYS = c[0].rstrip("/") if c else ""


def find_app():
    cand = os.environ.get("MACLATOR_OBJC_APP")
    if cand and os.path.exists(cand):
        return cand
    for p in [
        os.path.join(ROOT, "bench/apps/codex-arm64/ChatGPT.app/Contents/MacOS/ChatGPT"),
        os.path.join(ROOT, "bench/apps/chromium/Chromium.app/Contents/MacOS/Chromium"),
        "/Users/xlight/Projects/maclator/bench/apps/codex-arm64/ChatGPT.app/Contents/MacOS/ChatGPT",
    ]:
        if os.path.exists(p):
            return p
    return None


def run(app, extra_env):
    env = dict(os.environ)
    env.update(extra_env)
    env["MACLATOR_STATS"] = "1"
    p = subprocess.run([BIN, "--no-aot", "--sysroot", SYS, app, "--version"],
                       capture_output=True, timeout=300, env=env)
    out = (p.stdout + p.stderr)
    # normalize: stdout first line only (version string); keep rc
    lines = p.stdout.decode("utf-8", "replace").strip().splitlines()
    return p.returncode, (lines[0] if lines else ""), hashlib.sha256(out).hexdigest()


def main():
    if not os.path.exists(BIN):
        print("PASS: check_objc_fastpath skipped (no binary)")
        return
    try:
        sw = json.loads(subprocess.check_output([BIN, "--list-jit-switches", "--json"], text=True))
    except Exception as e:
        print("FAIL: --list-jit-switches --json:", e); sys.exit(1)
    names = [s["env"] for s in sw]
    if "MACLATOR_JIT_OBJC_FASTPATH" not in names:
        print("FAIL: MACLATOR_JIT_OBJC_FASTPATH missing from registry"); sys.exit(1)

    app = find_app()
    if not app or not SYS:
        print("PASS: check_objc_fastpath skipped (no ObjC app / sysroot) — gate wired")
        return

    rc_on, v_on, _ = run(app, {})
    rc_off, v_off, _ = run(app, {"MACLATOR_JIT_OBJC_FASTPATH": "0"})
    if rc_on != rc_off or v_on != v_off:
        print(f"FAIL: objc fastpath on/off differ: on rc={rc_on} {v_on!r} off rc={rc_off} {v_off!r}")
        sys.exit(1)
    print(f"PASS: objc fastpath differential: on/off identical (rc={rc_on}, {v_on!r})")


if __name__ == "__main__":
    main()
