# Maclator JIT 性能与兼容性交付总结

## 交付结果（已验证）

- **inflation（host insn / guest insn）**: 33.0 → **31.2**（deterministic gate，--no-aot）
- **bench wall（TOTAL 中位数）**: ~-7%（superblock 默认开启；10× 复测稳定）
- **前端发射器优化**：superblock 默认（含 unit 溢出崩溃回退修复）、loop-cache 体 ALU 原地化（逻辑/加减、带移位、rd≠rn）、LSR 冗余掩码消除、既有 DST 原地系列
- **所有尝试均配置开关**：MACLATOR_JIT_SUPERBLOCK / DST / BUDGET_COLD / WRITE_BACK / 等；变更与尝试逐条记录于 docs/JIT-OPT-PROGRESS.md

## 兼容性与正确性证据

- bench/apps 7 应用（rg/fd/jq/Chromium/ChatGPT/vscode/dsh）全部 PASS
- 20 类 --selftest-jit 全 mismatch=0
- --no-aot jit-verify bench-arm64 逐块解释器 vs JIT 0 mismatch（含真实 libcorecrypto 路径）
- cargo test --workspace TEST=0；bench/check_all.sh GATES=0；switch audit 46/0；openspec validate 6/6
- bench/run.sh --repeat 10 --fail-on-regression BENCH=0

## 已实证不可安全继续的方向

- load/地址直写 CREG → vscode os_unfair_lock 损坏（R107/108）
- loop-lazy-flags → 预算 sub 清 host flags（R95）
- SUPERBLOCK_B/BOTH → 更差/崩溃（R85）
- atomic_cold 禁用 → 16B 原子性风险（R88）
- broadened IR_LOWER → fd ptrauth BRK / 错误值 mis-lower（R81/R82/R119/R126/R138）；gate 保持 SVC-only

## 剩余任务（大型架构轨道，非安全增量可完成）

- cut-jit（33/37）: 4.1/4.2（deferred→jit-ir cc_op）、1.3（LEA bench 中性，带移位 lea 致段错误已回退）、5.2（vconst SIMD 风险）；7.4 已用可靠动态指标结案
- jit-ir: 1.3（lower 覆盖 + 安全门）、3.2（复用 emit 发射函数）、5.3（寄存器分配）、6.3（IR 默认开）

需要进一步 >1% 收益时，须走 cc_op / 寄存器分配的大型迁移，并以应用级 + --no-aot 验证为强制门槛。

## 回归保护

- bench/check_deterministic.py band 收紧为 inflation [31.0,31.6] / hipg [7.0,7.25]，实测 31.15–31.23 / 7.10–7.12，3× 无抖动。若 superblock 被关或 in-place 被破坏，门禁立即失败。
- bench/check_all.sh 已纳入 `cargo test --workspace`（R149b 发现此前缺失导致回归潜伏 24 轮）；现在规范门禁覆盖完整单测。
