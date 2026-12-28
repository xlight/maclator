#!/usr/bin/env python3
"""Opt-in hot-block profiler for maclator (openspec change jit-block-codegen, task 1.1).

Live mode:
    MACLATOR_HOTBLOCKS=1 ./target/release/maclator ...   # target launched in profiling mode
    bench/hotblocks.py <maclator-pid> [--duration 5] [--interval 5] [--cache-dir DIR]

The tool holds bench/.run.lock, runs Apple's sample command, then sends SIGUSR2
and waits for a fresh atomic snapshot from the monitor thread in the target.
Snapshot units carry guest block entry/host range/source; sample PCs inside the
generated-code cache but outside every unit are classified as gaps and make the
window invalid (never silently counted as helper or unattributed).

Offline mode (tests/fixtures):
    bench/hotblocks.py --sample-file S --snapshot-file P [--json]
"""
import argparse
import bisect
import fcntl
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
SNAPSHOT_PREFIX = "MACLATOR-HOTBLOCKS "
SNAPSHOT_MAGIC = SNAPSHOT_PREFIX + "1"
SAMPLE_RE = re.compile(r"^(\s*[+!:|\- ]*?)(\d+)\s+(.*)$")
THREAD_RE = re.compile(r"^\s*(\d+)\s+Thread_\d+:?\s*(.*)$")
HELPER_RE = re.compile(r"maclator_core::interp|helper_interp|\binterp::|interpreter")
ROLE_KEYS = [
    "fixed_prologue_epilogue_budget", "register_vector_cache", "flags_nzcv",
    "block_boundary_chaining", "guest_op_lowering", "other_unclassified",
]


class HotblocksError(RuntimeError):
    pass


def snapshot_path(pid):
    return Path("/tmp/maclator-hotblocks-%d.txt" % int(pid))


def read_snapshot_seq(path, pid):
    """Return the seq of an existing snapshot for this PID, or 0."""
    try:
        lines = Path(path).read_text(errors="replace").splitlines()
    except OSError:
        return 0
    if not lines or not lines[0].strip().startswith(SNAPSHOT_PREFIX):
        return 0
    meta = {}
    for line in lines[1:]:
        if line.startswith("unit "):
            continue
        if " " in line:
            k, v = line.split(" ", 1)
            meta[k] = v.strip()
    try:
        if int(meta.get("pid", -1)) != int(pid):
            return 0
        return int(meta.get("seq", 0))
    except ValueError:
        return 0


