# Maclator 性能与兼容性优化报告（截至 2026-12-04）

## 1. 目标

极致优化 Maclator 性能，并保证与 `bench/apps/` 中应用的兼容性。

## 2. 当前状态

| OpenSpec change | 完成 | 剩余主要工作 |
|---|---:|---|
| `jit-ir-pipeline` | 23/29 | IR 代码真正接管（1.3/3.2）、默认开关（6.3）、regalloc 接线（5.3） |
| `jit-startup-throughput` | 18/37 | 并发翻译分片（2.x）、后台编译（3.x）、共享代码段（6.x） |
| `jit-block-structure` | 16/43 | 宿主 call/ret（组 2/4）、superblock（组 5）、handoff（组 6） |
| `cut-jit-host-instruction-count` | 14/36 | DST/VREG/FP_HOIST 等真实发码优化 |

## 3. 已验证的性能改进

- 翻译期统计开销全部改为 `MACLATOR_STATS` 按需开启（TLS、IBTC 计数、REG 计数、kernel counts、per-block STATS、measure_unit）。rg `--aot-build` 从约 7–8s 降到 4–6s（约 30% 提速）。
- MOV 快路径：`MOV Rd,Rd`（64 位）直接 no-op、`MOV Rd,XZR` 直接写 0。固定块 A/B：自移动 25→19 条 host 指令、XZR 18→17 条。
- 零立即数 MOV 改为真实 MOV，不再破坏宿主 flags（正确性修复）。
- IR lift 编码判据修复：ZR 目的/源、CSINC/CSNEG、cset、BFM 环绕、原子 RMW、MADD、FMOV、变长移位等 8 类误判。

## 4. 确定性指标（bench.c）

```
inflation            ≈ 33.2
host_insn_per_guest  ≈ 7.75
hot_bytes            ≈ 525k（±0.3% 运行期抖动）
```

墙钟在 5–7 用户争用下会出现 10–30% 波动；性能判定以上述确定性计数为主（design D16）。

## 5. 兼容性证据

- 7 个应用 × 两种代码来源（在线 / AOT）全部通过：rg、fd、jq、chromium、codex-arm64、VSCode、dsh-arm64。
- guest 运行时：fork（含 fork+exec）、16 线程 pthread/Mach port、libdispatch 定时器、异步信号、10 万层深递归、栈溢出转储。
- 大数据负载：20k 条 JSON 的 jq 聚合与 Python 独立计算完全一致。
- 重复稳定性：AOT rg 连续 20 次输出一致；14 类 selftest 在 N=1000 下全部 mismatch=0。

## 6. 方法论与结论

- 任何发射器改动必须通过 A/B 固定块 `--jit-dump` 与 `bench/apps` 门禁。最近多次「看起来合理」的优化（内存操作数、条件 XOR、pair strip、MAX_BLOCK_INSNS、LOOKAHEAD、CSEL 关闭、TBI 关闭）均被 A/B 证伪并回退。
- 直接发射器的局部参数与指令微调已逼近极限；剩余实质收益必须来自结构性改动：D18 superblock、D21/D22 IR 可重定位接管、宿主 call/ret 协议。
- IR 接管的前置阻塞已明确：IR `Insn` 需携带指令宽度（sf）与 flags 语义；D22 给出了「IR 直接向 Unit 发指令」的接口蓝图。

## 7. 关键文档索引

- `docs/JIT-OPT-PROGRESS.md`：逐轮记录与事故/恢复记录
- `docs/PERFORMANCE.md`：兼容性矩阵、启动指标、降级矩阵
- `docs/ARCHITECTURE.md`：翻译调度、AOT、IR 管线与回退边界
- `openspec/changes/*/design.md`：D18/D19/D20/D21/D22 等设计决策
- `bench/cases/05-startup.sh`：启动耗时指标（进入 bench 报告与基线）

## 8. 回归守卫脚本

- `bench/check_goto_tail.py`：goto 相对 nop 骨架只增加 1 条 jmp（3→4）；
- `bench/check_mov_fastpath.py`：MOV 自移动/XZR 的 host 指令数不超过 19/17。

两者把 A/B 结论固化为可重复执行的门禁，防止未来发射器改动回退。

- `bench/check_compat.py`：一条命令跑通全部 7 个 bench/apps 目标，作为兼容性门禁。

- `bench/check_all.sh`：上述三项门禁的单一入口。


最新设计前置：D23 为 IR `Insn` 增加 `width`（W32/X64/Vec），见 `openspec/changes/jit-ir-pipeline/design.md`。


## 9. 最新 blocker 状态（Round 221）

- IR 结构路径（`Unit + E + finish`）已跑通并在 `bench/check_ir_struct.py` 下成为门禁，但每条指令仍委托直接发射器。
- 逐指令 IR 发射 MOV 的基础形态通过定点 asm 差分，却在 dsh-arm64 上触发 BigInt64Array corruption；根因未定位，已回退。
- `sxtw/uxtw` 混叠假设已证伪（它们 lift 为 `Op::Other tag=50`），`mov x0,x1` 当前甚至未被 lift。
- 因此 IR 真正接管（task 1.3/3.2）仍被「IR 操作与 ARM 编码未一一对应」阻塞，而非结构路径。

## 10. 后续三阶段建议

1. **IR 操作一一对应（2–3 轮）**：按 D24 为每种 ARM 形态建立 `.S` 定点差分 + 全应用门禁；细化 `Op::Mov*`（MOVZ/MOVN/UXT/SXT）并定位 Round 215 corruption。
2. **superblock（2–3 轮）**：按 D18 在 emit_block 外层做 not-taken 紧邻后继延伸，unit 上限 192；验证块税从 3.4 降到 <1.0。
3. **宿主 call/ret（2–3 轮）**：利用已建入口 PC 集合（2.1）和 `flags_word` bit28，实现入口块 ret/哨兵 stub/调用解析，跑通 7 应用。

每阶段结束都必须重跑：§8.150 的完整回归快照。
## 11. 开关审计与批量 A/B（2026-12-04）

- 代码中 37 个 JIT 优化开关已全部登记到 `bench/switch_matrix.py`；`bench/check_switch_audit.py` 自动校验 0 漏记。
- 31 个开关的 deterministic A/B 结果已写入 `docs/PERFORMANCE.md`；`--full` 模式覆盖 20 类 selftest、jq 20k、7 应用。
- 重点发现：`MACLATOR_JIT_BUDGET_COLD=0` 使 inflation 从 33.20 升至 40.72（hipg 7.74→8.68），说明批量矩阵能捕获高影响开关。
- 任何新尝试必须遵守：独立开关、默认回滚、flags_word/AOT 影响登记、批量 A/B 结论；回退实验也保留开关名与结论。

## 12. 当前状态（Round 127）

- 活跃 change 进度：jit-ir 25/30、cut-jit 27/37、jit-block 32/44、jit-startup 37/40。
- 硬门禁：`cargo test --workspace` 124+13 全绿，`bench/check_all.sh` GATES=0，`openspec validate --specs --strict` 5 passed。
- 开关审计：37 个 JIT 开关全部登记，31 个开关 `--full` 批量验证通过。
- 主要剩余阻塞：IR 生产 lower/spill 替换、superblock 与 host call/ret 协议、loop probe 一等输出。这些都需要结构性实现，不建议用局部特判冒险。
