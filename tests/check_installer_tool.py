"""Exercise installer-tool.sh (arch detection, sanitization, state, runtime, plan, icons, file ops, dmg).

Builds disposable `.app` bundles, fake sysroots and disk images in a temp directory, drives
every subcommand of scripts/installer-tool.sh, and asserts the k=v contract plus exit codes.
Nothing is ever written outside the temp directory (HOME and MACLATOR_INSTALLER_HOME point
inside it), and mounted images are always detached.

MACLATOR_PLAN_FIXTURE wires a canned --dry-run plan for the plan-parsing and badge-state
suites so they stay deterministic; the wrapper repaint path is the only piece that needs a
real maclator binary, and it is exercised through MACLATOR_BIN where noted.

Usage: check_installer_tool.py <installer-tool> [--keep]
"""
import argparse
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("tool", type=Path)
parser.add_argument("--keep", action="store_true", help="keep the fixture directory")
args = parser.parse_args()
tool = args.tool.resolve()

PROGRAM = "int main(void){return 0;}\n"

XML_PLIST = (
    '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<plist><dict><key>CFBundleExecutable</key><string>{exe}</string>{extra}</dict></plist>\n'
)
BINARY_PLIST = b"bplist00\x00\x01\x02\x03 deliberately unparsable"

failures = []
passed = []


def check(name, condition, expected, actual):
    if condition:
        passed.append(name)
        print(f"PASS {name}", flush=True)
    else:
        failures.append(name)
        print(f"FAIL {name}: expected={expected!r} actual={actual!r}", flush=True)


def run_tool(*cmd, env=None, input=None, timeout=120):
    """Run the tool with a scrubbed environment; callers add what they need."""
    base = {
        "HOME": os.environ["TEST_HOME"],
        "MACLATOR_INSTALLER_HOME": os.environ["TEST_INSTALLER_HOME"],
        "PATH": os.environ.get("PATH", "/usr/bin:/bin:/usr/sbin:/sbin"),
        "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
    }
    run_env = dict(base, **(env or {}))
    return subprocess.run(
        [str(tool), *cmd], input=input, capture_output=True, text=True,
        env=run_env, timeout=timeout,
    )


def fields(result):
    out = {}
    for line in result.stdout.splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            if key:
                out[key] = value
    return out


def run_script(argv, env=None, timeout=180):
    """跑同目录下的其它脚本（render-icon.sh 这种）。argv 的第一项是脚本名。"""
    script = tool.parent / argv[0]
    base = {
        "HOME": os.environ["TEST_HOME"],
        "MACLATOR_INSTALLER_HOME": os.environ["TEST_INSTALLER_HOME"],
        "PATH": os.environ.get("PATH", "/usr/bin:/bin:/usr/sbin:/sbin"),
        "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
    }
    run_env = dict(base, **(env or {}))
    return subprocess.run(
        [str(script), *argv[1:]], capture_output=True, text=True,
        env=run_env, timeout=timeout,
    )


# 顶层辅助函数：编译 FIXTURE_C 指定的 C 源码。
def clang(target, *archs):
    src = FIXTURE_C
    cmd = ["clang", *(a for pair in (("-arch", a) for a in archs) for a in pair),
           "-O0", "-o", str(target), str(src)]
    subprocess.run(cmd, check=True)
    os.chmod(target, 0o755)


FIXTURE_C = None


def bundle(parent, name, plist, executables, frameworks=()):
    """executables: {filename: Path-to-built-binary}; copied + chmod 755."""
    app = parent / f"{name}.app"
    macos = app / "Contents" / "MacOS"
    macos.mkdir(parents=True)
    (app / "Contents" / "Info.plist").write_bytes(plist)
    for filename, payload in executables.items():
        target = macos / filename
        shutil.copy2(payload, target)
        target.chmod(0o755)
    for framework in frameworks:
        (app / "Contents" / "Frameworks" / framework).mkdir(parents=True)
    return app


def dmg_from(root, name, srcdir):
    """Create a read-only HFS+ image containing `srcdir`'s contents at its root."""
    path = root / f"{name}.dmg"
    subprocess.run([
        "hdiutil", "create", "-size", "16m", "-fs", "HFS+",
        "-volname", name, "-srcfolder", str(srcdir), "-ov", "-quiet", str(path),
    ], check=True, capture_output=True)
    return path


class Mounted:
    """Context manager: attach read-only, yield mount point, always detach."""

    def __init__(self, image):
        self.image = image
        self.mount = None

    def __enter__(self):
        result = subprocess.run(
            ["hdiutil", "attach", "-nobrowse", "-readonly", "-plist", str(self.image)],
            capture_output=True, text=True, check=True, timeout=120)
        info = plistlib.loads(result.stdout.encode())
        for entity in info.get("system-entities", []):
            mount = entity.get("mount-point")
            if mount:
                self.mount = mount
                return mount
        raise AssertionError(f"no mount point parsed for {self.image}")

    def __exit__(self, *exc):
        if self.mount:
            subprocess.run(["hdiutil", "detach", self.mount],
                           capture_output=True, timeout=120)
        return False


# ===========================================================================
# Suite 1: arch — five slice forms plus the three failure shapes.
# ===========================================================================