def parse_snapshot(text, verify_exe=True):
    lines = text.splitlines()
    if not lines or lines[0].strip() not in (SNAPSHOT_PREFIX + "1", SNAPSHOT_PREFIX + "2", SNAPSHOT_PREFIX + "3"):
        raise HotblocksError("not a MACLATOR-HOTBLOCKS 1/2 snapshot")
    version = int(lines[0].strip().rsplit(" ", 1)[1])
    meta = {}
    units = []
    expect_units = None
    for line in lines[1:]:
        if not line.strip():
            continue
        if line.startswith("unit "):
            parts = line.split()
            want = 6 if version == 1 else (8 if version == 2 else 14)
            if len(parts) != want:
                raise HotblocksError("malformed unit line: %r" % line)
            try:
                hs = int(parts[1], 16)
                he = int(parts[2], 16)
                guest = int(parts[3], 16)
                kind = parts[4]
                def opt(tok, base):
                    return None if tok == "unknown" else int(tok, base)
                hot = opt(parts[5], 16)
                host_insn = opt(parts[6], 10) if version >= 2 else None
                guest_insn = opt(parts[7], 10) if version >= 2 else None
                roles = None
                if version >= 3:
                    vals = [opt(parts[8 + i], 10) for i in range(6)]
                    roles = None if any(v is None for v in vals) else tuple(vals)
            except ValueError as e:
                raise HotblocksError("bad unit numbers: %s" % e)
            if kind not in ("JIT", "AOT"):
                raise HotblocksError("bad unit source %r" % kind)
            if host_insn is not None and roles is not None and sum(roles) != host_insn:
                raise HotblocksError("role counts do not sum to host_insn")
            if he < hs:
                raise HotblocksError("unit host range reversed")
            if he > hs:
                units.append((hs, he, guest, kind, hot, host_insn, guest_insn, roles))
            continue
        if " " in line:
            k, v = line.split(" ", 1)
            meta[k] = v.strip()
        else:
            raise HotblocksError("malformed snapshot line: %r" % line)
    for k in ("pid", "seq", "timestamp_ns", "exe_size", "exe_mtime_ns", "exe_path",
              "code_cache_base", "code_cache_cursor", "units"):
        if k not in meta:
            raise HotblocksError("snapshot missing %s" % k)
    try:
        pid = int(meta["pid"])
        seq = int(meta["seq"])
        timestamp_ns = int(meta["timestamp_ns"])
        exe_size = int(meta["exe_size"])
        exe_mtime_ns = int(meta["exe_mtime_ns"])
        cc_base = int(meta["code_cache_base"], 0)
        cc_cursor = int(meta["code_cache_cursor"], 0)
        expect_units = int(meta["units"])
    except ValueError as e:
        raise HotblocksError("bad snapshot header: %s" % e)
    if len(units) != expect_units:
        raise HotblocksError("snapshot unit count mismatch: header %d actual %d" % (expect_units, len(units)))
    units.sort(key=lambda u: u[0])
    prev_end = None
    for u in units:
        if prev_end is not None and u[0] < prev_end:
            raise HotblocksError("overlapping snapshot unit host ranges")
        prev_end = u[1]
    if cc_cursor < cc_base:
        raise HotblocksError("code cache cursor before base")
    if verify_exe:
        p = Path(meta["exe_path"])
        try:
            st = p.stat()
        except OSError as e:
            raise HotblocksError("snapshot executable %s is not readable: %s" % (p, e))
        if st.st_size != exe_size or st.st_mtime_ns != exe_mtime_ns:
            raise HotblocksError("snapshot executable metadata mismatch (stale/mismatched build or PID)")
    starts = [u[0] for u in units]
    return {
        "meta": meta,
        "pid": pid,
        "seq": seq,
        "timestamp_ns": timestamp_ns,
        "exe_size": exe_size,
        "exe_mtime_ns": exe_mtime_ns,
        "exe_path": meta["exe_path"],
        "cc_base": cc_base,
        "cc_cursor": cc_cursor,
        "units": units,
        "starts": starts,
    }


def parse_sample(text):
    lines = text.splitlines()
    try:
        start = next(i for i, l in enumerate(lines) if l.strip() == "Call graph:")
    except StopIteration:
        raise HotblocksError("sample output has no Call graph")
    stop = len(lines)
    for i in range(start + 1, len(lines)):
        if lines[i].startswith("Total number in stack"):
            stop = i
            break
    headers = []
    for i in range(start + 1, stop):
        m = THREAD_RE.match(lines[i])
        if m:
            headers.append((i, m))
    if not headers:
        raise HotblocksError("sample output has no Thread_ headers")
    threads = []
    for n, (hi, hm) in enumerate(headers):
        end = headers[n + 1][0] if n + 1 < len(headers) else stop
        raw = lines[hi]
        label = THREAD_RE.sub(lambda m: m.group(2), raw, count=1).strip()
        rows = []
        for l in lines[hi:end]:
            m = SAMPLE_RE.match(l)
            if m:
                rows.append((len(m.group(1)), int(m.group(2)), m.group(3).strip()))
        leaves = []
        for k, (ind, cnt, rest) in enumerate(rows):
            nxt = rows[k + 1][0] if k + 1 < len(rows) else -1
            if nxt > ind:
                continue
            if rest.startswith("Thread_"):
                continue  # empty thread tree; header count is handled as missing below
            leaves.append((cnt, rest))
        threads.append({
            "header": raw.strip(),
            "label": label,
            "is_main": "com.apple.main-thread" in raw,
            "total": int(hm.group(1)),
            "leaves": leaves,
        })
    return threads


