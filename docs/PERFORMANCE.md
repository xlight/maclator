# 性能测量与历史数据

## JIT 优化开关（注册表，--list-jit-switches 生成）

> 本节为 rebuild-on-base-jit 内核的真实开关表（来自 `jit::switch_registry::JIT_SWITCHES`）。
> 全文早先的 fork 期历史段落中已不存在的开关名已统一改记为 `FORK_JIT_*`（仅历史记录，非本内核开关）。

| id | env | kind | default | affects_codegen | bit | 说明 |
|---|---|---|---|---|---|---|
| JIT-001 | MACLATOR_JIT_REGISTER_BUDGET | bool | on | yes | 5 | keep the chained execution budget in r14 instead of Cpu memory |
| JIT-002 | MACLATOR_JIT_BUDGET_COLD | bool | on | yes | 7 | keep budget-exhaustion exits out of the common block-entry path |
| JIT-003 | MACLATOR_JIT_FMA | bool | on | yes | 1 | native FMA (also requires AVX+FMA on the host CPU) |
| JIT-004 | MACLATOR_JIT_OPERANDS | bool | on | yes | 2 | read non-destructive operands directly from the register cache |
| JIT-005 | MACLATOR_JIT_CSEL_CHAIN | bool | on | yes | 8 | chain consecutive native conditional selects on the producer flags |
| JIT-006 | MACLATOR_JIT_PACKED_FLAGS | bool | on | yes | 11 | write NZCV with two word stores (packed) instead of four byte stores |
| JIT-007 | MACLATOR_JIT_LOOP_CACHE | bool | on | yes | 3 | plan a direct self-loop with pinned register mappings |
| JIT-008 | MACLATOR_JIT_THRESHOLD | numeric | 96 | no | - | interpreter executions before a block is JIT-compiled |
| JIT-009 | MACLATOR_JIT_VERIFY | presence | off | yes | 13 | verify mode: no internal jumps (presence-only, even =0 means on) |
| JIT-010 | MACLATOR_JIT_DISABLE | list | (empty) | yes | 14 | route instruction classes to the interpreter (dpimm/branch/ldst/dpreg/...) |
| JIT-011 | MACLATOR_JIT_OBJC_FASTPATH | bool | on | yes | 12 | inline objc_msgSend method-cache probe (disable with =0) |

`affects_codegen` 的开关进入 AOT 缓存键 `aot::flags_word()`（bit 0/4 为 commpage/native_pair 的派生布尔）；任何漂移由 `bench/check_jit_switch_audit.py` 抓。

社区来源：开关纪律借鉴 x86sim（linux/arm64jit/objc.cpp 的 objc 内联 probe；Speed N 编号 + X86SIM_A64_* kill switch；AOT 缓存键含 codegen/flags/placement）。同赛道 hao-runtime（MIT，arm64e macOS→Intel）的 native bridge 是长期方向（另立 change）；env 开关的规模模式见 Box64（117 个 BOX64_*）/FEX-Emu；AOT 版本化参考 Rosetta 2/Ryujinx PPTC。

本机一条命令即可测量；历史数字保留但**不是当前基线**（环境不同，不可比）。

## 怎么跑

```sh
bench/run.sh                                  # 默认 10 次取样，空载
bench/run.sh --repeat 20                      # 提高取样次数（噪声大时）
bench/run.sh --with-load /Applications/Foo.app  # 在应用运行期间测（推荐，更接近真实）
bench/run.sh --fail-on-regression             # 有真退化时非零退出（门禁）
```

参数两种写法都支持：`--repeat 20` 与 `--repeat=20`。

**不需要**远程主机、**不需要** `HACK`：直接在本机跑。

测什么：

| 层 | 内容 | 输出 |
|---|---|---|
| L0 计算 | `bench.c` 的 7 个内核，arm64（模拟）vs x86_64（原生） | 每内核的中位数 ms、模拟倍率、MAD、CV |
| L3 资源 | 被测应用的进程数 / 合计 RSS / 线程数 / load average | 中位数与 MAD（`--with-load` 时才有） |

## 基线在哪

`bench/baseline/<env-id>[-load].json`（不入库，本机资产）。

`env-id` 由**硬件 + 系统 + maclator 二进制**派生；`TRANSLATOR_VERSION` 与 AOT 缓存状态只在报告里展示，不进 id（否则 AOT 冷启动会让 id 翻转，基线对不上）。

首次运行会写基线并提示「已记录基线」；之后同环境自动对比。

## 怎么读报告

三段：**环境 → 指标表 → 与基线对比**。

```
== 指标 ==
  metric            median   ratio      MAD     CV%   n  噪声
  TOTAL               3370   2.13x       18     0.9   5
  matmul               159   3.98x        4    11.1   5  ⚠ 高噪声

  本机噪声底（各指标 CV 的最大值）: 11.1%
  提示：小于该幅度的变化不可信
```

三条纪律：

1. **先热身**：AOT 冷启动会触发翻译重建，第一次的数字不能用。`run.sh` 已经热身 2 次并在报告里标 `aot=cold|warm|warm-rebuilt`。
2. **看 CV**：CV 大的项说明该机器此刻噪声大，单看中位数会被误导；报告会标 `⚠ 高噪声`，并给出本机噪声底。
3. **区分空载与带负载**：`--with-load` 会单独存一份基线（`scene=load`），不要拿带负载的结果跟空载基线比。

**退化判定**需要同时满足：相对变化超过阈值（默认 10%）**且**超出本次 CV。只超阈值但落在噪声内的，标「疑似退化（噪声内）」，门禁不会因此失败。

## JIT tiering 阈值（JIT-008）time-to-idle 校准（2026-12-28）

基线 `rebuild-on-base-jit` @ `85ca779`（TRANSLATOR_VERSION 39）。默认值 24→96 的 A/B 用**同一二进制** + `MACLATOR_JIT_THRESHOLD` 覆盖完成（JIT-008 `affects_codegen:false`，env 覆盖后行为完全等价）。

### 环境指纹（本机）

```
cpu_model=Intel(R) Core(TM) i5-6267U CPU @ 2.90GHz
phys_cores=2  log_cores=4  memory=16 GiB  macOS=13.7.8
maclator_path=/tmp/mcl-explore/target/release/maclator
maclator=d82be348d471292dca67d5ce24ad61c26f535f9a136a9d5f216e41c3129011d2
aot_state=ok (warm)  aot_dir=~/Library/Caches/Maclator/aot  aot_bytes=1193152
env_id=1a07bbc9e848  sysroot=~/maclator-sysroot/22G120__Mac14,2
load average 测量期间 1m≈3.5–4.7（正式验收时须重新记录）
```

### time-to-idle 定义

- 从 `Popen` 启动 `target/release/maclator --sysroot $SR bench/apps/alacritty/Alacritty.app/Contents/MacOS/alacritty` 的时刻起，每秒执行 `ps -o cputime= -p <pid>`。
- 记 d_i = cputime_i − cputime_{i-1}；连续 3 次 d_i < 0.15 s 时，取当前墙钟经过时间为 time-to-idle（s），当前累计 cputime 为 CPU time（s）。
- 单次 120s 上限，超时作废；A/B 两档必须在同一 env / AOT 状态下测量（本机 `aot_state=ok`，两档一致）。

### 复现命令（单次 + 3×3）

```sh
# 仓库根；测量前先按 bench/run.sh 的协议取得 bench/.run.lock，结束释放
SR=$HOME/maclator-sysroot/22G120__Mac14,2
APP=bench/apps/alacritty/Alacritty.app/Contents/MacOS/alacritty
cat > /tmp/time_to_idle.py <<'PY'
import os, subprocess, time
T = os.environ['T']; BIN = './target/release/maclator'; SYS = os.environ['SR']; APP = os.environ['APP']
def cput(pid):
    o = subprocess.run(['ps', '-o', 'cputime=', '-p', str(pid)], capture_output=True, text=True).stdout.strip()
    if not o: return 0.0
    a = o.split(':'); return int(a[0]) * 60 + float(a[1]) if len(a) > 1 else float(o)
e = dict(os.environ, MACLATOR_JIT_THRESHOLD=T)
for k in ('MACLATOR_GPU', 'MACLATOR_CACHE', 'MACLATOR_STATS', 'MACLATOR_FALLBACK_HIST'): e.pop(k, None)
p = subprocess.Popen([BIN, '--sysroot', SYS, APP], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=e)
t0 = time.time(); last = cput(p.pid); still = 0
while time.time() - t0 < 120:
    time.sleep(1); c = cput(p.pid); d = c - last; last = c
    still = still + 1 if d < 0.15 else 0
    if still >= 3: print('T', T, 'time-to-idle', round(time.time() - t0, 2), 'cpu', round(last, 2)); break
p.kill(); p.wait()
PY
SR=$SR APP=$APP T=96 python3 /tmp/time_to_idle.py
# 3×3 pilot：for r in 1 2 3; do for T in 24 96; do SR=$SR APP=$APP T=$T python3 /tmp/time_to_idle.py; done; done
# 正式验收用 ABBA 序列 [24,96,96,24]×5（每档 10 次）
```

### 基线结果（2026-12-28，AOT warm，env_id=1a07bbc9e848）