def suite_arch(root):
    bins = {}
    for tag, archs in {
        "arm": ("arm64",),
        "arm64e": ("arm64e",),
        "mix": ("arm64", "arm64e"),
        "x86": ("x86_64",),
        "x86h": ("x86_64h",),
        "uni": ("x86_64", "arm64"),
    }.items():
        target = root / f"slice-{tag}"
        clang(target, *archs)
        bins[tag] = target

    cases = [
        ("Arm", {"Arm": bins["arm"]}, "arm64-only"),
        ("ArmE", {"ArmE": bins["arm64e"]}, "arm64-only"),
        ("ArmMix", {"ArmMix": bins["mix"]}, "arm64-only"),
        ("Inte", {"Inte": bins["x86"]}, "x86_64-only"),
        ("IntH", {"IntH": bins["x86h"]}, "x86_64-only"),
        ("Uni", {"Uni": bins["uni"]}, "universal"),
    ]
    for name, exes, want in cases:
        b = bundle(root / "arch-bundles", name,
                   XML_PLIST.format(exe=name, extra="").encode(), exes)
        r = run_tool("arch", str(b))
        f = fields(r)
        check(f"arch {name} -> {want}",
              r.returncode == 0 and f.get("arch") == want,
              f"exit=0 arch={want}", (r.returncode, f.get("arch"), r.stderr[-160:]))

    nf = bundle(root / "arch-nf", "Plain", b"not a plist at all",
                {"Plain": bins["arm"]})
    r = run_tool("arch", str(nf))
    check("arch works without a plist", r.returncode == 0
          and fields(r).get("arch") == "arm64-only", "arm64-only", r.stdout[-80:])

    amb = bundle(root / "arch-amb", "Amb", BINARY_PLIST,
                 {"One": bins["arm"], "Two": bins["arm"]})
    r = run_tool("arch", str(amb))
    check("arch ambiguous lists candidates",
          r.returncode != 0 and "has several executables" in r.stderr
          and "One" in r.stderr and "Two" in r.stderr,
          "exit!=0 naming both candidates", (r.returncode, r.stderr[-220:]))

    empty = amb.parent / "Empty.app"
    (empty / "Contents" / "MacOS").mkdir(parents=True)
    (empty / "Contents" / "Info.plist").write_bytes(b"<plist/>")
    r = run_tool("arch", str(empty))
    check("arch with no executable fails plainly", r.returncode != 0
          and "has no executable" in r.stderr, "exit!=0 'has no executable'", (r.returncode, r.stderr[-160:]))

    r = run_tool("arch", str(root / "does-not-exist.app"))
    check("arch rejects a non-bundle", r.returncode != 0,
          "exit!=0", (r.returncode, r.stderr[-120:]))

    chmodded = bundle(root / "arch-mode", "Chmod", BINARY_PLIST, {"Chmod": bins["arm"]})
    (chmodded / "Contents" / "MacOS" / "Chmod").chmod(0o644)
    r = run_tool("arch", str(chmodded))
    check("arch ignores a non-executable main", r.returncode != 0
          and "has no executable" in r.stderr, "exit!=0 (mirrors the Rust mode check)",
          (r.returncode, r.stderr[-160:]))


# ===========================================================================
# Suite 2: sanitize + identity + log-name + assert-inside.
# ===========================================================================

def suite_sanitize(root, arm_bin):
    def name(s):
        r = run_tool("sanitize-name", s)
        return r.returncode, fields(r).get("name", "")

    cases = [
        ("../../tmp/pwned", "tmppwned"),
        ("  ...Foo.  ", "Foo"),
        ("::Evil::", "Evil"),
        ("a:b", "ab"),
        ("", ""),
        ("...", ""),
        ("Firefox", "Firefox"),
        ("Visual Studio Code", "Visual Studio Code"),
    ]
    for text, want in cases:
        rc, got = name(text)
        check(f"sanitize-name {text!r}", rc == 0 and got == want,
              f"exit=0 name={want!r}", (rc, got))
    rc, got = name("\x01bad\x7fend")
    check("sanitize-name drops control characters", rc == 0 and got == "badend",
          "name=badend", (rc, got))
    long_name = "长" * 300
    rc, got = name(long_name)
    raw = got.encode("utf-8")
    try:
        raw.decode("utf-8")
        intact = True
    except UnicodeDecodeError:
        intact = False
    check("sanitize-name truncates long names without splitting UTF-8",
          rc == 0 and len(raw) <= 200 and intact, "<=200 bytes, valid UTF-8", (rc, len(raw), intact))

    evil_id = "com.x/../../evil"
    r = run_tool("sanitize-id", evil_id)
    got = fields(r).get("id", "")
    import re as _re
    ok = (r.returncode == 0 and _re.fullmatch(r"[A-Za-z0-9.-]+", got) is not None
          and _re.fullmatch(r"[0-9a-f]{8}", got.rsplit("-", 1)[-1]) is not None
          and got.startswith("com.x"))
    check("sanitize-id legalizes a malicious id with a hash suffix",
          ok, "id=com.x....evil-<8 hex> plus wrapper_id=...", (r.returncode, got))
    wid = fields(r).get("wrapper_id", "")
    check("sanitize-id spells the wrapper id",
          wid == f"com.maclator.wrapper.{got}", f"com.maclator.wrapper.{got}", wid)
    r = run_tool("sanitize-id", "com.apple.finder")
    check("sanitize-id leaves a legal id unchanged",
          fields(r).get("id") == "com.apple.finder", "com.apple.finder", fields(r).get("id"))

    evil = bundle(root / "evil", "Evil",
                  (XML_PLIST.format(exe="Evil", extra="<key>CFBundleName</key><string>../../tmp/pwned</string>"
                   "<key>CFBundleIdentifier</key><string>com.x/../../evil</string>").encode()),
                  {"Evil": bins_arm(root)})
    r = run_tool("identity", str(evil))
    got_name = fields(r).get("name", ""); got_disp = fields(r).get("display_name", "")
    got_wid = fields(r).get("wrapper_id", "")
    check("identity keeps the wrapper name inside /Applications", "/" not in got_name
          and not got_name.startswith("."), "plain name", (got_name, got_disp, got_wid))
    check("identity sanitizes the display name", "/" not in got_disp, "no slash", got_disp)
    check("identity emits a legal wrapper id",
          got_wid.startswith("com.maclator.wrapper.") and "/" not in got_wid,
          "com.maclator.wrapper.*", got_wid)

    l1 = name_of("log-name", ["/Users/x/.maclator/apps/A.app"])
    l2 = name_of("log-name", ["/Users/x/.maclator/apps/B.app"])
    l1b = name_of("log-name", ["/Users/x/.maclator/apps/A.app"])
    check("log-name is stable per path", l1 == l1b and l1, "same input, same output", (l1, l1b))
    check("log-name differs per app", bool(l1) and l1 != l2, "different outputs", (l1, l2))
    check("log-name has no path separators", "/" not in l1, "single token", l1)

    r = run_tool("assert-inside", "/Applications/Evil.app", "/Applications")
    check("assert-inside accepts a path inside", r.returncode == 0, "exit=0", r.returncode)
    for badpath in ("/tmp/pwned.app", "/Applications/../tmp/pwned.app", "/Applications"):
        r = run_tool("assert-inside", badpath, "/Applications")
        check(f"assert-inside rejects {badpath}", r.returncode != 0,
              "exit!=0", (r.returncode, r.stderr[-120:]))
    real = root / "realdir"
    real.mkdir()
    (root / "link").symlink_to(real, target_is_directory=True)
    r = run_tool("assert-inside", str(root / "link" / "X.app"), str(root / "link"))
    check("assert-inside resolves symlinked parents", r.returncode == 0, "exit=0", r.returncode)


# ===========================================================================
# Suite 4: runtime discovery (mirrors paths::discover_sysroot + gpu search).
# ===========================================================================