def classify_pc(pc, snap, leaf_rest):
    if snap["cc_base"] <= pc < snap["cc_cursor"]:
        i = bisect.bisect_right(snap["starts"], pc) - 1
        if i >= 0:
            hs, he, guest, kind, hot, host_insn, guest_insn, roles = snap["units"][i]
            if hs <= pc < he:
                return "generated", (guest, kind, hot, host_insn, guest_insn, roles)
        return "gap", None
    if HELPER_RE.search(leaf_rest):
        return "helper", None
    return "unattributed", None


def _empty_counts():
    return {"jit": 0.0, "aot": 0.0, "generated": 0.0, "helper": 0.0,
            "unattributed": 0.0, "gap": 0.0}


def _shares(c, total):
    if not total:
        return {k: 0.0 for k in ("jit", "aot", "generated", "helper", "unattributed", "gap")}
    return {k: c[k] / total for k in c}


def analyze_snapshot(snap, sample_text, top=100):
    threads = parse_sample(sample_text)
    main = next((t for t in threads if t["is_main"]), None)
    if main is None:
        raise HotblocksError("sample has no com.apple.main-thread")
    out_threads = []
    all_counts = _empty_counts()
    all_total = 0.0
    main_counts = _empty_counts()
    main_total = 0.0
    blocks_all = {}
    blocks_main = {}
    block_meta = {}
    reasons = []

    for t in threads:
        counts = _empty_counts()
        classified = 0.0
        for cnt, rest in t["leaves"]:
            addrs = [int(x, 16) for x in re.findall(r"0x[0-9a-fA-F]+", rest)]
            if not addrs:
                counts["unattributed"] += cnt
                classified += cnt
                continue
            w = cnt / len(addrs)
            for a in addrs:
                kind, unit = classify_pc(a, snap, rest)
                if kind == "generated":
                    guest, src, _hot, host_insn, guest_insn, roles = unit
                    block_meta[(guest, src)] = (host_insn, guest_insn, roles)
                    cat = "jit" if src == "JIT" else "aot"
                    counts[cat] += w
                    counts["generated"] += w
                    key = (guest, src)
                    blocks_all[key] = blocks_all.get(key, 0.0) + w
                    if t["is_main"]:
                        blocks_main[key] = blocks_main.get(key, 0.0) + w
                else:
                    counts[kind] += w
                classified += w
        total = float(t["total"])
        if classified < total:
            counts["unattributed"] += total - classified
        elif classified > total:
            total = classified
            reasons.append("sample count overflow in thread %s" % t["label"])
        tinfo = {
            "label": t["label"],
            "main": t["is_main"],
            "total_samples": total,
            "counts": counts,
            "shares": _shares(counts, total),
        }
        out_threads.append(tinfo)
        all_total += total
        for k in all_counts:
            all_counts[k] += counts[k]
        if t["is_main"]:
            main_total = total
            main_counts = counts
    if main_total <= 0:
        reasons.append("main thread has no samples")
    if main_counts["generated"] <= 0:
        reasons.append("no generated-code samples on main thread (inactive/syscall-wait or map coverage missing)")
    if all_counts["generated"] <= 0:
        reasons.append("no generated-code samples in window")
    if all_counts["gap"] > 0:
        reasons.append("%d generated-code-cache samples outside every unit (generated-code gap)" % int(all_counts["gap"]))
    valid = not reasons

    def block_list(src_counter, denom_total, denom_generated, limit=top):
        out = []
        if denom_generated <= 0:
            return out
        rows = sorted(src_counter.items(), key=lambda kv: (-kv[1], kv[0][0], kv[0][1]))
        if limit is not None:
            rows = rows[:limit]
        for (guest, src), samples in rows:
            hi, gi, roles = block_meta.get((guest, src), (None, None, None))
            item = {
                "guest_pc": "0x%x" % guest,
                "source": src,
                "image": "unknown",
                "function": "unknown",
                "samples": round(samples, 3),
                "share_of_thread_total": round(samples / denom_total, 6) if denom_total else 0.0,
                "share_of_thread_generated": round(samples / denom_generated, 6),
            }
            if hi is not None:
                item["host_insn"] = hi
            if gi is not None:
                item["guest_insn"] = gi
            if roles is not None:
                item["role_counts"] = dict(zip(ROLE_KEYS, roles))
            out.append(item)
        return out

    global_host = 0
    global_guest = 0
    global_roles = [0] * 6
    knowable_units = 0
    unknown_units = 0
    for u in snap["units"]:
        hi, gi, roles = u[5], u[6], u[7]
        if hi is None or gi is None or roles is None:
            unknown_units += 1
        else:
            knowable_units += 1
            global_host += hi
            global_guest += gi
            for i in range(6):
                global_roles[i] += roles[i]

    return {
        "window_valid": valid,
        "invalid_reasons": reasons,
        "threads": out_threads,
        "overall": {"total_samples": all_total, "counts": all_counts, "shares": _shares(all_counts, all_total)},
        "main": {"total_samples": main_total, "counts": main_counts, "shares": _shares(main_counts, main_total)},
        "top_blocks": block_list(blocks_main, main_total, main_counts["generated"]) if valid else [],
        "top_blocks_all_threads": block_list(blocks_all, all_total, all_counts["generated"]) if valid else [],
        "all_blocks_main": block_list(blocks_main, main_total, main_counts["generated"], None) if valid else [],
        "all_blocks_all_threads": block_list(blocks_all, all_total, all_counts["generated"], None) if valid else [],
        "global_static_cost": {
            "host_insn": global_host,
            "guest_insn": global_guest,
            "role_counts": dict(zip(ROLE_KEYS, global_roles)),
            "known_units": knowable_units,
            "unknown_units": unknown_units,
            "total_units": len(snap["units"]),
        },
        "snapshot": {
            "pid": snap["pid"], "seq": snap["seq"], "exe_path": snap["exe_path"],
            "exe_size": snap["exe_size"], "exe_mtime_ns": snap["exe_mtime_ns"],
            "code_cache_base": "0x%x" % snap["cc_base"], "code_cache_cursor": "0x%x" % snap["cc_cursor"],
            "unit_count": len(snap["units"]),
        },
    }


