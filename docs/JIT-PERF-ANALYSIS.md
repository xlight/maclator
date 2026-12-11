# JIT 性能深度分析：从 7.65 条 host 指令/guest 指令往下压

> 状态：分析报告（explore 产物），**不含实现**。所有数字都标注了口径与来源。
> 分析对象：`crates/maclator/src/jit/{emit,mod}.rs`，commit `141c275` + 未提交的 LDXR/STXR 快速路径。
> 测量日期：2026-12-02。

---

## 0. 结论摘要

**当前性能上限不在内存模型**。guest 虚拟地址与宿主虚拟地址是同一套（`crates/core/src/mem.rs`），
访存已经是直连，这是本项目最大的结构性优势。上限在**发射器的代码质量**：

```
当前      每条 guest 指令 → 约 7.65 条 host 指令（建模）／6-7 条（实测 dump）
目标      1.3-1.6 条（Rosetta 在 sqlite3 上实测 1.64x 膨胀）
```

墙钟上的 2.15x 只是这个差距被 x86 更高 IPC 部分抵消后的结果：guest 原生代码常常是延迟受限（约 1 IPC），
而模拟出来的代码并行度更高（2-3 IPC）。**指令数是可控量，墙钟不是。**

三个最重要的发现：

1. **块税（block tax）是第一性问题，比所有体优化加起来更值钱。**
   真实 arm64 二进制（ripgrep）平均每块只有 **4.43 条** guest 指令，**44% 的块只有 1-2 条**。
   每块约 15 条 host 指令的固定开销摊到 4.43 条指令上，等于每条 guest 指令背 **3.4 条**纯开销。
2. **向量寄存器缓存已经写好了，但被两个具体缺陷关掉。**
   `vc[8]` 存在，36 个 `vld` / 19 个 `vfin` 调用点没有一个用它；`loop_plan` 里 `v[]` 计数永不为 0 的路径
   让向量循环永远拿不到固定映射（实测 `loop cache: 101 blocks (0 with vector registers)`）。
3. **现有 `inflation` 指标（host 字节/guest 指令）约 43% 是永不执行的冷代码**，
   不能直接和 Rosetta 的 1.64x 对比，也会让「优化冷路径」看起来有效。

预期收益曲线（建模，按 IPC 折损估算）：

```
host insn/guest
 8 ┤ ● 现在 7.65
   │  ＼
 6 ┤   ＼ Phase 1: lea + 目的槽 + 向量缓存 + lazy flags + 计数 gate
   │     ＼
 5 ┤      ●
   │       ＼ Phase 2: superblock + 跨块交接 + fall-through 布局 + host call/ret
 3.5┤        ●
   │         ＼ Phase 3: IR（复制传播 / DCE / 地址折叠 / 线性扫描分配）
 2.2┤          ●
   └──────────────────────────────────────────────────────────
     墙钟：2.15x → ~1.7x → ~1.4x → ~1.25x
```

---

## 1. 测量方法与可信度

### 1.1 为什么这份分析不依赖墙钟

分析期间本机（Intel i5-6267U / 2 核 4 线程 / macOS 13.7.8）的 `load average` 为 **107**，
`pmset -g therm` 显示 `CPU_Speed_Limit = 75`。在这种负载下墙钟数字不可用：

- 同一次 `bench.c` 运行里 `qsort` 从历史记录的 1207 ms 涨到 11461 ms；
- `/usr/bin/time` 报 real 20.69s 而 user 只有 2.05s；
- 因此**所有性能结论都基于确定性静态分析**，墙钟只引用 `docs/PERFORMANCE.md` 里干净机器上的历史值（2.15x）。

### 1.2 三个确定性工具

| 工具 | 作用 | 输出 |
|---|---|---|
| `maclator --jit-dump <hex insn>...` | 把一段 guest 指令翻译成 host 机器码并以 hex 打印 | 与负载无关，可重复 |
| `ndisasm -b64` | 反汇编上一步的 hex | 逐条 host 指令 |
| 块结构扫描器（本次分析新写，未入库） | 解析 Mach-O + 复刻 `is_terminator`/`block_words` 分块规则 | 块长度分布、指令类分布、块终结指令分布 |

另有 `MACLATOR_STATS=1` 提供运行时计数：`insns_executed`、`host_bytes`、翻译耗时、
`reg_stores`/`reg_writes_distinct`、`dead_flag_skips`、loop cache 命中数。

### 1.3 已知局限

- 静态指令分布 ≠ 动态分布（循环体权重被低估）。本文在需要时用 `bench.c` 的实测倍率交叉校验。
- 成本模型（§9）是**建模**，不是测量；它的作用是给出量级和排序，不是精确预测。
- 本机是 Skylake（无 SHA-NI、有 AVX2/FMA），涉及宿主 ISA 的结论只对该代硬件成立。

---

## 2. 当前架构与成本模型

### 2.1 执行模型

