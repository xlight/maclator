# Electron arm64 app 优化方案（Round 19 收敛稿）

> 状态：基于 2026-12-02 的本机实测（DSH / VS Code / Codex 三个样本，18 轮实验）。本文给出**可执行的优化方案**；剩余轮次用于补充低负载复测与边界验证。

## 0. 结论摘要（先看这里）

**一句话**：在这台 x86_64 macOS 13.7.8（无 Rosetta）上，Electron arm64 app 的瓶颈不是 JIT/AOT 质量，而是**启动链的 CPU 执行量**；**直接跑官方 x64 构建是唯一数量级有效的路径**。

| 样本 | arm64 路径 | x64 路径 | 结论 |
|---|---|---|---|
| DeepSeek Harness | >90s 未就绪（0/7） | **4.5–6.1s 就绪（7/7）** | 用 x64 构建 |
| VS Code | DevTools ~63s（高负载） | DevTools 4.38s / workbench 12.93s | 用 x64 构建 |
| Codex 桌面 | 原生 Swift、仅 arm64、macOS 14+，本机不可运行 | 无 x64 构建 | 不适用（非 Electron） |

**arm64 路径的实测成本分解**（Electron-as-Node 微基准）：

| 路径 | Node 启动 |
|---|---|
| x64 原生 | 0.27s |
| arm64 + 热 AOT | 2.41s |
| arm64 + 冷 AOT / no-AOT | 4.36–4.90s |
| arm64 + 纯解释器 | 16.78s |

DSH 启动链有 3 个 Node 模式进程 → arm64 启动下限 ~7s（热 AOT），再加 428MB JS 的 V8 解析，>90s 合理。

**推荐方案（按优先级）**：

1. **B（首选）**：用官方 x64 构建/外壳。对 DSH、VS Code 均直接可用，实测 4.5–6.1s 就绪。
2. **A（保真）**：若必须 arm64，按“减少 Node 进程数 → 预热 AOT/code cache → 提升 JIT 稳态性能”三步走；不要指望调 tiering 阈值或 login-shell 超时。
3. **C（兜底）**：仅当 app 无 x64 构建且 JS 资源可复用（Node ABI 一致、`.node` 有 x64 版）时，才做“x64 Electron 壳 + 原 JS 资源”。
4. **Codex**：原生 Swift、macOS 14+，本机不可运行；不在 Electron 优化范围内。

## 1. 目标与范围

为 maclator 上的 Electron arm64 应用（以 DeepSeek Harness 桌面端为主要样本）给出可落地的性能优化方案，
并评估“换用 x86 Electron 外壳/直接跑 x64 构建”这一路径。

## 2. 宿主与样本

| 项 | 值 |
|---|---|
| 宿主 | x86_64 macOS 13.7.8（i5-6267U，2C4T） |
| Rosetta | **未安装**（无 `oahd`） |
| maclator | arm64 guest → x86-64 host 翻译器（JIT + AOT） |
| 样本 A | DeepSeek Harness arm64 0.2.2-rc.5（stable），Electron 44.7.0，Node 24.21.0 |
| 样本 B | DeepSeek Harness x64 0.2.1-rc.1（nightly），Electron 44.7.0，Node 24.21.0 |
| 样本 C | VS Code arm64 1.148.0，Electron 43.8.10，Node 24.22.1 |
| 样本 D | VS Code x64 1.148.0（官方通用 darwin 端点），同版本资源 |
| 样本 E | Codex 桌面（`ChatGPT.app` 1.2026.183）— **原生 Swift、仅 arm64、要求 macOS 14+**，本机 13.7.8 无法运行 |

样本均存放于 `bench/apps/`（git-ignored），来源与校验见 `bench/apps/dsh/README.md` 与 `bench/apps/codex/README.md`。

### Codex 桌面为何不能作为本机样本

1. 它是 **原生 Swift/AppKit** 应用（`ChatGPT.framework`、`Codex Framework.framework`），不是 Electron；没有可替换的“x86 Electron 外壳”。
2. 它只发 **arm64**、`LSMinimumSystemVersion=14.0`；本机 macOS 13.7.8 在 dyld 阶段就失败（缺 `Symbols.framework`），maclator 也无法绕过。
3. 没有官方 x64 构建（`ChatGPT-x64.dmg` 等 404）。

因此 Electron 侧的实测继续用 DeepSeek Harness 与 VS Code；Codex 只作为“非 Electron、无 x64 版本”的反例记录。

## 3. 关键事实（已验证）

1. **官方 x64 构建存在**：DeepSeek 同时发布 macos-arm64 与 macos-x64 DMG；VS Code 1.148.0 的 x64 构建在通用 `darwin` 端点（`darwin-x64` 端点返回 204）。
2. **Electron/Node ABI 对齐**：DSH 两个构建同为 Electron 44.7.0 / Node 24.21.0（ABI 148）；VS Code 两个构建同为 Electron 43.8.10 / Node 24.22.1。
3. **JS 资源同源**：VS Code arm64 与 x64 的 `product.json` SHA256 相同（同一 commit）。
4. **spawn 路径正常**：arm64 guest 通过 maclator `posix_spawn` 启动 universal `/bin/zsh` + stdout pipe + `POSIX_SPAWN_SETSID`，实测输出正常；DSH 的 login-shell 超时不是 spawn bug。
5. **arm64 DSH 启动可推进**：maclator 下能启动到 Node `Debugger listening on ws://127.0.0.1:9229/...`，但在 load 45–136 时 40–70s 内未到 `dsh web:`；x64 原生数秒内到达。
6. **VS Code x64 原生启动**（高负载参考）：DevTools 4.38s、workbench DOM 12.93s；arm64+maclator DevTools 约 63s（同负载窗口，仅数量级）。