def _run(cmd, env=None, timeout=120):
    p = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=timeout)
    if p.returncode != 0:
        raise HotblocksError("command failed (%s): %s" % (" ".join(cmd), (p.stderr or p.stdout).strip()[:800]))
    return p.stdout


def _parse_env_sh(out):
    env = {}
    for line in out.splitlines():
        if "=" in line and not line.startswith(" "):
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip()
    return env


def _sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _scan_cache_dir(cache_dir):
    p = Path(os.path.expanduser(str(cache_dir)))
    out = {"path": str(p), "files": []}
    try:
        names = sorted(p.iterdir()) if p.is_dir() else []
    except OSError:
        names = []
    for f in names:
        if not f.is_file():
            continue
        if f.suffix == ".aot" or ".hotblocks" in f.name or f.suffix in (".json", ".profile"):
            try:
                out["files"].append({"name": f.name, "size": f.stat().st_size, "sha256": _sha256_file(f)})
            except OSError:
                pass
    return out


def collect_env(binary, cache_dir=None):
    env = os.environ.copy()
    env["MACLATOR_BIN"] = binary
    if cache_dir:
        env["MACLATOR_CACHE"] = cache_dir
    data = {"binary": binary, "sysroot": env.get("MACLATOR_SYSROOT", "unknown"),
            "host_load": list(os.getloadavg()), "cpu_count": os.cpu_count(),
            "cache_dir": str(cache_dir or env.get("MACLATOR_CACHE") or os.path.expanduser("~/Library/Caches/Maclator/aot")),
            "profiling_mode": "on"}
    try:
        data["env_sh"] = _parse_env_sh(_run(["/bin/sh", str(HERE / "env.sh")], env=env, timeout=30))
    except Exception as e:
        data["env_sh_error"] = str(e)[:500]
    try:
        data["exe_sha256"] = _sha256_file(binary)
    except OSError as e:
        data["exe_sha256_error"] = str(e)
    try:
        root = HERE.parent
        commit = _run(["git", "-C", str(root), "rev-parse", "--short", "HEAD"], timeout=15).strip()
        dirty = bool(_run(["git", "-C", str(root), "status", "--porcelain"], timeout=15).strip())
        data["commit"] = commit
        data["dirty"] = dirty
    except Exception as e:
        data["commit"] = "unknown"
        data["git_error"] = str(e)[:300]
    try:
        sw = _run([binary, "--list-jit-switches", "--json"], env=env, timeout=30)
        data["jit_switches"] = json.loads(sw)
    except Exception as e:
        data["jit_switches_error"] = str(e)[:500]
    data["aot_cache_set"] = _scan_cache_dir(data["cache_dir"])
    # env.sh derives translator_version; verify it against the executable when possible.
    es = data.get("env_sh") or {}
    if data.get("exe_sha256") and es.get("maclator") not in (None, "unknown") and es.get("maclator") != data["exe_sha256"]:
        data["fingerprint_warning"] = "env.sh maclator hash differs from snapshot executable"
    return data


