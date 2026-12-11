"""Drive installer conflict detection end to end through the headless `--install` mode.

Builds a disposable arm64 .app, installs it into an isolated home, drops its state entry so the
stored copy becomes an orphan, then installs again and asserts the installer refuses with the
conflict path instead of the tool's raw error.

Usage: check_install_conflict.py [--keep]
"""
import argparse
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--keep", action="store_true")
args = parser.parse_args()

PROGRAM = "int main(void){return 0;}\n"
failures = []
passed = []


def check(name, condition, expected, actual):
    if condition:
        passed.append(name)
        print(f"PASS {name}", flush=True)
    else:
        failures.append(name)
        print(f"FAIL {name}: expected={expected!r} actual={actual!r}", flush=True)


def build_arm64(target: Path):
    subprocess.run(["clang", "-arch", "arm64", "-O0", "-o", str(target), "-x", "c", "-"],
                   input=PROGRAM, text=True, check=True, capture_output=True)
    target.chmod(0o755)


def make_app(parent: Path, name: str, exe: Path) -> Path:
    app = parent / f"{name}.app"
    macos = app / "Contents" / "MacOS"
    macos.mkdir(parents=True)
    shutil.copy2(exe, macos / name)
    (macos / name).chmod(0o755)
    plist = {
        "CFBundleExecutable": name,
        "CFBundleIdentifier": f"com.test.{name.lower().replace(' ', '')}",
        "CFBundleName": name,
        "CFBundleDisplayName": name,
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0",
    }
    (app / "Contents" / "Info.plist").write_bytes(plistlib.dumps(plist))
    return app


def installer_binary(repo: Path) -> Path:
    binary = repo / "apps" / "MaclatorInstaller" / ".build" / "debug" / "MaclatorInstaller"
    if not binary.is_file():
        subprocess.run(["swift", "build"], cwd=repo / "apps" / "MaclatorInstaller",
                       check=True, capture_output=True)
    return binary


def main() -> int:
    repo = Path(__file__).resolve().parent.parent
    binary = installer_binary(repo)
    if not binary.is_file():
        print(f"FAIL installer binary not found: {binary}")
        return 1

    root = Path(tempfile.mkdtemp(prefix="maclator-conflict-"))
    home = root / "home"
    installer_home = root / "installer-home"
    apps_dir = root / "apps"
    for d in (home, installer_home, apps_dir):
        d.mkdir(parents=True)

    env = dict(os.environ)
    env["HOME"] = str(home)
    env["MACLATOR_INSTALLER_HOME"] = str(installer_home)

    plan_file = root / "ready.plan"
    plan_file.write_text("target=/x\ngpu=unset\nsource=auto\nreason=not-chromium\nshim=none\nargv=\n")
    env["MACLATOR_PLAN_FIXTURE"] = str(plan_file)

    try:
        exe = root / "arm-bin"
        build_arm64(exe)
        app = make_app(root, "Conflict", exe)

        def install():
            return subprocess.run(
                # --copy：第一次安装不能把源包搬走，否则第二次没得装。
                [str(binary), "--install", str(app), "--copy", "--apps-dir=" + str(apps_dir)],
                capture_output=True, text=True, env=env, timeout=300)

        # --- 第一次安装：应当成功 ---
        r = install()
        check("first install exits 0", r.returncode == 0, 0, (r.returncode, r.stderr[-400:]))

        store = installer_home / "apps" / "Conflict.app"
        state = installer_home / "state.json"
        check("stored copy exists", store.is_dir(), True, store.is_dir())
        check("state.json written", state.is_file(), True, state.is_file())

        # --- 抹掉记录，让受管副本变成孤儿 ---
        subprocess.run([str(repo / "scripts" / "installer-tool.sh"), "state-del",
                        "com.test.conflict"], capture_output=True, text=True, env=env)
        doc = json.loads(state.read_text()) if state.is_file() else {"apps": []}
        check("state is now empty", doc.get("apps") == [], [], doc.get("apps"))
        check("orphan still on disk", store.is_dir(), True, store.is_dir())
        before = state.read_bytes()

        # --- 第二次安装：应当被冲突拦下 ---
        r2 = install()
        check("second install is refused", r2.returncode != 0, "non-zero", r2.returncode)
        combined = r2.stdout + r2.stderr
        check("conflict names the store path", str(store) in combined, str(store), combined[-500:])
        check("no raw shell error", "error: destination already exists" not in combined,
              "absent", combined[-300:])

        # --- 冲突后孤儿仍在、状态未变 ---
        check("orphan survives the refusal", store.is_dir(), True, store.is_dir())
        check("state.json untouched", state.read_bytes() == before, True,
              state.read_bytes()[:200])

        # --- 中断测试：搬运中途被 kill，最终路径不应有半成品 ---
        big = root / "big.app"
        big.write_bytes(b"\0" * (200 * 1024 * 1024))
        staging = root / "staging"
        staging.mkdir()
        interrupted_dst = root / "interrupted.app"
        proc = subprocess.Popen(
            [str(repo / "scripts" / "installer-tool.sh"), "copy-app", str(big),
             str(interrupted_dst), "--staging-dir=" + str(staging)],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env)
        time.sleep(0.05)
        proc.kill()
        proc.wait(timeout=30)
        check("interrupted copy leaves no half-placed bundle",
              not interrupted_dst.exists(), False, interrupted_dst.exists())

        # --- 收尾：注销测试外壳，别污染 LaunchServices ---
        for entry in (json.loads(before).get("apps") or []):
            wp = entry.get("wrapper_path")
            if wp:
                subprocess.run(["/System/Library/Frameworks/CoreServices.framework/Frameworks/"
                                "LaunchServices.framework/Support/lsregister",
                                "-u", wp], capture_output=True)
    finally:
        if args.keep:
            print(f"fixtures kept in {root}")
        else:
            shutil.rmtree(root, ignore_errors=True)

    print()
    print(f"{len(passed)} passed, {len(failures)} failed")
    if failures:
        print("failed: " + ", ".join(failures))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