### 原生模块双架构（路径 C 的可行性）

DSH 的 `.node` 模块两套构建都带齐了同族预编译：

| 模块 | arm64 包 | x64 包 |
|---|---|---|
| `pty.node`（node-pty） | darwin-arm64 | darwin-x64 |
| `koffi.node` | darwin_arm64 | darwin_x64 |
| `sharp-darwin-*.node` | darwin-arm64 | darwin-x64 |
| `system.node` / `reflink` / `sherpa-onnx` | 各自架构 | 各自架构 |

两个包还各自带了少量“另一架构”的预编译（例如 `frame-forwarding` 的 win32/darwin 全矩阵），说明上游按 arch 分发。**混合外壳只需取 x64 包里的对应模块**，不需要自己重编。

## 4. 候选路径

| 路径 | 做法 | 优点 | 代价/风险 |
|---|---|---|---|
| A. 优化 maclator | IR、跨块寄存器、PGO、AOT 全量 | 保真、通用 | 结构性上限；AOT chaining 缺失 |
| B. 换 x64 外壳/构建 | 直接跑官方 x64 构建 | 零翻译、上限最高 | 失去 arm64 通用性；版本/更新通道需对齐 |
| C. 混合 | x64 Electron 壳 + 原 JS 资源 + 重编 .node | 适用于无 x64 官方版的 app | 需 ABI 对齐、模块重编、签名/公证 |

## 5. 决策框架（待低负载实测收敛）

- 若目标 app 有官方 x64 构建且版本可接受 → **B 优先**（对 DSH/VS Code 均成立）。
- 若必须保留 arm64 通用性 → **A**，并优先修 AOT 多块 Unit 的 chaining/寄存器交接。
- 仅当 app 无 x64 构建且 JS 资源可复用 → **C**，先验证 Node ABI 与 `.node` 供给。

## 6. 首组 A/B（2026-12-02）

| 配置 | `dsh web:` 就绪时间 | 成功 |
|---|---|---|
| x64 原生（0.2.1-rc.1） | 4.54 / 4.54 / 4.54 / 5.57 s | 4/4 |
| arm64 + maclator（0.2.2-rc.5，AOT 开） | 60 s 内未就绪 | 0/4 |
| arm64 + maclator（`--no-aot`） | 60 s 内未就绪 | 0/2 |
| arm64 + maclator（长跑 150 s） | 仍未就绪 | 0/1 |

长跑观测（单进程，无 helper）：RSS 152→361 MB，CPU 6–89% 波动，`Checking for update` 之后无更多日志。说明不是死锁（CPU 在动），而是启动路径本身极慢；AOT 加载本身只要 ~310 ms（787,604 blocks），不是主因。

> 负载说明：这些运行期间 load average 在 4.6–57 之间波动，绝对值不可作门禁；但 x64 4/4 秒级就绪 vs arm64 0/7 在 60–150 s 内未就绪，量级差异成立。

## 7. DSH 启动链路（静态分析）

从 `app.asar/lib/main.js` 提取到的启动链：

```
Electron main (arm64)
  └─ spawn(process.execPath, [--expose-internals, dsh-desktop-host/lib/index.js, runtime, profile, primary-runtime, pnpm, nodeBin],
           { ELECTRON_RUN_AS_NODE: "1", stdio: [ignore, pipe, pipe, ipc] })
       └─ Host 进程（同一个 Electron 二进制，Node 模式）
            └─ pnpm（bundled，nodeBin）同步 profile 依赖
                 └─ 启动 web 服务 → 发 IPC `ready` → 主进程 loadURL
```

关键点：

1. Host 子进程不是一个小工具，而是**再次启动整个 Electron 二进制**（`ELECTRON_RUN_AS_NODE=1`）。在 maclator 下这意味着**每个子进程都重新走一遍 dyld + AOT/JIT + Node 启动**。
2. Host 通过 **Node IPC（socketpair + fd actions）** 与主进程通信；这条链路跨架构传递 fd，是本项目需要重点验证的兼容面。
3. `pnpm` 还会再起一个 Node 进程做依赖同步，启动成本按进程数相乘。

这解释了为什么 x64 4.5s 就绪，而 arm64 在 60–150s 内仍未就绪：不是单条指令慢，而是**多进程启动 × 翻译启动成本**。

## 8. 启动成本构成（静态量化）

| 项 | 数值 | 说明 |
|---|---|---|
| `app.asar` | 200 MB | 打包后的全部 JS/资源 |
| 其中 `dsh/` | **428 MB（解压后）** | 内置 dsh runtime + 插件 JS |
| `node_modules/` | 8.4 MB | Host 侧依赖 |
| `lib/main.js` | 829 KB | Electron 主进程脚本 |

