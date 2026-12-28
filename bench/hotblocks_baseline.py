#!/usr/bin/env python3
"""Fixed-workload hot-block baseline for the block-codegen gate (task 1.3).

Three sub-commands; every one only does real work when explicitly invoked:

  freeze     Build the profiling-on AOT cache with a warm-up session, wait for
             background AOT builders to go quiet, then copy the complete cache
             set (per-image .aot + .hotblocks sidecar + .profile) into a
             dedicated pinned directory.  All later sessions launch with
             MACLATOR_CACHE=<pinned> and MACLATOR_NO_AOT_BUILD=1.

  collect    Launch ONE independent fixed-workload session (alacritty with
             `top` in the window, profiling on, T=96, no GPU_GL, no --interp),
             wait for the pre-registered warm-up, apply the pre-registered
             host-load acceptance policy, sample, and append the raw window
             (accepted or discarded, with reasons) to a collection JSON.

  aggregate  Merge accepted windows: H = top-100 guest blocks by aggregated
             main-thread generated-code samples, weights w_i, baseline
             W = sum(w_i * static_host_insns_i), stratified bootstrap (fixed H,
             resample within windows, merge and renormalise), and write the
             versioned baseline bench/baseline/hotblocks-<env-id>.json.

Nothing fabricates measurements: aggregate refuses to run with fewer than
MIN_ACCEPTED real accepted windows; collect records exactly what happened.
"""

from __future__ import annotations

import argparse
import ctypes
import ctypes.util
import fcntl
import hashlib
import json
import math
import os
import random
import shutil
import statistics
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
BASELINE_VERSION = 1
MIN_ACCEPTED = 3
TOP_H = 100
MIN_BOOTSTRAP = 1000

# --------------------------------------------------------------------------
# Pre-registered acceptance policy.  Recorded verbatim in every output so a
# reader can tell a window was rejected by rule, not by judgement after the
# fact.  Change these only together with a new baseline version.
# --------------------------------------------------------------------------
POLICY = {
    "policy_version": 2,
    "policy_note": "v2 (user decision 2026-12-28): accept when the 1-minute load is below 5 "
                   "(1.25 per CPU on this 4-CPU host); drift between 1m/5m/15m is recorded but "
                   "not used to reject.  v1 (0.5/CPU, 15m<=1.0/CPU, drift<=0.5) never produced a "
                   "window on this host.",
    "load_max_1m_per_cpu": 1.25,       # 1m load < 5.0 on 4 CPUs (user-relaxed)
    "load_max_15m_per_cpu": 4.0,       # 15m load <= 400% of logical CPUs (extreme-case guard only)
    "load_drift_max": None,            # drift recorded, not enforced (v2)
    "warmup_s": 20.0,                  # fixed warm-up before the sample window
    "warmup_min_cputime_rate": 0.05,   # cpu-s/s at the end of warm-up (top must be active)
    "window_duration_s": 10,
    "sample_interval_ms": 5,
    "snapshot_timeout_s": 30.0,       # fresh-snapshot handshake after SIGUSR2 (~0.8s for 500k units)
    "min_main_generated_share": 0.5,   # window counts as "active" only above this
    "max_non_main_generated_share": 0.10,  # >=10% non-main generated = material
    "window_variation_max": 0.15,      # W relative range across accepted windows
    "bootstrap_resamples": 2000,
    "bootstrap_seed": 20261228,
    "top_h": TOP_H,
}
ROLE_KEYS = [
    "fixed_prologue_epilogue_budget", "register_vector_cache", "flags_nzcv",
    "block_boundary_chaining", "guest_op_lowering", "other_unclassified",
]
ROLE_CLASSIFIER = {
    "method": "iced_x86 structural classification of hot host instructions",
    "implementation": "crates/maclator/src/jit/roles.rs",
    "version": 1,
    "order": list(ROLE_KEYS),
}


class BaselineError(Exception):
    pass


# --------------------------------------------------------------------------
# small helpers
# --------------------------------------------------------------------------

def _utcnow_iso():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def _sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def scan_cache(dirpath):
    """Cache-set identity: per-image path + content hash (sorted by name)."""
    p = Path(os.path.expanduser(str(dirpath)))
    files = []
    if p.is_dir():
        for f in sorted(p.iterdir()):
            if not f.is_file():
                continue
            # In-progress builder files (.tmp) are part of the identity on purpose:
            # a cache set that is being written must never compare equal to a
            # frozen one, even if the completed files are unchanged.
            if f.suffix == ".aot" or ".hotblocks" in f.name or f.suffix == ".profile" or ".tmp" in f.name:
                files.append({"name": f.name, "size": f.stat().st_size, "sha256": _sha256_file(f)})
    return {"path": str(p), "files": files}


def cache_sets_equal(a, b):
    fa = {f["name"]: f["sha256"] for f in (a or {}).get("files", [])}
    fb = {f["name"]: f["sha256"] for f in (b or {}).get("files", [])}
    return bool(fa) and fa == fb


def cache_writes_pending(cache_dir):
    """Names of in-progress AOT builder files (partial writes) in cache_dir."""
    p = Path(os.path.expanduser(str(cache_dir)))
    try:
        names = sorted(p.iterdir())
    except OSError:
        return []
    return [f.name for f in names if f.is_file() and ".tmp" in f.name]


def wait_builder_quiet(cache_dir, quiet_s=3.0, timeout=90.0):
    """Block until cache_dir has had no in-progress builder files for quiet_s.

    Returns (ok, waited_s).  Also proves the cache is not being written by
    requiring the (name, size, mtime) set to be unchanged across the quiet
    period -- a builder that renames without leaving .tmp files still shows up.
    """
    deadline = time.monotonic() + timeout
    quiet_since = None
    baseline = None
    while True:
        pending = cache_writes_pending(cache_dir)
        stamp = _cache_stat_stamp(cache_dir)
        now = time.monotonic()
        if not pending and stamp == baseline:
            if quiet_since is None:
                quiet_since = now
            elif now - quiet_since >= quiet_s:
                return True, round(now - quiet_since, 3)
        else:
            quiet_since = None
            baseline = stamp
        if now >= deadline:
            return False, round(now - (quiet_since or now), 3)
        time.sleep(0.5)