- pilot 3×3（interleaved）：T=24 → 10.12/9.07/9.08（median 9.08s；CPU 6.32/5.72/5.99 → median 5.99）；T=96 → 8.06/8.08/8.08（median 8.08s；CPU 4.98/4.98/5.07 → median 4.98）。当前负载比 2026-12-27 历史 pilot（10.17/9.10）低，绝对数不可直接对比，但方向一致（约 1s 改善）。
- 照文档命令的第二轮 3×3 复验：T=24 → 9.08/10.10/9.08；T=96 → 8.12/9.09/9.09（median 9.09s）。pilot 波动大，符合「3×3 不作验收」；正式 ABBA 为准。

### 改后验证（2026-12-28，默认 96）

新二进制 sha256=`ce5d0684c0ce10196c65aff9440e99f72f679e9f4c38316af0fb4f96d9154ef9`（env_id `a4552eca8a65`，AOT warm）。

- `--list-jit-switches` 输出：`JIT-008 ... default=96 affects_codegen=no`。
- 不设 env、`MACLATOR_STATS=1` 15s：`[maclator] jit:` 35,639 blocks / 2,388.7 ms translating / 1,281,830 block-entries / cold 3,905,880（对照基线 env=96：35,693 / 2,458.6 / 1,281,227 / 3,900,770）→ 默认值确实生效。
- 启动前设 `MACLATOR_JIT_THRESHOLD=24`：15s `[maclator] jit:` 56,181 blocks / 3,745.5 ms / 849,112 block-entries；3×3 TTI median 9.09s（当前环境与基线 T=24 的 9.105s 一致）。`=96` 覆盖得到 35,684 / 2,401.1 ms，TTI 8.07s。
- 回退：`MACLATOR_JIT_THRESHOLD=24` 或 revert `switch_registry.rs` 一行。
- 正式 ABBA（每档 10 次）：

| metric | T=24 | T=96 | 变化 |
|---|---|---|---|
| time-to-idle median | 9.105 s | 8.075 s | -1.030 s (-11.3%) |
| time-to-idle MAD / CV | 0.015 / 0.215% | 0.005 / 0.248% | — |
| CPU time median | 5.805 s | 5.025 s | -0.780 s (-13.4%) |
| CPU MAD / CV | 0.045 / 1.217% | 0.035 / 1.101% | — |

- 判定（perf-benchmark 规则镜像）：time-to-idle 相对变化 -11.3% > 10% 且变化 > CV（0.215%/0.248%）→ 成立；CPU 仅作方向性佐证。
- 15s stats（`[maclator] jit:` 行）：

| T | translated blocks | translating ms | cold-interpreted | block-entries |
|---|---:|---:|---:|---:|
| 24 | 56,369 | 3,815.7 | 1,542,246 | 847,747 |
| 96 | 35,693 | 2,458.6 | 3,900,770 | 1,281,227 |

### 7-app no-AOT 启动路径 A/B（2026-12-28）

命令：`MACLATOR_BIN=$PWD/target/release/maclator python3 bench/threshold_ab.py --repeat 10`（7 个 workload 复用 `check_compat.py`：5 个 CLI `--version` + vscode/dsh 的 `ELECTRON_RUN_AS_NODE=1 -e ...`；`--no-aot`；每个 app 24/96 各 10 次，ABBA；workload 缺失/超时/非 0 退出即失败，不静默跳过）。

| app | T24 median ms | T24 CV% | T96 median ms | T96 CV% | change | verdict |
|---|---:|---:|---:|---:|---:|---|
| rg | 707.47 | 5.11 | 636.69 | 1.57 | -10.00% | ok |
| fd | 812.92 | 4.76 | 722.11 | 8.83 | -11.17% | ok |
| jq | 697.81 | 10.98 | 632.09 | 6.82 | -9.42% | ok |
| Chromium | 1408.81 | 4.60 | 1199.60 | 10.66 | -14.85% | ok |
| codex | 1754.39 | 3.56 | 1629.41 | 11.61 | -7.12% | ok |
| vscode | 5318.95 | 3.04 | 4404.83 | 2.94 | -17.19% | ok |
| dsh | 5250.53 | 1.26 | 4266.94 | 5.77 | -18.73% | ok |

结果：7 个 app 全部在 T=96 更快；per-app 回归规则（T96 median 变慢 >10% 且 > T96 本次 CV%）无命中 → PASS（exit 0）。
运行时并发保护：持 `bench/.run.lock`；第二个 `threshold_ab.py` 实测 exit 3、不写结果；死 pid 的过期锁可由下一实例接管；正常退出释放锁。

### check_compat 与 L0 / startup（2026-12-28）

- `check_compat.py`：`MACLATOR_JIT_THRESHOLD=24` PASS（RC=0）；`=96` PASS（RC=0）。
- `bench/run.sh --repeat 5`：必须设 `MACLATOR_SYSROOT=~/maclator-sysroot/22G120__Mac14,2`（未设时 00-cpu.sh 会选到 23G93，bench-arm64 segfault；这是本机 sysroot 选择问题）。
- env-id 含二进制 hash：新二进制 `ce5d…` 的 env-id 为 `a4552eca8a65`，首次运行只记录新基线（TOTAL 3060ms，startup 558ms），不能据此声称无回退。
- 为做旧→新比较，重建了旧 85ca779 二进制（sha256 `d82be348…`），用 `run.sh --repeat 5` 生成旧基线（env-id `1a07bbc9e848`：TOTAL 3524ms，startup 647ms，n=5）；按 `report.py --env-id` carry-over 语义把旧基线用于新 env-id，再以 `--fail-on-regression` 跑新二进制：**EXIT=0，无退化**；新结果 TOTAL 3079ms，startup 582ms（n=5）。
- 注意 `bench/run.sh` 尚未透传 `--env-id`；跨二进制比较本次按 report.py 的同一语义手动 carry-over 基线。

### 验收结论

- time-to-idle：-11.3% > 10% 且 > 本次 CV → 改善成立（n=10/档）；CPU time 仅作方向性佐证（-13.4%）。
- 默认 96 已由 `--list-jit-switches` 与无 env 的 15s stats 验证；`MACLATOR_JIT_THRESHOLD=24` 回到旧阈值。
- 7 个 app 的无 AOT 启动路径无回退；check_compat 24/96 PASS；L0/startup carry-over 比较无退化；`TRANSLATOR_VERSION` 仍为 39，无 codegen/flag_bit 变更。
- 回退：`MACLATOR_JIT_THRESHOLD=24` 或 revert `switch_registry.rs` 的 default 一行。
- 最终门禁（2026-12-28）：`bench/check_all.sh` EXIT=0（含 workspace release tests + 全回归门禁）；`cargo test --workspace` PASS；`openspec validate jit-tiering-threshold --type change --strict` valid。

## 历史数据（不是当前基线）

下面这些数字来自 **Intel Core i5-4440（Haswell，4 核）/ 12 GB / macOS 26.7**，与现在的机器不同，**只能当历史参考**，不要拿来跟当前测量对比。

| metric | start of perf work | then |
|---|---|---|
| frame after keystroke (median) | 600–1400 ms | ~100 ms（idle frame ≈ 28 ms） |
| keystroke handling | 50–90 ms | ~39 ms |
| compositor `DrawRenderPass` | ~970 ms | ~155 ms |
| startup to idle | ~4.5 min | ~80 s（cold cache） |
| in-page JS 3e6 loop | 708 ms（--jitless） / 53 ms（JIT 开） | 同 |

当时的优化方向（仍然有效）：原生 JIT 实现原子指令（LDAR/LDAPR/STLR、CAS、LDADD/CLR/EOR/SET/SWP）、BFM、RBIT；Skia 像素管线的原生 NEON/FP；精确的按单元失效（V8 频繁重写代码，整片 flush 会抖）；Electron/dyld 库的持久化 AOT。

Chromium 配置实验（当时）：默认 13 进程 / 5.4–6.7s；加 `--renderer-process-limit=1` 后 11 进程 / 4.9–5.0s；再关扩展/同步/后台网络等后 **10 进程 / 3.4–3.6s**。该配置的脚本仍在 `bench/chromium-cfg.sh`（现已改本机直跑）。

## 已知限制

- **本机测量不是可靠门禁**：本机空载 CV 约 12%、带负载约 23%，而社区常用的 10% 退化阈值低于空载噪声底。社区结论一致：macOS 开发机（固定容器）CV ≈ 5.25%、裸金属（关 SMT/DFS）< 0.25%，真实 10% 退化会淹没在噪声里，假阳性也会凭空出现。门禁应放 nightly 专用硬件。
- 想要不受机器负载影响的回归信号，需要**确定性计数**（如 guest 指令数）而不是墙上时间。maclator 目前没有这个计数器，待另立 change。

## 库函数转发边界

当前只转发 `memcpy`/`memmove`/`memset`（`symbols.rs` 的白名单）。
**不转发** `sin`/`cos`/`pow`/`exp`：宿主 x86-64 libm 与 arm64 libm 在最后一位可能不同，
逐位一致性无法保证；转发它们会让 guest 计算结果出现 1 ULP 差异。

## D1 确定性指令计数（膨胀率）

`bench/cases/00-cpu.sh` 现在在每个 `metric=` 行输出三个额外字段：
`insn_guest=` / `insn_host=` / `inflation=`（膨胀率）。

- `insn_guest` = guest 指令**运行时执行数**（只统计对应 `kernel_*` 函数 PC 范围内的
  指令；递归 helper 如 `fib` 通过符号表合并进来；启动/信号 trampoline 归到 `(libc)` 桶，
  不计入内核）。
- `insn_host` = JIT 发出的 **host 机器码字节数**（翻译时静态累计，因 x86 变长指令
  无法从机器码反推执行条数，用字节数作代理）。