```
dispatcher (Rust, jit/mod.rs::run)
  ├─ lookup(pc) → 已翻译块？
  │    ├─ 否 → 冷块计数 < hot_threshold(24) → 解释执行一整块
  │    │        否则 translate(pc)（全局 TRANSLATE 互斥）
  │    └─ 是 → ibtc_insert + maclator_jit_enter(cpu, host)
  ├─ 预算耗尽 / SVC / 未决信号 → 回到 dispatcher
  └─ 直接分支出口 → chain_slot() 把出口 slot patch 成目标块地址（后续直接跳）
```

生成码约定（`emit.rs` 顶部注释）：

- `r15` = `&mut Cpu`，guest 寄存器在 `Cpu` 结构体里（`xoff(n)` = 8 字节槽，`voff(n)` = 16 字节槽）；
- `r14` = 剩余预算（guest 指令数）；
- `rsp` 16 字节对齐，helper 可直接 `call`；
- 生成码不嵌宿主绝对地址（AOT 可持久化）；
- **块边界是唯一要求 `Cpu` 精确的点**（信号、预算挂起、`SIGUSR1` dump）。

### 2.2 寄存器缓存现状

```rust
const NCREGS: usize = 4;                                   // emit.rs:153
const CREGS: [R64; NCREGS] = [rbx, rbp, r12, r13];         // emit.rs:451
```

31 个 guest GPR 抢 4 个宿主寄存器；其余 9 个可用 GPR 被 r15/r14/rsp 和 rax/rcx/rdx/rsi/rdi/r8/r9 占作临时。
缓存是**写回 + 块内 LRU**，但：

- 块入口 `u.rc = RegCache::new()`（`emit.rs:1110`）→ **缓存不跨块存活**；
- `new_label()`（任何条件分支）调用 `flush_dirty()`（`emit.rs:520`）→ 连自循环回边也要落盘；
- `used_soon()`（`emit.rs:516`）扫 10 条指令里任意 5 位字段等于 n → 假阳性高，
  决定「值不值得缓存」的启发式很粗。

### 2.3 一个块的固定成本（实测）

以 ALU 自循环为例（`add/eor/add/subs/b.ne`，5 条 guest）：

```asm
; ── 块入口 ──────────────────────────────────────────────
mov rbx,[r15+0x48]      ; 4 条 guest 寄存器装载（固定映射）
mov rbp,[r15+0x50]
mov r12,[r15+0x58]
mov r13,[r15+0x40]
sub r14,5               ; 预算
jc  budget_exit
; ── 计数（纯测量开销）──────────────────────────────────
add qword [r15+0x380],5 ; insns_executed
mov rax,[r15+0x388]     ; kernel_counts 指针（依赖装载）
add qword [rax+0x70],5  ; per-kernel 桶
; ── 块体（20 条）──────────────────────────────────────
; ── 块出口 ──────────────────────────────────────────────
mov [r15+0x48],rbx      ; 4 条脏寄存器落盘
mov [r15+0x50],rbp
mov [r15+0x58],r12
mov [r15+0x40],r13
jz  done
jmp 0x10                ; 回边
```

**每次迭代 31 条 host 指令执行 5 条 guest 指令（6.2x）**，其中 15 条与计算无关。

---

## 3. 实测证据：四类代码的展开

### 3.1 ALU 自循环（整数轨代表）

```
add  x9, x10, x9          3 条  →  lea rbx,[rbp+rbx]                    1 条（理想）
eor  x10, x11, x10        3 条  →  xor rbp,r12                          1 条（理想，Rd==Rm）
add  x11, x11, x9, asr#1  5 条  →  mov rcx,rbx; sar rcx,1; add r12,rcx   3 条
subs w8, w8, #1           9 条  →  sub r13d,1                           1 条 + flags
b.ne                     1 条  →  jz                                  1 条
```

`subs` 的 9 条里有 **6 条只为把 NZCV 写进内存**（4×`setcc` + 2 条 16 位 store），
而紧接着的 `b.ne` 用的是宿主标志位——这 6 条是纯冗余。

### 3.2 向量访存循环（向量轨代表）

`ldp q4,q5,[x11]` 一条 guest 指令展开成 **42 条** host：

```asm
mov rax,rbp
mov r8,rax / mov r9,rax        ; 保存地址（access 会破坏 rax）
shl rax,8 / shr rax,8          ; TBI 掩码
mov [r15+0x58],rbp             ; new_label() 触发 flush_dirty → 地址寄存器落盘
test al,0xf / jnz unaligned    ; 128 位单拷贝原子性检查
vmovdqa xmm0,[rax]
jmp loaded
unaligned: movdqu xmm0,[rax]
loaded: movdqu [r15+0x150],xmm0 ; 写回 guest V4 内存
... 第二个 16 字节重复一遍 ...
```

随后 `add.2d v4,v4,v1` 是 **4 条**（两次 `movdqu` 载入 + `paddq` + `movdqu` 存回）。
整个块 **10 条 guest → 71 条 host（7.1x）**。

### 3.3 标量浮点（FP 轨代表）

每条 `fadd d0,d0,d1` 是 **12 条** host：