def _wait_fresh(pid, old_seq, timeout):
    path = snapshot_path(pid)
    deadline = time.monotonic() + timeout
    last_err = None
    while time.monotonic() < deadline:
        try:
            snap = parse_snapshot(path.read_text(errors="replace"), verify_exe=True)
            if snap["pid"] == int(pid) and snap["seq"] > old_seq:
                return snap
        except Exception as e:
            last_err = e
        time.sleep(0.05)
    raise HotblocksError("no fresh snapshot after SIGUSR2 for pid %s (profiling mode must be enabled with MACLATOR_HOTBLOCKS=1): %s" % (pid, last_err))



def symbolize_result(result, sysroot=None, ipsw="ipsw", enabled=True):
    """Annotate top_blocks with guest image/function via ipsw dyld a2s.

    Shared-cache guest addresses are converted with the repo's convention:
        unslid = 0x180000000 + (guest_pc - 0x600000000)
    Only top_blocks (main thread) are resolved; failures stay "unknown".
    """
    sysroot = Path(os.path.expanduser(sysroot or os.environ.get("MACLATOR_SYSROOT")
                    or str(Path.home() / "maclator-sysroot/22G120__Mac14,2")))
    dsc = sysroot / "dyld_shared_cache_arm64e"
    tool = shutil.which(ipsw) if os.sep not in ipsw else ipsw
    info = {
        "tool": "ipsw dyld a2s",
        "ipsw": tool or ipsw,
        "shared_cache": str(dsc),
        "shared_cache_available": dsc.is_file(),
        "dylib_extraction": "direct read of dyld_shared_cache_arm64e (no extraction)",
        "unslid_formula": "unslid=0x180000000+(guest_pc-0x600000000) for shared-cache guest PCs",
        "enabled": bool(enabled and tool and dsc.is_file()),
        "attempted": 0,
        "resolved": 0,
    }
    if not info["enabled"]:
        result["symbolization"] = info
        return
    cache = {}
    for b in result.get("top_blocks", []):
        pc = int(b["guest_pc"], 16)
        if pc in cache:
            image, function = cache[pc]
        elif 0x600000000 <= pc < 0x700000000:
            unslid = 0x180000000 + (pc - 0x600000000)
            try:
                proc = subprocess.run([tool, "dyld", "a2s", str(dsc), hex(unslid), "-d"], capture_output=True, text=True, timeout=30)
                out = (proc.stdout or "") + "\n" + (proc.stderr or "")
                info["attempted"] += 1
                mi = re.search(r"dylib=([^\s]+)", out)
                mf = re.search(r"0x[0-9a-fA-F]+:\s+(.+)", out)
                image = os.path.basename(mi.group(1)) if mi else "unknown"
                function = mf.group(1).strip() if mf else "unknown"
                if image != "unknown":
                    info["resolved"] += 1
            except Exception:
                image, function = "unknown", "unknown"
            cache[pc] = (image, function)
        else:
            image, function = "unknown", "unknown"
            cache[pc] = (image, function)
        b["image"] = image
        b["function"] = function
    result["symbolization"] = info


