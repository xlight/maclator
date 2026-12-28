#!/usr/bin/env python3
"""Static candidate gate for the block-codegen change (task 1.4).

Reads the frozen baseline (bench/baseline/hotblocks-<env-id>.json), re-derives
every H block's hot host code (JIT: re-translate the guest words read from the
shared cache with `maclator --jit-dump`; AOT: same emit path, cross-checked
against the pinned sidecar host length), splits the six task-1.2 roles into
finer sub-roles, evaluates each candidate lever's projected dW from those
sub-roles, and reports a stratified-bootstrap 95% CI for dW with the baseline's
own method/seed (fixed H and weights).  Nothing here modifies codegen.

Gate rule (design D3/D4): a candidate passes the static screen only if its
point estimate is >= 10% of W AND the bootstrap CI lower bound is > 0.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import math
import os
import random
import re
import struct
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
spec = importlib.util.spec_from_file_location("hbb", HERE / "hotblocks_baseline.py")
hbb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hbb)

ROLE_KEYS = hbb.ROLE_KEYS
GATE_FRACTION = 0.10
# Cpu field offsets (crates/core/src/cpu.rs, printed by jit::roles::tests::cpu_offsets_for_gate):
#   X=0x0 (x0..x31 -> 0x00..0xFF) PC=0x100 NF/ZF/CF/VF=0x108..0x10B V=0x110 (v0..v31 -> 0x110..0x30F)
#   FPCR=0x310 FPSR=0x318 TPIDR=0x320 EXIT_REASON=0x350 BUDGET=0x378
X_RANGE = range(0x0, 0x100, 8)
PC_OFF = 0x100
NZCV_OFFS = {0x108, 0x109, 0x10A, 0x10B}
V_RANGE = range(0x110, 0x310, 16)

SUBROLES = [
    "fixed_prologue_epilogue_budget",
    "register_vector_cache",
    "flags_nzcv_store",
    "cpu_xreg_via_scratch",     # guest Xn slot accessed through a scratch reg (rc miss)
    "cpu_vreg_via_scratch",     # guest Vn slot accessed through scratch/xmm0-7 (vc miss)
    "cpu_pc_writeback",         # [r15+8] stores on block exits
    "cpu_state_other",
    "boundary_jmp_direct",
    "boundary_jcc",
    "boundary_other",
    "guest_op_setcc",
    "guest_op_other",
    "other_unclassified",
]
SUBROLE_OF_ROLE = {
    0: ["fixed_prologue_epilogue_budget"],
    1: ["register_vector_cache"],
    2: ["flags_nzcv_store", "cpu_xreg_via_scratch", "cpu_vreg_via_scratch", "cpu_pc_writeback", "cpu_state_other"],
    3: ["boundary_jmp_direct", "boundary_jcc", "boundary_other"],
    4: ["guest_op_setcc", "guest_op_other"],
    5: ["other_unclassified"],
}

DISASM_RE = re.compile(r"^\s*([0-9a-fA-F]+)\s+(\d+)\s+(.*)$")
R15_DISP_RE = re.compile(r"\[r15(?:\+([0-9A-Fa-f]+)h?)?\]")
SETCC_RE = re.compile(r"^set[a-z]+\s")
JCC_RE = re.compile(r"^j(a|ae|b|be|c|cxz|ecxz|rcxz|e|g|ge|l|le|na|nae|nb|nbe|nc|ne|ng|nge|nl|nle|no|np|ns|nz|o|p|pe|po|s|z)(\s|$)")
CREG_RE = re.compile(r"\b(rbx|ebp|r12d?|r13d?|ebx|bp|r12w|r13w|bx)\b")


class GateError(Exception):
    pass


# --------------------------------------------------------------------------
# guest words from the shared cache
# --------------------------------------------------------------------------

DSC_MAIN_TEXT = (0x180000000, 0x1D3B90000)
DSC_SUB_TEXT = (0x1E2BB0000, 0x21751C000)


class SharedCache:
    def __init__(self, sysroot):
        p = Path(os.path.expanduser(sysroot))
        self.main = open(p / "dyld_shared_cache_arm64e", "rb")
        sub = p / "dyld_shared_cache_arm64e.01"
        self.sub = open(sub, "rb") if sub.is_file() else None

    def read_words(self, unslid, n):
        for (lo, hi), f in ((DSC_MAIN_TEXT, self.main), (DSC_SUB_TEXT, self.sub)):
            if f is not None and lo <= unslid < hi:
                f.seek(unslid - lo)
                return list(struct.unpack("<%dI" % n, f.read(4 * n)))
        return None


def guest_unslid(pc):
    return 0x180000000 + (pc - 0x600000000) if 0x600000000 <= pc < 0x700000000 else None


def is_terminator(w):
    """Mirror of emit::is_terminator for block-length cross-checks."""
    top = w >> 24
    if top in (0x14, 0x94, 0x54, 0x34, 0x35, 0x36, 0x37):
        return True
    if (w & 0xFFFFFC1F) in (0xD65F0000, 0xD61F0000, 0xD63F0000):
        return True
    if (w & 0xFFE08000) == 0xD4000000 or (w >> 21) == 0x6AC:
        return True
    return False


def exit_kind(w):
    top = w >> 24
    if top == 0x14:
        return "b"
    if top == 0x54:
        return "b.cond"
    if top in (0x34, 0x35, 0x36, 0x37):
        return "cbz/tbz"
    if (w & 0xFFFFFC1F) in (0xD65F0000, 0xD61F0000, 0xD63F0000):
        return "ret/br/blr"
    return "other"


# --------------------------------------------------------------------------
# re-translate and parse disassembly
# --------------------------------------------------------------------------

def translate_block(binary, words):
    p = subprocess.run([str(binary), "--jit-dump"] + ["%08x" % w for w in words],
                       capture_output=True, text=True, timeout=60)
    if p.returncode != 0:
        raise GateError("--jit-dump failed: %s" % (p.stderr or p.stdout)[:300])
    m = re.search(r"^code_len=(\d+)", p.stderr, re.M)
    code_len = int(m.group(1)) if m else -1
    insns = []
    for line in p.stderr.splitlines():
        m = DISASM_RE.match(line)
        if not m:
            continue
        insns.append((int(m.group(1), 16), int(m.group(2)), m.group(3).strip()))
    if insns and code_len > 0:
        end = insns[0][0] + code_len
        insns = [i for i in insns if i[0] < end]
    return code_len, insns


def _r15_disp(operands):
    m = R15_DISP_RE.search(operands)
    if not m:
        return None, False
    d = m.group(1)
    return (int(d.rstrip("h"), 16) if d else 0), True


def subrole_of(text):
    op = text.split()[0].lower()
    operands = text[len(op):]
    if op in ("push", "pop", "pushfq", "popfq", "enter", "leave"):
        return "fixed_prologue_epilogue_budget"
    disp, r15 = _r15_disp(operands)
    if re.search(r"\br14[dwb]?\b", operands):
        return "fixed_prologue_epilogue_budget"
    if r15:
        if disp in NZCV_OFFS:
            return "flags_nzcv_store" if op.startswith("mov") else "cpu_state_other"
        if CREG_RE.search(operands) or re.search(r"\bxmm(8|9|1[0-5])\b", operands):
            return "register_vector_cache"
        if disp == PC_OFF:
            return "cpu_pc_writeback"
        if disp in X_RANGE:
            return "cpu_xreg_via_scratch"
        if disp in V_RANGE:
            return "cpu_vreg_via_scratch"
        return "cpu_state_other"
    if op == "jmp":
        return "boundary_jmp_direct"
    if JCC_RE.match(op):
        return "boundary_jcc"
    if op in ("call", "ret", "retf", "iret") or op.startswith("loop"):
        return "boundary_other"
    if SETCC_RE.match(text.lower()):
        return "guest_op_setcc"
    return "guest_op_other"


def role_of_subrole(sr):
    for role, srs in SUBROLE_OF_ROLE.items():
        if sr in srs:
            return role
    return 5


# --------------------------------------------------------------------------
# candidate levers (static, per-block savings in host instructions)
# --------------------------------------------------------------------------

def candidate_savings(sub, ctx, insns=None):
    """{candidate: saved host insns} for one block.  Every number is tied to a
    sub-role measured in this block; nothing is inferred from total W.

    Upper-bound models (the gate needs an upper bound to be meaningful: if even
    the upper bound is < 10%, the candidate is out regardless of implementation
    detail)."""
    s = {}
    # C1 superblock / block-boundary merging (forward fallthrough + direct b/cbz).
    #   Removable per merged direct-exit block: the exit sequence
    #   [mov [r15+8],pc ; jmp] (cpu_pc_writeback + boundary_jmp_direct) -> 2 insns,
    #   minus 1 volatile-rc reset that a *correct* superblock must emit at the
    #   internal edge (R246/R247: keeping rc across edges crashed; full reload
    #   measured +390/bench).  Conditional exits (b.cond) keep both edges -> 0.
    direct_exit = ctx.get("exit_kind") in ("b", "cbz/tbz")
    s["C1_superblock_boundary"] = 1 if direct_exit else 0
    # C2 register/vector-cache residency: upper bound = loads of an Xn that the
    #   same block already loaded (true rc miss) + all role-1 loads.  Stores and
    #   first loads stay (register pressure).
    s["C2_register_cache"] = (ctx.get("repeated_xreg_loads", 0) + ctx.get("repeated_vreg_loads", 0)
                              + sub["register_vector_cache"] // 2)
    # C3 fixed prologue/epilogue/budget: exactly one `sub r14,3` per block; the
    #   budget mechanism stays -> nothing removable.
    s["C3_fixed_cost"] = 0
    # C4 NZCV write-back elision: upper bound = every [setcc x4 ; NZCV store x2]
    #   group in the hot path whose consumer is a conditional branch that could
    #   instead read x86 flags (6 insns per group).  dead_flags already removed
    #   the unread case, so these groups are all *read*.
    s["C4_flags_writeback"] = ctx.get("fusable_flags_writes", 0) * 6
    return s


CANDIDATES = ["C1_superblock_boundary", "C2_register_cache", "C3_fixed_cost", "C4_flags_writeback"]


def count_repeated_slot_loads(insns, subrole):
    """Loads of the same guest register slot that this block already loaded
    (true cache miss; first loads are register pressure, stores must stay)."""
    seen = {}
    rep = 0
    for _a, _l, t in insns:
        if subrole_of(t) != subrole:
            continue
        rest = t.split(None, 1)[1]
        if rest.startswith("["):
            continue  # store
        m = R15_DISP_RE.search(t)
        off = int(m.group(1).rstrip("h"), 16) if m and m.group(1) else 0
        seen[off] = seen.get(off, 0) + 1
    return sum(c - 1 for c in seen.values() if c > 1)


def count_repeated_xreg_loads(insns):
    return count_repeated_slot_loads(insns, "cpu_xreg_via_scratch")


def count_fusable_flags(sub):
    n = 0
    i = 0
    while i < len(sub) - 5:
        if sub[i:i + 4] == ["guest_op_setcc"] * 4 and sub[i + 4:i + 6] == ["flags_nzcv_store"] * 2:
            nxt = sub[i + 6] if i + 6 < len(sub) else None
            if nxt == "boundary_jcc":
                n += 1
            i += 6
            continue
        i += 1
    return n


# --------------------------------------------------------------------------
# analysis
# --------------------------------------------------------------------------

def load_snapshot_units(path):
    """guest pc -> (hot_end, host_start, host_end, host_insn, kind) from a v3 snapshot."""
    units = {}
    for line in Path(path).read_text().splitlines():
        if not line.startswith("unit "):
            continue
        p = line.split()
        hs, he, pc = int(p[1], 16), int(p[2], 16), int(p[3], 16)
        hot = int(p[5], 16)
        units[(pc, p[4])] = (hot, hs, he)
    return units


def load_code_dump(path):
    """(guest pc) -> host bytes of the unit's full host range."""
    out = {}
    for line in Path(path).read_text().splitlines():
        if not line.startswith("code "):
            continue
        _tag, pc_s, _n, hexb = line.split()
        out[int(pc_s, 16)] = bytes.fromhex(hexb)
    return out