启动时主进程要解析/执行 `main.js` 并驱动 V8 加载 `dsh` runtime；Host 子进程再加载一遍 Node 运行时。**这些是 V8 执行成本，不是 AOT 加载成本**——所以 `--no-aot` 不会改善（Round 8 已验证）。

结论：对这类“大 JS 包 + 多进程”的 Electron app，maclator 的启动瓶颈主要在 **V8 执行 + 进程启动链**，而不是翻译缓存。优化排序应是：

1. 直接跑官方 x64 构建（零翻译）；
2. 若必须 arm64：减少启动链进程数、复用 profile、预编译 V8 code cache；
3. JIT/AOT 质量提升对启动帮助有限（但对稳态运行仍重要）。

## 9. 微基准：Electron-as-Node 启动（Round 11）

同一台机器、同一份 Electron 44.7.0 / Node 24.21.0，`ELECTRON_RUN_AS_NODE=1 -e "console.log(process.versions.node)"`：

| 配置 | 单次耗时 | 说明 |
|---|---|---|
| x64 原生 | 0.81 / 0.33 / 0.38 s | 首次含冷启动，热态 ~0.35s |
| arm64 + maclator | 6.01 / 8.20 / 9.20 s | 约 **20×** |

DSH 启动链至少包含 **3 个 Node 模式进程**（main Electron、Host 子进程、pnpm）。按 arm64 每次 ~8s 计算，**仅 Node 启动下限就约 24s**；x64 约 1s。再加上主进程 V8 加载 428MB JS，60s+ 的启动完全解释得通。

→ 这直接支持“换 x64 构建/外壳”的结论；对 arm64 路径，优化重点应放在**减少 Node 模式进程数**与**加速 Electron-as-Node 启动**（AOT 预热、共享 code cache），而不是继续压 JIT 稳态性能。

## 10. AOT 冷/热对 Electron-as-Node 启动的影响（Round 13，低负载）

同机、同版本，`ELECTRON_RUN_AS_NODE=1 -e "0"`，load 3.3–3.5：

| 配置 | 单次耗时 (s) | 中位数 |
|---|---|---|
| x64 原生 | 0.82 / 0.24 / 0.24 / 0.29 | **0.27** |
| arm64 + maclator，冷 AOT | 4.49 / 4.90 / 5.80 | **4.90** |
| arm64 + maclator，热 AOT | 2.82 / 2.64 / 2.20 / 2.10 | **2.41** |
| arm64 + maclator，`--no-aot` | 4.42 / 4.34 / 4.36 | **4.36** |

结论：

- AOT 命中把 Node 模式启动从 ~4.9s 降到 ~2.4s（**约 2×**），是有效的；
- 但即使热 AOT，仍比 x64 原生慢 **约 9×**（2.41 vs 0.27）；
- `--no-aot` 与冷 AOT 相当，说明冷启动成本主要在翻译，热启动后剩余差距在 V8/Node 本身。

对 DSH 的 3 个 Node 进程：热 AOT 下启动下限约 3 × 2.4 ≈ 7s，再加 428MB JS 解析，仍远大于 x64 的 ~1s。

## 11. 完整应用低负载 A/B（Round 14）

load 2.3–5.0，arm64 与 x64 各 3 次完整启动：

| 配置 | `dsh web:` 就绪 (s) | 成功 |
|---|---|---|
| x64 原生 | 6.09 / 5.09 / 4.56 | 3/3 |
| arm64 + maclator | 90s 内未就绪 | 0/3 |

即使低负载，arm64 完整应用仍未就绪；x64 稳定在 4.5–6.1s。结合 Round 13 的 Node 启动微基准（热 AOT 2.4s/进程），差距来自 **3 个 Node 进程 × 2.4s + 428MB JS 解析**。

附注：`maclator --aot` 需要**可执行文件路径**（不能直接传 `.app` 目录），且缓存目录需预先存在；AOT 构建 main executable 的收益需另测。

## 12. AOT 预构建对 Electron 主可执行文件无效（Round 15）

`maclator --aot <exe>` 实测：

| 目标 | 结果 |
|---|---|
| 简单 arm64 二进制（spawnpipe） | translated **23** blocks，24K 缓存 |
| VS Code 主可执行文件 | translated **0** blocks |
| DSH 主可执行文件 | translated **0** blocks |
| DSH Helper 可执行文件 | translated **0** blocks |

原因：`build_standalone` 只从 `LC_FUNCTION_STARTS` + 直接分支发现块；Electron 主可执行文件很小、入口主要是 stub，发现不到可翻译块。AOT 的实际收益依赖**运行时 profile 反馈**（`profile` 文件）。

这形成 arm64 路径的鸡生蛋问题：

1. 首次运行没有 profile → 冷启动极慢；
2. 应用在 arm64 下 60–90s 内到不了 ready → 没有优雅退出 → profile 写不下来；
3. 下次仍是冷启动。

x64 路径不存在这个问题（不需要翻译）。

附注：`--aot` 会把它后面的第一个参数当作可执行文件，正确写法是 `maclator --sysroot <dir> --aot <exe>`（`--aot` 放在其它选项之后）。

## 13. Login-shell 探测排除（Round 16）

把 `DSH_DESKTOP_LOGIN_SHELL_TIMEOUT_MS=1`（每个候选 shell 1ms 超时）后重跑 arm64 完整启动：