def _cache_stat_stamp(cache_dir):
    p = Path(os.path.expanduser(str(cache_dir)))
    out = []
    try:
        for f in sorted(p.iterdir()):
            if f.is_file():
                st = f.stat()
                out.append((f.name, st.st_size, st.st_mtime_ns))
    except OSError:
        pass
    return tuple(out)


def _loadavg():
    return [round(x, 2) for x in os.getloadavg()]


def load_window_ok(load, cpu_count):
    """Apply POLICY to (1m, 5m, 15m).  Returns (ok, reasons)."""
    reasons = []
    try:
        l1, l5, l15 = (float(x) for x in load)
    except (TypeError, ValueError):
        return False, ["malformed load %r" % (load,)]
    if not all(math.isfinite(x) for x in (l1, l5, l15)):
        return False, ["non-finite load %r" % (load,)]
    if not cpu_count or cpu_count <= 0:
        reasons.append("cpu_count=%r" % cpu_count)
    else:
        if l1 > POLICY["load_max_1m_per_cpu"] * cpu_count:
            reasons.append("load_1m=%.2f > %.2f" % (l1, POLICY["load_max_1m_per_cpu"] * cpu_count))
        if l15 > POLICY["load_max_15m_per_cpu"] * cpu_count:
            reasons.append("load_15m=%.2f > %.2f" % (l15, POLICY["load_max_15m_per_cpu"] * cpu_count))
    drift_max = POLICY.get("load_drift_max")
    if drift_max is not None:
        if abs(l1 - l5) > drift_max:
            reasons.append("drift |1m-5m|=%.2f > %.2f" % (abs(l1 - l5), drift_max))
        if abs(l5 - l15) > drift_max:
            reasons.append("drift |5m-15m|=%.2f > %.2f" % (abs(l5 - l15), drift_max))
    return (not reasons), reasons


def _run(cmd, env=None, timeout=120, check=True):
    p = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=timeout)
    if check and p.returncode != 0:
        raise BaselineError("command failed (%s): %s" % (" ".join(map(str, cmd)), (p.stderr or p.stdout).strip()[:800]))
    return p


def _git(root=ROOT):
    try:
        c = _run(["git", "-C", str(root), "rev-parse", "HEAD"], timeout=15).stdout.strip()
        d = bool(_run(["git", "-C", str(root), "status", "--porcelain"], timeout=15).stdout.strip())
        return c, d
    except Exception:  # pragma: no cover
        return "unknown", True


def _ps_lstart(pid):
    try:
        return _run(["ps", "-o", "lstart=", "-p", str(pid)], timeout=10, check=False).stdout.strip()
    except Exception:  # pragma: no cover
        return ""


def _ps_cputime(pid):
    try:
        out = _run(["ps", "-o", "cputime=", "-p", str(pid)], timeout=10, check=False).stdout.strip()
    except Exception:  # pragma: no cover
        return None
    if not out:
        return None
    parts = out.split(":")
    try:
        if len(parts) == 3:
            return int(parts[0]) * 3600 + int(parts[1]) * 60 + float(parts[2])
        return int(parts[0]) * 60 + float(parts[1]) if len(parts) > 1 else float(out)
    except ValueError:
        return None


def _pid_alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def _parse_env_sh(out):
    env = {}
    for line in out.splitlines():
        if "=" in line and not line.startswith(" "):
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip()
    return env


def run_env_sh(binary, cache_dir):
    env = os.environ.copy()
    env["MACLATOR_BIN"] = str(binary)
    env["MACLATOR_CACHE"] = str(cache_dir)
    return _parse_env_sh(_run(["/bin/sh", str(HERE / "env.sh")], env=env, timeout=30).stdout)


def verify_pinned_env_sh(binary, pinned, expected_translator=39):
    """Task 1.3 verification: env.sh run with MACLATOR_CACHE=<pinned> must report
    aot_dir == pinned, aot_files == number of .aot files in pinned, and the real
    translator_version (39 on this tree), never unknown."""
    es = run_env_sh(binary, pinned)
    pinned = Path(os.path.expanduser(str(pinned)))
    n_aot = len(list(pinned.glob("*.aot")))
    checks = {
        "aot_dir_is_pinned": _same_path(es.get("aot_dir"), pinned),
        "aot_files_match": es.get("aot_files") == str(n_aot),
        "translator_version_expected": es.get("translator_version") == str(expected_translator),
    }
    return checks, es


def _same_path(a, b):
    """Compare two paths after resolving symlinks (/tmp -> /private/tmp on macOS)."""
    if not a or not b:
        return False
    try:
        return Path(str(a)).expanduser().resolve() == Path(str(b)).expanduser().resolve()
    except OSError:
        return False


def _probe_version(cmd, timeout=10):
    """Best-effort version string; a failure is recorded as unknown, never fatal
    (the probe must not be able to abort a collection session)."""
    try:
        p = _run(cmd, check=False, timeout=timeout)
    except Exception as e:  # pragma: no cover
        return "unknown (%s)" % str(e)[:80]
    return ((p.stdout or "").strip() or (p.stderr or "").strip())[:200] or "unknown"


def _jit_switches(binary, env=None):
    return json.loads(_run([str(binary), "--list-jit-switches", "--json"], env=env, timeout=30).stdout)


# --------------------------------------------------------------------------
# process environment (launch record + post-hoc verification)
# --------------------------------------------------------------------------