def suite_runtime(root, home):
    base = {
        "HOME": str(home),
        "MACLATOR_INSTALLER_HOME": str(home / ".maclator"),
    }

    def rt(env=None):
        merged = dict(base)
        merged.update(env or {})
        return run_tool("runtime", env=merged)

    r = rt()
    f = fields(r)
    check("runtime with nothing installed", f.get("sysroot") == ""
          and f.get("dyld") == "/usr/lib/dyld" and f.get("shim") == "missing"
          and f.get("bridge") == "missing",
          "sysroot=, dyld=/usr/lib/dyld, shim/bridge missing", (f, r.returncode))

    (home / "maclator-sysroot" / "22G120__X").mkdir(parents=True)
    (home / "maclator-sysroot" / "9A100__X").mkdir(parents=True)
    for d in ("22G120__X", "9A100__X"):
        (home / "maclator-sysroot" / d / "dyld_shared_cache_arm64e").write_bytes(b"cache")
    f = fields(rt())
    check("runtime picks the sorted-last sysroot",
          f.get("sysroot") == str(home / "maclator-sysroot" / "9A100__X"),
          "9A100__X", f.get("sysroot"))

    override = home / "env-sysroot"
    override.mkdir()
    (override / "dyld_shared_cache_arm64e").write_bytes(b"cache")
    f = fields(rt({"MACLATOR_SYSROOT": str(override)}))
    check("MACLATOR_SYSROOT wins", f.get("sysroot") == str(override), str(override), f.get("sysroot"))

    cfg = home / ".maclator" / "sysroot"
    cfg.parent.mkdir(parents=True, exist_ok=True)
    cfg.mkdir()
    (cfg / "dyld_shared_cache_arm64e").write_bytes(b"cache")
    f = fields(rt())
    check("~/.maclator/sysroot as a directory wins over maclator-sysroot",
          f.get("sysroot") == str(cfg), str(cfg), f.get("sysroot"))
    shutil.rmtree(cfg)
    pointed = home / "target-sysroot"
    pointed.mkdir()
    (pointed / "dyld_shared_cache_arm64e").write_bytes(b"cache")
    cfg.write_text(f"  {pointed}  \n", encoding="utf-8")
    f = fields(rt())
    check("~/.maclator/sysroot as a pointer file is read through",
          f.get("sysroot") == str(pointed), str(pointed), f.get("sysroot"))
    cfg.unlink()

    here = home / "maclator-sysroot" / "22G120__X"
    (here / "dyld").write_bytes(b"fake dyld")
    (here / "sysroot.json").write_text(
        json.dumps({"schema": 1, "version": "13.6", "build": "22G120", "device": "Mac14,2", "dyld": ""}),
        encoding="utf-8")
    shutil.rmtree(home / "maclator-sysroot" / "9A100__X", ignore_errors=True)
    f = fields(rt())
    check("the sysroot's own dyld wins over the host dyld",
          f.get("dyld") == str(here / "dyld"), str(here / "dyld"), f.get("dyld"))
    check("guest version and build come from sysroot.json",
          f.get("guest_version") == "13.6" and f.get("guest_build") == "22G120",
          "13.6 / 22G120", (f.get("guest_version"), f.get("guest_build")))
    (here / "dyld").unlink()
    f = fields(rt())
    check("without a bundled dyld the host dyld is reported",
          f.get("dyld") == "/usr/lib/dyld", "/usr/lib/dyld", f.get("dyld"))

    bindir = home / "bin"
    bindir.mkdir(exist_ok=True)
    (bindir / "maclator").write_text("#!/bin/sh\n")
    (bindir / "maclator").chmod(0o755)
    gpudir = bindir / "gpu"
    gpudir.mkdir()
    (gpudir / "libmclmetal.dylib").write_bytes(b"shim")
    f = fields(rt())
    check("shim without bridge is reported as incomplete",
          f.get("shim") == "ok" and f.get("bridge") == "missing",
          "shim=ok bridge=missing", (f.get("shim"), f.get("bridge")))
    (gpudir / "libmclbridge.dylib").write_bytes(b"bridge")
    f = fields(rt())
    check("shim plus bridge reports both present", f.get("shim") == "ok"
          and f.get("bridge") == "ok", "shim=ok bridge=ok", (f.get("shim"), f.get("bridge")))

    alt = home / "alt-gpu"
    alt.mkdir()
    (alt / "libmclmetal.dylib").write_bytes(b"shim")
    (alt / "libmclbridge.dylib").write_bytes(b"bridge")
    shutil.rmtree(gpudir)
    f = fields(rt({"MACLATOR_GPU_DIR": str(alt)}))
    check("MACLATOR_GPU_DIR is honoured", f.get("shim") == "ok" and f.get("bridge") == "ok",
          "both ok", (f.get("shim"), f.get("bridge")))


# ===========================================================================
# Suite 3: state store (layout, CRUD, corruption, concurrency).
# ===========================================================================