```asm
cmp qword [r15+0x310],0        ; FPCR 模式检查（每条 FP 指令都查）
jnz slow
movsd xmm0,[r15+0x110]         ; 从内存取 d0
addsd xmm0,[r15+0x120]         ; 从内存取 d1
movq rax,xmm0
mov rcx,0xfff8000000000000     ; 10 字节 movabs，每条 FP 指令重发
cmp rax,rcx / jnz ok
mov rax,0x7ff8000000000000 / movq xmm0,rax   ; ARM 默认 NaN 修正
ok: movdqu [r15+0x110],xmm0
jmp done
slow: call helper_interp
```

整块约 **9.3x**。

### 3.4 叶子函数与返回路径

`add x8,x0,x0,lsl#1; add x0,x8,#1; ret`（3 条 guest）→ **25 条 host（8.3x）**：

| 部分 | 条数 | 占比 |
|---|---|---|
| 计算（理想 2 条 lea） | 7 | 28% |
| 预算 + 计数 | 5 | 20% |
| 寄存器搬运（入口/出口） | 3 | 12% |
| 返回地址查找（IBTC） | 7 | 28% |
| 取 LR | 1 | 4% |

**72% 的执行时间与「计算」无关。** `ret` 的 7 条 IBTC 查找（`emit.rs:2342`）与一次真正的间接跳转同价：

```asm
mov rcx,rax / shr ecx,2 / and ecx,0x7fff / shl ecx,4
add rcx,[r15+0x368] / cmp rax,[rcx] / jnz miss / jmp [rcx+8]
```

### 3.5 真实二进制统计（ripgrep / fd）

| 指标 | rg | fd | bench.c |
|---|---|---|---|
| 指令数 | 670,956 | 501,856 | 14,472 |
| 块数 | 151,391 | 115,419 | 2,746 |
| **平均块长** | **4.43** | **4.35** | 5.27 |
| 1 条指令的块 | 22.7% | — | — |
| ≤2 条指令的块 | **43.9%** | — | — |

块终结指令分布（rg）：

```
b.cond 29%  │  bl 24%  │  b 18%  │  cbz/cbnz 17%  │  tbz/tbnz 6%  │  ret 4%  │  blr 1%
└────────── 64% 分支类 ──────────┘   └──── 28% 调用/返回类 ────┘
```

指令类分布（rg，静态）：

| 类 | 占比 | 类 | 占比 |
|---|---|---|---|
| `ldst_imm` 访存 | 16.5% | `addsub`（含 lsl） | 6.1% |
| `addimm` | 13.7% | `ldst_pair` | 6.2% |
| `logic` | 7.3% | `vec_ldst` | 3.7% |
| `movz/movn` | 7.1% | `simd_fp` | 3.4% |
| `b.cond` | 6.6% | `ret_br` | 1.2% |

其中 **19.6% 的整数指令是 `lea` 候选**（`add Xd,Xn,Xm,lsl #0..3` 或 `add Xd,Xn,#imm`），
现在每条要 3-4 条 host，理想 1 条。

---

## 4. 块税：第一性问题

### 4.1 定义

```
块税 = 每块的固定 host 开销 / 平均块长
     = 15 / 4.43 ≈ 3.4 条 host 指令 / guest 指令
     ≈ 总 host 指令（7.65/guest）的 44%
```

### 4.2 四个来源

| 来源 | 条数/块 | 能否消除 | 手段 |
|---|---|---|---|
| 寄存器装载 + 落盘 | 6-8 | 能 | superblock / 跨块交接 / edge cloning |
| 预算检查 | 2 | 部分 | 只在 unit 入口与循环回边检查（−1） |
| 度量计数 | 3 | **能** | 编译期 feature-gate（−3，零风险） |
| 分支出口 | 1-2 | 部分 | fall-through 布局（−1，29% 的块） |

### 4.3 为什么块这么短

`is_terminator`（`emit.rs:1016`）把 B / B.cond / CBZ / TBZ / BR / BLR / RET / SVC / IC IVAU 全部当块边界。
于是**每一次函数调用、每一个 if、每一次循环判断都是一个块边界**。
在 rg 里 24% 的块以 `bl` 结尾、29% 以 `b.cond` 结尾——两者合计 53%。

---

## 5. 泄漏点清单（按收益 / 改动成本排序）

### L1. 目的寄存器定向（目的槽抽象）

现在所有结果先算进 `rax` 再 `mov` 到缓存槽（`addsub_rhs` → `stx`，`emit.rs:1895`/`614`）。
引入 `Dst { Reg(R64), Slot(usize), Mem(i32) }` 抽象后：

| 场景 | 现在 | 改后 |
|---|---|---|
| `add x0,x1,#imm` | 3 | 1（`lea`） |
| `add x0,x0,#imm` | 3 | 1 |
| `movz x0,#imm` | 2 | 1 |
| `ldr x0,[x1,#imm]` | 5 | 1-2 |
| `add.2d v4,v4,v1` | 4 | 1 |

**风险**：低。需要保证 `Rd` 已在缓存槽、且不破坏 flags 语义。

### L2. `lea` 折叠三操作数 add

