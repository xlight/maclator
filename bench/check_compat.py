#!/usr/bin/env python3
"""Compatibility smoke test for bench/apps (both online and AOT can be used)."""
import argparse, json, os, subprocess, sys
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.environ.get("MACLATOR_BIN", os.path.join(ROOT, "target", "release", "maclator"))
SYS = os.environ.get("MACLATOR_SYSROOT")
if not SYS:
    import glob
    cands = sorted(glob.glob(os.path.expanduser("~/maclator-sysroot/*/")))
    SYS = cands[0].rstrip("/") if cands else ""
assert SYS and os.path.isfile(os.path.join(SYS, "dyld_shared_cache_arm64e")), "missing sysroot"

parser = argparse.ArgumentParser(add_help=True)
parser.add_argument("--repacked", metavar="APP", help="check one repacked .app instead of bench/apps")
parser.add_argument("--plan", metavar="JSON", help="read a plan JSON and check its repacked/output app")
args = parser.parse_args()

def check_repacked(app):
    exe = subprocess.run(["/usr/libexec/PlistBuddy", "-c", "Print :CFBundleExecutable",
                          os.path.join(app, "Contents/Info.plist")],
                         capture_output=True, text=True).stdout.strip()
    env = dict(os.environ); env["ELECTRON_RUN_AS_NODE"] = "1"
    p = subprocess.run([os.path.join(app, "Contents/MacOS", exe), "-e",
                        "console.log(process.versions.electron, process.versions.chrome, process.versions.modules)"],
                       env=env, capture_output=True, text=True, timeout=60)
    out = p.stdout.strip().split()
    assert p.returncode == 0 and len(out) >= 3, f"repacked app failed: {p.stderr[:200]}"
    assert out[0] == "43.9.1" and out[1].startswith("150.") and out[2] == "148", f"unexpected versions: {out}"
    print(f"OK repacked: electron={out[0]} chrome={out[1]} abi={out[2]}")

if args.repacked:
    check_repacked(args.repacked); print("PASS: repacked app check"); sys.exit(0)
if args.plan:
    payload = json.load(open(args.plan))
    app = payload.get("repacked_app") or payload.get("output_app") or (payload.get("artifacts") or {}).get("output_app", {}).get("path")
    assert app, "plan has no repacked_app/output_app path"
    check_repacked(app); print("PASS: plan-driven repacked app check"); sys.exit(0)

CHECKS = [
    ("bench/apps/cli/bin/rg", ["--version"], "ripgrep"),
    ("bench/apps/cli/bin/fd", ["--version"], "fd"),
    ("bench/apps/cli/bin/jq", ["--version"], "jq"),
    ("bench/apps/chromium/Chromium.app/Contents/MacOS/Chromium", ["--version"], "Chromium"),
    ("bench/apps/codex-arm64/ChatGPT.app/Contents/MacOS/ChatGPT", ["--version"], "26."),
]
for path, args, needle in CHECKS:
    p = subprocess.run([BIN, "--no-aot", "--sysroot", SYS, os.path.join(ROOT, path)] + args,
                       capture_output=True, text=True, timeout=300)
    out = (p.stdout + p.stderr).strip()
    assert p.returncode == 0 and needle in out, f"{path}: rc={p.returncode} out={out[:120]!r}"
    print(f"OK {path}: {out.splitlines()[0][:70]}")
for label, path in [
    ("vscode", "bench/apps/vscode/Visual Studio Code.app/Contents/MacOS/Code"),
    ("dsh-arm64", "bench/apps/dsh/arm64/DeepSeek Harness.app/Contents/MacOS/DeepSeek Harness"),
]:
    env = dict(os.environ); env["ELECTRON_RUN_AS_NODE"] = "1"
    p = subprocess.run([BIN, "--no-aot", "--sysroot", SYS, os.path.join(ROOT, path), "-e", "console.log('OK')"],
                       env=env, capture_output=True, text=True, timeout=300)
    assert p.returncode == 0 and "OK" in p.stdout, f"{label}: rc={p.returncode} out={p.stdout[:120]!r}"
    print(f"OK {label}")
print("PASS: all bench/apps compatibility checks")