def suite_state(root):
    home_present = Path(os.environ["TEST_INSTALLER_HOME"])
    home_present.mkdir(parents=True, exist_ok=True)
    state = home_present / "state.json"
    env = {"MACLATOR_INSTALLER_HOME": str(home_present)}

    def srun(*cmd, **kw):
        merged = dict(env)
        merged.update(kw.get("env") or {})
        kw["env"] = merged
        return run_tool(*cmd, **kw)

    r = srun("state-init")
    got = fields(r)
    check("state-init creates the layout", r.returncode == 0
          and (home_present / "apps").is_dir() and (home_present / "logs").is_dir()
          and state.is_file(), "dirs + state.json", (r.returncode, got))
    mode = oct(state.stat().st_mode & 0o777)
    check("state.json is 0600", mode == "0o600", "0o600", mode)
    check("state-init reports the path",
          fields(srun("state-dir")).get("dir") == str(home_present), str(home_present),
          fields(srun("state-dir")).get("dir"))

    entry = {"bundle_id": "com.k", "display_name": "K", "arch": "arm64-only",
             "store_path": "apps/K.app", "wrapper_path": "/Applications/K.app",
             "source_kind": "app", "source_mode": "copied", "origin_path": "/tmp/K.app",
             "runtime": {"sysroot": "/s", "dyld": ""},
             "badge_state": "ready", "installed_at": "2026-01-01T00:00:00Z"}
    r = srun("state-put", "com.k", input=json.dumps(entry))
    check("state-put accepts a full D12 entry", r.returncode == 0
          and fields(r).get("stored") == "com.k", "stored=com.k", (r.returncode, r.stderr[-120:]))
    r = srun("state-get", "com.k")
    check("state-get round-trips the entry",
          r.returncode == 0 and json.loads(r.stdout) == entry, entry, r.stdout[-200:])
    r = srun("state-list")
    check("state-list names the entry", r.returncode == 0 and r.stdout.split() == ["com.k"],
          "com.k", r.stdout)

    r = srun("state-put", "com.z", input='{"bundle_id":"com.other"}')
    check("state-put rejects a mismatched bundle id", r.returncode != 0,
          "exit!=0", (r.returncode, r.stderr[-120:]))
    r = srun("state-put", "com.z", input="not json")
    check("state-put rejects invalid JSON", r.returncode != 0, "exit!=0", r.returncode)
    r = srun("state-get", "com.nope")
    check("state-get on a missing entry is 4", r.returncode == 4, "exit 4", r.returncode)
    r = srun("state-del", "com.nope")
    check("state-del on a missing entry is 4", r.returncode == 4, "exit 4", r.returncode)

    # 同一个 bundle_id 反复 put 必须是“覆盖”，不能堆成多条。
    # 实测坑：plutil -replace apps.$idx 对 JSON 文件不是替换，而是把新元素插到最前面，
    # 于是同 id 越写越多，且 state-get 读到的是最旧那条。
    srun("state-put", "com.k", input=json.dumps(dict(entry, display_name="First")))
    srun("state-put", "com.m", input=json.dumps(dict(entry, bundle_id="com.m", display_name="M")))
    r = srun("state-put", "com.k", input=json.dumps(dict(entry, display_name="Second")))
    entries = json.loads(state.read_text(encoding="utf-8"))["apps"]
    k_entries = [a for a in entries if a["bundle_id"] == "com.k"]
    check("state-put replaces an existing entry instead of appending",
          r.returncode == 0 and len(k_entries) == 1,
          "1 entry for com.k", [a.get("display_name") for a in entries])
    check("replacing one entry keeps the other entries",
          len(entries) == 2 and any(a["bundle_id"] == "com.m" for a in entries),
          "2 entries incl. com.m", [a["bundle_id"] for a in entries])
    r = srun("state-get", "com.k")
    check("state-get returns the newest entry, not the oldest",
          json.loads(r.stdout).get("display_name") == "Second",
          "display_name=Second", r.stdout[-120:])
    srun("state-del", "com.m")

    raw = state.read_text(encoding="utf-8")
    state.write_text("this is not json", encoding="utf-8")
    r = srun("state-read")
    check("corrupt JSON degrades with exit 3", r.returncode == 3
          and "read-only" in r.stderr, "exit 3 + read-only", (r.returncode, r.stderr[-120:]))
    r = srun("state-put", "com.x", input='{"bundle_id":"com.x"}')
    check("corrupt state cannot be written through", r.returncode == 3, "exit 3", r.returncode)
    state.write_text(raw, encoding="utf-8")
    check("state file is untouched by a refused write",
          json.loads(state.read_text(encoding="utf-8"))["apps"][0]["bundle_id"] == "com.k",
          "com.k still there", state.read_text(encoding="utf-8")[-80:])

    state.write_text('{"schema":99,"apps":[]}', encoding="utf-8")
    r = srun("state-read")
    check("unknown schema degrades with exit 3", r.returncode == 3
          and "99" in r.stderr, "exit 3 naming the schema", (r.returncode, r.stderr[-120:]))
    r = srun("state-put", "com.x", input='{"bundle_id":"com.x"}')
    check("unknown schema blocks writes", r.returncode == 3, "exit 3", r.returncode)

    state.write_text('{"schema":1,"apps":[]}', encoding="utf-8")
    leftover = state.with_name(state.name + ".tmp.99999")
    leftover.write_text('{"schema":1,"apps":[]}', encoding="utf-8")
    r = srun("state-list")
    check("a leftover temp file does not hide the real state",
          r.returncode == 0 and r.stdout.strip() == "", "empty list", (r.returncode, r.stdout))
    leftover.unlink()

    state.write_text('{"schema":1,"apps":[]}', encoding="utf-8")
    procs = [subprocess.Popen(
        [str(tool), "state-put", f"com.p{i:02d}"],
        stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        env={**os.environ, "HOME": os.environ["TEST_HOME"],
              "MACLATOR_INSTALLER_HOME": str(home_present),
              "PATH": os.environ.get("PATH", "/usr/bin:/bin"),},
        text=True) for i in range(12)]
    for i, p in enumerate(procs):
        p.communicate(input=json.dumps({"bundle_id": f"com.p{i:02d}"}), timeout=120)
    failed = [p.returncode for p in procs if p.returncode != 0]
    got = fields(srun("state-list"))
    got = srun("state-list").stdout.split()
    check("concurrent writers lose nothing", not failed and sorted(got) == sorted(f"com.p{i:02d}" for i in range(12)),
          "12/12 entries", (failed, sorted(got)))
    check("concurrency leaves no lock or temp files",
          not (home_present / ".state.lock").exists()
          and not list(home_present.glob("state.json.tmp.*"))
          and not list(home_present.glob("state.json.entry.*"))
          and not list(home_present.glob("state.json.tmp*"))
          and not list(home_present.glob("state.json.entry*")),
          "no leftovers", [p.name for p in home_present.iterdir() if p.name.startswith(".")])
    check("state stays valid JSON after the race",
          json.loads(state.read_text(encoding="utf-8"))["schema"] == 1, "schema 1",
          state.read_text(encoding="utf-8")[-60:])


def name_of(command, argv):
    r = run_tool(command, *argv)
    return fields(r).get("log_name" if command == "log-name" else "name", "")


def bins_arm(root):
    target = root / "solo-arm64"
    clang(target, "arm64")
    return target


# ===========================================================================
# Suite 4: runtime discovery (mirrors paths::discover_sysroot + gpu search).
# ===========================================================================