def proc_environ(pid):
    """Environment of a live process via KERN_PROCARGS2, or None when the OS
    hides it (SIP / different session).  Used only to VERIFY a launched
    session; the launch record itself is captured at spawn time."""
    try:
        libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
        mib = (ctypes.c_int * 8)()
        size = ctypes.c_size_t(8)
        if libc.sysctlnametomib(b"kern.procargs2", mib, ctypes.byref(size)) != 0:
            return None
        mib[size.value] = int(pid)
        n = size.value + 1
        buf = ctypes.create_string_buffer(1 << 18)
        blen = ctypes.c_size_t(len(buf))
        if libc.sysctl(mib, n, buf, ctypes.byref(blen), None, 0) != 0:
            return None
        data = buf.raw[: blen.value]
        # int argc | exec_path\0 | padding \0s | argv strings | env strings
        parts = [s for s in data.split(b"\0") if s]
        env = {}
        for s in parts:
            if b"=" in s:
                k, v = s.split(b"=", 1)
                if k.decode(errors="replace").isidentifier():
                    env[k.decode(errors="replace")] = v.decode(errors="replace")
        return env or None
    except Exception:  # pragma: no cover
        return None


def _thread_shares(result):
    out = []
    for t in result.get("threads", []):
        c = t["counts"]
        tot = t["total_samples"] or 0
        out.append({
            "label": t["label"],
            # hotblocks.py marks the main thread by the sample's thread header
            # ("DispatchQueue_1: com.apple.main-thread"); the label itself is longer.
            "is_main": bool(t.get("is_main", "com.apple.main-thread" in t["label"])),
            "total_samples": tot,
            "generated": c["generated"],
            "jit": c["jit"],
            "aot": c["aot"],
            "helper": c["helper"],
            "unattributed": c["unattributed"],
            "gap": c["gap"],
            "generated_share_of_thread": (c["generated"] / tot) if tot else 0.0,
            "generated_share_of_all_generated": None,  # filled by caller
        })
    allg = sum(t["generated"] for t in out)
    for t in out:
        t["generated_share_of_all_generated"] = (t["generated"] / allg) if allg else 0.0
    return out


def summarize_window(result):
    """Compact per-window record stored in the collection JSON; the full
    per-block counts stay in the same file (needed for bootstrap)."""
    main = result["main"]
    overall = result["overall"]
    threads = _thread_shares(result)
    non_main_gen = sum(t["generated"] for t in threads if not t["is_main"])
    all_gen = sum(t["generated"] for t in threads)
    blocks = result.get("all_blocks_main") or []
    total_main_gen = main["counts"]["generated"]
    h = blocks[:POLICY["top_h"]]
    h_samples = sum(b["samples"] for b in h)
    return {
        "window_valid": bool(result.get("window_valid")),
        "invalid_reasons": list(result.get("invalid_reasons") or []),
        "main": {"total_samples": main["total_samples"], "counts": main["counts"], "shares": main["shares"]},
        "overall": {"total_samples": overall["total_samples"], "counts": overall["counts"], "shares": overall["shares"]},
        "threads": threads,
        "non_main_generated_share": (non_main_gen / all_gen) if all_gen else 0.0,
        "main_generated_share_of_main_samples": main["shares"]["generated"],
        "h_coverage_in_window": (h_samples / total_main_gen) if total_main_gen else 0.0,
        "blocks_main_count": len(blocks),
        "main_generated_samples": total_main_gen,
    }


def window_window_W(blocks):
    """Static cost of the window's own top-H blocks weighted by its own samples.
    Used for the window-to-window W variation report (baseline W uses fixed H)."""
    top = blocks[:POLICY["top_h"]]
    tot = sum(b["samples"] for b in top)
    if not tot:
        return None
    return sum(b["samples"] * b["host_insn"] for b in top if "host_insn" in b) / tot


# --------------------------------------------------------------------------
# freeze
# --------------------------------------------------------------------------

def cmd_freeze(args):
    src = Path(os.path.expanduser(args.cache_dir))
    pinned = Path(os.path.expanduser(args.pinned))
    binary = Path(os.path.expanduser(args.binary)).resolve()
    if pinned.exists() and any(pinned.iterdir()):
        raise BaselineError("pinned dir %s is not empty (refusing to overwrite a frozen set)" % pinned)
    if not src.is_dir():
        raise BaselineError("source cache dir %s does not exist" % src)
    lock = _acquire_lock()
    try:
        ok, waited = wait_builder_quiet(src, quiet_s=args.quiet_s, timeout=args.timeout)
        if not ok:
            raise BaselineError("AOT builders did not go quiet within %ss (pending=%s)" % (args.timeout, cache_writes_pending(src)))
        before = scan_cache(src)
        # second look after the quiet period: the set must be stable
        time.sleep(1.0)
        after = scan_cache(src)
        if not cache_sets_equal(before, after):
            raise BaselineError("cache set changed during freeze (%s)" % src)
        # builders are quiet and the set is stable; drop any stale .tmp from the frozen identity
        after["files"] = [f for f in after["files"] if ".tmp" not in f["name"]]
        if not any(f["name"].endswith(".aot") for f in after["files"]):
            raise BaselineError("no .aot files in %s; run a profiling-on warm-up session first" % src)
        missing_sidecar = [f["name"] for f in after["files"] if f["name"].endswith(".aot")
                           and (f["name"][:-4] + ".hotblocks") not in {g["name"] for g in after["files"]}]
        if missing_sidecar:
            raise BaselineError("AOT files without .hotblocks sidecar (not built in profiling mode): %s" % missing_sidecar[:5])
        pinned.mkdir(parents=True, exist_ok=True)
        for f in after["files"]:
            shutil.copy2(src / f["name"], pinned / f["name"])
        frozen = scan_cache(pinned)
        if not cache_sets_equal(after, frozen):
            raise BaselineError("pinned copy differs from source cache")
        checks, es = verify_pinned_env_sh(binary, pinned, args.expected_translator)
        commit, dirty = _git()
        out = {
            "version": BASELINE_VERSION,
            "kind": "hotblocks-pinned-aot-cache",
            "created_at": _utcnow_iso(),
            "source_cache": after,
            "pinned_cache": frozen,
            "builder_quiet_s": waited,
            "env_sh_with_pinned": es,
            "env_sh_checks": checks,
            "binary_sha256": _sha256_file(binary),
            "binary": str(binary),
            "commit": commit,
            "dirty": dirty,
        }
        frozen["read_only"] = True
        (pinned / "PINNED.json").write_text(json.dumps(out, indent=2, sort_keys=True) + "\n")
        # freeze: read-only files and directory (the directory bit is cleared again
        # by anyone who legitimately needs to replace the whole set)
        for f in pinned.iterdir():
            if f.is_file():
                f.chmod(0o444)
        pinned.chmod(0o555)
        print(json.dumps(out, indent=2, sort_keys=True))
        return 0 if all(checks.values()) else 3
    finally:
        _release_lock(lock)