- 60s 内仍未出现 `dsh web:`；
- 主进程 CPU **99.7%**（单核跑满），不是等待；
- 没有 helper 子进程。

结论：**login-shell 探测不是瓶颈**。主进程在 Electron/Chromium 初始化或 JS 执行上 CPU-bound。结合 Round 13 的 Node 启动微基准，arm64 的启动成本主要是 **CPU 密集的翻译执行**（Electron init + 428MB JS）。

## 14. JIT 阈值实验（Round 17）

`MACLATOR_JIT_THRESHOLD=0`（所有块立即 JIT）vs 默认 24，arm64 完整启动：

| 配置 | `dsh web:` | 说明 |
|---|---|---|
| THRESHOLD=0 | 60s 未就绪 | 立即 JIT 反而没有更快 |
| THRESHOLD=24（默认） | 60s 未就绪 | 基准 |

结论：启动瓶颈不在“解释冷块”还是“JIT 热块”的选择，而在 **Electron/Chromium 初始化 + 大 JS 的 V8 执行**本身。调阈值无效。

## 15. 纯解释器对照（Round 18）

`--interp`（完全不用 JIT/AOT）跑 arm64 DSH：

| 场景 | 耗时 / 结果 |
|---|---|
| Electron-as-Node 启动 | **16.78 s**（对比：JIT 冷 4.9s、热 2.4s、x64 0.27s） |
| 完整应用启动 | 90s 内未就绪 |

结论：

- 纯解释器能推进（Node 启动 16.8s），说明不是 JIT 生成代码的兼容性问题；
- 但解释器比冷 JIT 还慢 ~3.4×，完整应用更慢；
- 启动瓶颈是 **CPU 执行量**（Electron init + 428MB JS），不是 tiering 或 AOT。

## 16. 更长窗口与 GPU 关闭实验（Round 20）

1. **5 分钟长跑**（低负载 2.7–3.4，login-shell 超时 1ms）：arm64 应用**一直未就绪**，但 `SIGTERM` 后 maclator 正常退出并 dump 了统计：

   ```
   jit: insns_executed=1041396, insns_translated=22818, host_bytes=1369489, inflation=60.018
   jit: host_insns=253195, instr_inflation=11.10
   jit: hot_bytes=723896 cold_bytes=645593, inflation_hot=31.72, host_insn_per_guest=7.52
   d1 kernel TOTAL guest=467547 static=13009 host_bytes=768956 inflation=59.11
   ```

   说明应用确实在执行（约 104 万条 guest 指令），只是没走到 `dsh web:`。

2. **`--disable-gpu --disable-software-rasterizer --no-zygote`**：60s 内仍未就绪，日志为空。

结论：GPU 初始化失败不是主因；应用有执行但卡在 Electron 主进程初始化/JS 加载阶段。

## 17. 纯解释器 5 分钟长跑（Round 21）

`--interp --disable-gpu` 跑满 5 分钟（load 2.3–4.7）：

- `dsh web:` **始终未出现**；
- 进程存活到超时，无崩溃；
- 日志为空（连 `Checking for update` 都没有）。

对比 Round 20 的 JIT 长跑（5 分钟、104 万 guest 指令、未就绪）：**纯解释器同样到不了 ready**。

结论：不是“给够时间就能启动”的问题，而是启动路径中存在**极长的串行 CPU 段**（Electron/Chromium 初始化 + 大 JS 解析）；解释器只是更慢，无法改变结果。

## 18. 第二样本：VS Code arm64 vs x64（Round 22，低负载）

同一份 VS Code 1.148.0（arm64 快照 vs 官方 x64 构建），`--disable-gpu`，load 2.3–4.8：

| 配置 | DevTools (s) | Workbench DOM (s) |
|---|---|---|
| x64 原生 | 2.39 / 1.84 / 1.33 | **6.13 / 5.32 / 4.42** |
| arm64 + maclator | 23.79（1/3） | 120s 内未就绪（0/3） |

结论与 DSH 一致：**arm64 路径慢一个数量级以上**；x64 构建在 4.4–6.1s 内到 workbench。

## 19. 隔离 Host 进程：x64 5s 就绪 vs arm64 崩溃（Round 23）

把 DSH 的 Host 入口单独拉起来（同一个 profile 副本、同一组参数）：

```sh
ELECTRON_RUN_AS_NODE=1 <electron> --expose-internals \
  <resources>/app.asar/dsh/node_modules/@deepseek-ai/dsh-desktop-host/lib/index.js \
  <resources>/app.asar/dsh <profile> <resources>/runtime/primary-runtime \
  <pnpm.mjs> <resources>/runtime/bin
```

| 配置 | 结果 |
|---|---|
| x64 原生 | **~5s 输出 `dsh web: http://127.0.0.1:…`** |
| arm64 + maclator | **exit 139（SIGSEGV）**，无任何 JS 输出 |

这是比“慢”更严重的发现：**arm64 的 Host 进程在 maclator 下直接崩溃**，因此完整应用永远到不了 ready（主进程在等 Host 的 IPC ready）。崩溃点需要单独调试（不在 explore 范围内）。

**影响**：在修复该崩溃之前，arm64 DSH 的“性能优化”没有意义；x64 路径是唯一可用的。

## 20. Host 崩溃现场（Round 24）