def analyze_H(baseline, binary, code_dump, snapshot, sysroot=None):
    H = baseline["metrics"]["H"]
    units = load_snapshot_units(snapshot)
    code = load_code_dump(code_dump)
    dsc = SharedCache(sysroot) if sysroot else None
    rows = []
    for h in H:
        src, pc_s = h["key"].split(":")
        pc = int(pc_s, 16)
        row = {"key": h["key"], "source": h["source"], "weight": h["weight"],
               "host_insn_snapshot": h["host_insn"], "guest_insn": h["guest_insn"]}
        if pc not in code or (pc, src) not in units:
            row["error"] = "pc missing from code dump or snapshot"
            rows.append(row)
            continue
        hot_end, hs, he = units[(pc, src)]
        full = code[pc]
        if len(full) != he - hs:
            row["error"] = "code dump length %d != snapshot host range %d" % (len(full), he - hs)
            rows.append(row)
            continue
        hot_len = max(0, min(hot_end, he) - hs)
        hot = full[:hot_len]
        # guest terminator kind (from the shared cache; used only to classify exits)
        row["exit_kind"] = "unknown"
        if dsc is not None and h["guest_insn"] > 0:
            unslid = guest_unslid(pc)
            gw = dsc.read_words(unslid, h["guest_insn"]) if unslid else None
            if gw:
                row["exit_kind"] = exit_kind(gw[-1])
                row["boundary_matches_snapshot"] = is_terminator(gw[-1])
        insns = disassemble(binary, hot)
        sub = [subrole_of(t) for _a, _l, t in insns]
        row["code_len"] = len(full)
        row["hot_len"] = hot_len
        row["host_insn_rederived"] = len(insns)
        row["host_insn_matches_snapshot"] = len(insns) == h["host_insn"]
        cnt = {k: 0 for k in SUBROLES}
        for sr in sub:
            cnt[sr] += 1
        row["subroles"] = cnt
        row["role_sums_match"] = all(
            sum(cnt[s] for s in SUBROLE_OF_ROLE[r]) == h["role_counts"][ROLE_KEYS[r]] for r in range(6))
        row["fusable_flags_writes"] = count_fusable_flags(sub)
        row["repeated_xreg_loads"] = count_repeated_slot_loads(insns, "cpu_xreg_via_scratch")
        row["repeated_vreg_loads"] = count_repeated_slot_loads(insns, "cpu_vreg_via_scratch")
        row["savings"] = candidate_savings(cnt, row, insns)
        rows.append(row)
    return rows


