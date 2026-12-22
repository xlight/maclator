#!/usr/bin/env python3
"""JIT selftests (base kernel-supported classes + jit-glvm-simd-coverage SIMD classes).

Assert mismatch=0 for every class. SIMD_CLASSES additionally assert native>0
(the handler really is a native JIT path, not helper_interp).
PHASE2_CLASSES carry a per-class expect_native flag: guarded-slow-path handlers
(fmla x3, fmaxnm) have native==0 by construction and only assert that.
NOTE: for expect_native=False classes, assert native==0 cannot distinguish
"handler ok but NaN slow path" from "handler disabled->interp" — coverage
evidence for those comes from the hist/selftest records (design Round15).
"""
import os, re, subprocess, sys

BIN = os.environ.get("MACLATOR_BIN", "../target/release/maclator")
CLASSES = ["dpimm", "dpreg", "ldst", "branch"]

# jit-glvm-simd-coverage: class masks derived in design.md (all 100% native)
SIMD_CLASSES = [
    ("FFFFFC00:6EB0A800", "umaxv_4s"),
    ("FFFFFC00:6EB1A800", "uminv_4s"),
    ("FFFFFC00:6E70A800", "umaxv_8h"),
    ("FFFFFC00:6E71A800", "uminv_8h"),
    ("FFFFFC00:6E30A800", "umaxv_8b"),
    ("BFF8FC00:0E000000", "tbl_16b"),
]

# jit-glvm-simd-coverage Phase 2: (mask, name, expect_native)
# expect_native=False for guarded-slow-path handlers: selftest native counter is 0 by construction
PHASE2_CLASSES = [
    ("ffe0fd00:4e20cc00", "fmla_3same_s", False),
    ("ffe0fd00:4e60cc00", "fmla_3same_d", False),
    ("ffdff798:4f801000", "fmla_byelem_s", False),
    ("EFFFFC00:6E21D800", "ucvtf_s", True),
    ("fff89f18:6e000000", "ext", True),
    ("bfc0f400:f809000", "fmul_s", True),
    ("bf60fc00:e20c400", "fmaxnm", False),
    ("fec0fc00:e803800", "zip1", True),
    ("fec0fc00:e807800", "zip2", True),
    ("fec0fc00:4e806800", "trn2", True),
    ("bf7ffc00:0e209800", "cmeq_imm", True),
    ("effffc00:4ea0e800", "fcmlt", True),
    ("efbffc00:4e21d800", "scvtf", True),
    ("ffffffde:6ea0b800", "neg", True),
    ("fffffc00:5e209800", "cmeq_b_scalar", True),
    ("fffffc00:5e609800", "cmeq_h_scalar", True),
    ("fffffc00:5ee09800", "cmeq_d_scalar", True),
    ("fffffc00:5ee0e800", "fcmlt_d_scalar", True),
    ("fffffc00:5ea0e800", "fcmlt_s_scalar", True),
    ("fffffc00:1e22c000", "fcvt_d_s_scalar", False),
    ("fffffc00:1e624000", "fcvt_s_d_scalar", False),
    ("fffffc00:2e303800", "uaddlv_8b", True),
    ("ffe0fc00:2e208000", "umlal_8h", True),
]

for cls in CLASSES:
    p = subprocess.run([BIN, "--selftest-jit", cls, "100"], capture_output=True, text=True, timeout=180)
    out = p.stdout + p.stderr
    assert p.returncode == 0 and ("mismatch=0" in out or "mismatches=0" in out), f"{cls}: rc={p.returncode} {out[-200:]}"

for cls, name in SIMD_CLASSES:
    p = subprocess.run([BIN, "--selftest-jit", cls, "100"], capture_output=True, text=True, timeout=180)
    out = p.stdout + p.stderr
    m = re.search(r"native=(\d+)", out)
    assert p.returncode == 0 and "mismatch=0" in out and m and int(m.group(1)) > 0, f"{name}: rc={p.returncode} {out[-200:]}"

for cls, name, expect_native in PHASE2_CLASSES:
    p = subprocess.run([BIN, "--selftest-jit", cls, "100"], capture_output=True, text=True, timeout=180)
    out = p.stdout + p.stderr
    m = re.search(r"native=(\d+)", out)
    ok = p.returncode == 0 and "mismatch=0" in out and m is not None
    if expect_native:
        ok = ok and int(m.group(1)) > 0
    else:
        ok = ok and int(m.group(1)) == 0  # guarded handler: native is 0 by construction
    assert ok, f"{name}: rc={p.returncode} {out[-200:]}"

print(f"PASS: {len(CLASSES)} JIT selftests mismatch=0 (base-supported)")
print(f"PASS: {len(SIMD_CLASSES)} SIMD selftests mismatch=0 native>0 (glvm-simd-coverage)")
print(f"PASS: {len(PHASE2_CLASSES)} PHASE2 selftests mismatch=0 (glvm-simd-coverage)")