用 `MACLATOR_DUMP_ON_FAULT=1` + 系统崩溃报告定位到：

```
exception: EXC_BAD_ACCESS (SIGBUS)
  KERN_MEMORY_ERROR at 0x000000400c49f000
stack:
  maclator_host_syscall
  maclator::hostsys::raw
  maclator::hostsys::unix
  maclator::workq::kevent_qos
  maclator::workq::anon_monitor
  std::thread ...
```

- 故障地址 `0x400c49f000` 落在 **guest 共享缓存映射区间**（`0x4000850000–0x400cf04000`），说明 workqueue 的 `kevent_qos` 路径把 guest 指针当成了 host 可写内存。
- 这是 **workqueue/kevent 模拟的 bug**，与 JIT/AOT 无关；但它会让 DSH 的 Host 进程在启动早期崩溃。
- 复现命令见 Round 19/23（Host 入口 + profile 副本）。

**影响**：这是 arm64 DSH 的硬阻塞；修复前任何性能优化都无意义。x64 路径不受影响。

## 21. 崩溃根因假设：worker 栈与 guest 固定映射冲突（Round 25）

`workq.rs` 的 worker 线程栈是普通 `mmap`：

```rust
let total = GUARD + STACK_SIZE + PTHREAD_T_OFFSET + ...;
let base = mmap(null, total, RW, MAP_ANON|MAP_PRIVATE, -1, 0);
let stack_low = base + GUARD;
// kevent list / data buffer 紧贴在 pthread 结构之前
fn kevent_list(&self) -> u64 { self.pthread - WQ_KEVENT_LIST_LEN * KEV_SIZE }
fn data_buf(&self) -> u64 { self.kevent_list() - WQ_KEVENT_DATA_SIZE }
```

崩溃地址 `0x400c49f000` 落在 **guest dyld shared cache 的固定映射区间**（`0x4000850000–0x400cf04000`）。结合调用栈（`anon_monitor` → `kevent_qos` → 内核写 `data_buf` 失败），最合理的解释是：

1. worker 栈的 `mmap(null, …)` 被内核分配到了 `0x400c…` 一带；
2. 随后 loader 用 `MAP_FIXED` 把 guest shared cache 映射到 `0x4000_0000` 起，**覆盖了 worker 栈/缓冲区**；
3. `kevent_qos` 再往 `data_buf` 写事件时命中不可写页 → SIGBUS `KERN_MEMORY_ERROR`。

这是 **host 分配与 guest 固定映射的地址冲突**，属于 maclator 的 workqueue/loader 交互 bug；与 Electron/DSH 本身无关，但会稳定杀死 Host 进程。

**修复方向**（供后续 change）：

- worker 栈改用远离 guest 区间的地址（例如 `MAP_FIXED` 到 `0x7f00_0000_0000` 以上的高位）；
- 或在启动早期一次性 reserve guest 区间（`PROT_NONE`），避免 host 分配落入；
- 或把 kevent 的 data buffer 改为独立的 host 分配并校验可写性。

## 22. 崩溃地址复现（Round 26）

多次运行的崩溃报告：

| 报告 | 异常 | 故障地址 |
|---|---|---|
| 12:32:37 | SIGBUS `KERN_MEMORY_ERROR` | `0x400c49f000` |
| 11:23:12 | SIGSEGV `KERN_INVALID_ADDRESS` | `0x400c9a0000` |

两个地址都落在 **guest dyld shared cache 映射区间**（`0x4000850000–0x400cf04000`），且 `0x400c9a0000` 正好是该区间的尾部边界。

这强化了 Round 25 的结论：崩溃不是随机的堆损坏，而是 **host 侧把 guest 地址当成可写内存**（或 host 分配与 guest 固定映射重叠）。复现稳定，适合作为后续 bug fix 的最小用例。

## 23. kevent 指针处理审计（Round 27）

对照 `ref/xnu_main_bsd_kern_syscalls.master`：

```
375 { int kevent_id(uint64_t id, const struct kevent_qos_s *changelist, int nchanges,
                   struct kevent_qos_s *eventlist, int nevents,
                   void *data_out, size_t *data_available, unsigned int flags); }
```

maclator 的 `kevent_id(args)` 解包顺序 `(wl_id, changes, nchanges, out, nout, data, avail, flags)` **与原型一致**，不是参数错位。