`add Xd,Xn,Xm,lsl #k`（k≤3）→ `lea dst,[rn+rm*2^k]`；`add Xd,Xn,#imm` → `lea dst,[rn+imm]`。
rg 里 19.6% 的整数指令，3-4 条 → 1 条。

**风险**：低。`add` 不写 flags，`lea` 也不写——语义完全一致（除非 `S` 位，那时走原路径）。

### L3. 向量寄存器分配

`vc[8]`（xmm8-xmm15）**存在但没用起来**：36 个 `vld`（`emit.rs:2906`）与 19 个 `vfin`（`emit.rs:2915`）
无条件走内存。更关键的是 `loop_plan`（`emit.rs:1050`）有两个具体缺陷：

```rust
// 缺陷 1：v[] 计数只由访存/FMA 的 match 分支填充，vld/vfin 不记账
//         → 向量寄存器的使用频次恒为 0 → top() 返回全 0xff
// 缺陷 2：op0 == 7 | 15 的分支只接受 FMA（0x1f00_0000），
//         普通 SIMD 三目运算（add.2d 等）直接 vectors_ok = false
```

`add.2d v4,v4,v1` 的 op0 恰好是 7 → 落入 `7 | 15` 分支 → 不是 FMA → 整个循环放弃向量缓存。
实测 `loop cache: 101 blocks (0 with vector registers)` 就是这个原因。

**收益**：向量密集代码 4 条/指令 → 1 条/指令。**风险**：低（缓存语义与 GPR 缓存同构）。

### L4. 128 位原子性检查冷路径化

`access()`（`emit.rs:2657`）对每个 16 字节访存发：

```asm
test al,0xf / jnz unaligned / vmovdqa / jmp loaded / movdqu   ; 6 条
```

改成 `test al,15 / jnz cold`（2 条）+ 冷路径放块尾。顺带消掉 `new_label()` 触发的 `flush_dirty()`
（dump 里那条 `mov [r15+0x58],rbp`）。

**风险**：低。原子性语义不变（未对齐仍走 `movdqu`）。

### L5. flags 延迟物化到块出口

现状：`flags_add/sub/logic`（`emit.rs:679`）**立即**发 6 条（4×`setcc` + 2×store），
只有 `flags_dead_at` 在 24 条内找到 kill 才跳过。实测 `dead_flag_skips=0 / candidates=338`——
在真实循环里**几乎从不触发**，因为 `cmp; b.cond` 里 flags 是活的。

真正需要的是：置位时只标「flags 脏」，**块出口按 live-out 位集物化**；任何 helper 调用点前保守落盘。

**收益**：rg 里带 S 的指令约 7%，每条省 5-6 条。**风险**：中（预算挂起点必须精确，
`budget_flags_selftest` 已覆盖这条路径）。

### L6. 跨块寄存器分配 / superblock

三条路：

```
方案 A  superblock（前向延伸 + side exit）
        循环体 + 回边落进同一 unit → 块边界消失 → 搬运归零
        对 44% 的 1-2 条块不适用（它们本来就没有循环）

方案 B  跨块交接协议（有效位掩码）
        块出口记录「x1 在 rbx、x3 在 rbp」，chained 后继按掩码接管
        每个后继要为每种前驱映射准备入口（edge cloning），代码膨胀

方案 C  edge cloning（B 的简化版）
        只对热边克隆后继入口；需要热度反馈；不改块模型
```

**推荐顺序：A（循环）→ C（调用/返回）→ B（剩余热边）。**

### L7. 度量计数进生产路径

`emit_block` 里的三行（`emit.rs:1198-1205`）是纯测量，用 feature 关掉，每块 −3 条。

### L8. 浮点：FPCR 检查 + NaN 常量

| 项 | 现在 | 改后 |
|---|---|---|
| `cmp [r15+0x310],0 / jnz slow` | 2 条/FP | 块入口 1 次（含 `msr fpcr` 的块走慢路径） |
| `mov rcx,0xfff8...`（10 字节） | 1 条/FP | 块入口保留寄存器 1 次 |
| NaN 守卫 | 5 条/FP | opt-in fast 模式 0 条 |

### L9. 翻译速度与并发

实测 `4492 ms translating` / 2746 块 = **1.63 ms/块**（本机被压满，干净机器会低很多，但量级仍不对）。
三个原因：

1. `loop_plan` 对每个自循环**翻译两遍**（probe + 真译）；
2. iced-x86 `CodeAssembler` 每块新建 + label 解析；
3. `TRANSLATE: Mutex<()>` 全局串行——Chromium 十几个进程/线程全部排队。

这是「启动到 idle 80 秒」的主要来源之一，属于启动路径的独立战场。

---

## 6. 双轨优化：整数轨与向量轨

两条轨道的共享地基占 Phase 1 工作量的约 60%：