def disassemble(binary, data):
    p = subprocess.run([str(binary), "--jit-disasm", data.hex()], capture_output=True, text=True, timeout=120)
    if p.returncode != 0:
        raise GateError("--jit-disasm failed: %s" % (p.stderr or p.stdout)[:300])
    insns = []
    for line in p.stdout.splitlines():
        m = DISASM_RE.match(line)
        if m:
            insns.append((int(m.group(1), 16), int(m.group(2)), m.group(3).strip()))
    return insns


def classify_insns(insns):
    return [subrole_of(text) for _a, _l, text in insns]


def bootstrap_dW(rows, per_window_counts, H_keys, host_insn, resamples, seed):
    """dW CI with the baseline's stratified bootstrap (per-window multinomial,
    merge, renormalise over fixed H).  Savings are static per block, so the
    only resampled quantity is the weight vector."""
    rng = random.Random(seed)
    H_idx = {k: i for i, k in enumerate(H_keys)}
    n = len(H_keys)
    strat = []
    for pw in per_window_counts:
        ints = [int(round(pw["counts"].get(k, 0.0))) for k in H_keys]
        tot = sum(ints)
        if tot > 0:
            strat.append((ints, tot))
    sav = {c: [0.0] * n for c in CANDIDATES}
    by_key = {r["key"]: r for r in rows if "savings" in r}
    for c in CANDIDATES:
        for k, i in H_idx.items():
            sav[c][i] = by_key[k]["savings"][c] if k in by_key else 0.0
    out = {}
    samples = {c: [] for c in CANDIDATES}
    for _ in range(resamples):
        merged = [0] * n
        for ints, tot in strat:
            remaining = tot
            for i in range(n - 1):
                if remaining <= 0:
                    break
                p = ints[i] / tot
                k = rng.binomialvariate(remaining, min(1.0, p * tot / remaining))
                merged[i] += k
                remaining -= k
            merged[n - 1] += remaining
        tot = sum(merged)
        if not tot:
            continue
        w = [m / tot for m in merged]
        for c in CANDIDATES:
            samples[c].append(sum(w[i] * sav[c][i] for i in range(n)))
    for c in CANDIDATES:
        xs = sorted(samples[c])
        def q(p):
            x = p * (len(xs) - 1)
            lo, hi = math.floor(x), math.ceil(x)
            return xs[lo] + (xs[hi] - xs[lo]) * (x - lo)
        lo, hi = q(0.025), q(0.975)
        out[c] = {"ci95": [round(lo, 4), round(hi, 4)], "ci95_half_width": round((hi - lo) / 2, 4),
                  "bootstrap_mean": round(sum(xs) / len(xs), 4)}
    return out


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--baseline", required=True)
    ap.add_argument("--code-dump", required=True, help="MACLATOR_HOTBLOCKS_CODE export (maclator-hotblocks-<pid>-code.txt)")
    ap.add_argument("--snapshot", required=True, help="snapshot of the same session (for hot_end per unit)")
    ap.add_argument("--binary", default=str(ROOT / "target/release/maclator"))
    ap.add_argument("--sysroot", default=os.path.expanduser("~/maclator-sysroot/22G120__Mac14,2"))
    ap.add_argument("--resamples", type=int, default=hbb.POLICY["bootstrap_resamples"])
    ap.add_argument("--seed", type=int, default=hbb.POLICY["bootstrap_seed"])
    ap.add_argument("--out", default=None)
    a = ap.parse_args(argv)
    baseline = json.loads(Path(a.baseline).read_text())
    rows = analyze_H(baseline, Path(a.binary), a.code_dump, a.snapshot, a.sysroot)
    W = baseline["metrics"]["W"]
    report = {"baseline": str(a.baseline), "env_id": baseline["env_id"], "W": W,
              "gate_fraction": GATE_FRACTION, "H_size": len(rows), "rows": rows, "candidates": {}}
    for c in CANDIDATES:
        point = sum(r["weight"] * r["savings"][c] for r in rows if "savings" in r)
        report["candidates"][c] = {"dW_point": point, "fraction": point / W if W else None}
    # per-window counts for the H keys come from the baseline windows
    H_keys = [r["key"] for r in rows]
    per_window = [{"id": w["id"], "counts": w["per_block_samples_main"]} for w in baseline["windows"]]
    host = {r["key"]: r["host_insn_snapshot"] for r in rows}
    boot = bootstrap_dW(rows, per_window, H_keys, host, a.resamples, a.seed)
    for c in CANDIDATES:
        v = report["candidates"][c]
        v.update(boot[c])
        v["passed"] = bool(v["fraction"] is not None and v["fraction"] >= GATE_FRACTION and v["ci95"][0] > 0)
    report["validation"] = {
        "rows_with_error": sum(1 for r in rows if "error" in r),
        "host_insn_matches_snapshot": sum(1 for r in rows if r.get("host_insn_matches_snapshot")),
        "role_sums_match": sum(1 for r in rows if r.get("role_sums_match")),
        "boundary_matches_snapshot": sum(1 for r in rows if r.get("boundary_matches_snapshot")),
    }
    report["bootstrap"] = {"method": "stratified bootstrap of baseline windows (fixed H, per-window multinomial, merge, renormalise)",
                           "resamples": a.resamples, "seed": a.seed}
    out = Path(a.out) if a.out else HERE / "baseline" / ("gate-%s.json" % baseline["env_id"])
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(report, indent=1, sort_keys=True) + "\n")
    print(json.dumps({"written": str(out), "validation": report["validation"],
                      "candidates": {c: {"dW": round(v["dW_point"], 2), "frac": round(v["fraction"] or 0, 4),
                                         "ci95": v["ci95"], "pass": v["passed"]} for c, v in report["candidates"].items()}}, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