def suite_runtime(root, home):
    base = {
        "HOME": str(home),
        "MACLATOR_INSTALLER_HOME": str(home / ".maclator"),
    }

    def rt(env=None):
        merged = dict(base)
        merged.update(env or {})
        return run_tool("runtime", env=merged)

    r = rt()
    f = fields(r)
    check("runtime with nothing installed", f.get("sysroot") == ""
          and f.get("dyld") == "/usr/lib/dyld" and f.get("shim") == "missing"
          and f.get("bridge") == "missing",
          "sysroot=, dyld=/usr/lib/dyld, shim/bridge missing", (f, r.returncode))

    (home / "maclator-sysroot" / "22G120__X").mkdir(parents=True)
    (home / "maclator-sysroot" / "9A100__X").mkdir(parents=True)
    for d in ("22G120__X", "9A100__X"):
        (home / "maclator-sysroot" / d / "dyld_shared_cache_arm64e").write_bytes(b"cache")
    f = fields(rt())
    check("runtime picks the sorted-last sysroot",
          f.get("sysroot") == str(home / "maclator-sysroot" / "9A100__X"),
          "9A100__X", f.get("sysroot"))

    override = home / "env-sysroot"
    override.mkdir()
    (override / "dyld_shared_cache_arm64e").write_bytes(b"cache")
    f = fields(rt({"MACLATOR_SYSROOT": str(override)}))
    check("MACLATOR_SYSROOT wins", f.get("sysroot") == str(override), str(override), f.get("sysroot"))

    cfg = home / ".maclator" / "sysroot"
    cfg.parent.mkdir(parents=True, exist_ok=True)
    cfg.mkdir()
    (cfg / "dyld_shared_cache_arm64e").write_bytes(b"cache")
    f = fields(rt())
    check("~/.maclator/sysroot as a directory wins over maclator-sysroot",
          f.get("sysroot") == str(cfg), str(cfg), f.get("sysroot"))
    shutil.rmtree(cfg)
    pointed = home / "target-sysroot"
    pointed.mkdir()
    (pointed / "dyld_shared_cache_arm64e").write_bytes(b"cache")
    cfg.write_text(f"  {pointed}  \n", encoding="utf-8")
    f = fields(rt())
    check("~/.maclator/sysroot as a pointer file is read through",
          f.get("sysroot") == str(pointed), str(pointed), f.get("sysroot"))
    cfg.unlink()

    here = home / "maclator-sysroot" / "22G120__X"
    (here / "dyld").write_bytes(b"fake dyld")
    (here / "sysroot.json").write_text(
        json.dumps({"schema": 1, "version": "13.6", "build": "22G120", "device": "Mac14,2", "dyld": ""}),
        encoding="utf-8")
    shutil.rmtree(home / "maclator-sysroot" / "9A100__X", ignore_errors=True)
    f = fields(rt())
    check("the sysroot's own dyld wins over the host dyld",
          f.get("dyld") == str(here / "dyld"), str(here / "dyld"), f.get("dyld"))
    check("guest version and build come from sysroot.json",
          f.get("guest_version") == "13.6" and f.get("guest_build") == "22G120",
          "13.6 / 22G120", (f.get("guest_version"), f.get("guest_build")))
    (here / "dyld").unlink()
    f = fields(rt())
    check("without a bundled dyld the host dyld is reported",
          f.get("dyld") == "/usr/lib/dyld", "/usr/lib/dyld", f.get("dyld"))

    bindir = home / "bin"
    bindir.mkdir(exist_ok=True)
    (bindir / "maclator").write_text("#!/bin/sh\n")
    (bindir / "maclator").chmod(0o755)
    gpudir = bindir / "gpu"
    gpudir.mkdir()
    (gpudir / "libmclmetal.dylib").write_bytes(b"shim")
    f = fields(rt())
    check("shim without bridge is reported as incomplete",
          f.get("shim") == "ok" and f.get("bridge") == "missing",
          "shim=ok bridge=missing", (f.get("shim"), f.get("bridge")))
    (gpudir / "libmclbridge.dylib").write_bytes(b"bridge")
    f = fields(rt())
    check("shim plus bridge reports both present", f.get("shim") == "ok"
          and f.get("bridge") == "ok", "shim=ok bridge=ok", (f.get("shim"), f.get("bridge")))

    alt = home / "alt-gpu"
    alt.mkdir()
    (alt / "libmclmetal.dylib").write_bytes(b"shim")
    (alt / "libmclbridge.dylib").write_bytes(b"bridge")
    shutil.rmtree(gpudir)
    f = fields(rt({"MACLATOR_GPU_DIR": str(alt)}))
    check("MACLATOR_GPU_DIR is honoured", f.get("shim") == "ok" and f.get("bridge") == "ok",
          "both ok", (f.get("shim"), f.get("bridge")))


# ===========================================================================
# Suite 5: plan parsing and badge-state judgement.
# ===========================================================================


PLAN_KEYS = ["target", "gpu", "source", "reason", "shim", "argv"]


def write_plan(path, text):
    path.write_text(text, encoding="utf-8")
    return str(path)


def suite_plan(root, arm_bin):
    def plan_of(text, app):
        fixture = write_plan(root / "plan.txt", text)
        return run_tool("plan", str(app), env={"MACLATOR_PLAN_FIXTURE": fixture})

    nix = bundle(root / "plan-bundles", "N",
                 XML_PLIST.format(exe="N", extra="").encode(), {"N": arm_bin})

    full = ("maclator: chromium-family app; enabling Metal bridge (--no-gpu to disable)\n"
            "target=/x/Foo.app/Contents/MacOS/Foo\n"
            "gpu=scoped\nsource=auto\nreason=chromium-family\n"
            "shim=/g/libmclmetal.dylib\nargv=\n")
    r = plan_of(full, nix)
    f = fields(r)
    check("plan parses a full notice plus plan",
          r.returncode == 0 and f.get("plan") == "ok" and f.get("reason") == "chromium-family"
          and f.get("shim") == "/g/libmclmetal.dylib" and f.get("argv") == "",
          "plan=ok reason/shim/empty argv", (r.returncode, f))

    r = plan_of("target=/x\ngpu=unset\nsource=auto\nargv=\n", nix)
    check("plan with a missing key is not a plan",
          r.returncode != 0 and "plan=missing" in r.stdout, "exit!=0 plan=missing", (r.returncode, r.stdout))

    r = plan_of("target=/tmp/a=b/Foo.app/Contents/MacOS/Foo\ngpu=unset\nsource=auto\n"
                "reason=not-in-bundle\nshim=none\nargv=\n", nix)
    check("plan splits on the first '=' inside a value",
          fields(r).get("target") == "/tmp/a=b/Foo.app/Contents/MacOS/Foo",
          "/tmp/a=b/.../Foo", fields(r).get("target"))

    noisy = ("warning: something happened\n"
             "target=/x\ngpu=unset\nsource=auto\nreason=not-chromium\nshim=none\nargv=\n")
    r = plan_of(noisy, nix)
    check("plan ignores non-plan lines",
          r.returncode == 0 and fields(r).get("plan") == "ok", "plan=ok", (r.returncode, r.stdout[-120:]))