```
                    ┌─────────────────────────────┐
                    │   共享地基（Phase 0 + 1）    │
                    │  度量 / 计数 gate / 布局 /   │
                    │  flags / 目的槽抽象          │
                    └───────────┬─────────┬───────┘
                                │         │
                 ┌──────────────┘         └──────────────┐
                 ▼                                       ▼
        ┌─────────────────┐                     ┌─────────────────┐
        │  Track I 整数    │                     │  Track V 向量/FP │
        │  lea / 目的定向  │                     │  向量缓存接线     │
        │  movz / 返回路径 │                     │  原子性冷路径     │
        │  MRS/MSR        │                     │  FPCR / NaN      │
        └────────┬────────┘                     └────────┬────────┘
                 └──────────────┬─────────────────────────┘
                                ▼
                    ┌─────────────────────────────┐
                    │  共享结构（Phase 2）         │
                    │  superblock / 跨块交接 /     │
                    │  host call-ret              │
                    └─────────────────────────────┘
```

### Track I（整数 / 分支密集，代表负载 rg / fd）

| # | 改动 | rg 占比 | 现在 → 改后 | 风险 |
|---|---|---|---|---|
| I1 | `lea` 折叠三操作数 add | 19.6% | 3 → 1 | 低 |
| I2 | 目的寄存器定向 | 6.5% | 3 → 1 | 低 |
| I3 | `movz/movn` 直接写槽 | 7.1% | 2 → 1 | 低 |
| I4 | 返回路径（§7） | ret 4% + bl 24% | 7 → 1 | **高** |
| I5 | `cbz/tbz` fall-through | 9.8% | 2 → 1 | 低 |
| I6 | MRS/MSR 内联 | ~1% | ~50 → 2 | 低 |

### Track V（向量 / 浮点，代表负载 Chromium / Skia）

| # | 改动 | 影响 | 现在 → 改后 | 风险 |
|---|---|---|---|---|
| V1 | 向量缓存接线 + `loop_plan` 修复 | 所有 SIMD 算术 | 4 → 1 | 低 |
| V2 | 原子性检查冷路径化 | 所有 16B 访存 | 6 → 2 | 低 |
| V3 | FPCR 上提 + NaN 常量提升 | 标量 FP | 12 → 7 | 低 |
| V4 | NaN fast 模式（opt-in） | 标量 FP | 7 → 2 | 中（语义） |
| V5 | 32 字节 pair 合并（AVX2） | `ldp q,q` | 42 → 6 | 中 |

---

## 7. 返回路径：host `call`/`ret` 设计（方案 A）

### 7.1 动机

`ret` 现在无条件走 IBTC 7 条；影子栈（RAS）已实现但默认关闭，因为 `emit_ras_push`（`emit.rs:2326`）要 9 条：

```asm
mov r8,[shadow] / mov r9,[top] / and r9 / shl r9,4
mov rdx,guest_ret / mov [r8+r9],rdx
mov rdx,ret_host  / mov [r8+r9+8],rdx / inc [top]
```

**把 9 条压到 `bl`（24% 的块边界）上，换 `ret`（4%）省 2 条——净亏。**

### 7.2 生成码形态

```asm
; guest: bl target
mov  [r15+x30], rax_ret     ; 1 条，写 guest LR
call rel32                   ; 1 条，压宿主返回地址

; guest: ret
ret                          ; 1 条
```

**宿主返回地址在栈上，不在任何数据结构里**——这是全部红利：硬件 RAS 预测、零软件状态、零查找。

### 7.3 入口 ABI

生成码已满足宿主调用约定：`r15`/`r14` 是 callee-saved（`jit/mod.rs:48` 的 `global_asm!` 入口保存它们），
`rsp` 16 字节对齐，代码位置无关（`call rel32` 也是 PC 相对）。

因此**入口不需要复制**，只需要**出口有两种**：

```
函数入口块（LC_FUNCTION_STARTS 内）:  ... 块体 ...  ret
普通块:                              ... 块体 ...  jmp [slot]
```

判断依据：`aot::function_starts()`（`aot.rs:547`）已能从 `LC_FUNCTION_STARTS` 解出所有函数入口。

### 7.4 三个逃逸出口

| 场景 | 处理 |
|---|---|
| 预算耗尽 / 信号挂起（函数中间） | `Cpu` 加 `host_rsp_base` 字段，退出时 `mov rsp,[r15+host_rsp_base]` 再 `ret`（零热路径成本） |
| helper 调用 | 不受影响（helper 是普通 SysV 函数，不碰 guest 帧） |
| `blr` 目标未知 | IBTC 命中后 `call [rcx+8]`（而不是 `jmp`），未命中走 dispatcher |

于是不变量变成：**函数入口只能被 `call` 进入**。`b` 到函数入口（尾调用）多压一层宿主帧，语义等价。

### 7.5 AOT 影响

| 项 | 影响 |
|---|---|
| 代码本身 | 位置无关不变 |
| 索引 | 不变（仍是 `pc → host offset`） |
| **新增** | `pc → is_function_entry` 位图，否则加载 AOT 后不知道哪些块该发 `ret` |
| 版本 | `TRANSLATOR_VERSION` 递增 |

位图来源 `LC_FUNCTION_STARTS`，存进 AOT 文件头，加载时校验。

### 7.6 收益