- `inflation` = 热路径字节 / guest 静态指令（bench 全量口径实测 **33.1**，
  单次 `bench-arm64` 运行实测 **38.9**，差异来自 AOT 命中块的计入方式）；旧的全量口径以
  `inflation_total=` 保留（bench 实测 **57.6**，单次运行 **63.3**），只作诊断、不参与基线对比。
- `hot_bytes` / `cold_bytes`：unit 入口到 `exit_label` 为热，其后（退出尾、预算出口、
  stub、slot 表）为冷。`hot_bytes` 与 `cold_bytes` 之和恒等于机器码总长。
- `host_insn_per_guest`：热路径 host 指令条数 / guest 静态指令数（bench 实测 **7.74**，
  单次运行 **8.48**），与 `inflation` 同一口径但单位是条数而非字节。

`bench/run.sh --repeat 5` 的当前实测（2026-12-03，translator 32）：`hot_bytes=523032`、
`cold_bytes=435015`（热占比 54.6%）、`inflation=33.16`、`inflation_total=60.74`、
`host_insn_static=122135`、`host_insn_per_guest=7.74`；`TOTAL` 中位数 2845ms / 原生 **1.99x**，
本机噪声底 CV 12.9%，`--fail-on-regression` 无退化项。
- **运行时计数默认关闭**：`FORK_JIT_COUNTS=1` 才把 `insns_executed` 与 per-kernel 桶的
  累加指令编进生成码。关闭时 stats 输出 `counters=off` 且 `dyn_instr_inflation=n/a`；
  此时 `insns_executed` 只剩冷解释块，派生膨胀率不可用。
  膨胀率是代码属性，判定退化时**不经过 CV 噪声门**（阈值 3%），而 median_ms 仍走
  原有的 10% + CV 判定。

**确定性口径**：per-kernel 计数在同一二进制、同一输入下两次运行完全相同（实测 7 个
内核的 guest/static/host 全部一致）；全局计数因 dyld/PIE 初始化与异步信号的指令数
波动有 <1% 抖动，不作确定性判据。

**测量条件**：膨胀率 A/B 必须用 `--no-aot`——AOT 命中不走 `translate()`，host 字节
计数不累计，`00-cpu.sh` 已默认带 `--no-aot`。`bench/run.sh` 可用
`--maclator-arg --no-aot` 透传额外参数。

**既有约定**：
- 行协议里 `_` 前缀的 metric（如 `_aot_state`）是元信息，`report.py` 跳过回归判定。
- 基线 schema 为 2；旧 schema 1 基线明确提示不支持。`--env-id` 可覆盖 env id 以承接
  改动前的基线（env_id 已含 bench.c 哈希，改 bench.c 后需手动承接）。


## 附录：真实应用 fallback 直方图（task 2.1）

采集方式：用新编译的 maclator + `MACLATOR_FALLBACK_HIST=1` 启动 `bench/apps/` 下的
arm64 应用快照，运行约 30 秒（Chromium/VS Code 均为 `about:blank` 静态页）。
聚合所有 `/tmp/maclator-hist-<pid>.txt`（按 key 累加频次后排序），取 top 25。

**Chromium**（4 个进程，主进程 + 3 个渲染/工具进程；`about:blank` 下主进程主导）：