def suite_badge_state(root, home, arm_bin):
    base = {"HOME": str(home), "MACLATOR_INSTALLER_HOME": str(home / ".maclator")}

    def judged(app, fixture_name=None, fixture_text=None, env=None):
        merged = dict(base)
        merged.update(env or {})
        if fixture_text is not None:
            merged["MACLATOR_PLAN_FIXTURE"] = write_plan(root / fixture_name, fixture_text)
        return run_tool("badge-state", str(app), env=merged)

    sysroot = home / "sys" / "22G120__Mac14,2"
    sysroot.mkdir(parents=True)
    (sysroot / "dyld_shared_cache_arm64e").write_bytes(b"cache")
    (sysroot / "sysroot.json").write_text(json.dumps(
        {"schema": 1, "version": "13.6", "build": "22G120", "device": "Mac14,2", "dyld": ""}),
        encoding="utf-8")
    (home / ".maclator" / "sysroot").parent.mkdir(parents=True, exist_ok=True)
    (home / ".maclator" / "sysroot").write_text(str(sysroot) + "\n", encoding="utf-8")

    bindir = home / "bin"
    bindir.mkdir(exist_ok=True)
    (bindir / "maclator").write_text("#!/bin/sh\n")
    (bindir / "maclator").chmod(0o755)
    gpudir = bindir / "gpu"
    gpudir.mkdir(exist_ok=True)
    (gpudir / "libmclmetal.dylib").write_bytes(b"shim")
    (gpudir / "libmclbridge.dylib").write_bytes(b"bridge")

    app = bundle(root / "badge-bundles", "C",
                 XML_PLIST.format(exe="C", extra="").encode(), {"C": arm_bin},
                 frameworks=("Electron Framework.framework",))
    full = ("target=/x\ngpu=scoped\nsource=auto\nreason=chromium-family\n"
            "shim=/g/libmclmetal.dylib\nargv=\n")
    r = judged(app, "c.plan", full)
    check("badge is ready when bridge and sysroot are complete",
          fields(r).get("state") == "ready", "ready", (fields(r), r.stderr[-120:]))

    (gpudir / "libmclbridge.dylib").unlink()
    r = judged(app, "c.plan", full)
    check("a half-installed bridge is a warning, not ready",
          fields(r).get("state") == "warning" and "software" in fields(r).get("detail", ""),
          "warning + software rendering", (fields(r), r.stderr[-160:]))
    (gpudir / "libmclbridge.dylib").write_bytes(b"bridge")

    plain = bundle(root / "badge-bundles", "N",
                   XML_PLIST.format(exe="N", extra="").encode(), {"N": arm_bin})
    ncpu = ("target=/x\ngpu=unset\nsource=auto\nreason=not-chromium\nshim=none\nargv=\n")
    r = judged(plain, "n.plan", ncpu)
    check("no Chromium family means no bridge is needed",
          fields(r).get("state") == "ready", "ready", (fields(r), r.stderr[-120:]))

    lsmin = XML_PLIST.format(exe="G", extra="<key>LSMinimumSystemVersion</key><string>14.0</string>")
    g14 = bundle(root / "badge-bundles", "G", lsmin.encode(), {"G": arm_bin},
                 frameworks=("Electron Framework.framework",))
    r = judged(g14, "g.plan", full)
    detail = fields(r).get("detail", "")
    check("a guest older than LSMinimumSystemVersion is an error",
          fields(r).get("state") == "error" and "14.0" in detail and "13.6" in detail,
          "error naming both versions", (fields(r), r.stderr[-160:]))

    (gpudir / "libmclbridge.dylib").unlink()
    r = judged(g14, "g.plan", full)
    check("a too-old guest outranks a missing bridge",
          fields(r).get("state") == "error", "error", (fields(r), r.stderr[-160:]))
    (gpudir / "libmclbridge.dylib").write_bytes(b"bridge")

    nosys = bundle(root / "badge-bundles", "X", XML_PLIST.format(exe="X", extra="").encode(),
                   {"X": arm_bin})
    case_home = home / ".maclator" / "sysroot"
    case_home.write_text("/no/such/place\n", encoding="utf-8")
    r = judged(nosys, "n.plan", ncpu)
    check("no sysroot at all is a warning", fields(r).get("state") == "warning",
          "warning", (fields(r), r.stderr[-160:]))
    case_home.write_text(str(sysroot) + "\n", encoding="utf-8")

    r = judged(nosys, "empty.plan", "target=/x\ngpu=unset\n")
    check("no plan at all is unknown, not a state",
          fields(r).get("state") == "unknown", "unknown", (fields(r), r.stderr[-160:]))

    weird = ("target=/x\ngpu=unset\nsource=auto\nreason=something-new\nshim=none\nargv=\n")
    r = judged(nosys, "w.plan", weird)
    check("an unknown reason is reported as unknown",
          fields(r).get("state") == "unknown", "unknown", (fields(r), r.stderr[-160:]))

    for a, b, want in [("13.6", "14.0", "no"), ("14.0", "14.0", "yes"),
                       ("14.1", "14.0", "yes"), ("9.0", "14.0", "no"),
                       ("13.10", "13.6", "yes"), ("14", "14.0", "yes")]:
        r = run_tool("version-ge", a, b)
        check(f"version {a} >= {b} is {want}",
              fields(r).get("ge") == want, f"ge={want}", (fields(r), r.returncode))


# ===========================================================================
# Suite 6: file sources — copy/move, dmg, zip, register.
# ===========================================================================