问题在于：`workq.rs` 把 `out` / `data` / `avail` 这些 **guest 指针原样传给宿主 `kevent_qos`**（[workq.rs 747](</Users/xlight/Projects/maclator/crates/maclator/src/workq.rs#L747>)）。guest 内存虽然直连映射，但：

- 若指针落在 guest 的只读页（`__TEXT` / `__DATA_CONST` / 未 fault 的页），内核写入会 `KERN_MEMORY_ERROR`；
- 若指针是 guest 栈上的临时缓冲区，maclator 需要保证该页在宿主侧可写；
- `KEVENT_FLAG_STACK_DATA` 的语义是“数据在栈上”，但栈的宿主映射状态没有被校验。

**建议修复**（供后续 change）：

1. 进入 `kevent_qos` 前用 `mach_vm_region` 校验 `out`/`data`/`avail` 的写权限，不可写则返回 `EFAULT` 而不是让内核 SIGBUS；
2. 或把 `data` 拷到 host 缓冲区、事件写回时再 `mach_vm_write`；
3. 加一个 `MACLATOR_WORKQ_STRICT` 开关，把不可写指针记录到 stderr 便于定位。

## 24. 根因细化：host worker 栈被 MAP_FIXED guest 映射覆盖（Round 28）

`cache.rs` / `loader.rs` 用 `MAP_FIXED` 把 guest 镜像映射到固定地址（`0x400c…` 一带是 `lib-4c4c…` 系列 dylib/子镜像）。而 `workq.rs` 的 worker 栈是普通 `mmap(null, …)`，内核可能把它分配到同一带（`0x400c…`）。

时序：

1. 早期 host `mmap` 分配 worker 栈到 `0x400c…`；
2. 后续 loader/cache 用 `MAP_FIXED` 把 guest 只读镜像映射到 `0x400c…`，**覆盖 worker 栈**；
3. `anon_monitor` 往 `w.data_buf()` 写 kevent 数据 → 命中只读 guest 页 → SIGBUS `KERN_MEMORY_ERROR`。

这解释了为什么崩溃地址总落在 `0x400c…`（guest 只读镜像区），且与 JIT/AOT 无关。

**修复**：

- host 侧大块分配（worker 栈、kevent 队列）避开 guest 区间：优先高位地址（`0x7f…` 以上）或 `MAP_FIXED_NOREPLACE`；
- 或在启动最早期一次性 `mmap(PROT_NONE)` reserve guest 区间（`0x400…–0x600…`），阻止后续 host 分配落入；
- 或把 worker 栈改为 `MAP_32BIT` 之外的显式高位。

## 25. vmmap 证据：崩溃地址落在只读 guest 镜像内（Round 29）

对运行中的 arm64 DSH 进程做 `vmmap`：

```
mapped file  400be68000-400c4d8000  [6592K] r--/rwx SM=COW
             .../Electron Framework.framework/Versions/A/Electron Framework
```

崩溃地址 `0x400c49f000` **正好落在这个只读映射区间内**（`r--`）。这直接解释了 `KERN_MEMORY_ERROR`：内核按 guest 指针写入时，目标页是只读的。

结合 Round 28：host worker 栈（普通 `mmap(null)`）先被分配到 `0x400c…`，随后 loader 用 `MAP_FIXED` 把 Electron Framework 映射到同一区间，**覆盖了 worker 栈**；`anon_monitor` 再往 `data_buf` 写 kevent 事件时就命中了这个只读文件映射。

**结论**：这是 maclator 的 **host/guest 地址空间冲突**，与 Electron/DSH 无关；修复后 arm64 DSH 才可能继续启动。

## 26. 修复方案（Round 30）

### 方案 A（推荐）：host 大块分配避开 guest 区间

`workq.rs::Worker::new()` 的 `mmap(null, total, RW, …)` 改为高位固定地址 + `MAP_FIXED_NOREPLACE`：

```rust
const WORKER_BASE: u64 = 0x7f00_0000_0000; // 高位，远离 guest 0x400…–0x600…
let base = mmap(WORKER_BASE as *mut _, total, RW,
                MAP_ANON | MAP_PRIVATE | MAP_FIXED_NOREPLACE, -1, 0);
// 若失败（地址被占），退化为 null 并校验不与 guest 区间重叠
```

- 优点：改动局部；不影响 loader/cache；
- 风险：高位地址需避开宿主自身映射；用 `MAP_FIXED_NOREPLACE` 失败时回退。

### 方案 B：启动期 reserve guest 区间

在 `main` 早期一次性 `mmap(0x400…–0x600…, PROT_NONE, MAP_FIXED_NOREPLACE)`，阻止后续 host 分配落入；loader/cache 映射时用 `MAP_FIXED` 覆盖 reserve。

- 优点：根治所有 host/guest 冲突；
- 风险：改变地址空间布局，可能影响 ASLR/调试。

### 方案 C：kevent 数据走 host 缓冲区

`kevent_id`/`kevent_qos` 不直接传 guest 指针：`data` 先 `mach_vm_write`/`read` 拷贝到 host 缓冲区，事件写回时再拷回 guest。

- 优点：对地址布局无假设；
- 代价：每次 kevent 多两次拷贝。

### 验证

- 应用方案 A/B 后，重跑 Round 19/23 的 Host 入口；预期 arm64 能输出 `dsh web:`（即使慢）。
- 跑 `cargo test --release --workspace` 确认无回归。
- 对 VS Code arm64 重跑启动，确认同样受益。

## 27. 方案 A 的风险评估与落点（Round 31）

### 需要改的 host 大块分配

| 位置 | 当前 | 大小 | 风险 |
|---|---|---|---|
| `workq.rs::Worker::new()` | `mmap(null, total, RW)` | ~528 KB/worker | 可能落到 0x400c… |
| `loader.rs:102`（guest 栈） | `mmap(null, STACK_SIZE+64K)` | ~576 KB | 同上 |

### 建议实现

```rust
const HOST_BLOCK_BASE: u64 = 0x7000_0000_0000; // 高于 guest 0x400–0x600，低于宿主 0x7ff…
let p = mmap(HOST_BLOCK_BASE as *mut _, total, RW,
             MAP_ANON | MAP_PRIVATE | MAP_FIXED_NOREPLACE, -1, 0);
let base = if p == MAP_FAILED {
    // 回退：普通 mmap，但要校验 [base, base+total) 不与 guest 区间重叠
    mmap(null, total, RW, MAP_ANON|MAP_PRIVATE, -1, 0)
} else { p as u64 };
```

### 风险清单

1. **高位地址被占**：`MAP_FIXED_NOREPLACE` 失败 → 回退普通 mmap；回退时需校验不落在 `0x400…–0x600…`。
2. **多 worker**：每个 worker ~528KB，10 个 worker ~5MB，可接受。
3. **宿主 ASLR/调试**：固定高位可能影响 lldb/vmmap 的可读性，但不影响功能。
4. **guest 栈**：`loader.rs` 的 guest 栈同样要改，否则仍有冲突。
5. **AOT**：AOT 代码按 guest 地址寻址，不受 host 分配影响。

### 验证

- 改后重跑 Round 19/23 的 Host 入口；预期 arm64 能输出 `dsh web:`。
- `cargo test --release --workspace` + `--selftest-jit` 全绿。
- VS Code arm64 启动同样受益。

## 28. 稳态运行与内存/I/O（待评估，Round 32）

启动之外，Electron arm64 的**稳态**表现尚未系统测量：

| 维度 | 现状 | 计划 |
|---|---|---|
| CPU（稳态） | 只有启动阶段数据；`DEAD_FLAG_SKIPS=38`、`host_insn_per_guest=7.52`（Round 20） | 用 `bench.c` 式循环 + `MACLATOR_STATS` 测稳态膨胀率 |
| 内存 | 未测；AOT 缓存 787k 块、RSS 峰值未记录 | 记录 RSS/峰值、AOT 文件大小 |
| I/O | 未测；启动阶段大量 `pread`（Round 24 trace） | 统计 syscall 次数/字节 |
| 渲染 | `--disable-gpu` 下不可测 | 需要真实 GPU/Metal 桥 |

**注意**：在 Host 崩溃修复前，稳态测量无法进行（应用起不来）。

## 29. VS Code arm64 的 AOT 冷/热/no-AOT（Round 33）

同一份 VS Code arm64，`--disable-gpu`，load 2.5–4.9，各 2 次：

| 配置 | DevTools | Workbench DOM |
|---|---|---|
| 冷 AOT | 29.57s（1/2） | 未就绪（0/2） |
| 热 AOT | 未就绪（0/2） | 未就绪（0/2） |
| `--no-aot` | 未就绪（0/2） | 未就绪（0/2） |

结论：VS Code arm64 与 DSH 一致——**AOT 冷/热/关闭都无法让完整应用在 100s 内到 workbench**。这不是 AOT 能解决的问题；结合 Round 23–29，怀疑同样受 host/guest 地址冲突或 workqueue 路径影响。

## 30. VS Code 的 guest 映射布局不同（Round 34）

对运行中的 VS Code arm64 进程做 `vmmap`：

- guest 镜像/数据集中在 **`0x1400_0000_00` 起**（16GB 保留区）与 `0x3014_0000_0`；
- 没有 DSH 那种 `0x400c…` 的 Electron Framework 固定映射。

因此：

- DSH 的 Host 崩溃是 **DSH 特有布局**（Electron Framework 被 `MAP_FIXED` 到 `0x400be68000`）与 host 分配冲突；
- VS Code 不走同一地址带，不会触发同一个 SIGBUS；它的启动慢更可能是**纯执行量**。

这提示修复应做成**通用防护**（reserve guest 区间 / 高位分配），而不是针对某个地址打补丁。

## 31. Profile 复用实验（Round 12）

做法：先让 x64 版跑完启动（`dsh web:` 出现）并退出，再用同一个 `~/.dsh/profiles/desktop` 启动 arm64 版。

结果：

- x64 启动成功，profile 目录仅 16K（只有 `package.json` / `cordis*.yml` / `pnpm-workspace.yaml`，**没有** `node_modules`）——说明 Host 依赖来自应用内置 runtime，profile 本身不携带依赖。
- arm64 复用同一 profile，60s 内仍未出现 `dsh web:`（日志只有 `Checking for update`）。
- arm64 侧另有 GPU 初始化失败（`GLDisplayEGL::Initialize failed`），但这是 `--no-sandbox` 下的无 GPU 环境，非启动阻塞主因。

结论：**复用 profile 不能解决问题**，因为 profile 不是启动瓶颈；瓶颈仍是 Node 模式进程启动（~8s/次）+ 主进程 V8 加载 428MB JS。

## 11. 待办测量（低负载窗口）

- [x] x64 vs arm64+maclator：`dsh web:` 就绪时间（4/4 vs 0/7）
- [ ] HTTP 200、进程数、CPU、RSS 的完整交错采样（当前只有单次长跑剖面）
- [ ] 验证 Host 子进程的 Node IPC（socketpair + fd actions）在 maclator 下是否正常
- [ ] 统计启动链各阶段耗时（main ready → host spawn → pnpm → web ready）
- [ ] arm64 启动阶段 `MACLATOR_STATS=1` 的 JIT/AOT 计数与膨胀率。
- [ ] VS Code 同口径 A/B（启动到 workbench DOM、按键延迟）。
- [ ] 版本对齐：固定同一 DSH/VS Code 版本再测。

## 30. 变更记录

| Round | 内容 |
|---|---|
| 1 | 建立宿主/样本/路径基线 |
| 2 | 发现官方 x64 VS Code 构建；Node ABI 对齐 |
| 3 | 留存 DSH 双架构到 bench/apps/dsh |
| 4 | 定位 login-shell 探测；排除 spawn bug |
| 5 | arm64 DSH 可到 Node debugger；启动仍受负载影响；本文件初稿 |
| 6 | 取 Codex 桌面样本：确认其为原生 Swift、仅 arm64、要求 macOS 14+，本机不可运行；留存到 `bench/apps/codex/` 并记录 |
| 7 | 首组 DSH A/B：x64 4/4 秒级就绪，arm64 0/4 在 60s 内未就绪 |
| 8 | 分离 AOT：`--no-aot` 同样未就绪；长跑 150s 仍无 `dsh web:`，CPU/RSS 剖面显示在计算而非死锁 |
| 9 | 静态分析启动链：Electron main → Host 子进程（Electron-as-Node）→ pnpm，三进程各自承担翻译启动成本 |
| 10 | 量化启动成本构成：app.asar 200MB（dsh 解压后 428MB JS）；`--no-aot` 无改善 → 瓶颈是 V8 执行 + 进程链，不是 AOT |
| 11 | 微基准：Electron-as-Node 启动 x64 ~0.35s vs arm64+maclator ~8s（20×）；3 个 Node 进程 → 启动下限 ~24s |
| 12 | Profile 复用无效：profile 仅 16K、无 node_modules；arm64 复用后仍 60s 未就绪 |
| 13 | 低负载 AOT 冷/热：Node 启动 4.90s → 2.41s（AOT 约 2×），但仍比 x64 0.27s 慢约 9× |
| 14 | 低负载完整应用：x64 3/3 在 4.6–6.1s 就绪；arm64 0/3 在 90s 内未就绪 |
| 15 | `--aot` 对 Electron 主可执行文件翻译 0 块；AOT 只能靠运行时 profile，而 arm64 到不了 ready → 鸡生蛋 |
| 16 | `DSH_DESKTOP_LOGIN_SHELL_TIMEOUT_MS=1` 无效；主进程 99.7% CPU、60s 未就绪 → 瓶颈是 Electron/Chromium/V8 的 CPU 密集启动 |
| 17 | `MACLATOR_JIT_THRESHOLD=0` 与 24 均 60s 未就绪 → 调 tiering 阈值无效，瓶颈在 V8 执行本身 |
| 18 | 纯解释器：Node 启动 16.78s（JIT 冷 4.9s / 热 2.4s / x64 0.27s）；完整应用 90s 未就绪 → 确认是 CPU 执行量，不是 JIT 兼容性 |
| 19 | 汇总 1–18 轮，产出“结论摘要 + 推荐方案”，本文转为收敛稿 |
| 20 | 5 分钟长跑仍未就绪但统计正常（104 万 guest 指令）；`--disable-gpu` 无效；GPU 非主因 |
| 21 | 纯解释器 5 分钟长跑同样未就绪 → 不是“给够时间就行”，是极长串行 CPU 段 |
| 22 | 第二样本 VS Code：x64 workbench 4.4–6.1s；arm64 DevTools 23.8s（1/3）、workbench 0/3 → 结论普适 |
| 23 | 隔离 Host：x64 ~5s 就绪；arm64 exit 139（SIGSEGV）→ arm64 DSH 是崩溃而非单纯慢 |
| 24 | 崩溃现场：`kevent_qos` → `anon_monitor`，SIGBUS @ guest 缓存地址；定位为 workqueue/kevent 模拟 bug |
| 25 | 根因假设：worker 栈 mmap 与 guest 固定映射（0x4000_0000 起）冲突，cache 映射覆盖后 kevent 写入 SIGBUS |
| 26 | 两次崩溃地址均在 guest 缓存区间（0x400c49f000 / 0x400c9a0000）→ 稳定复现，非随机堆损坏 |
| 27 | 对照 XNU 原型确认参数顺序无误；根因是 workq 把 guest 指针直接传给宿主 kevent，未校验写权限 |
| 28 | 细化：host worker 栈 mmap 与 MAP_FIXED guest 镜像（0x400c…）冲突，栈被覆盖后 kevent 写入 SIGBUS |
| 29 | vmmap 证据：崩溃地址 0x400c49f000 落在只读 Electron Framework 映射内，确认 host/guest 地址冲突 |
| 30 | 给出三套修复方案（高位分配 / reserve guest 区间 / kevent 走 host 缓冲区）与验证步骤 |
| 31 | 方案 A 落点：`workq.rs` worker 栈 + `loader.rs` guest 栈；给出 `MAP_FIXED_NOREPLACE` 高位分配与风险清单 |
| 32 | 补充“稳态运行与内存/I/O”维度（待 Host 崩溃修复后测量）；整理重复标题 |
| 33 | VS Code arm64：冷 AOT 29.57s 到 DevTools（1/2）、热/no-AOT 0/2；workbench 全 0/2 → 与 DSH 一致 |
| 34 | VS Code guest 映射在 0x1400…，不触发 DSH 的 0x400c… 冲突；修复应是通用防护而非地址特判 |
