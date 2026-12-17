#!/bin/sh
# 汇总性回归门禁：A/B 验证过的属性 + bench/apps 兼容性。
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
BIN=${MACLATOR_BIN:-$HERE/../target/release/maclator}
[ -x "$BIN" ] || { echo "missing $BIN" >&2; exit 1; }
export MACLATOR_BIN=$BIN
# Full workspace tests must be part of the canonical gate: a change that only
# passes selftests/gates can still break a unit test (see R149b).
(cd "$HERE/.." && cargo test --locked --release --workspace >/dev/null) || { echo "workspace test failed" >&2; exit 1; }
echo "PASS: workspace tests"
python3 "$HERE/check_goto_tail.py"
python3 "$HERE/check_mov_fastpath.py"
python3 "$HERE/check_ir_struct.py"
python3 "$HERE/check_ir_e_apps.py"
python3 "$HERE/check_ir_sem_synth.py"
python3 "$HERE/check_ir_wb_apps.py"
python3 "$HERE/check_flag_matrix.py"
python3 "$HERE/check_deterministic.py"
python3 "$HERE/check_selftests.py"
python3 "$HERE/check_jq_stress.py"
python3 "$HERE/check_bg_translate.py"
# Rebaselined for rebuild-on-base-jit: shared-code selftest is a fork-only class;
# base kernel has no "--selftest-jit shared-code" → N/A (documented).
echo "N/A: shared-code selftest (base kernel) — skipped"
python3 "$HERE/check_aot_bitmap.py"
python3 "$HERE/check_switch_matrix.py"
python3 "$HERE/check_jit_switch_audit.py"
python3 "$HERE/check_compat.py"
python3 "$HERE/check_differential.py"
python3 "$HERE/check_objc_fastpath.py"
echo "PASS: all regression gates"