def _acquire_lock(timeout=120.0):
    lock = open(HERE / ".run.lock", "w")
    deadline = time.monotonic() + timeout
    while True:
        try:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            return lock
        except BlockingIOError:
            if time.monotonic() >= deadline:
                lock.close()
                raise BaselineError("bench/.run.lock is held by another benchmark (waited %ss)" % timeout)
            time.sleep(0.5)


def _release_lock(lock):
    try:
        fcntl.flock(lock.fileno(), fcntl.LOCK_UN)
        lock.close()
    except Exception:  # pragma: no cover
        pass


# --------------------------------------------------------------------------
# collect
# --------------------------------------------------------------------------

def _workload_env(pinned, threshold, extra=None):
    """Environment every baseline/A-B session must use (fixed by policy)."""
    drop = [k for k in os.environ if k.startswith("MACLATOR_")]
    env = {k: v for k, v in os.environ.items() if k not in drop}
    env.update({
        "MACLATOR_HOTBLOCKS": "1",
        "MACLATOR_CACHE": str(pinned),
        "MACLATOR_NO_AOT_BUILD": "1",
        "MACLATOR_JIT_THRESHOLD": str(threshold),
    })
    for k in ("LANG", "LC_ALL", "LC_CTYPE"):
        env.pop(k, None)
    env["LANG"] = POLICY_LOCALE[0]
    env["LC_ALL"] = POLICY_LOCALE[1]
    env.update(extra or {})
    return env


POLICY_LOCALE = ("en_US.UTF-8", "en_US.UTF-8")


def cmd_collect(args):
    import importlib.util
    spec = importlib.util.spec_from_file_location("hotblocks", HERE / "hotblocks.py")
    hb = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(hb)

    binary = Path(os.path.expanduser(args.binary)).resolve()
    pinned = Path(os.path.expanduser(args.pinned)).resolve()
    coll = Path(args.collection)
    if not (pinned / "PINNED.json").is_file():
        raise BaselineError("%s is not a frozen pinned cache (PINNED.json missing)" % pinned)
    pinned_rec = json.loads((pinned / "PINNED.json").read_text())
    frozen = scan_cache(pinned)
    if not cache_sets_equal(pinned_rec["pinned_cache"], frozen):
        raise BaselineError("pinned cache set drifted from PINNED.json")
    if cache_writes_pending(pinned):
        raise BaselineError("pinned cache has in-progress writes")

    # Every window in one collection must share the same binary, pinned cache set
    # and threshold: a baseline (and its later A/B runs) can only be compared
    # window-to-window if these are identical.
    coll_data = _load_collection(coll)
    my_sha = _sha256_file(binary)
    for prev in coll_data["windows"]:
        if prev.get("status") != "accepted":
            continue
        if prev.get("binary_sha256") != my_sha:
            raise BaselineError("collection already holds accepted windows from binary %s; this run is %s (use a new --collection)"
                                % (prev.get("binary_sha256", "?")[:12], my_sha[:12]))
        if not cache_sets_equal(prev.get("pinned_cache"), frozen):
            raise BaselineError("pinned cache set differs from accepted window %s in this collection" % prev.get("id"))
        if prev.get("threshold_T") != int(args.threshold):
            raise BaselineError("threshold T=%s differs from accepted window %s (T=%s)" % (args.threshold, prev.get("id"), prev.get("threshold_T")))
    threshold = int(args.threshold)
    env = _workload_env(pinned, threshold)
    alacritty = Path(os.path.expanduser(args.alacritty)).resolve()
    if not alacritty.is_file():
        raise BaselineError("alacritty binary not found: %s" % alacritty)
    geometry = args.geometry
    cols, rows = (int(x) for x in geometry.lower().split("x"))
    sysroot = str(Path(os.path.expanduser(args.sysroot)).resolve())
    # maclator --sysroot SR alacritty -o window.dimensions.columns=C -o window.dimensions.lines=R -e top
    top_cmd = shlex_split(args.top_cmd)
    cmd = [str(binary), "--sysroot", sysroot, str(alacritty),
           "-o", "window.dimensions.columns=%d" % cols, "-o", "window.dimensions.lines=%d" % rows,
           "-e"] + top_cmd
    app_version = _probe_version([str(alacritty), "--version"])
    top_version = _probe_version(["/usr/bin/top", "-v"]) if os.path.basename(top_cmd[0]) == "top" else "unknown"
    checks, es = verify_pinned_env_sh(binary, pinned, args.expected_translator)
    commit, dirty = _git()
    # NOTE: do not take bench/.run.lock here.  hotblocks.run_live() acquires it for
    # the sampling window; taking it twice from one process deadlocks on macOS.
    session = {
        "version": BASELINE_VERSION,
        "kind": "hotblocks-baseline-window",
        "status": "launched",
        "launched_at": _utcnow_iso(),
        "binary": str(binary),
        "binary_sha256": _sha256_file(binary),
        "commit": commit,
        "dirty": dirty,
        "threshold_T": threshold,
        "profiling_mode": "on",
        "launch_env": {k: env[k] for k in sorted(env) if k.startswith("MACLATOR_") or k in ("LANG", "LC_ALL")},
        "argv": cmd,
        "workload": {
            "alacritty": str(alacritty),
            "alacritty_version": app_version,
            "top_command": args.top_cmd,
            "top_argv": top_cmd,
            "top_version": top_version,
            "terminal_geometry": {"columns": cols, "lines": rows},
            "locale": {"LANG": env["LANG"], "LC_ALL": env["LC_ALL"]},
            "gpu_gl": "off (no GPU_GL, no --gpu; MACLATOR_GPU removed)",
            "interp": "off (no --interp)",
            "sysroot": str(Path(os.path.expanduser(args.sysroot)).resolve()),
        },
        "pinned_cache": frozen,
        "env_sh_with_pinned": es,
        "env_sh_checks": checks,
        "jit_switches": _jit_switches(binary, env),
    }
    proc = None
    try:
        if not all(checks.values()):
            raise BaselineError("pinned env.sh verification failed: %s" % checks)
        proc = subprocess.Popen(cmd, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                start_new_session=True)
        session["pid"] = proc.pid
        session["pid_lstart"] = _ps_lstart(proc.pid)
        session["verify_environ"] = _verify_launch_env(proc.pid, env)
        warm = _warmup(proc, env, args)
        session["warmup"] = warm
        if not warm["ok"]:
            session["status"] = "discarded"
            session["discard_reasons"] = warm["reasons"]
        else:
            load = _loadavg()
            cpu = os.cpu_count() or 0
            ok, reasons = load_window_ok(load, cpu)
            session["host_load"] = {"loadavg": load, "cpu_count": cpu,
                                   "drift_1m_5m": round(abs(load[0] - load[1]), 2), "drift_5m_15m": round(abs(load[1] - load[2]), 2)}
            if args.load_override:
                # Pipeline rehearsal only: the window is kept despite failing the
                # pre-registered load policy, and aggregate marks the baseline
                # review_required so it can never pass as a real baseline.
                session["host_load"]["load_policy_override"] = True
                session["host_load"]["load_policy_reasons"] = reasons
                ok, reasons = True, []
            if not ok:
                session["status"] = "discarded"
                session["discard_reasons"] = reasons
            else:
                stable_before = scan_cache(pinned)
                res = hb.run_live(argparse.Namespace(pid=proc.pid, duration=POLICY["window_duration_s"],
                                                   interval=POLICY["sample_interval_ms"], timeout=POLICY["snapshot_timeout_s"],
                                                   top=POLICY["top_h"], cache_dir=str(pinned),
                                                   sysroot=args.sysroot, ipsw="ipsw", no_symbolize=False))
                stable_after = scan_cache(pinned)
                res["cache_set_stable_during_window"] = cache_sets_equal(stable_before, stable_after)
                res["pinned_dir_untouched"] = not _pinned_written(pinned, stable_before, stable_after)
                session["window"] = res
                session["summary"] = summarize_window(res)
                reasons = _acceptance_reasons(res, session["summary"])
                session["status"] = "accepted" if not reasons else "discarded"
                session["discard_reasons"] = reasons
        return _finish_session(session, coll, proc, args)
    except BaseException as e:
        session["status"] = "discarded"
        session["discard_reasons"] = ["error: %s" % str(e)[:500]]
        _finish_session(session, coll, proc, args)
        raise