以 3 条指令的叶子函数为例：25 条 → **5 条（5x）**。
放到 rg 的块分布上，建模从 7.65 降到约 **6.3**（单项 −18%）。

### 7.7 风险

| 风险 | 缓解 |
|---|---|
| 宿主栈溢出（深递归） | 8MB 栈 + guard page（`threads.rs:87`）；每层仅 8 字节返回地址，8MB 可撑约 100 万层 |
| 预算挂起时栈上有 guest 帧 | `host_rsp_base` 字段 |
| `blr` 目标未翻译 | 保持 IBTC 回退 |
| AOT 缺位图 | 文件头位图 + 版本校验 |
| 信号处理 | 不变（信号走 guest 栈，与宿主栈无关） |

### 7.8 实施顺序（每步可 A/B、可回退）

```
Step 1  加 Cpu.host_rsp_base + enter 时保存 rsp              [零风险]
Step 2  函数入口块出口改 ret（MACLATOR_JIT_CALLRET=0 回退）
Step 3  bl 改 call rel32 + 写 x30
Step 4  blr 命中改 call [rcx+8]
Step 5  预算出口用 host_rsp_base 重置 rsp
Step 6  AOT 位图 + 版本递增
Step 7  差分测试：深递归 / 调用中间预算挂起 / blr 多态 / fork
```

---

## 8. 度量体系修正

### 8.1 问题

`inflation = host_bytes / guest_static` 把**永不执行的冷代码**算进去了。以 ALU 块为例：

```
热路径（0x00–0x8A）        138 字节  ← 真正执行
预算出口（0x97–0xC0）       41 字节  ← 每 65536 条才走一次
stub（0xC0–0xF1）           49 字节  ← 每个出口一份，只在首次走
slot + 0xcc padding          ~16 字节
────────────────────────────────
总计                        244 字节   热路径只占约 57%
```

实测全局 `62.2 字节/guest 指令` 里约 **43% 是冷代码**。后果：

- 不能和 Rosetta 的 1.64x 对比（口径不同）；
- 优化冷路径在指标上「有效」、在墙钟上无效；
- 热路径的真实膨胀率被低估。

### 8.2 建议

拆成两个确定性指标：

| 指标 | 定义 | 用途 |
|---|---|---|
| `hot_body_bytes / guest_insn` | 只算块入口到第一个出口之间的机器码 | 与性能相关，可和 Rosetta 对比 |
| `cold_bytes / block` | stub + 预算出口 + slot | 代码体积 / I-cache 压力 |

实现：在 `Unit` 里记录每个 stub 和 budget exit 的起止偏移，`finish()` 后做减法。零运行时开销。

### 8.3 建议新增的验收口径

| 负载 | 主指标（确定性） | 辅指标（墙钟，需干净机器） |
|---|---|---|
| rg / fd | `hot_body_bytes/guest_insn` | 固定搜索任务的 wall time |
| bench.c 7 内核 | per-kernel `inflation`（已有） | median_ms / 倍率 |
| Chromium | fallback 直方图频次下降 | 启动到 idle、按键延迟、canvas fps |

---

## 9. 收益预测

成本模型（每条 guest 指令的 host 指令数）：

| 指令类 | 现在 | Phase 1 | 说明 |
|---|---|---|---|
| `addsub`（可 lea） | 3 | 1 | LEA 折叠 |
| `addsub`（其他） | 3 | 1.6 | 目的定向 |
| `addimm` | 3 | 1 | LEA |
| `logic` | 3 | 2.4 | `Rd==Rn/Rm` 时原地 |
| `ldst_imm` | 5 | 2.4 | 地址已在寄存器 + 无 tag 掩码 |
| `ldst_pair` | 10 | 4 | 32 字节合并 + 冷路径原子性 |
| `vec_ldst` | 8 | 3 | 向量缓存 |
| `simd_fp` | 6 | 2.2 | 向量缓存 |
| `movz` | 2 | 1 | 直接写槽 |
| `b` / `bl` / `b.cond` | 1 | 1 | — |
| `cbz` | 2 | 1 | 条件直出 |
| `ret_br` | 7 | 3（Phase 2 用方案 A → 1） | — |
| 每块固定开销 | 15 | 4 | 计数 gate + 跨块交接 |

| 负载 | 现在 | Phase 1 | Phase 2 | Phase 3 |
|---|---|---|---|---|
| rg / fd（整数） | 7.65 | 5.0 | 3.2 | 2.2 |
| mem_ld（向量访存） | 7.1 | 4.2 | 2.8 | 1.8 |
| fadd（标量 FP） | 9.3 | 5.0 | 3.0 | 2.0 |
| 墙钟（按 IPC 折损） | 2.15x | ~1.7x | ~1.4x | ~1.25x |

**注意**：墙钟收益与指令数收益非线性。访存密集型（每个地址 5-9 条设置指令全在关键路径上）接近线性；
纯 ALU 依赖链会被 IPC 抵消一部分。所以**先做访存和向量，再做 ALU**。

---

## 10. 路线图