def run_live(args):
    lock = open(HERE / ".run.lock", "w")
    fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
    try:
        pid = int(args.pid)
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            raise HotblocksError("pid %d is not running" % pid)
        old_seq = read_snapshot_seq(snapshot_path(pid), pid)
        sample_file = Path("/tmp/maclator-hotblocks-sample-%d-%d.txt" % (pid, int(time.time() * 1000)))
        try:
            _run(["sample", str(pid), str(args.duration), str(args.interval), "-file", str(sample_file)], timeout=args.duration + 30)
            sample_text = sample_file.read_text(errors="replace")
        finally:
            try:
                sample_file.unlink()
            except OSError:
                pass
        os.kill(pid, signal.SIGUSR2)
        snap = _wait_fresh(pid, old_seq, args.timeout)
        result = analyze_snapshot(snap, sample_text, top=args.top)
        result["env"] = collect_env(snap["exe_path"], args.cache_dir)
        symbolize_result(result, args.sysroot, args.ipsw, enabled=not args.no_symbolize)
        result["sampling"] = {"duration_s": args.duration, "interval_ms": args.interval}
        return result
    finally:
        fcntl.flock(lock.fileno(), fcntl.LOCK_UN)
        lock.close()


def print_result(res, as_json):
    if as_json:
        print(json.dumps(res, indent=2, sort_keys=True))
        return
    print("window_valid=%s" % res["window_valid"])
    if res.get("invalid_reasons"):
        print("invalid_reasons: " + "; ".join(res["invalid_reasons"]))
    for name in ("overall", "main"):
        o = res[name]
        print("%-8s samples=%.1f jit=%.3f aot=%.3f helper=%.3f unattributed=%.3f gap=%.3f" % (
            name, o["total_samples"], o["shares"]["jit"], o["shares"]["aot"], o["shares"]["helper"],
            o["shares"]["unattributed"], o["shares"]["gap"]))
    print("threads:")
    for t in res["threads"]:
        print("  %-60s samples=%.1f shares=%s" % (t["label"][:60], t["total_samples"],
              " ".join("%s=%.3f" % (k, v) for k, v in sorted(t["shares"].items()))))
    if res["top_blocks"]:
        print("top_blocks (main thread):")
        for b in res["top_blocks"]:
            print("  %-12s %-8s samples=%-8.1f share_total=%.3f share_generated=%.3f" % (
                b["source"], b["guest_pc"], b["samples"], b["share_of_thread_total"], b["share_of_thread_generated"]))
    print("snapshot: pid=%s seq=%s units=%s exe=%s" % (
        res["snapshot"]["pid"], res["snapshot"]["seq"], res["snapshot"]["unit_count"], res["snapshot"]["exe_path"]))


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("pid", nargs="?")
    ap.add_argument("--duration", type=int, default=5)
    ap.add_argument("--interval", type=int, default=5)
    ap.add_argument("--timeout", type=float, default=10.0)
    ap.add_argument("--top", type=int, default=100)
    ap.add_argument("--cache-dir", default=None)
    ap.add_argument("--sample-file", default=None)
    ap.add_argument("--snapshot-file", default=None)
    ap.add_argument("--sysroot", default=None)
    ap.add_argument("--ipsw", default="ipsw")
    ap.add_argument("--no-symbolize", action="store_true")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    try:
        if a.sample_file or a.snapshot_file:
            if not (a.sample_file and a.snapshot_file):
                raise HotblocksError("--sample-file and --snapshot-file must be used together")
            snap = parse_snapshot(Path(a.snapshot_file).read_text(errors="replace"), verify_exe=False)
            res = analyze_snapshot(snap, Path(a.sample_file).read_text(errors="replace"), top=a.top)
            res["mode"] = "offline"
        else:
            if not a.pid:
                raise HotblocksError("live mode requires a maclator PID (or use --sample-file/--snapshot-file)")
            res = run_live(a)
            res["mode"] = "live"
        print_result(res, a.json)
        return 0
    except (HotblocksError, OSError, subprocess.TimeoutExpired) as e:
        print("hotblocks: error: %s" % e, file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