def suite_files(root, arm_bin):
    fixtures = root / "files"
    fixtures.mkdir()

    src = bundle(fixtures, "Src", XML_PLIST.format(exe="Src", extra="").encode(),
                 {"Src": arm_bin})
    (fixtures / "Src.app" / "Contents" / "Frameworks" / "Electron Framework.framework" / "Versions" / "A").mkdir(parents=True)
    lib = fixtures / "Src.app" / "Contents" / "Frameworks" / "Electron Framework.framework" / "Versions" / "A" / "ElectronLib"
    lib.write_bytes(b"lib")
    (fixtures / "Src.app" / "Contents" / "Frameworks" / "Electron Framework.framework" / "Versions" / "Current").symlink_to("A/ElectronLib")
    xattr_link = fixtures / "Src.app"
    subprocess.run(["xattr", "-w", "com.apple.quarantine", "0081;test", str(xattr_link)],
                   capture_output=True)

    store = fixtures / "store"
    store.mkdir()

    r = run_tool("copy-app", str(src), str(store / "C1.app"))
    check("copy-app succeeds", r.returncode == 0 and fields(r).get("copied") == str(store / "C1.app"),
          f"copied={store / 'C1.app'}", (r.returncode, r.stdout[-120:], r.stderr[-120:]))
    chk_mode = (store / "C1.app").stat().st_mode
    check("copy-app keeps the quarantine mark",
          b"0081;test" in subprocess.run(
              ["xattr", "-p", "com.apple.quarantine", str(store / "C1.app")],
              capture_output=True).stdout,
          "quarantine preserved", xattr_link)
    r = run_tool("copy-app", str(src), str(store / "C1.app"))
    check("copy-app refuses to overwrite", r.returncode != 0 and "already exists" in r.stderr,
          "exit!=0 already exists", (r.returncode, r.stderr[-120:]))

    mvsrc = bundle(fixtures, "Mv", XML_PLIST.format(exe="Mv", extra="").encode(), {"Mv": arm_bin})
    r = run_tool("move-app", str(mvsrc), str(store / "Mv.app"))
    check("move-app on one volume renames",
          r.returncode == 0 and fields(r).get("mode") == "same-volume"
          and not mvsrc.exists() and (store / "Mv.app").exists(),
          "mode=same-volume, source gone", (r.returncode, fields(r), mvsrc.exists()))

    block = bundle(fixtures, "Block", XML_PLIST.format(exe="Block", extra="").encode(), {"Block": arm_bin})
    lock = store / "Mv.app"
    r = run_tool("move-app", str(block), str(lock))
    check("move-app refuses to overwrite and keeps the source",
          r.returncode != 0 and block.exists(), "exit!=0, source kept", (r.returncode, block.exists()))

    zippath = fixtures / "pack.zip"
    with zipfile.ZipFile(zippath, "w", zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("Top.app/Contents/Info.plist",
                    XML_PLIST.format(exe="Top", extra="").encode().decode())
    r = run_tool("unzip-app", str(zippath), str(fixtures / "unzip"))
    got = fields(r).get("extracted", "")
    check("unzip-app expands into a fresh directory",
          r.returncode == 0 and got and Path(got).is_dir(), "extracted=<new dir>",
          (r.returncode, got, r.stderr[-120:]))

    with zipfile.ZipFile(zippath, "w", zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("nested/Deep.app/Contents/Info.plist",
                    XML_PLIST.format(exe="Deep", extra="").encode().decode())
    r = run_tool("unzip-app", str(zippath), str(fixtures / "unzip2"))
    got = fields(r).get("extracted", "")
    check("unzip-app finds apps nested in folders",
          r.returncode == 0 and list(Path(got).rglob("*.app")), "a .app inside",
          (r.returncode, got))

    r = run_tool("register", str(src))
    check("register reports the bundle",
          r.returncode == 0 and fields(r).get("registered") == str(src),
          f"registered={src}", (r.returncode, fields(r)))
    r = run_tool("register", str(fixtures / "nope"))
    check("register rejects a missing bundle", r.returncode != 0, "exit!=0", r.returncode)
    r = run_tool("unregister", str(src))
    check("unregister reports the bundle",
          r.returncode == 0 and fields(r).get("unregistered") == str(src),
          f"unregistered={src}", (r.returncode, fields(r)))

    stager = root / "dmg-stager"
    stager.mkdir()
    ok_app = bundle(stager, "DmgApp", XML_PLIST.format(exe="DmgApp", extra="").encode(),
                    {"DmgApp": arm_bin}, frameworks=("Electron Framework.framework",))
    image = dmg_from(root, "withapp", stager)
    with Mounted(image) as mount:
        r = run_tool("mount-dmg", str(image))
        f = fields(r)
        check("mount-dmg reports the mount point",
              r.returncode == 0 and f.get("mount") == mount, f"mount={mount}", (r.returncode, f))
        r = run_tool("unmount-dmg", mount)
        check("unmount-dmg detaches the image",
              r.returncode == 0, "unmounted", (r.returncode, r.stderr[-120:]))
    r = run_tool("copy-from-dmg", str(image), str(store / "FromDmg.app"))
    f = fields(r)
    got = store / "FromDmg.app"
    check("copy-from-dmg extracts the app and unmounts",
          r.returncode == 0 and f.get("copied") == str(got) and got.is_dir()
          and "unmounted" in f, "copied + unmounted", (r.returncode, f))
    again = run_tool("copy-from-dmg", str(image), str(store / "FromDmg.app"))
    check("copy-from-dmg refuses to overwrite", again.returncode != 0, "exit!=0", again.returncode)

    stager2 = root / "dmg-stager-broken"
    stager2.mkdir()
    bad = bundle(stager2, "NoExec", XML_PLIST.format(exe="NoExec", extra="").encode(),
                 {"NoExec": arm_bin})
    (bad / "Contents" / "MacOS" / "NoExec").chmod(0o644)
    broken = dmg_from(root, "broken", stager2)
    r = run_tool("copy-from-dmg", str(broken), str(store / "Broken.app"))
    check("copy-from-dmg names an unusable app instead of silent refusal",
          r.returncode != 0 and "cannot run" in r.stderr
          and "no application bundle" not in r.stderr,
          "names the real cause", (r.returncode, r.stderr[-200:]))
    check("an unusable app is not copied",
          not (store / "Broken.app").exists(), "nothing copied", list(store.iterdir()))


# ===========================================================================
# Suite 7: badge-refresh honours the badge_state in state.json.
# ===========================================================================

def suite_badge_refresh(root, home, arm_bin):
    if shutil.which("iconutil") is None:
        print("SKIP badge-refresh (iconutil not found)")
        return
    installer_home = home / ".maclator"
    installer_home.mkdir(parents=True, exist_ok=True)
    for d in ("apps", "logs"):
        (installer_home / d).mkdir(exist_ok=True)
    base = {"HOME": str(home), "MACLATOR_INSTALLER_HOME": str(installer_home)}

    def st(*cmd, env=None, **kw):
        merged = dict(base)
        merged.update(env or {})
        return run_tool(*cmd, env=merged, **kw)

    r = st("state-init")
    check("badge-refresh fixture keeps a clean home", r.returncode == 0, "exit=0", r.returncode)

    store = installer_home / "apps" / "Ref.app"
    shutil.copytree(bundle(root / "refresh", "Ref",
                           (XML_PLIST.format(exe="Ref", extra="")
                            + "").encode(),
                           {"Ref": arm_bin}), store)
    (installer_home / "state.json").write_text(
        json.dumps({"schema": 1, "apps": [{
            "bundle_id": "com.refresh", "display_name": "Ref", "arch": "arm64-only",
            "store_path": "apps/Ref.app", "wrapper_path": None,
            "source_kind": "app", "source_mode": "copied", "origin_path": "/tmp/Ref.app",
            "runtime": {"sysroot": "", "dyld": ""}, "badge_state": "error",
            "installed_at": "2026-01-01T00:00:00Z"}]}),
        encoding="utf-8")

    shutil.copytree(store, root / "Wrap.app", symlinks=True)
    wrap = root / "Wrap.app"
    sysroot = home / "sys" / "22G120__Mac14,2"
    sysroot.mkdir(parents=True)
    (sysroot / "dyld_shared_cache_arm64e").write_bytes(b"cache")
    (sysroot / "sysroot.json").write_text(json.dumps(
        {"schema": 1, "version": "13.6", "build": "22G120", "device": "Mac14,2", "dyld": ""}),
        encoding="utf-8")
    write_plan(root / "ready.plan",
               "target=/x\ngpu=unset\nsource=auto\nreason=not-chromium\nshim=none\nargv=\n")
    env = {"MACLATOR_PLAN_FIXTURE": str(root / "ready.plan"),
           "HOME": str(home), "MACLATOR_SYSROOT": str(sysroot)}
    icon = wrap / "Contents" / "Resources" / "icon.icns"
    icon.parent.mkdir(parents=True, exist_ok=True)
    icon.write_bytes(b"placeholder-icon")

    plist_path = wrap / "Contents" / "Info.plist"
    plist_path.parent.mkdir(parents=True, exist_ok=True)
    plist = {
        "CFBundleIdentifier": "com.maclator.wrapper.com.refresh",
        "CFBundleExecutable": "Ref",
        "MaclatorTargetApp": str(store),
        "MaclatorTargetBundleId": "com.refresh",
    }
    with open(plist_path, "wb") as fh:
        plistlib.dump(plist, fh)

    before = icon.read_bytes()
    r = st("badge-refresh", str(wrap), env=env)
    out = fields(r)
    check("badge-refresh repaints a diverged badge",
          out.get("changed") == "yes" and out.get("state") == "ready",
          "changed=yes state=ready", (out, r.stderr[-160:]))
    check("the repainted icon actually differs", icon.read_bytes() != before,
          "bytes changed", (len(before), len(icon.read_bytes())))

    # 改包内容必须重签，否则 CodeResources 封印对不上（design D7）。
    cs = subprocess.run(["codesign", "--verify", "--verbose=2", str(wrap)],
                        capture_output=True, text=True)
    check("badge-refresh re-signs the wrapper", cs.returncode == 0, 0,
          (cs.returncode, cs.stderr[-200:]))
    # 换完图标要刷 LaunchServices，否则 Finder/Dock 可能继续显示旧的。
    check("badge-refresh refreshes LaunchServices", "registered=" in r.stdout, True,
          r.stdout[-200:])
    r = st("state-get", "com.refresh")
    check("badge-refresh writes the new state back",
          json.loads(r.stdout).get("badge_state") == "ready", "ready",
          r.stdout[-120:])
    r = st("badge-refresh", str(wrap), env=env)
    check("badge-refresh is idempotent when the badge matches",
          fields(r).get("changed") == "no" and fields(r).get("state") == "ready",
          "changed=no", (fields(r), r.stderr[-160:]))

    # ---- 图标源优先级：包内 .icns > .app ----------
    # 目标是 arm64-only（在本机跑不起来）。直接拿 .app 去渲染时，NSWorkspace 会把系统对
    # “不可执行应用”的半透明蒙层一并烤进图标，角标图标就天生带着“不可执行”的外观。
    # bundle_icon_source 必须先选中包内 .icns，把这条真机 bug 钉住。
    src_icns = store / "Contents" / "Resources" / "AppIcon.icns"
    src_icns.parent.mkdir(parents=True, exist_ok=True)
    rr = run_script(["render-icon.sh", str(src_icns), "ready", ""], env=base)
    check("badge-refresh fixture can generate a source .icns",
          rr.returncode == 0 and src_icns.exists(),
          "exit=0 + file", (rr.returncode, rr.stderr[-160:]))

    # 把状态改回与现状不符，让 badge-refresh 真的走一次重绘（才会打印 icon_source）。
    (installer_home / "state.json").write_text(
        json.dumps({"schema": 1, "apps": [{
            "bundle_id": "com.refresh", "display_name": "Ref", "arch": "arm64-only",
            "store_path": "apps/Ref.app", "wrapper_path": None,
            "source_kind": "app", "source_mode": "copied", "origin_path": "/tmp/Ref.app",
            "runtime": {"sysroot": "", "dyld": ""}, "badge_state": "error",
            "installed_at": "2026-01-01T00:00:00Z"}]}),
        encoding="utf-8")
    r = st("badge-refresh", str(wrap), env=env)
    out = fields(r)
    check("badge-refresh prefers the bundle .icns over the .app",
          out.get("icon_source", "").endswith("AppIcon.icns"),
          "icon_source=.../AppIcon.icns", out)


# ===========================================================================
# Driver.
# ===========================================================================

def main():
    if not tool.is_file():
        sys.exit(f"tool not found: {tool}")
    root = Path(tempfile.mkdtemp(prefix="maclator-installer-tool-"))
    home = root / "home"
    home.mkdir()
    os.environ["TEST_HOME"] = str(home)
    os.environ["TEST_INSTALLER_HOME"] = str(home / "installer-home")
    try:
        global FIXTURE_C
        FIXTURE_C = root / "fixture.c"
        FIXTURE_C.write_text(PROGRAM)
        arm_bin = bins_arm(root)

        suite_arch(root)
        suite_sanitize(root, arm_bin)
        suite_state(root)
        installer_home = Path(os.environ["TEST_INSTALLER_HOME"])
        rt_home = root / "rt-home"
        rt_home.mkdir()
        suite_runtime(root, rt_home)
        suite_plan(root, arm_bin)
        badge_home = root / "badge-home"
        badge_home.mkdir()
        suite_badge_state(root, badge_home, arm_bin)
        suite_files(root, arm_bin)
        suite_badge_refresh(root, home, arm_bin)
    finally:
        if args.keep:
            print(f"fixtures kept in {root}")
        else:
            shutil.rmtree(root, ignore_errors=True)

    print(f"\n{len(passed)} passed, {len(failures)} failed")
    if failures:
        print("failed: " + ", ".join(failures))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