```
Week 1      Phase 0  度量拆分 + 计数 gate + fall-through 布局        [共享]
Week 2-3    Phase 1a 目的槽抽象 + lea + movz + 目的定向              [共享→I]
Week 3-4    Phase 1b 向量缓存接线 + loop_plan 修复 + 原子性冷路径     [V]
Week 4      Phase 1c flags 延迟物化 + FPCR/NaN 上提                  [共享]
            ── 里程碑：rg 5.0 / mem_ld 4.2，全部 selftest 绿 ──
Week 5-8    Phase 2  superblock + 跨块交接 + host call/ret            [共享]
Week 9-16   Phase 3  IR（复制传播/DCE/地址折叠/线性扫描分配）          [共享]
并行        Phase 4  翻译并发化 / 静态 AOT+PGO / 库转发 / 多进程共享   [系统]
```

### 已拆成三个 OpenSpec change（`openspec/changes/`）

| change | 范围 | 风险 |
|---|---|---|
| `jit-hot-path-metrics` | Phase 0：度量拆分、计数 gate、fall-through 布局 | 极低 |
| `cut-jit-host-instruction-count` | Phase 1：目的槽、lea、向量缓存、flags、FPCR | 低 |
| `jit-block-structure` | Phase 2：superblock、跨块交接、host call/ret | 高（动 AOT 约定） |

---

## 11. 必须守住的不变量

| 不变量 | 谁依赖它 | 哪条改动会挑战它 |
|---|---|---|
| 块边界处 `Cpu` 精确（PC/NZCV/寄存器） | 信号投递、预算挂起、`SIGUSR1` dump | L5、L6 |
| helper 调用点前 flush | `helper_interp` 直接读 `cpu.x[]` | L1、L5 |
| 生成码位置无关（不嵌宿主绝对地址） | AOT 缓存 | L8 的常量寄存器、L4 的冷路径 |
| 新开关必须进 `aot.rs::flags_word()` | AOT 复用正确性 | 每条 Phase 1 改动 |
| 差分测试 `--selftest-jit` 全绿 | 唯一的安全网 | 每步 |
| **（新增）宿主栈深度 ≈ guest 调用深度** | 方案 A | 深递归 / fork |

---

## 12. 附录：复现方法

### 12.1 编译与运行基准

```sh
cargo build --release
SYSROOT=$(ls -d ~/maclator-sysroot/*/ | head -1)
clang -arch arm64 -O2 -g bench/bench.c -o /tmp/bench-arm64
codesign -f -s - /tmp/bench-arm64
MACLATOR_STATS=1 ./target/release/maclator --no-aot --sysroot "$SYSROOT" /tmp/bench-arm64
```

`MACLATOR_STATS=1` 会输出：

```
[maclator] jit: 2746 blocks, 14472 insns translated, 4492.0 ms translating; 14094 block entries
[maclator] jit: insns_executed=204714938, insns_translated=14472, host_bytes=900655, inflation=62.234
[maclator] jit: reg_stores=20058 reg_writes_distinct=13830
[maclator] jit: dead_flag_skips=0 candidates=338
[maclator] jit: loop cache: 101 blocks (0 with vector registers)
```

### 12.2 反汇编一个块

```sh
# 1) 从二进制取指令字（__TEXT 段 file offset == va - 0x100000000）
python3 -c "d=open('bin','rb').read(); print(' '.join(format(int.from_bytes(d[a-0x100000000:a-0x100000000+4],'little'),'08x') for a in range(0x100003944,0x100003958,4)))"

# 2) 让 JIT 翻译并打印 host hex
./target/release/maclator --jit-dump 8b090149 ca0a016a 8b89056b 71000508 54ffff81 > dump.hex

# 3) 反汇编
python3 -c "import binascii;d=open('dump.hex').read().strip();open('dump.bin','wb').write(binascii.unhexlify(d))"
ndisasm -b64 dump.bin
```

### 12.3 块结构统计

本次分析用的扫描器（未入库）解析 Mach-O `LC_SEGMENT_64` 的 `__TEXT,__text`，
复刻 `emit.rs::is_terminator` 与 `block_words` 的分块规则，统计：

- 块长度直方图；
- 块终结指令分布；
- 指令类分布与 `lea` 候选占比；
- 建模的 host 指令成本（现在 vs 优化后）。

脚本当前在 `/tmp/mcl-probe/{scan,model}.py`（未入库）。若要长期复现，建议移入 `bench/`
并纳入 `bench/README.md` 的工具表——它和 `report.py` 一样是确定性工具，不依赖墙钟。

---


## 14. 实测校准（2026-12-02，load ≈ 7，比 §1 的 load=107 可信）

```
MACLATOR_STATS=1 maclator --no-aot --sysroot ... bench-arm64
  jit: 2960 blocks, 15871 insns translated, 329.2 ms translating   → 0.111 ms/块
  jit: host_insns=183915 (static), host_insns_executed=26,468,670,900
  jit: instr_inflation=11.59 (静态 host/guest), dyn_instr_inflation=10.38 (动态)
  jit: reg_stores=22472 reg_writes_distinct=15197                  → 32.4% 重复写
  jit: dead_flag_skips=0 candidates=425
  jit: loop cache: 135 blocks (2 with vector registers)

emu  TOTAL 4404 ms / 7207 ms（两次）   native TOTAL 4370 ms
  fib 123/12 = 10.25x   qsort 1731/648 = 2.67x   sieve 1953/633 = 3.09x
  crc32 1119/506 = 2.21x  matmul 263/103 = 2.55x
  list 1765/2096 = 0.84x  memops 255/372 = 0.69x  ← 编译后的 x86_64 二进制本身太慢
```

