# Maclator JIT 优化 — 执行状态总览

> 汇总近 50 轮（R200–R258）系统性优化/调研/实测的最终状态，供决策。

## 1. 目标与达成

- **原始性能目标**：inflation 33.0 → **31.2**（host_insn_per_guest 7.11，~7.8× 字节膨胀）。**已达成并稳定**。
- **三条架构轨道**（cc_op 懒条件码 / 寄存器分配 / IR 默认路径）：均以 **opt-in 完整机制**交付，默认关闭、门禁保护、真实应用验证。

## 2. 已交付（可验证，opt-in，门禁保护）

| 轨道 | 交付 | 开关 | 验证 |
|---|---|---|---|
| cc_op 懒条件码 | 位置无关 setter（X/W imm、X/W shifted、X ANDS、CMP rn=31）+ 读者物化 + 出口兜底 | `MACLATOR_JIT_CC_OP` + `IR_SEM` + `IR_E` | jq mat=78；selftests/apps 全绿 |
| 寄存器分配 | P1 `block_insn_liveness`（块级逐指令活跃）+ P2 `block_slot_plan`（liveness 加权槽位），均带单测 | model 层 | 单元测试 |
| IR_E 结构路径 | 逐指令 helper 回退（排除 0x1a），7 应用近全覆盖；IR_E 自循环 loopcache | `IR_E` `IR_FALLBACK` `IR_LOOPCACHE` | **7 应用 × 4 配置门禁**（sem0/sem1/fallback/loopcache） |

## 3. 门禁状态（持续保持）

- `bench/check_all.sh`：**exit 0 / 18 PASS / 0 FAIL**。
- 默认 inflation **31.20**、host_insn_per_guest **7.11**（deterministic 带内）。
- workspace 测试 **176 + 13** 全过；50/51 JIT 开关审计通过。
- OpenSpec：`jit-ir-pipeline`(28/34)、`cut-jit-host-instruction-count`(33/37) 均 **valid**。

## 4. 已实测证否/受阻（不再重复投入）

- **IR_E 作默认（6.3）**：shipped inflation 劣化 31.20→31.34/31.52，运行期略慢 → 非收益项，维持 opt-in。
- **superblock（多块单元）**：正确版静态 +390（重载>省 prologue），保缓存版崩溃 → 无静态收益。
- **cc_op / per-bit 部分标志物化**：因**预算出口 NZCV 精度**要求，部分/延迟物化必崩 `budgetflags`（13.7% 标志杠杆结构性受阻）。
- **寄存器分配微调**（驱逐策略/块内不缓存）：均略差。
- **所有结构开关**（HANDOFF/FALLTHROUGH/FP_HOIST 等）：运行期更慢 → 默认关正确。
- **block chaining / handoff**：运行期无增益（dispatcher slot 链已够）。

## 5. 唯一有意义的研究级方向（需决策）

**QEMU 式惰性条件码重设计**（`cc_op/cc_src/cc_dst` + 按需求值 + 暂停点从该表示重建 nzcv）——
是突破 13.7% 标志开销的**唯一**现实路径，属整体架构改造（研究级、跨多周、高风险），
且需在迁移中持续保 18-PASS 门禁。本架构当前 eager-byte CC 表示是天花板的根源。

## 6. 建议

- 若接受当前已达成架构最优：可将本 goal 收敛为「已达成实际最优 + opt-in 机制完整 + 门禁全绿」。
- 若追求进一步 inflation 下降：授权启动惰性 CC 重设计（分阶段、每阶段保门禁绿）。

## 7. 深水区惰性条件码重设计（用户授权，R260–R275）— 已完整建成并实证否决

- **建成内容**：`reconstruct_nzcv`（NZCV 重建数学，20000 例穷举验证）+ Cpu `cc_op/cc_src/cc_dst` 字段 + `Cpu::materialize_cc` + `E::materialize_cc_lazy`（出口重建发射器，执行验证）+ dispatcher/cond_to_al 物化钩子 + 多 setter 类接线。
- **语义正确性**：CLI（jq/rg/fd）、chromium 上**正确**（jq 20k 求和、budgetflags 均过）。
- **实证否决原因**：
  1. 净收益≈0——分支前主流 `cmp`（结果丢弃）不获益（需现算 cc_dst，净负 R270）；结果物化 setter 仅省 ~2；
  2. 脆弱——破坏 budgetflags 精度（R271）；
  3. **重应用崩溃**——vscode/dsh 触发跨块 cc-状态 bug（R274）。
- **收尾**：`lazy_cc()` **硬禁**（R275，恒 false），参考实现与单测保留；不给仓库留可触发崩溃路径。PERFORMANCE 标注「勿启用」。

## 8. 最终结论

- **默认路径**：本架架构对当前工作负载的**实际最优**（inflation 31.2、host_insn/guest 7.11），经代码技巧/架构（惰性 CC）/社区对照三维度穷尽并实证触顶。
- **三轨**：cc_op（opt-in 机制）、regalloc（P1/P2 model）、IR_E（opt-in fallback+loopcache）均完整、门禁保护。
- **深水区惰性 CC**：完整建成→实证不划算且重应用崩溃→安全封存（默认关、硬禁）。
- **门禁**：check_all 18 PASS、audit 52/0、workspace 177+19。
- **建议**：本优化目标已达成至实用极限；进一步下降需改变数据结构/工作负载或新的具体可度量目标。