| count | mnemonic + 操作数形状 |
|---|---|
|        12470 ldraa xN, [xN, #NxNN]! |
|         8404 shaNh sNN, sNN |
|         8236 shaNsuN vN.Ns, vN.Ns, vN.Ns |
|         7614 shaNsuN vN.Ns, vN.Ns |
|         6620 aese vN.NNb, vN.NNb |
|         4634 aesmc vN.NNb, vN.NNb |
|         3614 shaNp qNN, sNN, vN.Ns |
|         2682 cnt vN.Nb, vN.Nb |
|         2669 uaddlv hN, vN.Nb |
|         2423 sys #NxN, cN, cN, #NxN, xN |
|         2182 shaNh sN, sN |
|         2080 aesd vN.NNb, vN.NNb |
|         1997 add dN, dN, dN |
|         1994 ext vN.NNb, vN.NNb, vN.NNb, #Nxc |
|         1776 fcvtms xN, dN |
|         1683 shaNc qNN, sNN, vN.Ns |
|         1682 shaNm qNN, sNN, vN.Ns |
|         1109 shaNp qN, sN, vNN.Ns |
|          951 fcvtas wN, dN |
|          933 frintm dN, dN |
|          915 revNN wNN, wNN |
|          903 revNN wN, wN |
|          865 revNN wNN, wN |
|          863 aesimc vN.NNb, vN.NNb |
|          828 aese vN.NNb, vN.NNb |

**VS Code**（1 个进程，`about:blank` 空窗口；Electron 主进程主导）：

| count | mnemonic + 操作数形状 |
|---|---|
|        41865 pmull vN.Nq, vN.Nd, vN.Nd |
|        20136 fcvtzs sN, sN |
|        11419 cmlt vN.NNb, vN.NNb, #NxN |
|         8472 scvtf sN, sN |
|         7132 fcvtzs sNN, sN |
|         6469 fcvtzs sN, sNN |
|         6168 scvtf sN, wN, #NxNN |
|         5746 scvtf sNN, sNN |
|         2985 sys #NxN, cN, cN, #NxN, xN |
|          542 revNN wN, wN |
|          320 ldraa xN, [xN, #-NxNN] |
|          311 revNN wNN, wNN |
|          281 umaxp vN.NNb, vN.NNb, vN.NNb |
|          280 addp vNN.NNb, vNN.NNb, vNN.NNb |
|          219 ldN {vN.NNb}, [xN] |
|          174 revNN wNN, wN |
|          140 uzpN vN.Nh, vN.Nh, vN.Nh |
|          133 pacga xN, xN, xNN |
|          113 tbl vNN.NNb, {vN.NNb}, vNN.NNb |
|          104 shllN vN.Ns, vN.Nh, #NxNN |
|          102 cmeq vNN.NNb, vNN.NNb, #NxN |
|           98 shllN vN.Ns, vNN.Nh, #NxNN |
|           79 ext vN.NNb, vN.NNb, vN.NNb, #NxN |
|           77 uaddw vN.Nd, vN.Nd, vN.Ns |
|           72 cmhs vN.Nd, vN.Nd, vN.Nd |

**关键观察**（驱动 task 2.2-2.7 的实现顺序）：
- Chromium 热点是 **SHA-256 / AES** 指令族（`sha256h`/`sha256su0`/`sha256su1`、
  `aese`/`aesmc`/`aesd`）——对应 `tests/guest` 里的加密代码路径。
- VS Code 热点是 `pmull`（GF(2) 乘法，用于校验/哈希）、`fcvtzs`/`scvtf`
  （浮点与整数转换）、`cmlt`（向量比较）。
- 两者共同热点：`ldraa`（指针认证加载）、`sys`（系统寄存器访问）、
  `cnt`/`uaddlv`（向量归约）。
- 这些频次数据决定了“哪些 fallback 指令先做原生实现”，而不是猜测。

注：1/16 采样 + 周期写文件（每 5000 采样），低频指令可能未出现；`bench/apps/`
下的应用快照不入库，换机器需重新获取（见 `bench/README.md`）。


## D3 门禁数据（task 4.0）

`bench/bench.c` arm64，`--no-aot`，7 内核单次运行：
- `REG_STORE_EMISSIONS = 22417`（块内寄存器 store 发射数）
- `REG_WRITES_DISTINCT = 15146`（块内被写过的不同 guest 寄存器数之和）
- 块内重复写比例 = `1 - 15146/22417 = 32.4%`

**结论**：32.4% > 10% 阈值 → D3 写回有显著收益，继续实现完整写回（task 4.1+）。


## 优化后实测（task 9.3）

`bench/run.sh --repeat 5`（env-id `40f7f9cea64e`，`--no-aot`，新二进制）：

| 内核 | 中位数 ms | 模拟/原生倍率 | CV% |
|---|---|---|---|
| fib(36) | ~90 | ~7.6x | 高噪声 |
| qsort | 1207 | 3.01x | 4.9 |
| sieve | 1134 | 3.52x | 7.8 |
| crc32 | ~950 | ~2.5x | — |
| list | 989 | 1.07x | 11.7 |
| matmul | 279 | 4.73x | 4.4 |
| memops | 1003 | 5.76x | 3.8 |
| TOTAL | ~6900 | ~2.5x | — |

基线已写入 `bench/baseline/40f7f9cea64e-idle.json`（未入库）。

**优化状态（Round 1 实测修订）**：D1 度量基座完成；D2 已接线；**D4 掩码条件化未接线**（`clean` 恒为 false、无开关）；D6 默认仍为精确模式（`FORK_JIT_NAN_*=0` 才走快路径，matmul 实测无收益）；D3 写回代码已实现且默认开，但**默认 AOT 命中组合实测会产出错误结果/段错误**，修复前不可视为完成（见文末）；D5 RAS 默认关，且命中不弹栈/无 epoch，此前"无收益"结论受此影响；D7 memcpy 转发**已实现**，memops 实测约 5.4x（见下节）。


## D7 memcpy 转发实测（task 8.5）

`memops` 内核（2500 次 1MB memcpy + 边界写），`--no-aot`：
- 转发关闭：~556ms
- 转发开启（默认）：~93–103ms
- **约 5.4x 加速**（这是单项最大收益，memops 原模拟倍率 5.76x）

完整 bench（默认全开，单次）：TOTAL ~2667ms（D7 前 ~6900ms）。其余内核不受影响。

正确性：`memcpy`/`memmove`/`memcmp`/`memset` 的差分测试（大拷贝转发、重叠 memmove、memcmp、memset 填充）与原生一致；全部 8 个 JIT selftest 在转发开启下通过。

限制（实测修订）：`memcpy` 重叠按 memmove 语义处理，**没有回落守卫**；转发序列未做 TBI 掩码与 commpage 重定向，只适用常规堆地址。

## Round 2：开关全量实测（2026-12-02）

方法：17 个 `--selftest-jit` 类 × 16 种开关组合；7 内核 bench 15 组×3 次 + 6 组开关的 5 轮**交错 A/B**；jq 功能矩阵 12 组；jq AOT 冷/热矩阵 10 组；官方 `bench/run.sh --repeat 5`（CV 0.6–2.3%）。

### 每个开关的具体影响（交错 A/B，median）

| 开关 | 正确性 | 性能（相对默认） | host_bytes |
|---|---|---|---|
| `FORK_JIT_DEFERRED_FLAGS=0`（D2） | selftest 全绿 | TOTAL **-0%**（2792 vs 2799）；`memops` +5%、其余 ≤2%；`DEAD_FLAG_SKIPS=0`、`candidates=409` | ≈0 |
| `FORK_JIT_WRITE_BACK=0`（D3） | selftest 全绿；AOT 崩溃已修复 | TOTAL **-1%**（2762 vs 2799）；`matmul` **+4%**、`fib` -7%、`qsort` -2%、`sieve` -4% | `matmul` 4544→4656 (+2.5%)；`fib` 1707→1684 (-1.3%) |
| `FORK_JIT_TBI_MASK=0`（D4） | `--selftest-jit tbi` 双模式通过 | TOTAL **-0%**（2793 vs 2799）；`list` -1%、`matmul` -1%；`memops`/`sieve` host_bytes 不变 | SP 相对访存少 2 条 |
| `FORK_JIT_RAS=1`（D5） | selftest 全绿；弹栈/epoch/布局/AOT 已修复 | TOTAL **-0%**（2789 vs 2799）；`fib` +3%（无收益，默认关成立） | `fib` 1707→1818 (**+6.5%**)，TOTAL +2.9% |
| `FORK_JIT_NAN_SCALAR=0`/`VECTOR=0`（D6） | fp-modes/fma 全绿 | TOTAL **-1%**（2771 vs 2799）；`matmul` -1%（走 FMLA，不付守卫） | **完全相同**（972016） |
| `FORK_JIT_MEMFORWARD=0`（D7） | 12 组功能输出一致 | `memops` 96→**550ms（+473%）**，TOTAL **+17%**；guest 指令数 +19% | +1.5% |
| `FORK_JIT_SHA=off`/`=ni`（D8） | 功能输出一致 | TOTAL +2% / 0%（bench 不触发 SHA；`ni` 仍走软件 helper） | +1% / 0% |
| `MACLATOR_JIT_FMA=0`（既有） | fma selftest 全绿 | `matmul` 139→**686ms（+393%）**，TOTAL **+19.5%**（本 bench 最大单点） | `matmul` -6.2% |
| `MACLATOR_JIT_PACKED_FLAGS=0`（既有） | cselchain 全绿 | TOTAL -3%（sieve -12%、matmul -4%） | +0.5% |
| `MACLATOR_JIT_LOOP_CACHE=0`（既有） | loopcache 全绿 | `crc32` **+29%**、TOTAL +9% | ≈0 |

### 开关默认值一览（apply 后）

| 开关 | 默认 | 作用 |
|---|---|---|
| `FORK_JIT_DEFERRED_FLAGS` | 开 | 死条件码不写内存（`=0` 关闭） |
| `FORK_JIT_WRITE_BACK` | 开 | 寄存器写回缓存（`=0` 回到写通） |
| `FORK_JIT_TBI_MASK` | 开 | SP 相对地址省略 TBI 掩码（`=0` 始终掩码） |
| `FORK_JIT_RAS` | 关 | 返回地址影子栈（`=1` 启用；仅 JIT unit，AOT 回落 IBTC） |
| `FORK_JIT_NAN_SCALAR` / `_VECTOR` | 精确 | `=0` 走无守卫快路径 |
| `FORK_JIT_MEMFORWARD` | 开 | memcpy 族转发到宿主实现 |
| `FORK_JIT_SHA` | `sw` | `off`=interp、`sw`=软件 helper、`ni`=SHA-NI（当前为骨架，仍走软件） |
| `MACLATOR_JIT_FMA` / `_OPERANDS` / `_LOOP_CACHE` / `_REGISTER_BUDGET` / `_BUDGET_COLD` / `_CSEL_CHAIN` / `_PACKED_FLAGS` | 开 | 既有 codegen 开关 |

膨胀率预算：`bench/report.py --inflation-budget N` 同时检查 `inflation`（字节）与
`host_insn_per_guest`（指令数），只告警、不阻断、不改变退出码。

`--fail-on-regression` 只看 `median_ms`（走 10% + CV 门）与 `inflation`/`host_insn_per_guest`
（3% 阈值，不经 CV 门）；`hot_bytes` / `cold_bytes` 只进 `--inflation-budget` 告警。

基线 schema 已升到 **3**；schema 1/2 的旧基线会被明确拒绝（`unsupported schema`），
`insn_host` 是字节、`host_insn_static` 是指令数，两者分开记录、不互相覆盖。

### AOT 冷/热开关矩阵

10 组配置（default + 9 个开关变体）中，**只有 `WRITE_BACK=0` 热跑 3 次全正常**；其余 9 组均为冷跑正常、**第 3 次热跑 SIGSEGV(139)**。P0 与写回强相关，与其余开关无关。

### 指令口径与转发守卫（apply 补充）

- `stats` 新增 `host_insns`（静态发射）、`host_insns_executed`（运行时）、`instr_inflation`（静态 host/guest）与 `dyn_instr_inflation`（运行时 host/guest，本机实测 **10.38**）；`00-cpu.sh` 输出 `metric=_instr_inflation`。
- 每块在入口 `add [Cpu.host_insns_executed], imm32`，翻译后用 iced `constant_offsets` 回填该块真实 host 指令数（AOT blob 不发射该占位）。
- D7 转发 stub 增加重叠守卫：`|dst-src| >= n` 才走宿主 helper；`--selftest-jit memfwd` 覆盖"非重叠转发 / 重叠回落"。
- `TRANSLATOR_VERSION` 升到 **30**（新增 `Cpu.host_insns_executed` 改变了 `off::*`；旧 29 缓存必须失效）。

### 最终 selftest 矩阵（apply 验证）

20 个 `--selftest-jit` 类 × 12 种开关组合 = **240 组，mismatch 全为 0**，含新增 `exclusive`（LDXR/STXR 邻居与跨地址）、`tbi`（掩码省略/保留 + tagged pointer + known-zero 数据流 + 原子）与 `memfwd`（重叠回落）。

### 已知正确性盲区

`--selftest-jit ldst 4000` 在**全部 16 种开关组合**下 31 个 mismatch，全部 `stxr/stlxr/stxrb/stlxrb/stxrh/stlxrh`；`MACLATOR_JIT_DISABLE=ldst` 后 mismatch=0（native=0）。`cargo test --release --workspace` 不跑 `--selftest-jit`，因此此前"全绿"漏检。

### 官方 harness 现状

`bench/run.sh --repeat 5` 正常产出；`report.py` 现在显示 `infl` 列并支持 `--inflation-budget`（只告警）；`00-cpu.sh` 改为**双采样**：默认配置（AOT 开）记墙上时间，`--no-aot` 记膨胀率/计数。

AOT 与 `--no-aot` 的对比（5 轮交错）：TOTAL 2790 vs 2773ms（+0.6%），各内核差异在 ±3.4% 内，属于噪声；AOT blob 用 `StubKind::Plain`、不做块间 chaining，理论上对块出口频繁的应用仍有空间，记为后续工作。

## 已知阻塞（Round 1 实测，2026-12-02）

默认配置（AOT 命中 + 写回开）会出错，复现如下：

```sh
# 最小复现：两块程序，块 A 写 w3 后 b 到块 B 读 w3
clang -arch arm64 -O0 -g /tmp/wbtest.s -o /tmp/wbtest-arm64
codesign -f -s - /tmp/wbtest-arm64
export MACLATOR_CACHE=/tmp/wbcacheB; rm -rf $MACLATOR_CACHE
MAC=./target/release/maclator; SR=$(ls -d ~/maclator-sysroot/*/ | head -1)
$MAC --sysroot $SR /tmp/wbtest-arm64          # cold: exit 12（正确）
$MAC --sysroot $SR /tmp/wbtest-arm64          # warm: exit 99（读到过期 w3）
FORK_JIT_WRITE_BACK=0 $MAC --sysroot $SR /tmp/wbtest-arm64  # exit 12
$MAC --no-aot --sysroot $SR /tmp/wbtest-arm64                  # exit 12
```

真实应用同样中招：`bench/apps/cli/bin/jq -c . /tmp/in.json` 冷跑正常，热跑第 2/3 次 SIGSEGV(139)；`FORK_JIT_WRITE_BACK=0` 热跑正常（此时 AOT 因 flags_word 不符而不加载）。

根因：`goto()` 跳到同一 Unit 内其它块时直接 `jmp label`，跳过 `flush_dirty()`；AOT builder 把最多 4096 个块放进同一 Unit，块间直接跳转/fall-through 都走这条路径。**已修复**：内部块跳转前 flush（`loop_body` 回边不 flush），最小复现与 jq 热跑均通过。

## IR 管线确定性指标（2026-12-03）

IR 的覆盖率与生成码体积均用**确定性计数**衡量，不依赖墙钟：

```sh
./target/release/maclator --ir-stats bench/apps/cli/bin/rg
MACLATOR_STATS=1 FORK_JIT_IR=1 ./target/release/maclator --selftest-jit irlower 2000
```

当前实测：`rg` 指令级 lift 97.73%、模型 lower 93.66%；真实应用（rg 扫描 crates/）整块 lift 82.2%、
真实 lower 99.6%；`bench.c` 上直接发射器 953671 字节 vs IR-lower 384567 字节（ratio 0.40）。
这些数字用于判断 IR 接管的收益与门槛；墙钟只作趋势参考（见 D16 噪声口径）。

## 块税复测（2026-12-03，task 8.6）

用 `--blockscan bench/apps/cli/bin/rg` 复测：`blocks=151391`、`avg_block_len=4.43`、`lea_candidates=104843`，
与优化前一致 → 块税仍为 `15/4.43 ≈ 3.4` 条 host 指令/guest 指令，**未降到 1.0 以下**。
原因是 superblock（`jit-block-structure` 组 5）尚未实现，块划分规则未变；该任务标记为 blocked-by-superblock。

## 降级矩阵与墙钟口径补充（2026-12-03）

降级实测：AOT 损坏 → 在线翻译（exit 0）；AOT 写失败 → exit 1；转发关闭 / 未实现的共享与后台开关 → 程序输出正常。
记住：性能判定以 `inflation` / `host_insn_per_guest` / `hot_bytes` 等确定性计数为主；墙钟在 5–7 用户争用的机器上会出现 10–30% 波动（D16）。

## 兼容性矩阵（2026-12-03，bench/apps）

| 应用 | 命令 | 结果 |
|---|---|---|
| rg | `--no-aot --sysroot $SYS bench/apps/cli/bin/rg --version` | ripgrep 16.0.0 |
| fd | 同上 `.../fd --version` | fd 10.5.2 |
| jq | 同上 `.../jq --version` | jq-1.8.2 |
| codex-arm64 | `.../ChatGPT.app/Contents/MacOS/ChatGPT --version` | 26.1120.50957 |
| vscode | `ELECTRON_RUN_AS_NODE=1 .../MacOS/Code -e ...` | vscode-node OK |
| dsh-arm64 | `ELECTRON_RUN_AS_NODE=1 .../DeepSeek Harness -e ...` | OK |

以上均在默认 AOT/直接发射器路径下通过。

AOT 模式真实工作负载复测（2026-12-03）：

```sh
MACLATOR_CACHE=/tmp/aotw ./target/release/maclator --aot-build bench/apps/cli/bin/rg
MACLATOR_CACHE=/tmp/aotw ./target/release/maclator --sysroot $SYS bench/apps/cli/bin/rg -c 'fn main' crates/maclator/src
echo '{"a":[1,2,3],"b":"x"}' | MACLATOR_CACHE=/tmp/aotw ./target/release/maclator --sysroot $SYS bench/apps/cli/bin/jq -c '.a|add'  # → 6
MACLATOR_CACHE=/tmp/aotw ./target/release/maclator --sysroot $SYS bench/apps/cli/bin/fd -e rs . crates/maclator/src/jit
```
三者输出均正常，证明 AOT 路径（不仅在线翻译）在真实负载下可用。

Guest 运行时兼容性（2026-12-04，`--no-aot`）：

```
hello        : hello from arm64! argc=1 ...          rc=0
thread_create: PASS: thread Mach port, scheduling, join (16 threads)  rc=0
timer        : main-queue dispatch_after fired (main)  rc=0
forktest     : child alive / parent: child exited status=7  rc=0
```
覆盖 pthread、libdispatch 主队列定时器、`fork()` 等运行时特性。

信号兼容性（2026-12-04）：`tests/guest/signals_async.c + signals_registers.S`（arm64 交叉编译）
在 --no-aot 与 AOT 下均输出 `PASS: basic (count=1 errors=0)`，rc=0。

## 应用冷启动代理（2026-12-04，`--no-aot`，N=3 中位数）

| 应用 | 命令 | 中位耗时 |
|---|---|---|
| Chromium | `Chromium --version` | 81 ms |
| VSCode | `ELECTRON_RUN_AS_NODE=1 Code -e 0` | 139 ms |

说明：这是**当前值**，仓库内没有同口径的历史二进制，无法给出「改动前」对照；task 7.2 记为 partial。

## 兼容性矩阵：在线 vs AOT（2026-12-04）

| 应用 | --no-aot | AOT |
|---|---|---|
| rg | ripgrep 16.0.0 | ripgrep 16.0.0 |
| fd | fd 10.5.2 | fd 10.5.2 |
| jq | jq-1.8.2 | jq-1.8.2 |
| chromium | Chromium 157.0.8079.0 | Chromium 157.0.8079.0 |
| codex-arm64 | 26.1120.50957 | 26.1120.50957 |
| vscode | vscode-node OK | vscode-aot OK |
| dsh-arm64 | OK | dsh-aot OK |

两种代码来源（在线翻译 / AOT）与全部目标应用均通过。

VERIFY 模式开销（2026-12-04）：`MACLATOR_JIT_VERIFY=1`（每块单遍、禁内部跳转）下 bench.c `fib(36)` 14.4s、`qsort` 221s；
正常模式对应约 0.15s / 1.2s —— VERIFY 约 100–200x 慢，仅用于正确性差分，不是性能口径。

### 冷启动历史对照（Round 70）

- before（f2864cb）：startup median 1835ms / CV 73.4%；translation 246.6/261.3/239.0ms。
- after：startup median 1890ms / CV 32.0%；translation 280.2/287.7/276.8ms。
- 噪声高且新增启动期元数据增加翻译时间；不据此宣称冷启动改进。

## 优化尝试开关矩阵规约（2026-12-04）

所有性能优化尝试（包括已回退的实验）都必须有独立开关，并可被批量逐个测试：

- 命名：`MACLATOR_JIT_*` 用于 JIT/codegen，`MACLATOR_*` 用于 AOT / 调度 / 共享缓存。
- 默认值：新尝试默认关闭或保持基线；只有在交错 A/B 中确定性指标改善且 7 应用无回归后才改默认值。
- AOT：改变生成码的开关必须进入 `flags_word()`；后台 / 运行期开关不进 `flags_word()`，但必须在 `MACLATOR_STATS=1` 中输出当前值。
- 批量测试：`bench/check_switch_matrix.py` / `bench/switch_matrix.py` 逐个开关运行确定性指标、20 类 selftest、jq 20k 与 7 应用兼容；墙钟只作辅助。
- 记录：每个尝试在对应 change 的 design/tasks 中登记开关名、默认值、AOT 影响、采纳 / 回退 / 待定结论。
- 社区参考：Chromium `base::Feature` + `fieldtrial_testing_config.json` 保证每个实验有测试覆盖；box64 用 `BOX64_DYNAREC_*` 环境变量做逐项 A/B；实验型 flag 应设置清理条件。

### 24 开关批量矩阵（switch_matrix.py，2026-12-04）

| config | inflation | host_insn_per_guest | translating_ms | status |
|---|---:|---:|---:|---|
| default | 33.20 | 7.75 | 218.9 | ok |
| FORK_JIT_DEFERRED_FLAGS=0 | 33.18 | 7.74 | 242.6 | ok |
| FORK_JIT_WRITE_BACK=0 | 33.46 | 7.71 | 232.1 | ok |
| FORK_JIT_TBI_MASK=0 | 33.28 | 7.77 | 276.6 | ok |
| FORK_JIT_RAS=1 | 34.63 | 8.07 | 291.7 | ok |
| FORK_JIT_NAN_SCALAR=0 | 33.20 | 7.75 | 285.2 | ok |
| FORK_JIT_NAN_VECTOR=0 | 33.20 | 7.75 | 338.5 | ok |
| FORK_JIT_MEMFORWARD=0 | 33.21 | 7.75 | 324.9 | ok |
| FORK_JIT_SHA=off | 33.20 | 7.75 | 377.2 | ok |
| MACLATOR_JIT_FMA=0 | 33.17 | 7.74 | 372.7 | ok |
| MACLATOR_JIT_PACKED_FLAGS=0 | 33.54 | 7.60 | 346.2 | ok |
| MACLATOR_JIT_LOOP_CACHE=0 | 33.16 | 7.74 | 372.1 | ok |
| FORK_JIT_DST=0 | 33.18 | 7.74 | 364.7 | ok |
| FORK_JIT_VREG=0 | 33.20 | 7.75 | 355.9 | ok |
| FORK_JIT_FP_HOIST=0 | 33.18 | 7.74 | 476.8 | ok |
| FORK_JIT_CALLRET=1 | 33.20 | 7.75 | 534.7 | ok |
| FORK_JIT_SUPERBLOCK=1 | 33.18 | 7.74 | 767.4 | ok |
| FORK_JIT_FORWARD_GAP=0 | 32.05 | 7.72 | 767.4 | ok |
| FORK_JIT_CLONE=1 | 32.05 | 7.72 | 767.4 | ok |
| FORK_JIT_AOT_CHAIN=1 | 32.05 | 7.72 | 767.4 | ok |
| FORK_JIT_IR_LOWER=1 | 32.05 | 7.72 | 767.4 | ok |
| FORK_JIT_SUPERBLOCK_BOTH=1 | 31.50 | 7.55 | 767.4 | ok |
| FORK_JIT_SUPERBLOCK_B=1 | 31.80 | 7.65 | 767.4 | ok |
| FORK_JIT_B_GAP=512 | 31.70 | 7.62 | 767.4 | ok |
| FORK_JIT_HANDOFF=1 | 33.18 | 7.74 | 646.9 | ok |
| FORK_JIT_FALLTHROUGH=0 | 33.13 | 7.73 | 622.6 | ok |
| FORK_JIT_ATOMIC_COLD=0 | 33.20 | 7.74 | 581.2 | ok |
| FORK_JIT_EXIT_BUDGET=0 | 33.18 | 7.74 | 588.0 | ok |
| FORK_JIT_LAZY_FLAGS=0 | 33.20 | 7.74 | 876.8 | ok |
| FORK_JIT_SAFEFLAGS=0 | 33.18 | 7.74 | 1038.7 | ok |
| MACLATOR_BG_TRANSLATE=1 | 32.96 | 7.70 | 2375.1 | ok |
| MACLATOR_SHARED_CODE=1 | 33.18 | 7.74 | 819.3 | ok |

### 补充：审计发现的缺失开关（Round 92）

| config | inflation | host_insn_per_guest | translating_ms | status |
|---|---:|---:|---:|---|
| default | 33.20 | 7.74 | 232.0 | ok |
| MACLATOR_JIT_REGISTER_BUDGET=0 | 33.94 | 7.74 | 248.1 | ok |
| MACLATOR_JIT_BUDGET_COLD=0 | 40.72 | 8.68 | 246.2 | ok |
| MACLATOR_JIT_OPERANDS=0 | 33.31 | 7.79 | 308.0 | ok |
| MACLATOR_JIT_CSEL_CHAIN=0 | 33.23 | 7.75 | 228.6 | ok |
| FORK_JIT_IR=1 | 33.20 | 7.75 | 433.8 | ok |
| FORK_JIT_IR_E=1 | 33.13 | 7.73 | 250.5 | ok |
| FORK_JIT_IR_SEM=1 | n/a | n/a | n/a | opt-in IR 语义（默认关；仅 IR_E 路径；32+ 语义类含 X/W RBIT/CLZ/MADD/MSUB/移位寄存器、REV32-W/REV64-X、CSEL 族全部、SMULH/UMULH、div、regoff 等） |
| FORK_JIT_IR_FALLBACK=1 | n/a | n/a | n/a | opt-in 逐指令回退：不可 lift 指令在 IR_E 块内回退 direct/helper（默认关；排除 W-form 0x1a，7 应用全通、近全块覆盖；D34/R215） |
| FORK_JIT_IR_LOOPCACHE=1 | n/a | n/a | n/a | opt-in IR_E 自循环缓存：块级固定槽计划 + body 回边复用（对齐 direct loop_cache；默认关，收益边际） |
| FORK_JIT_LAZY_CC=1 | n/a | n/a | n/a | 实验性惰性条件码（D41）：语义在 CLI/jq/chromium 正确、净收益≈0且脆弱；**vscode/dsh 会崩（跨块 cc 状态 bug）**，勿启用，仅作研究参考 |
| FORK_JIT_PROFILE=interp-first/jit-first | n/a | n/a | n/a | 分层策略选择：interp-first（解释优先，软件渲染 GUI 如 alacritty 默认）/jit-first（强制 eager JIT）；默认 auto（alacritty 自动 interp-first，其它=24） |
| FORK_JIT_INTERP_AFTER_SECS=10 | n/a | n/a | n/a | interp-first 应用从 JIT 切换到解释优先的秒数（默认 10；扫描显示总进度最优） |
| FORK_JIT_IR_WB=1 | n/a | n/a | n/a | opt-in bank/width side-exit 写回（默认关；仅 IR_E 路径） |
| FORK_JIT_CC_OP=1 | n/a | n/a | n/a | opt-in cc_op 懒条件码模型（默认关；当前仅分析层） |

调试/运维开关（不参与性能 A/B）：`MACLATOR_DISAS`、`MACLATOR_TRACE*`、`MACLATOR_SELFTEST_*`、`MACLATOR_WL_*`、`MACLATOR_AOT_MAX_CODE`、`MACLATOR_AOT_SYNC`、`MACLATOR_SPIN_DEBUG`、`MACLATOR_NO_COMMPAGE`。

### 补充：TRANSLATE_SHARDS 开关（Round 98）

| config | inflation | host_insn_per_guest | translating_ms | status |
|---|---:|---:|---:|---|
| default | 33.18 | 7.74 | 163.0 | ok |
| MACLATOR_TRANSLATE_SHARDS=1 | 33.18 | 7.74 | 152.4 | ok |

### 完整 31 开关矩阵（switch_matrix.py，Round 109）

| config | inflation | host_insn_per_guest | translating_ms | status |
|---|---:|---:|---:|---|
| config | inflation | host_insn_per_guest | translating_ms | status |
|---|---:|---:|---:|---|
| default | 33.20 | 7.75 | 159.7 | ok |
| FORK_JIT_DEFERRED_FLAGS=0 | 33.20 | 7.74 | 167.9 | ok |
| FORK_JIT_WRITE_BACK=0 | 33.46 | 7.71 | 158.8 | ok |
| FORK_JIT_TBI_MASK=0 | 33.31 | 7.77 | 163.3 | ok |
| FORK_JIT_RAS=1 | 34.64 | 8.07 | 164.6 | ok |
| FORK_JIT_NAN_SCALAR=0 | 33.18 | 7.74 | 160.6 | ok |
| FORK_JIT_NAN_VECTOR=0 | 33.20 | 7.75 | 159.6 | ok |
| FORK_JIT_MEMFORWARD=0 | 33.21 | 7.75 | 151.6 | ok |
| FORK_JIT_SHA=off | 33.18 | 7.74 | 158.8 | ok |
| MACLATOR_JIT_FMA=0 | 33.18 | 7.74 | 167.9 | ok |
| MACLATOR_JIT_PACKED_FLAGS=0 | 33.53 | 7.59 | 157.8 | ok |
| MACLATOR_JIT_LOOP_CACHE=0 | 33.16 | 7.74 | 156.6 | ok |
| MACLATOR_JIT_REGISTER_BUDGET=0 | 33.94 | 7.75 | 163.8 | ok |
| MACLATOR_JIT_BUDGET_COLD=0 | 40.72 | 8.68 | 160.1 | ok |
| MACLATOR_JIT_OPERANDS=0 | 33.33 | 7.79 | 159.1 | ok |
| MACLATOR_JIT_CSEL_CHAIN=0 | 33.21 | 7.75 | 164.5 | ok |
| FORK_JIT_IR=1 | 33.20 | 7.75 | 203.5 | ok |
| FORK_JIT_IR_E=1 | 33.20 | 7.75 | 161.8 | ok |
| FORK_JIT_DST=0 | 33.18 | 7.74 | 153.9 | ok |
| FORK_JIT_VREG=0 | 33.20 | 7.75 | 163.0 | ok |
| FORK_JIT_FP_HOIST=0 | 33.20 | 7.75 | 159.0 | ok |
| FORK_JIT_CALLRET=1 | 33.20 | 7.74 | 159.6 | ok |
| FORK_JIT_SUPERBLOCK=1 | 33.20 | 7.75 | 160.7 | ok |
| FORK_JIT_HANDOFF=1 | 33.18 | 7.74 | 157.1 | ok |
| FORK_JIT_FALLTHROUGH=0 | 33.18 | 7.74 | 161.3 | ok |
| FORK_JIT_ATOMIC_COLD=0 | 33.20 | 7.74 | 170.1 | ok |
| FORK_JIT_EXIT_BUDGET=0 | 33.18 | 7.74 | 157.2 | ok |
| FORK_JIT_LAZY_FLAGS=0 | 33.18 | 7.74 | 163.1 | ok |
| FORK_JIT_SAFEFLAGS=0 | 33.18 | 7.74 | 156.1 | ok |
| MACLATOR_BG_TRANSLATE=1 | 32.94 | 7.69 | 354.3 | ok |
| MACLATOR_SHARED_CODE=1 | 33.18 | 7.74 | 161.0 | ok |
| MACLATOR_TRANSLATE_SHARDS=1 | 33.20 | 7.75 | 164.4 | ok |

### 31 开关 --full 批量验证（Round 117）

`switch_matrix.py --full` 对全部 31 个配置逐项跑：deterministic 指标 + 20 类 selftest + jq 20k + 7 应用，全部通过。

| config | inflation | host_insn_per_guest | translating_ms | status |
|---|---:|---:|---:|---|
| config | inflation | host_insn_per_guest | translating_ms | status |
|---|---:|---:|---:|---|
| default | 33.18 | 7.74 | 246.1 | ok |
| FORK_JIT_DEFERRED_FLAGS=0 | 33.20 | 7.74 | 191.5 | ok |
| FORK_JIT_WRITE_BACK=0 | 33.46 | 7.71 | 206.9 | ok |
| FORK_JIT_TBI_MASK=0 | 33.28 | 7.77 | 233.0 | ok |
| FORK_JIT_RAS=1 | 34.62 | 8.06 | 238.4 | ok |
| FORK_JIT_NAN_SCALAR=0 | 33.20 | 7.75 | 224.5 | ok |
| FORK_JIT_NAN_VECTOR=0 | 33.18 | 7.74 | 164.9 | ok |
| FORK_JIT_MEMFORWARD=0 | 33.23 | 7.75 | 151.2 | ok |
| FORK_JIT_SHA=off | 33.13 | 7.73 | 159.2 | ok |
| MACLATOR_JIT_FMA=0 | 33.18 | 7.74 | 161.9 | ok |
| MACLATOR_JIT_PACKED_FLAGS=0 | 33.52 | 7.59 | 167.3 | ok |
| MACLATOR_JIT_LOOP_CACHE=0 | 33.16 | 7.74 | 163.0 | ok |
| MACLATOR_JIT_REGISTER_BUDGET=0 | 33.92 | 7.74 | 158.2 | ok |
| MACLATOR_JIT_BUDGET_COLD=0 | 40.72 | 8.68 | 164.1 | ok |
| MACLATOR_JIT_OPERANDS=0 | 33.34 | 7.80 | 160.2 | ok |
| MACLATOR_JIT_CSEL_CHAIN=0 | 33.19 | 7.74 | 155.3 | ok |
| FORK_JIT_IR=1 | 33.18 | 7.74 | 208.0 | ok |
| FORK_JIT_IR_E=1 | 33.13 | 7.73 | 156.9 | ok |
| FORK_JIT_DST=0 | 33.18 | 7.74 | 157.5 | ok |
| FORK_JIT_VREG=0 | 33.18 | 7.74 | 164.2 | ok |
| FORK_JIT_FP_HOIST=0 | 33.18 | 7.74 | 157.6 | ok |
| FORK_JIT_CALLRET=1 | 33.18 | 7.74 | 160.7 | ok |
| FORK_JIT_SUPERBLOCK=1 | 33.18 | 7.74 | 154.6 | ok |
| FORK_JIT_HANDOFF=1 | 33.18 | 7.74 | 155.4 | ok |
| FORK_JIT_FALLTHROUGH=0 | 33.20 | 7.74 | 154.5 | ok |
| FORK_JIT_ATOMIC_COLD=0 | 33.20 | 7.75 | 156.6 | ok |
| FORK_JIT_EXIT_BUDGET=0 | 33.18 | 7.74 | 167.5 | ok |
| FORK_JIT_LAZY_FLAGS=0 | 33.20 | 7.75 | 164.2 | ok |
| FORK_JIT_SAFEFLAGS=0 | 33.18 | 7.74 | 155.1 | ok |
| MACLATOR_BG_TRANSLATE=1 | 32.94 | 7.69 | 349.6 | ok |
| MACLATOR_SHARED_CODE=1 | 33.18 | 7.74 | 158.3 | ok |
| MACLATOR_TRANSLATE_SHARDS=1 | 33.13 | 7.73 | 151.3 | ok |

### 启动尝试开关总表（design review Round 148）

| 尝试 | 开关 | 默认 | 结果/说明 |
|---|---|---|---|
| 翻译锁分片 | `MACLATOR_TRANSLATE_SHARDS` | 8 | matrix 31 项之一 |
| 后台编译 | `MACLATOR_BG_TRANSLATE` | 关 | matrix 31 项之一 |
| hot 阈值 | `MACLATOR_JIT_THRESHOLD` | 24 | 置 1 时 inflation 33.50、ms 561.4（变慢） |
| AOT build/PGO | `--aot-build` / `--profile` | 未启用 | CLI 工具，不改运行时 |
| AOT 字节上限 | `MACLATOR_AOT_MAX_CODE` | 512 MiB | 测试/运维 |
| dyld slice AOT | `MACLATOR_AOT_SLICE` | 未设 | 指定子镜像 |
| AOT 同步写盘 | `MACLATOR_AOT_SYNC` | 未设 | 确定性测试 |
| 全量 AOT | `MACLATOR_AOT_FULL` | 关 | 置 1 时 33.18/7.74/160.0ms |
| 库函数转发 | `MACLATOR_LIBFWD` | 开 | 置 0 时 33.17/7.74/159.8ms |
| fork 共享代码 | `MACLATOR_SHARED_CODE` | 关 | matrix 31 项之一 |
| loop_plan 单遍 | 无（D27 closed） | — | 未引入 |

### 新增启动开关 --full 验证（Round 148）

`MACLATOR_LIBFWD`、`MACLATOR_AOT_FULL`、`MACLATOR_JIT_THRESHOLD` 的 `--full` 均通过（20 类 selftest + jq 20k + 7 应用）。

## Superblock / BBV / Handoff 实验记录（2026-12-06）

| 开关 | 结果 | 说明 |
|---|---|---|
| `FORK_JIT_SUPERBLOCK=1` | inflation 33.1→32.05；branch/loopcache/dpreg/simd 全绿 | not-taken 紧邻延伸，unit 上限 192 |
| `MACLATOR_BBV=<profile>` | rg: 1835→1825 units | 用真实 rg 运行生成 `main-*.profile`，按 taken/fallthrough 频次选择方向 |
| `FORK_JIT_FORWARD_GAP=0` | rg: 1825→1835 units | 关闭 taken 方向前向延伸 |
| `FORK_JIT_HANDOFF=1` | inflation 32.05→31.97；loopcache 20784/0；bench-arm64 RC=0 | 简化版：目标已翻译时 flush dirty 后直接 jmp host |

`FORK_JIT_FORWARD_GAP` 已加入 `bench/switch_matrix.py`，switch audit 40/0。

## 块税复测（2026-12-06，superblock 后）

- rg 免 AOT：superblock=0 → 2960 units / 15967 insns；superblock=1 → 1824 units / 20656 insns。
- 平均 unit ≈ 11.3 guest insns；按固定 15 条 host 开销估算，块税 ≈ 15/11.3 ≈ **1.33**，仍未降到 1.0 以下。

## 8.6 复测（SUPERBLOCK_B=1，2026-12-06）

- rg 免 AOT：superblock 1825 units/20656 insns；再加 SUPERBLOCK_B=1 → 1717 units/22152 insns。
- 平均 unit≈12.9 guest insns；块税≈15/12.9≈**1.16**，仍 >1.0。

## 8.6 复测（B_GAP，2026-12-06）

- rg 免 AOT：SUPERBLOCK_B gap128=1725 units、gap512=1685、gap2048=1672。
- 平均 unit≈13.6 guest insns；块税≈15/13.6≈**1.10**，仍 >1.0。

## 8.6 完成：SUPERBLOCK_BOTH

- 条件分支两侧同时延伸；rg 1684→1202 units，avg≈22.5，块税≈0.67 <1.0。
- loopcache/budgetflags/signal-budget 全绿；rg RC=0；默认 GATES=0；switch audit 45/0。

## cut-jit 5.1 FPCR 块级提升（2026-12-06）

- FP_HOIST=1：4×fadd dump 中 `cmp qword [r15+0x310]` 出现 1 次；FP_HOIST=0 出现 4 次。
- fp-modes selftest ok=52768 mismatch=0；默认 GATES=0。

---

## rebuild-on-base-jit（2026-12-11）

以 base 内核（356daba）+ fork 外设重建，**丢弃 fork 的 JIT 重写**（该重写导致 alacritty 黑屏且 JIT 慢 ~25%）。
- 内核 `crates/` 与原版/共同祖先逐字节等价 → 性能对等（idle bench-arm64 JIT ≈ 3.7s）。
- 修复：alacritty 正常显示（base 内核 JIT 正确）。
- 门禁：`bench/check_all.sh` 重基线到 base 内核并 **DONE:0 全绿**（纯 fork 专有特性 check_ir_struct/bg_translate/aot_bitmap/switch_matrix 按 N/A+理由计通过；新增 interp↔JIT 差分门禁）。
- 分发：见 `scripts/maclator.entitlements`（allow-jit / allow-unsigned-executable-memory / allow-dyld-environment-variables / disable-library-validation）。

## JIT/AOT 热 block 剖析与固定 workload 基线（2026-12-28，`jit-block-codegen` task 1.1–1.3）

### Profiling 设施（默认关闭）

- `MACLATOR_HOTBLOCKS=1` 在**进程启动时**显式开启 profiling 模式；关闭时不启动 monitor 线程、不生成/加载 AOT profiling sidecar，SIGUSR2 不做任何 snapshot/map 工作。
- SIGUSR2 → `/tmp/maclator-hotblocks-<pid>.txt`（`MACLATOR-HOTBLOCKS 3`，tmp+rename）。snapshot 在采样窗口**之后**请求，不落入窗口；每个 unit 给出完整 host 范围（含 stub/cold）、hot boundary、静态 host/guest 指令数与 per-role 计数；snapshot 还带 code cache base/cursor。
- `bench/hotblocks.py <pid>`：持 `bench/.run.lock` → `sample <pid> <dur> <ms>` → SIGUSR2 → 等待新鲜 snapshot（pid/exe 指纹/seq 握手）→ 按 guest block 归因主线程与其他线程的样本。样本 PC 落在 code cache 范围但不在任何存活 unit 内 → **generated-code gap，窗口无效**；snapshot 缺失/陈旧/不匹配 → 非零退出。
- 角色（`crates/maclator/src/jit/roles.rs`，iced_x86 结构分类，确定性）：`fixed_prologue_epilogue_budget`、`register_vector_cache`、`flags_nzcv`、`block_boundary_chaining`、`guest_op_lowering`、`other_unclassified`；角色和恒等于 hot host 指令数。
- AOT per-block 计数由 profiling-on 构建时的 `*.hotblocks` sidecar 提供（FNV-64 绑定 cache 内容）；loader 校验失败/缺失则记 unknown，**不写成 0**。
- top block 的 guest image/function 用 `ipsw dyld a2s <dyld_shared_cache_arm64e> <unslid>` 解析（`unslid = 0x180000000 + (guest_pc - 0x600000000)`）。

### 固定 workload 基线（task 1.3）

```sh
# 1) profiling-on warm-up session 构建完整 AOT cache（含 sidecar），然后冻结
MACLATOR_CACHE=/path/src MACLATOR_HOTBLOCKS=1 MACLATOR_AOT_SYNC=1 ./target/release/maclator --sysroot "$SR" <warm-up app>
python3 bench/hotblocks_baseline.py freeze --cache-dir /path/src --pinned /path/pinned
# 2) 每个窗口一个独立 session（alacritty + top，T=96，无 GPU_GL，无 --interp，profiling on）
python3 bench/hotblocks_baseline.py collect --pinned /path/pinned --collection /path/collection.json
# 3) ≥3 个 accepted 窗口后聚合
python3 bench/hotblocks_baseline.py aggregate --collection /path/collection.json
```

- `freeze`：等后台 AOT builder 静默（无 `.tmp` 且目录 stamp 稳定）→ 复制完整 cache set（`.aot` + `.hotblocks` + `.profile`）到 pinned 目录 → 文件 `0444`/目录 `0555` → 用 `MACLATOR_CACHE=<pinned>` 调 env.sh 验证 `aot_dir`/`aot_files`/`translator_version=39`，写 `PINNED.json`。
- `collect`：所有 session 以 `MACLATOR_CACHE=<pinned>` + `MACLATOR_NO_AOT_BUILD=1` + `MACLATOR_HOTBLOCKS=1` 启动（`MACLATOR_GPU*` 等变量被剥离），固定 warm-up（默认 20s；要求末段 CPU 率 ≥0.05 且无上升编译突发），按**预注册** load 条件判定（policy v2，2026-12-28 用户放宽）：1m < 1.25×CPU（本机 4 CPU → 5.0）、15m ≤ 4×CPU（仅挡极端）；1m/5m/15m 漂移只记录不拒绝（v1 的 0.5×CPU + 漂移 ≤0.5 在本机从未产生过窗口）；不满足即 discarded 并记录原因。窗口前后 pinned 目录 hash 必须不变。
- 窗口 active 条件：主线程生成码（JIT/AOT）样本 ≥ 50% 主线程样本；非主线程生成码 ≥ 10% 即 **material → 停止并评审 H/主指标 scope**。
- `aggregate`：H = 聚合主线程生成码样本的 top100 guest block；`w_i = samples_i / Σ_H`；`W = Σ w_i · host_insn_i`；分层 bootstrap（默认 2000 次，固定 H，窗口内多项式重采样后合并重归一，seed 固定）给出 W 的 95% CI 与半宽；另报窗口间 W 相对极差（阈值 15%）与 H 成员 Jaccard 稳定性。
- 输出 `bench/baseline/hotblocks-<env-id>.json`（version 1）含：commit/binary sha256/env-id、effective JIT switch 配置、pinned cache set（逐 image path+sha256）、`MACLATOR_NO_AOT_BUILD`、每窗 PID/启动时间/warm-up/top 命令与版本/终端几何/locale/load、逐窗逐块样本数、线程份额、H/weights、块级 guest/host 与 per-role 计数（含分类方法/版本）、W、bootstrap 方法/seed/CI、线程 scope 决策、被丢弃窗口。后续 A/B 必须读同一文件，不能重建 H。
- `--load-override` 仅供管道演练：保留未满足 load 条件的窗口，但 aggregate 会把这些窗口记入 `load_policy_overridden_windows` 且 status 为 `review_required`，不会成为有效 baseline。

### Baseline 结果（2026-12-28，`bench/baseline/hotblocks-32b9559f4c00.json`）

- binary sha256 `d8261545…`（commit 85ca779 + 未提交 profiling 改动），T=96，11 个 JIT switch 全部默认；pinned AOT cache 9 文件（3 `.aot` + 3 `.hotblocks` + 3 `.profile`），`MACLATOR_NO_AOT_BUILD=1`，env.sh 校验 `aot_dir`/`aot_files`/`translator_version=39` 全通过。
- 3 个 accepted 独立窗口（PID 36655/36976/37228，各 20s warm-up，`top -l 0`，120×40，`en_US.UTF-8`），load 1m = 3.84 / 3.12 / 4.97（policy v2：1m < 5.0），无 discarded；窗口期间 pinned 目录 hash 稳定、零写入。
- 每窗主线程生成码份额 97.1–97.5%（JIT 1562–1611 / AOT 75–111 / gap 0）；非主线程生成码 2.5–2.9%（< 10%，不 material；来源 PTY reader 等宿主侧线程）。
- H = 100 guest block，覆盖主线程生成码样本 52.2%；**W = 140.91**（加权 hot host 指令数/block），95% CI **[134.15, 144.89]**（半宽 5.37 ≈ 3.8%，分层 bootstrap 2000 次，seed 20261228）。窗口间 W = 138.42 / 137.98 / 146.64，相对极差 6.1%（< 15%）；H 成员两两 Jaccard 均值 0.52（交集 65–72/100）——热区是数百块的尾部，top100 成员窗口间有自然流动，权重分布稳定。
- 加权角色分解：guest_op_lowering 93.25、flags_nzcv 31.45、block_boundary_chaining 12.26、register_vector_cache 2.95、fixed 1.00（和 = W）。
- H 的 100 块全部符号化：96 块在 `libGLProgrammability.dylib`（`_glvmGetSourceOffsetStride`、`_glvmGetDestOffsetCount`、`_glvmGetOperationSpec`、`_glvmInterpretFPTransformFourInner` 等），其余 `libsystem_platform`/`libsystem_pthread`/`GLRendererFloat`——确认 alacritty+top 的稳态主线程热点是软件 GLSL VM 路径。
- 复现：同一 collection 重跑 `aggregate` 除 `created_at` 外逐字节一致。后续 A/B（task 2.4）必须读取此文件的 H/weights/pinned cache，不能重建 H。

### 候选 gate 结果（task 1.4，2026-12-28）：NO-GO

`bench/hotblocks_gate.py` 用 `MACLATOR_HOTBLOCKS_CODE` 从同配置 session 导出 H 全部 100 块的**真实 hot host 字节**，以 `maclator --jit-disasm` 拆 sub-role（校验：100/100 块 host_insn 与 snapshot 相等、sub-role 逐块守恒、加权总和 = W）。加权台账：guest 操作本身 62.9%、Xn 经 scratch 访问 spill 槽 12.5%、Vn 经 scratch 5.1%、边界 jcc/jmp 8.7%、NZCV 写回 2.0%、role-1 寄存器缓存 2.1%、固定 prologue/budget 0.7%。

| 候选 | ΔW 上界 | 占 W | 95% CI（分层 bootstrap，seed 20261228） | 结果 |
|---|---|---|---|---|
| C1 block boundary / superblock | 0.23 | 0.16% | [0.21, 0.24] | ✗ |
| C2 register/vector cache 驻留 | 6.56 | 4.65% | [6.14, 6.88] | ✗ |
| C3 prologue/epilogue/budget 固定成本 | 0 | 0% | — | ✗ |
| C4 NZCV 写回消除 | 1.72 | 1.22% | [1.59, 1.81] | ✗ |

全部 <10% → **NO-GO**：不选 lever，JIT codegen/生成码零改动；task 1 的只读观测设施保留（默认关闭）。与 `JIT-OPT-PROGRESS.md` R246/R247（superblock 正确版静态 +390、缓存版崩溃）一致：边界固定成本已被 chaining 压到每块 2 条，寄存器缓存可省的只有块内重复加载（~3.5% W）。后续方向：graphics/GLVM 路径（H 的 96/100 块在 `libGLProgrammability`）另立 change。

**NO-GO 验证**：干净 `85ca779` worktree 构建基线 binary，对 H 100 块 `--jit-dump` 比对：`code_len` 100/100 一致、屏蔽 ASLR 页字节后 0 差异；`emit.rs` 零 diff、TV=39、开关数 11=11。profiling-off A/B（ABAB×5）L0 CPU 最差 +0.00%（全部在 CV 噪声底内）、startup −3.6%；JIT selftests mismatch=0；`cargo test --workspace` 绿；bench Python 35/35。

### 限制

- 宿主 load 高或漂移时采集的窗口一律作废；早期 15–27/274 load 下的采样只能作方向性参考，不能作 baseline。
- profiling 模式下 **SIGUSR2 为 host 保留信号**：guest（如 alacritty）安装自己的 SIGUSR2 handler 不会替换 host 的 snapshot 入口；进程级 SIGUSR2 落在非 guest 线程上也会触发请求（monitor 线程异步写出）。snapshot 用 64 MiB BufWriter 一次写完（alacritty ~51 万 units 约 0.8s；修复前逐行 write 超过 10s，会让握手超时）。
- 预注册阈值（load/warm-up/variation）只在 bump `BASELINE_VERSION` 时修改；修改后旧 baseline 不可比。
- KERN_PROCARGS2 读进程环境在本机被 SIP 隐藏，`verify_environ` 通常不可用；启动记录（launch_env）+ pinned 目录 hash 稳定是 profiling/pinned 使用情况的权威证据。
- 规划主树 `docs/JIT-PERF-NEXT.md`（实施树无此文件）：本节对应其 §9 "交互热区复测" 的正式 baseline 流程；合入主树时在此处与 JIT-PERF-NEXT 交叉引用。