**对前文假设的修正**：

| 前文 | 实测 | 结论 |
|---|---|---|
| 7.65 host insn/guest（建模） | 11.59 静态 / 10.38 动态 | **低估约 4 条** |
| 1.63 ms/块 | 0.111 ms/块 | **高估 15 倍**（load=107 导致） |
| 2.15x 墙钟 | 1.008x–1.65x（同一二进制两次） | 单次墙钟不可用 |
| 「host_insn_per_guest 是新指标」 | 代码已有 `instr_inflation` / `dyn_instr_inflation` | 必须复用 |

多出的 4 条主要在 `(libc)` 桶：host_bytes=983386 / 总 1007184 = **97.7%**，inflation=64.29。
bench 的 7 个 kernel 只占 host 字节的 2.3%，因此**只看 per-kernel 膨胀率会严重低估真实开销**。

这一节是「以实测为基础」的锚点：后续优化必须先看这组计数，再看墙钟。

## 15. 实测口径：为什么以指令数为主（2026-12-02）

目标要求：没有标准性能环境，因此实测以 ①翻译指令数 ②执行周期 为主，③本机墙钟为辅。

### 15.1 实测的确定性（两次运行对照）

| 指标 | run 1 | run 2 | 结论 |
|---|---|---|---|
| per-kernel guest/static/host_bytes（7 个 kernel） | 见 §14 | 见 §14 | **逐位相同** |
| TOTAL guest | 2,550,128,776 | 2,550,131,840 | +0.00012% |
| TOTAL static | 15,875 | 15,842 | +0.21% |
| TOTAL host_bytes | 1,007,674 | 1,005,887 | +0.18% |
| instr_inflation | 11.59 | 11.60 | +0.09% |
| dyn_instr_inflation | 10.38 | 10.38 | 0% |
| 墙钟 TOTAL | 4404 ms | 7207 ms | **+64%** |

结论：**指令数口径确定，墙钟口径不可用**。同一二进制两次墙钟差 64%，
而指令数差 <0.2%——这直接证明了「以实测为基础」必须看计数。

**注意（Round 40）**：行协议字段 `insn_host` 实际填的是 `host_bytes`（见 `00-cpu.sh:93,140`），
**不是** host 指令数。真正的 host 指令数只有全局的 `STATS_HOST_INSNS`。
下表的「per-kernel insn_host」应理解为字节口径；指令数口径需新增 `host_insn_static`。

### 15.2 判定阈值

```
per-kernel 计数         阈值 0      （两次必须完全一致）
全局计数                阈值 0.5%   （dyld/PIE + 信号抖动）
instr_inflation         阈值 0.1%   （11.59 → 11.60 实测）
dyn_instr_inflation     阈值 0.1%
墙钟 median_ms          阈值 10% + CV 门（仅趋势）
```

### 15.3 「执行周期」的代理

macOS 没有可靠的 cycles 计数器（`kperf` 需要 SIP 关闭），因此以
`dyn_instr_inflation`（动态 host 指令/guest 指令）作为执行周期的代理：

```
执行周期 ≈ 动态 host 指令数 × 平均 IPC
```

同一宿主 ISA 上平均 IPC 近似恒定（2–3），因此动态指令数足以判定 3% 级回归。
**这是代理，不是真实 cycles**，文档 MUST 标注。
## 13. 未决问题

1. **`b` 尾调用到函数入口**：接受「多压一层宿主帧」（简单、语义等价），还是做「先 ret 再 jmp」（省 8 字节但复杂）？
2. **宿主栈大小**：8MB 保持，还是提到 16MB？
3. **NaN fast 模式**是否默认关（当前设计是精确优先）？
4. **superblock 与跨块交接**合并成一个 change 还是拆开？本文建议拆开（前者收益确定、后者风险高）。
5. **静态 AOT + PGO** 是否进入 Phase 2 并行轨道（它与发射器改动正交）。

## 7.4 四个代表块的基线（2026-12-03）

用 `--jit-dump <guest hex words> | python3 bench/jitdump_hist.py` 测量：

```
ALU  (add/cmp/b.eq)   : 49 host insns / 256 bytes
VEC  (ldr q / add v)  : 31 host insns / 176 bytes
FP   (fmov/fadd)      : 65 host insns / 384 bytes
LEAF (bl/ret)         : 30 host insns / 160 bytes
```

这些是**基线**数字；7.4 要求四类块的 host 指令数及 `host_insn_per_guest` 下降，
但对应优化（DST/VREG/FP_HOIST/CALLRET）尚未实现，因此本任务标记为 blocked-by-implementation。