def shlex_split(s):
    import shlex
    return shlex.split(s)


def _verify_launch_env(pid, env):
    """Compare the live process environment to the intended launch env where
    the OS lets us read it; otherwise record that verification was unavailable
    (the launch record + pinned hash checks are the authoritative evidence)."""
    cur = proc_environ(pid)
    want = {k: v for k, v in env.items() if k.startswith("MACLATOR_") or k in ("LANG", "LC_ALL")}
    if cur is None:
        return {"verified": False, "reason": "KERN_PROCARGS2 environment not readable from this session"}
    diff = {k: (want.get(k), cur.get(k)) for k in sorted(set(want) | {c for c in cur if c.startswith("MACLATOR_")})
            if str(want.get(k)) != str(cur.get(k))}
    return {"verified": not diff, "mismatches": diff, "checked": sorted(want)}


def _warmup(proc, env, args):
    """Fixed warm-up: the session must stay alive and busy (top redrawing) for
    warmup_s; JIT/AOT compile bursts show up as a falling CPU rate, so we
    additionally require the last half of the warm-up to be no busier than
    the first half + tolerance."""
    total = float(args.warmup_s)
    t0 = time.monotonic()
    rates = []
    prev = _ps_cputime(proc.pid)
    while time.monotonic() - t0 < total:
        time.sleep(1.0)
        if proc.poll() is not None:
            return {"ok": False, "reasons": ["session exited during warm-up (rc=%s)" % proc.returncode], "elapsed_s": round(time.monotonic() - t0, 2)}
        cur = _ps_cputime(proc.pid)
        if prev is not None and cur is not None:
            rates.append(cur - prev)
        prev = cur
    reasons = []
    if len(rates) < 2:
        reasons.append("could not read cputime during warm-up")
    else:
        first, last = sum(rates[: len(rates) // 2]) / max(1, len(rates) // 2), sum(rates[len(rates) // 2 :]) / max(1, len(rates) - len(rates) // 2)
        if last < POLICY["warmup_min_cputime_rate"]:
            reasons.append("session idle at end of warm-up (%.3f cpu-s/s < %.3f): top not active?" % (last, POLICY["warmup_min_cputime_rate"]))
        if first > 0 and last > first * 1.5 + 0.5:
            reasons.append("CPU rate rising during warm-up (%.2f -> %.2f): compile burst" % (first, last))
    return {"ok": not reasons, "reasons": reasons, "elapsed_s": round(time.monotonic() - t0, 2),
            "cpu_rate_first_half": round(first, 3) if len(rates) >= 2 else None,
            "cpu_rate_second_half": round(last, 3) if len(rates) >= 2 else None,
            "cpu_rate_series": [round(r, 3) for r in rates]}


def _pinned_written(pinned, before, after):
    return not cache_sets_equal(before, after) or bool(cache_writes_pending(pinned))


def _acceptance_reasons(res, summary):
    reasons = []
    if not res.get("window_valid"):
        reasons.append("hotblocks window invalid: %s" % "; ".join(res.get("invalid_reasons") or ["unknown"]))
    if not res.get("cache_set_stable_during_window"):
        reasons.append("pinned AOT cache set changed during window")
    if not res.get("pinned_dir_untouched"):
        reasons.append("pinned AOT cache dir was written during window")
    if summary["main_generated_share_of_main_samples"] < POLICY["min_main_generated_share"]:
        reasons.append("window not active: main generated share %.3f < %.2f" % (summary["main_generated_share_of_main_samples"], POLICY["min_main_generated_share"]))
    return reasons


def _finish_session(session, coll, proc, args):
    if proc is not None and proc.poll() is None:
        try:
            os.killpg(proc.pid, getattr(signal, "SIGTERM", 15))
        except Exception:
            proc.terminate()
        try:
            proc.wait(timeout=10)
        except Exception:
            try:
                os.killpg(proc.pid, getattr(signal, "SIGKILL", 9))
            except Exception:
                proc.kill()
    session["finished_at"] = _utcnow_iso()
    session["policy"] = dict(POLICY)
    data = _load_collection(coll)
    session["id"] = "w%02d" % (len(data["windows"]) + 1)
    data["windows"].append(session)
    _save_collection(coll, data)
    s = session.get("summary") or {}
    print("status=%s pid=%s reasons=%s main_generated=%s non_main_gen_share=%s" % (
        session["status"], session.get("pid"), session.get("discard_reasons") or [],
        s.get("main_generated_samples"), round(s.get("non_main_generated_share", 0.0), 4)))
    return 0 if session["status"] == "accepted" else 1


def _load_collection(path):
    p = Path(path)
    if p.is_file():
        data = json.loads(p.read_text())
        data.setdefault("windows", [])
        return data
    return {"version": BASELINE_VERSION, "kind": "hotblocks-baseline-collection", "windows": []}


def _save_collection(path, data):
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_suffix(p.suffix + ".tmp")
    tmp.write_text(json.dumps(data, indent=1, sort_keys=True) + "\n")
    tmp.replace(p)


# --------------------------------------------------------------------------
# aggregate
# --------------------------------------------------------------------------

def _block_key(b):
    return "%s:%s" % (b["source"], b["guest_pc"])


def _known_static(b):
    return "host_insn" in b and "guest_insn" in b and "role_counts" in b


def aggregate_windows(windows, top_h=None, resamples=None, seed=None):
    """Pure function: accepted window dicts -> baseline metrics.

    windows: list of dicts with "summary" and "window" (the hotblocks result,
    including all_blocks_main).  Raises BaselineError on policy violations.
    """
    top_h = top_h or POLICY["top_h"]
    resamples = resamples or POLICY["bootstrap_resamples"]
    seed = POLICY["bootstrap_seed"] if seed is None else seed
    acc = [w for w in windows if w.get("status") == "accepted"]
    if len(acc) < MIN_ACCEPTED:
        raise BaselineError("need >= %d accepted windows, have %d (nothing aggregated)" % (MIN_ACCEPTED, len(acc)))
    # --- per-block aggregated counts over main-thread generated samples ---
    agg = {}
    per_window = []
    for w in acc:
        blocks = w["window"]["all_blocks_main"]
        cw = {}
        for b in blocks:
            k = _block_key(b)
            cw[k] = cw.get(k, 0.0) + b["samples"]
            a = agg.setdefault(k, {"samples": 0.0, "block": b})
            a["samples"] += b["samples"]
        per_window.append({"id": w.get("id"), "pid": w.get("pid"), "counts": cw})
    total = sum(v["samples"] for v in agg.values())
    if total <= 0:
        raise BaselineError("no main-thread generated samples in accepted windows")
    H = sorted(agg.items(), key=lambda kv: (-kv[1]["samples"], kv[0]))[:top_h]
    H_keys = [k for k, _ in H]
    h_total = sum(v["samples"] for _, v in H)
    weights = {k: v["samples"] / h_total for k, v in H}
    # --- static cost per H member (must be consistent across windows) ---
    blocks_out = []
    W = 0.0
    for k, _v in H:
        b = agg[k]["block"]
        host = b.get("host_insn")
        if host is None:
            raise BaselineError("H member %s has unknown static host cost; sidecar/snapshot incomplete" % k)
        W += weights[k] * host
        entry = {
            "key": k, "source": b["source"], "guest_pc": b["guest_pc"],
            "weight": round(weights[k], 8), "samples": agg[k]["samples"],
            "host_insn": host, "guest_insn": b.get("guest_insn"),
            "role_counts": {r: b["role_counts"][r] for r in ROLE_KEYS if r in b.get("role_counts", {})},
            "per_window_samples": {str(pw["id"]): pw["counts"].get(k, 0.0) for pw in per_window},
            "image": b.get("image", "unknown"), "function": b.get("function", "unknown"),
        }
        blocks_out.append(entry)
    role_totals = {r: 0.0 for r in ROLE_KEYS}
    for e in blocks_out:
        for r, c in e["role_counts"].items():
            role_totals[r] += e["weight"] * c
    W_by_window = {}
    weights_by_window = {}
    for pw in per_window:
        tot = sum(pw["counts"].get(k, 0.0) for k in H_keys)
        if tot <= 0:
            W_by_window[str(pw["id"])] = None
            continue
        W_by_window[str(pw["id"])] = sum((pw["counts"].get(k, 0.0) / tot) * agg[k]["block"]["host_insn"] for k in H_keys)
        weights_by_window[str(pw["id"])] = {k: round(pw["counts"].get(k, 0.0) / tot, 8) for k in H_keys}
    boot = stratified_bootstrap(per_window, {k: agg[k]["block"]["host_insn"] for k in H_keys}, H_keys, resamples, seed)
    Ws = [v for v in W_by_window.values() if v is not None]
    variation = {
        "W_by_window": {k: round(v, 4) if v is not None else None for k, v in W_by_window.items()},
        "W_relative_range": (max(Ws) - min(Ws)) / (sum(Ws) / len(Ws)) if Ws else None,
        "weight_l1_by_window": {k: sum(abs(v - weights[k2]) for k2, v in w.items()) for k, w in weights_by_window.items()},
        "weight_l1_max": max([sum(abs(v - weights[k2]) for k2, v in w.items()) for w in weights_by_window.values()] or [0.0]),
    }
    membership = h_membership_stability(per_window, top_h)
    return {
        "H_size": len(H_keys),
        "H": blocks_out,
        "weights": {k: round(v, 8) for k, v in weights.items()},
        "H_coverage_of_main_generated": h_total / total,
        "W": W,
        "role_weighted_host_insn": {r: round(v, 4) for r, v in role_totals.items()},
        "bootstrap": boot,
        "window_variation": variation,
        "h_membership_stability": membership,
        "W_window_variation_within_threshold": (variation["W_relative_range"] or 0.0) <= POLICY["window_variation_max"],
    }


def h_membership_stability(per_window, top_h):
    """Top-H membership overlap between windows: pairwise Jaccard and the
    number of windows each block appears in (for the union top-H)."""
    sets = {}
    for pw in per_window:
        top = sorted(pw["counts"].items(), key=lambda kv: (-kv[1], kv[0]))[:top_h]
        sets[str(pw["id"])] = {k for k, _ in top}
    ids = sorted(sets)
    pairs = []
    for i, a in enumerate(ids):
        for b in ids[i + 1 :]:
            inter = len(sets[a] & sets[b])
            union = len(sets[a] | sets[b])
            pairs.append({"a": a, "b": b, "intersection": inter, "jaccard": round(inter / union, 4) if union else 0.0})
    return {"per_window_top_h": {k: sorted(v) for k, v in sets.items()}, "pairwise": pairs,
            "mean_jaccard": round(statistics.fmean(p["jaccard"] for p in pairs), 4) if pairs else None}


def stratified_bootstrap(per_window, host_insn, H_keys, resamples, seed):
    """Stratified bootstrap of W with fixed H membership.

    Strata = accepted windows (equal weight per window, which mirrors the
    baseline aggregation by summed samples).  Within each window the block
    counts are a multinomial over H with the window's own block shares; the
    resampled windows are then merged and the weights renormalised over the
    fixed H.  Seed and method are recorded in the output for reproducibility.
    """
    rng = random.Random(seed)
    H_idx = {k: i for i, k in enumerate(H_keys)}
    n = len(H_keys)
    strat = []
    for pw in per_window:
        counts = [pw["counts"].get(k, 0.0) for k in H_keys]
        tot = sum(counts)
        if tot <= 0:
            continue
        # multinomial needs integer counts; sample counts are integers (ms units)
        ints = [int(round(c)) for c in counts]
        if sum(ints) <= 0:
            continue
        strat.append((ints, sum(ints)))
    if not strat:
        raise BaselineError("no samples in H for bootstrap")
    host = [host_insn[k] for k in H_keys]
    Ws = []
    for _ in range(resamples):
        merged = [0] * n
        for ints, tot in strat:
            # multinomial resample of this window's H samples
            remaining = tot
            for i in range(n - 1):
                if remaining <= 0:
                    break
                p = ints[i] / tot if tot else 0.0
                k = rng.binomialvariate(remaining, min(1.0, p * tot / remaining)) if remaining else 0
                merged[i] += k
                remaining -= k
            merged[n - 1] += remaining
        tot = sum(merged)
        Ws.append(sum(merged[i] / tot * host[i] for i in range(n)) if tot else 0.0)
    Ws.sort()
    def q(p):
        x = p * (len(Ws) - 1)
        lo = math.floor(x)
        hi = math.ceil(x)
        return Ws[lo] + (Ws[hi] - Ws[lo]) * (x - lo)
    lo, hi = q(0.025), q(0.975)
    return {
        "method": "stratified bootstrap: resample per-window block counts (multinomial, fixed H), merge windows, renormalise weights",
        "resamples": resamples,
        "seed": seed,
        "windows_resampled": len(strat),
        "W_mean": round(statistics.fmean(Ws), 4),
        "W_sd": round(statistics.pstdev(Ws), 4),
        "ci95": [round(lo, 4), round(hi, 4)],
        "ci95_half_width": round((hi - lo) / 2, 4),
        "quantile_method": "linear interpolation on sorted resamples (p*(n-1))",
    }


def cmd_aggregate(args):
    data = _load_collection(args.collection)
    windows = data.get("windows", [])
    for i, w in enumerate(windows):
        w.setdefault("id", "w%02d" % (i + 1))
    accepted = [w for w in windows if w.get("status") == "accepted"]
    discarded = [w for w in windows if w.get("status") != "accepted"]
    # The raw hotblocks result (window) is authoritative; recompute summaries so
    # a fix in the analysis code is reflected without re-collecting samples.
    for w in accepted:
        if w.get("window"):
            w["summary"] = summarize_window(w["window"])
    metrics = aggregate_windows(windows, args.top_h, args.resamples, args.seed)
    # H members were not necessarily in every window's top-N, so resolve their
    # guest image/function now (one ipsw call per H member; failures stay unknown).
    first = accepted[0]
    if not args.no_symbolize:
        metrics["H_symbolization"] = _symbolize_H(metrics["H"], sysroot=(first.get("workload") or {}).get("sysroot"), ipsw=args.ipsw)
    # thread-scope decision (pre-registered material threshold)
    non_main = [w["summary"]["non_main_generated_share"] for w in accepted]
    material = any(x >= POLICY["max_non_main_generated_share"] for x in non_main)
    env = first.get("env") or {}
    out = {
        "version": BASELINE_VERSION,
        "kind": "hotblocks-baseline",
        "created_at": _utcnow_iso(),
        "change": "jit-block-codegen",
        "env_id": args.env_id or (first.get("env_sh_with_pinned") or {}).get("env_id") or "unknown",
        "binary": first["binary"],
        "binary_sha256": first["binary_sha256"],
        "commit": first["commit"],
        "dirty": first["dirty"],
        "profiling_mode": "on",
        "jit_switch_config": first.get("jit_switches"),
        "jit_threshold_T": first["threshold_T"],
        "workload": first["workload"],
        "policy": dict(POLICY),
        "role_classifier": ROLE_CLASSIFIER,
        "aot_cache_set": first["pinned_cache"],
        "pinned_cache_dir": first["pinned_cache"]["path"],
        "MACLATOR_NO_AOT_BUILD": True,
        "env_sh_with_pinned": first.get("env_sh_with_pinned"),
        "env_sh_checks": first.get("env_sh_checks"),
        "accepted_windows": len(accepted),
        "discarded_windows": [{"id": w.get("id"), "status": w.get("status"), "reasons": w.get("discard_reasons"),
                               "host_load": w.get("host_load")} for w in discarded],
        "windows": [_public_window(w) for w in accepted],
        "metrics": metrics,
        "h_symbolization": metrics.get("H_symbolization"),
        "thread_scope": {
            "non_main_generated_share_by_window": {w["id"]: round(x, 4) for w, x in zip(accepted, non_main)},
            "material_threshold": POLICY["max_non_main_generated_share"],
            "material": material,
            "decision": ("STOP: non-main generated code is material; review H/live metric scope before using this baseline"
                         if material else "main-thread generated-code samples define H (non-main share below threshold)")
        },
    }
    overridden = [w["id"] for w in accepted if (w.get("host_load") or {}).get("load_policy_override")]
    out["load_policy_overridden_windows"] = overridden
    out["status"] = "valid" if (not material and not overridden and metrics["W_window_variation_within_threshold"]) else "review_required"
    if args.out:
        outp = Path(args.out)
    else:
        outp = HERE / "baseline" / ("hotblocks-%s.json" % out["env_id"])
    outp.parent.mkdir(parents=True, exist_ok=True)
    outp.write_text(json.dumps(out, indent=1, sort_keys=True) + "\n")
    print(json.dumps({"written": str(outp), "status": out["status"], "env_id": out["env_id"], "W": round(metrics["W"], 4),
                      "ci95": metrics["bootstrap"]["ci95"], "accepted": len(accepted), "discarded": len(discarded)}, indent=2))
    return 0 if out["status"] == "valid" else 3


def _symbolize_H(H, sysroot=None, ipsw="ipsw"):
    import importlib.util
    spec = importlib.util.spec_from_file_location("hotblocks", HERE / "hotblocks.py")
    hb = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(hb)
    probe = {"top_blocks": H}
    hb.symbolize_result(probe, sysroot, ipsw, enabled=True)
    for e in H:
        e.setdefault("image", "unknown")
        e.setdefault("function", "unknown")
    return probe.get("symbolization")


def _public_window(w):
    win = w["window"]
    return {
        "id": w["id"], "pid": w["pid"], "pid_lstart": w.get("pid_lstart"), "launched_at": w.get("launched_at"),
        "warmup": w.get("warmup"), "host_load": w.get("host_load"), "sampling": win.get("sampling"),
        "summary": w["summary"],
        "per_block_samples_main": {("%s:%s" % (b["source"], b["guest_pc"])): b["samples"] for b in win["all_blocks_main"]},
        "blocks_main": [{k: b[k] for k in ("source", "guest_pc", "samples", "host_insn", "guest_insn", "role_counts", "image", "function") if k in b}
                        for b in win["all_blocks_main"]],
        "symbolization": win.get("symbolization"),
        "snapshot": {k: v for k, v in (win.get("snapshot") or {}).items() if k in ("pid", "seq", "timestamp_ns", "unit_count", "exe_path", "exe_size", "code_cache_base", "code_cache_cursor")},
        "cache_set_stable_during_window": win.get("cache_set_stable_during_window"),
        "pinned_dir_untouched": win.get("pinned_dir_untouched"),
        "launch_env": w.get("launch_env"), "verify_environ": w.get("verify_environ"),
        "jit_switches_sha256": hashlib.sha256(json.dumps(w.get("jit_switches"), sort_keys=True).encode()).hexdigest(),
    }


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------

def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--binary", default=str(ROOT / "target/release/maclator"))
    common.add_argument("--pinned", required=True, help="dedicated pinned AOT cache dir")
    common.add_argument("--expected-translator", type=int, default=39)
    f = sub.add_parser("freeze", parents=[common], help="freeze the profiling-on AOT cache into --pinned")
    f.add_argument("--cache-dir", required=True, help="source AOT cache (built in profiling mode)")
    f.add_argument("--quiet-s", type=float, default=3.0)
    f.add_argument("--timeout", type=float, default=90.0)
    f.set_defaults(func=cmd_freeze)
    c = sub.add_parser("collect", parents=[common], help="launch one independent fixed-workload session and sample")
    c.add_argument("--collection", required=True, help="collection JSON to append this window to")
    c.add_argument("--alacritty", default=str(ROOT / "bench/apps/alacritty/Alacritty.app/Contents/MacOS/alacritty"))
    c.add_argument("--sysroot", default=os.path.expanduser("~/maclator-sysroot/22G120__Mac14,2"))
    c.add_argument("--top-cmd", default="top -l 0", help="exact top command run inside the alacritty window")
    c.add_argument("--geometry", default="120x40", help="terminal geometry COLUMNSxROWS")
    c.add_argument("--threshold", type=int, default=96, help="MACLATOR_JIT_THRESHOLD (T)")
    c.add_argument("--warmup-s", type=float, default=POLICY["warmup_s"])
    c.add_argument("--load-override", action="store_true",
                   help="rehearsal only: keep windows that fail the load policy (baseline becomes review_required)")
    c.set_defaults(func=cmd_collect)
    a = sub.add_parser("aggregate", parents=[argparse.ArgumentParser(add_help=False)], help="merge accepted windows into the baseline JSON")
    a.add_argument("--collection", required=True)
    a.add_argument("--out", default=None)
    a.add_argument("--env-id", default=None)
    a.add_argument("--top-h", type=int, default=POLICY["top_h"])
    a.add_argument("--resamples", type=int, default=POLICY["bootstrap_resamples"])
    a.add_argument("--seed", type=int, default=POLICY["bootstrap_seed"])
    a.add_argument("--ipsw", default="ipsw")
    a.add_argument("--no-symbolize", action="store_true")
    a.set_defaults(func=cmd_aggregate)
    args = ap.parse_args(argv)
    try:
        if getattr(args, "resamples", MIN_BOOTSTRAP) < MIN_BOOTSTRAP:
            raise BaselineError("--resamples must be >= %d" % MIN_BOOTSTRAP)
        return args.func(args)
    except (BaselineError, OSError, subprocess.TimeoutExpired) as e:
        print("hotblocks_baseline: error: %s" % e, file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
