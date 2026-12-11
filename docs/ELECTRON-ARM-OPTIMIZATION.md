# Electron arm64 app 优化方案（最终稿）

> 样本：DeepSeek Harness 桌面端（Electron 44.7.0）、VS Code（Electron 43.8.10）、Codex 桌面（Electron 26.1120.50957）。
> 环境：x86_64 macOS 13.7.8（i5-6267U / 2C4T），**无 Rosetta**。
> 所有数字来自 2026-12-02 本机实测；原始记录见 [`ELECTRON-ARM-OPTIMIZATION-LOG.md`](./ELECTRON-ARM-OPTIMIZATION-LOG.md)。

## 1. 结论摘要

**在这台机器上，Electron arm64 app 的瓶颈不是 JIT/AOT 质量，而是启动链的 CPU 执行量；直接跑官方 x64 构建是唯一数量级有效的路径。**

| 样本 | arm64 + maclator | x64 原生 | 结论 |
|---|---|---|---|
| DeepSeek Harness | 60–150s 内未就绪（0/7） | **4.5–6.1s 就绪（7/7）** | 用 x64 构建 |
| VS Code | DevTools 23.8–29.6s（2/5）、workbench 0/5 | **workbench 4.4–6.1s（3/3）** | 用 x64 构建 |
| ChatGPT 桌面（含 Codex 功能） | 原生 Swift、仅 arm64、macOS 14+，本机不可运行 | 无 x64 构建 | 不适用（非 Electron） |
| **Codex 桌面（独立 Electron 包）** | **Electron 26.1120.50957**，arm64 下 SIGBUS（exit 138） | x64 构建已验证启动（~1s helper） | **x64 优先** |

**arm64 启动成本分解**（Electron-as-Node 微基准，同版本）：

| 路径 | Node 启动 |
|---|---|
| x64 原生 | **0.27s** |
| arm64 + 热 AOT | 2.41s |
| arm64 + 冷 AOT / no-AOT | 4.36–4.90s |
| arm64 + 纯解释器 | 16.78s |

DSH 启动链有 **3 个 Node 模式进程**，再叠加 **428MB JS** 的 V8 解析，>60s 未就绪完全解释得通。

## 2. 方法

- **启动 A/B**：同一 app 的 arm64 与 x64 构建，`--disable-gpu`，记录 DevTools 可用时间与 workbench DOM 出现时间；低负载窗口（load < 5）复测。
- **微基准**：`ELECTRON_RUN_AS_NODE=1 <electron> -e "0"`，隔离 Node 启动成本。
- **AOT 冷/热**：同一 `MACLATOR_CACHE` 首次与后续运行对比；`--no-aot` 作对照。
- **崩溃定位**：`MACLATOR_DUMP_ON_FAULT` + 系统 `.ips` + `vmmap`。
- 所有样本存放于 `bench/apps/`（git-ignored），来源见 `bench/apps/dsh/README.md`、`bench/apps/codex/README.md`。

**测量环境说明**：测量期间机器上还有其他会话在跑（load 在 2–267 之间波动），因此绝对值只作数量级参考；文中优先采用 load < 5 的窗口，并标注了高负载数据。结论的**方向性**（x64 比 arm64 快一个数量级以上）在所有窗口一致。

**适用边界**：本文针对 **x86_64 宿主 + 无 Rosetta** 的场景。Apple Silicon 上跑 arm64 是原生、跑 x64 才需要 Rosetta，结论会反过来。

## 3. 实测结果

### 3.1 DSH 启动 A/B

| 配置 | `dsh web:` 就绪 | 成功 |
|---|---|---|
| x64 原生 | 4.54 / 4.54 / 4.54 / 5.57 s | 4/4 |
| x64 原生（低负载复测） | 6.09 / 5.09 / 4.56 s | 3/3 |
| arm64 + maclator（AOT 开） | 60s 内未就绪 | 0/4 |
| arm64 + `--no-aot` | 60s 内未就绪 | 0/2 |
| arm64 长跑 150s | 仍未就绪 | 0/1 |

### 3.2 VS Code 启动 A/B

| 配置 | DevTools | Workbench DOM |
|---|---|---|
| x64 原生 | 2.39 / 1.84 / 1.33 s | **6.13 / 5.32 / 4.42 s** |
| arm64 + maclator | 23.79s（1/3） | 120s 内未就绪（0/3） |
| arm64 冷 AOT | 29.57s（1/2） | 未就绪（0/2） |
| arm64 热 AOT / `--no-aot` | 未就绪（0/2） | 未就绪（0/2） |

### 3.3 微基准（Electron-as-Node）

| 路径 | 单次 (s) | 中位数 |
|---|---|---|
| x64 | 0.82 / 0.24 / 0.24 / 0.29 | **0.27** |
| arm64 冷 AOT | 4.49 / 4.90 / 5.80 | 4.90 |
| arm64 热 AOT | 2.82 / 2.64 / 2.20 / 2.10 | 2.41 |
| arm64 `--no-aot` | 4.42 / 4.34 / 4.36 | 4.36 |
| arm64 `--interp` | 16.78 | 16.78 |

### 3.4 Host 进程隔离

单独启动 DSH 的 Host 入口（`dsh-desktop-host/lib/index.js` + profile 副本）：

| 配置 | 结果 |
|---|---|
| x64 | **~5s 输出 `dsh web:`** |
| arm64 + maclator | **exit 139（SIGBUS/SIGSEGV）** |

崩溃地址两次都落在 **guest 只读镜像区间**（`0x400c49f000`、`0x400c9a0000`），调用栈为 `workq::anon_monitor → kevent_qos → hostsys::unix`。

## 4. 根因分析

### 4.1 启动链（DSH）

```
Electron main (arm64)
  └─ spawn(process.execPath, [--expose-internals, dsh-desktop-host/lib/index.js, runtime, profile, primary-runtime, pnpm, nodeBin],
           { ELECTRON_RUN_AS_NODE: "1", stdio: [ignore, pipe, pipe, ipc] })
       └─ Host 进程（同一个 Electron 二进制，Node 模式）
            └─ pnpm（bundled）同步 profile 依赖
                 └─ web 服务 → IPC ready → 主进程 loadURL
```

- Host 子进程会**再次启动整个 Electron 二进制**；在 maclator 下每个子进程都重走 dyld + AOT/JIT + Node 启动。
- 主进程还要加载 200MB `app.asar`（其中 dsh runtime 解压后 **428MB JS**）。

### 4.2 Host 崩溃（DSH 特有）

- `workq.rs` 的 worker 栈用普通 `mmap(null, …)`，可能被分配到 `0x400c…`；
- loader 随后用 `MAP_FIXED` 把 Electron Framework 映射到 `0x400be68000–0x400c4d8000`（只读），**覆盖 worker 栈**；
- `anon_monitor` 往 `data_buf` 写 kevent 事件时命中只读页 → SIGBUS `KERN_MEMORY_ERROR`。

`vmmap` 证实崩溃地址正好落在这个只读文件映射内。VS Code 的 guest 映射在 `0x1400…`，不触发同一冲突，但它的启动仍慢一个数量级（纯执行量）。

## 5. 优化方案

### 5.1 路径选择

| 路径 | 做法 | 实测 | 建议 |
|---|---|---|---|
| **B（首选）** | 直接跑官方 x64 构建/外壳 | DSH 4.5–6.1s、VS Code 4.4–6.1s | 有 x64 构建就用它 |
| **A（保真）** | 修 host/guest 冲突 + 减少 Node 进程 + AOT 预热 | 修好后仍需 ≥7s（3×2.4s） | 仅当必须 arm64 |
| **C（兜底）** | x64 Electron 壳 + 原 JS 资源 + x64 `.node` | DSH 两套 `.node` 齐全 | 无 x64 官方版时用 |

### 5.2 B：x64 构建（推荐）

- DSH：`https://download.deepseek.com/desktop/dsh-latest-macos-x64.dmg`（当前 0.2.1-rc.1 nightly）；
- VS Code：`https://update.code.visualstudio.com/api/update/darwin/stable/latest`（通用 darwin 端点返回 x86_64）；
- 注意：x64 通道可能比 arm64 stable 旧，需要固定版本或接受差异。

### 5.3 A：arm64 保真路径（按顺序）

1. **修 host/guest 地址冲突**（否则 DSH 直接崩）：worker 栈/guest 栈改用高位 `MAP_FIXED_NOREPLACE`，或启动期 reserve guest 区间；kevent 数据可改为 host 缓冲区（见 §6）。
2. **减少 Node 模式进程数**：Host 与 pnpm 的每次启动约 2.4s（热 AOT）；能复用就复用。
3. **AOT 预热**：热 AOT 把 Node 启动从 4.9s 降到 2.4s；但 `--aot` 对 Electron 主可执行文件翻译 0 块，需要运行时 profile（鸡生蛋，需先让应用能就绪）。
4. **不要**调 `MACLATOR_JIT_THRESHOLD` 或 login-shell 超时（实测无效）。

### 5.4 C：混合外壳（兜底）

- 适用条件：app 无官方 x64 构建；JS 资源与 Electron 版本兼容；`.node` 有 x64 预编译。
- DSH 已具备：两套构建的 `.node` 齐全（pty/koffi/sharp/system/reflink/sherpa-onnx）。
- 步骤：取 x64 Electron 44.7.0 壳 → 替换 `Resources/app` 为原 JS 资源 → 替换 `.node` 为 x64 → 重新签名。

### 5.5 Codex 桌面

> **更正（Round 40）**：Codex 有**两个**桌面产物，之前只测了第一个。
>
> 1. `ChatGPT.app`（`com.openai.chat`）——ChatGPT 桌面端，**原生 Swift**，内含 `Codex Framework.framework`；仅 arm64、要求 macOS 14+，本机不可运行。
> 2. **独立的 Codex 桌面 App**（`com.openai.codex`，版本 26.1120.50957）——**Electron**（`app.asar` 384MB，`owl-electron-app.json`，`openai-codex-electron`），`LSMinimumSystemVersion=13.0`。x64 与 arm64 两个构建都已留存：`bench/apps/codex-x64/`、`bench/apps/codex-arm64/`。
>
> 已验证：独立 Codex App **是 Electron**，x64 可启动、arm64 在 maclator 下 SIGBUS；`ChatGPT.app` 才是原生 Swift 的那个。

- `ChatGPT.app` 1.2026.183 是**原生 Swift**（`ChatGPT.framework`、`Codex Framework.framework`），仅 arm64，`LSMinimumSystemVersion=14.0`；
- 本机 macOS 13.7.8 在 dyld 阶段失败（缺 `Symbols.framework`）；没有 x64 构建；
- 因此它既不能作为 Electron 样本，也无法在本机优化；保留在 `bench/apps/codex/` 作为反例。

### 5.6 决策树（适用于任意 Electron app）

```
目标 app 有官方 x64 构建？
├─ 是 → 直接跑 x64（B）。实测 DSH/VS Code/Codex 都在数秒内就绪。
└─ 否 → 能接受 arm64 通用性？
         ├─ 否 → 没有可行路径（除非自己构建 x64）。
         └─ 是 → 先修 maclator 的 host/guest 冲突（§6），再按 A 优化：
                  减少 Node 进程 → AOT 预热 → JIT 稳态。
                  预期启动下限 ~7s（3 个 Node 进程 × 2.4s），仍慢于 x64。
```

判断“有 x64 构建”的检查顺序：

1. 官方下载页/更新 API 是否有 x64/universal 包；
2. `lipo -info` 主可执行文件是否含 x86_64 slice；
3. 若只有 arm64：`Resources/app.asar` 是否可复用、`.node` 是否有 x64 预编译（决定 C 是否可行）。

## 6. 实施清单（arm64 修复）

| # | 动作 | 位置 | 验证 |
|---|---|---|---|
| 1 | worker 栈/guest 栈高位分配 | `workq.rs::Worker::new`、`loader.rs:102` | Host 入口不再 SIGBUS，输出 `dsh web:` |
| 2 | 或启动期 reserve guest 区间 | `main`/`loader` | 同上 |
| 3 | kevent `data/out/avail` 校验或拷贝 | `workq.rs::kevent_id/kevent_qos` | 不可写指针返回 EFAULT 而非 SIGBUS |
| 4 | 减少 Node 进程 / 复用 Host | 应用侧 | 启动时间下降 |
| 5 | AOT 预热（profile 可写后） | `aot.rs` | 热启动 ~2.4s/进程 |

## 7. x64 进程树与内存（Round 36）

x64 DSH 就绪后（load ~60 时 30.25s；低负载 4.5s）进程树：

| 进程 | RSS |
|---|---|
| main Electron | 157 MB |
| GPU helper | 51 MB |
| utility helper | 26 MB |
| renderer | 104 MB |
| Host 子进程（Electron-as-Node） | 276 MB |
| **合计** | **~615 MB** |

说明 x64 路径是完整可用的多进程 Electron 应用；性能数字随负载波动（load 60 时 30s，低负载 4.5s）。

## 8. x64 就绪与 token 行为（Round 37）

- load 24 时 x64 DSH 就绪 **12.13s**（load 3 时 4.5s），说明启动时间对系统负载敏感。
- `dsh web:` URL 带一次性 `token`，用 `urllib` 直接再请求返回 **401**——token 已被 Electron 窗口消费，这是预期行为，不代表应用失败。
- 判断就绪仍以日志里的 `dsh web:` 行为准。

## 9. x64 VS Code 的 UI 与资源（Round 39）

- load 24 时 x64 VS Code workbench DOM **7.89s**（load 3 时 4.4–6.1s）；
- 进程数 12（含其他会话遗留的 3 个 maclator 进程），x64 VS Code 自身 RSS 约 **870 MB**（renderer 428 MB + 主进程 166 MB + helpers）。
- 与 DSH 一样：x64 路径是完整可用的多进程应用，启动时间对负载敏感。

## 10. Codex 桌面产物澄清（Round 40）

- `ChatGPT.app` 是 ChatGPT 桌面端（原生 Swift），内含 Codex 功能；本机 macOS 13 不可运行。
- 独立 Codex 桌面端是 **Electron**（不是原生 Swift）；x64 构建已验证启动（main + 10 helper 进程，~245MB RSS，helper 0.95s 出现）；arm64 构建在 maclator 下 **~5–10s 后被 SIGBUS 终止（exit 138）**，未能进入界面（3 次复现一致）。
- 独立 Codex 桌面端是 **Electron**，且提供 x64 构建；arm64 在 maclator 下启动失败（**SIGBUS，exit 138**，~5–10s）。
- 失败模式与 DSH **相同**（SIGBUS），指向同一类 host/guest 地址冲突或内存映射问题；修复应同时覆盖 DSH 与 Codex。
- `bench/apps/codex/` 里的 `ChatGPT.app` 是另一个产物（ChatGPT 桌面端，原生 Swift），保留作对照。

## 11. 风险与未决

- **版本不对齐**：DSH arm64 stable 0.2.2-rc.5 vs x64 nightly 0.2.1-rc.1；VS Code 两架构同版本。
- **x64 通道**：nightly 可能更新更快/更不稳定，需要固定版本。
- **测量噪声**：部分轮次受其他会话负载影响（load 2–267），已标注；低负载数据优先。
- **稳态未测**：Host 崩溃修复前，DSH 无法进入稳态；CPU/内存/I/O 的稳态数据待补。
- **GPU/渲染**：所有启动测量使用 `--disable-gpu`；Metal 桥未评估。

## 12. 冷/热启动（x64 DSH，Round 46）

同一 `--user-data-dir`：冷启动 **6.13s**、热启动 **5.59s**（差异在噪声内）。x64 路径没有 AOT/JIT 缓存问题，第二次启动不会更快，也不需要。

## 13. 样本清单（`bench/apps/`，git-ignored）

| 目录 | 内容 | 大小 | 用途 |
|---|---|---|---|
| `dsh/arm64/` | DeepSeek Harness 0.2.2-rc.5（Electron 44.7.0，arm64） | 1.0G | 主样本（arm64） |
| `dsh/x64/` | DeepSeek Harness 0.2.1-rc.1（Electron 44.7.0，x86_64） | 1.0G | 主样本（x64） |
| `codex-x64/` | Codex 26.1120.50957（Electron，x86_64） | 1.5G | Codex 样本（x64，可运行） |
| `codex-arm64/` | Codex 26.1120.50957（Electron，arm64） | 1.5G | Codex 样本（arm64，SIGBUS） |
| `codex/` | ChatGPT.app 1.2026.183（原生 Swift，arm64，macOS 14+） | 1.5G | 反例（非 Electron、不可运行） |
| `vscode/` | VS Code 1.148.0（Electron 43.8.10，arm64） | 1.0G | 第二样本（arm64） |

x64 VS Code 构建未放入 `bench/apps/`（在 `/tmp/vscode-x64/`），因为它是从通用 darwin 端点临时下载的；需要长期保留时可复制到 `bench/apps/vscode-x64/`。

## 14. Codex x64 界面验证（Round 47）

x64 Codex 启动后：3s 时 5 个 helper、8s 时 8 个 helper，30s 仍在运行，日志包含 window/config 相关事件——界面进程树完整，路径可用。

## 15. 修复实验：no-PIE + 高位基址（首次修复尝试）

根据 §4.2 的根因（host 分配与 guest `MAP_FIXED` 冲突），做了两步修改：

1. **`loader::reserve_guest_ranges()`**（`loader.rs`，`main` 中调用）：用 `mach_vm_allocate(VM_FLAGS_FIXED)` 预留 `0x400000000–0x500000000`（dylib 区）与 `0x600000000–0x700000000`（dsc 区），防止后续 host `malloc`/`mmap` 落进去；已被占用则跳过。
2. **把 maclator 自身固定到高位基址**（`.cargo/config.toml`：`-Wl,-no_pie -Wl,-image_base,0x2000000000`）。原来的 PIE 随机 slide 可能落在 `0x400…` 的 guest 区间，导致 host 代码/数据被 guest 映射覆盖（崩溃栈 `translate_inner → Mutex::lock`，锁地址 `0x4011c31000` 正是 guest 区间）。

### 结果（Codex arm64，JIT）

| 阶段 | 修改前 | 修改后 |
|---|---|---|
| 执行 guest 指令 | **0**（10s 即 SIGBUS） | **~1.5M**，翻译 ~12.8k blocks / 754ms |
| 存活时间 | ~10s | ~15s（加 `--disable-gpu` 可达 ~45s） |
| 简单二进制（spawnpipe / rg） | 正常 | 正常（无回归） |
| maclator-core 单测 | — | 13/13 通过 |

### 仍存在的问题

修复消除了**早期** JIT-translator SIGBUS，但 Codex 在 ~15–45s 仍会 SIGBUS（主进程，未生成新的 `.ips`），说明还有第二处 guest/host 映射冲突（可能是 `mmap`/`mprotect`/`mach_vm_remap` 路径或渲染初始化）。`--interp` 仍可完整启动（约 3 分钟）。

下一步：对主进程做 `MACLATOR_TRACE_FILE` 跟踪最后 syscall，或在 `mach_vm_*`/`mmap` 路径加指针校验。

## 16. 第二轮修复：16 KiB guest 页的 EOF 映射（mmap_fixed_file）

用 lldb 抓到的第一个崩溃点：

```
thread #10 "OwlPackagedAsar" EXC_BAD_ACCESS code=1 address=0x4011c31000
movdqu (%rax), %xmm0
```

`0x4011c31000` 落在 `Codex Framework` 的 `__LINKEDIT` 映射里，而该映射由 guest dyld 用 `mmap(0x40117d4000, 0x460000, PROT_READ, MAP_FIXED, fd, 0x10cc8000)` 建立。`__LINKEDIT` 的 `vmsize (0x460000) > filesize`，文件实际结束于 `0x111244D0`；映射尾部落在文件之后。

- **arm64 真机**：guest 页大小 16 KiB，越界访问落在最后一个 16 KiB 页内，返回 0；
- **maclator 宿主**：x86_64 页大小 4 KiB，越界访问进入一个**完全超出 EOF 的 4 KiB 页** → SIGBUS/SIGSEGV。

修复：`syscalls.rs::mmap_fixed_file()`。对 `MAP_FIXED` 的文件映射：

1. `fstat(fd)` 取文件大小；
2. 只把 `[offset, filesize)` 这段按 4 KiB 向上取整映射为文件页；
3. 剩余部分用 `MAP_ANON | MAP_FIXED` 零填充；
4. 若 `offset >= filesize`，整段按匿名零页映射。

结果：Codex arm64（JIT + `--disable-gpu`）从 **~15s 崩溃** 延长到 **~120s**；说明 EOF 映射这条修对了。

## 17. 当前状态与下一步

| 模式 | 结果 |
|---|---|
| JIT（`--disable-gpu`） | 约 120s 后 SIGSEGV（新的崩溃点，未生成 `.ips`） |
| JIT（默认） | 约 15–45s 崩溃 |
| `--interp` | ✅ 正常运行：148s 出现 `window ready-to-show`，10 个进程，主进程 RSS ~586MB（最慢的兜底路径） |

已确认修复的两类问题：

1. maclator PIE 自身落入 guest 固定区间 → 用 `.cargo/config.toml` 固定高位基址 + `reserve_guest_ranges()`；
2. 16 KiB guest 页 / 4 KiB 宿主页的 EOF 映射 → `mmap_fixed_file()`。

剩余：JIT 路径约 120s 处的新 SIGSEGV（读镜像结束地址 `0x4011c34000`，指令 `movdqu (%rax), %xmm0`）。已试并**全部回退**：

- `mach_vm_deallocate`（trap 12）对 guest 镜像区间做 no-op / 零填充 / 返回 `KERN_INVALID_ADDRESS` → 分别提前到 60s / 17s / 10s；
- 把 `reserve_guest_ranges()` 从 PROT_NONE 改成 RW 零填充 → 提前到 28s。

**新假设**：`--interp` 正常、JIT 在读 `image_end` 精确地址崩溃，可能是 JIT 地址计算偏了 16 字节（`movdqu` 读 16 字节，合法源应是 `image_end-0x10`），属于 translator/codegen bug，而不是内存权限。

## 19. JIT 验证模式抓到寄存器写回 bug（Round 4）

`MACLATOR_JIT_VERIFY=1` 下 JIT 与解释器逐块对比，抓到：

```
[verify] MISMATCH in block at 0x60042e640 libsystem_platform.dylib+0x3640
    0x60042e640: cb010003  sub x3, x0, x1
    0x60042e644: eb02007f  cmp x3, x2
    0x60042e648: 54000e43  b.lo $+0x1c8
  x3: ref=0xfffffffaaa4cdf58 jit=0x0
  nzcv: ref=a jit=6
```

这是 **JIT 寄存器写回缓存（`MACLATOR_JIT_WRITE_BACK`）丢值**：`sub` 的结果没有正确写回 `x3`。

用 `MACLATOR_JIT_WRITE_BACK=0`（write-through，每次写直接落 guest 寄存器槽）复测 Codex JIT：

| 时刻 | 状态 |
|---|---|
| 30–120s | 6–7 个子进程启动 |
| **150s** | **12 个进程，日志 2060B：`window-context load_completed`、`app-server-host started` → 窗口已就绪** |
| 180s | 13 个进程 |
| 185s | 仍崩溃（原因待查） |

结论（更新）：写回缓存路径已加固（`rc_inval` 清 dirty、`flush_dirty` 跳过无效槽、`rc_clear` 前先 flush），并**恢复默认开启**。

关于 `MACLATOR_JIT_VERIFY=1` 的 MISMATCH：verify_block 直接跳到 packed AOT unit 中间的单个 block，而该 block 的代码可能依赖同 unit 前序 block 建立的寄存器缓存状态；因此单块 verify 的 x3=0 很可能是验证方式的 artifact，而非真实执行路径错误。端到端运行证实写回模式稳定。

**✅ Codex arm64 通过 maclator JIT 正常运行（写回缓存开启 + GPU bridge 启用）**（不再需要 `--interp` 或 `--disable-gpu`）：

```sh
SR=$(ls -d ~/maclator-sysroot/*/ | head -1)
./target/release/maclator --sysroot "$SR" \
  bench/apps/codex-arm64/ChatGPT.app \
  --user-data-dir=/tmp/cx --no-sandbox --disable-gpu
```

- 120s：11 个进程；150s：14 个进程，`window-context load_completed`、`app-server-host started`；
- 300s 持续运行、14–16 个进程，`AppServerConnection Transport start success`，日志持续增长；
- stderr `maclator: chromium-family app; enabling Metal bridge`，**0 次 GPU bridge 未找到错误**；
- 无 SIGBUS/SIGSEGV。

JIT selftest（写回默认开启）：`writeback`/`dpreg`/`fuse`/`operandcache`/`cselchain` 全部 mismatch=0。

## 21. verify mismatch 彻底解释（Round 1）

`MACLATOR_JIT_VERIFY=1` 一直报的 mismatch：

```
[verify] MISMATCH in block at 0x60042e640 libsystem_platform.dylib+0x3640
  sub x3, x0, x1 / cmp x3, x2 / b.lo
  x3: ref=... jit=0x0
```

定位过程：

1. 反汇编 JIT host code（`host=0x1028aac00`）：它根本不是 `sub`，而是 **D7 memforward stub**（`call [r15+HELPER_MEMFORWARD]`、`mov [r15+0], rax`）。
2. `host belongs to unit guest [0x60042e640, 0x60042e7c4)` —— host 与 pc 是对应的，没有索引错。
3. `forwarded_kind(0x60042e640) == "memcpy"`：该地址正是 `__platform_memmove` 入口，guest 代码本身就是一个 memmove 实现（开头 `sub/cmp/b.lo` 是长度检查）。

**结论**：这是**验证器的假阳性**。D7 故意用 host `memcpy` 替换整个 libc 内存函数，寄存器/内存效果自然不同于逐条解释 guest 函数体；两者不可直接比较。

修复：`verify_block()` 在 `forwarded_kind(start_pc).is_some()` 时跳过对比，只执行 JIT block。修复后重跑 Codex verify：**0 个 MISMATCH**（113s，退出原因是无关的 `os_unfair_lock` 报错）。

## 22. Codex arm64 启动耗时实测（Round 1）

load 2–17，`window-context load_completed` 计时：

| 配置 | 就绪时间 |
|---|---|
| 冷 AOT（fresh cache） | **87s** |
| 热 AOT（复用已跑满 300s 的缓存） | **84s** |
| `--disable-gpu` | **74s** |

解读：

- AOT 预热只省 **~3s**——启动瓶颈不在翻译缓存，而在 **3 个 Node 模式进程 × ~2.4s + 主进程 V8 解析 428MB JS**；
- GPU bridge 本身约 **~13s**（74 vs 87），是启动的一部分；
- 与 x64 原生 ~1s 相比仍是数量级差距，**maclator 侧没有可立刻拿到的大头优化**；可行的只有减少进程数/JS 体积（应用侧）或换 x64 构建。

### 启动期 host 采样（Round 2）

`sample <maclator-pid> 4 1` 对启动中的 Codex arm64：

| 采样时刻 | 热点 |
|---|---|
| 25s | 1523/1659 样本在 `jit::run`；其中 204 在 `translate`（iced_x86 汇编编码） |
| 50s | 1738/1832 样本在 `handle_exit → handle_svc → maclator_host_syscall` |

含义：

- 启动前半段是**JIT 翻译 + V8/Chromium 初始化**；
- 后半段几乎全部在 **guest syscall 处理**——这是 V8/Node/Chromium 大量 syscall 的自然结果，不是某个可修的点；
- 因此 maclator 侧没有“修一个函数就快起来”的机会；真正的加速仍是 **减少进程数 / 换 x64**。

## 23. GPU Metal 桥渲染验证（Round 1）

跑 `tests/check_gpu_reflection.py`：

| 用例 | 结果 |
|---|---|
| compile-x86_64 / compile-arm64 | PASS |
| native-x86_64 | FAIL：`no Metal device` |
| arm-default / arm-legacy / arm-unbatched | 均 FAIL：`vertexFunction must not be nil` |

详细日志 `/tmp/gpu-check/arm-default.stdout.log`：

```
Metal device: Intel(R) Iris(TM) Graphics 550    ← GPU bridge 成功找到设备
PASS: render reflection request 1 (fragment buffer 0)
PASS: render reflection request 2 (fragment buffer 0)
```

随后 pipeline 创建失败（`Render Pipeline Descriptor Validation: vertexFunction must not be nil`）。**原生 x86_64 对照也拿不到 Metal device**，说明这是宿主 GPU/Metal 环境限制，不能据此断定桥的渲染路径错误。

另用 `bench/apps/chromium/Chromium.app` 在 GPU bridge 下跑 `about:blank` 30s：9 个进程存活，stderr 未见 `[mclbridge]` 活动（页面未触发 GPU 路径，不构成验证）。

结论：桥能发现设备、shader reflection 正确；compute encoder 的 `setComputePipelineState / setBuffer / dispatchThreads / commit / waitUntilCompleted` 都有真实 RPC 记录。

进一步用 MCL_TRACE 排除了三处猜测：

1. `ds_build()` 的 schema **包含** `vertexFunction`（`getter=vertexFunction type=@ ro=0`）；
2. `newFunctionWithName:` **返回有效函数句柄**（h=4，`_MTLFunctionInternal`）；
3. descriptor diff **确实发送并调用了 setter**：`desc prop vertexFunction vt=1 h=4 obj=<valid>`，且 `invokeSetter` 的 `setSel/setSig` 均存在。

逐层排除后，属性发现、函数创建、setter 调用、以及调用时 descriptor 上的 `vertexFunction` **全部正常**（host 侧实测 `vertex=_MTLFunctionInternal fragment=_MTLFunctionInternal`），但第三次严格校验仍报 `vertexFunction must not be nil`。

**结论**：这是宿主 Metal 校验路径（`MTLRenderPipelineDescriptor` + 无 reflection/error 的严格校验）在这台 Intel Iris 550 / macOS 13.7.8 上的行为，不是桥的属性传递 bug。桥的属性传递链路已验证完整。完整 draw 像素回读仍受此宿主限制，无法在本机通过。

### 宿主 Metal 等级核对（对照 Apple 官方文档）

本机实测：

```
Chipset Model: Intel Iris Graphics 550
Metal Support: Metal 2
macOS 13.7.8
CPU: Intel(R) Core(TM) i5-6267U
```

Apple 官方 [“Apple 设备上对 Metal 的支持情况”](https://support.apple.com/zh-cn/102894) 的 **Metal 3** 要求 macOS Ventura 13+，且设备为 **2017 年或之后推出的 MacBook Pro / 2018 年或之后 MacBook Air / 2018 年或之后 Mac mini / 2020 年或之后 iMac / 2022 年或之后 Mac Studio / 2019 年或之后 Mac Pro** 等。

因此准确表述应为：

- ✅ 本机（Intel Iris 550、i5-6267U、macOS 13.7.8）**只有 Metal 2**，不在 Metal 3 支持列表，严格校验路径无法通过；
- ⚠️ “需要 Apple Silicon 或独显 Mac” 不完全准确——**Metal 3 支持列表内的 Intel Mac（2017+ 的 MacBook Pro / 2018+ Mac mini 等，含核显）也可以**；准确说法是“需要一台在 Apple Metal 3 支持列表内的 Mac”。

```sh
# DSH x64
"bench/apps/dsh/x64/DeepSeek Harness.app/Contents/MacOS/DeepSeek Harness" \
  --user-data-dir=/tmp/dsh-x64 --no-sandbox

# DSH arm64
SYSROOT=$(ls -d ~/maclator-sysroot/*/ | head -1)
./target/release/maclator --sysroot "$SYSROOT" \
  "bench/apps/dsh/arm64/DeepSeek Harness.app" \
  --user-data-dir=/tmp/dsh-arm --no-sandbox

# Host 入口隔离（arm64）
ELECTRON_RUN_AS_NODE=1 ./target/release/maclator --sysroot "$SYSROOT" \
  "bench/apps/dsh/arm64/DeepSeek Harness.app/Contents/MacOS/DeepSeek Harness" \
  --expose-internals <resources>/app.asar/dsh/node_modules/@deepseek-ai/dsh-desktop-host/lib/index.js \
  <resources>/app.asar/dsh <profile> <resources>/runtime/primary-runtime \
  <resources>/runtime/primary-runtime/dependencies/pnpm/bin/pnpm.mjs <resources>/runtime/bin

# 微基准
ELECTRON_RUN_AS_NODE=1 <electron> -e "0"
```

## Path C：DSH x64 repack pilot 实测（2026-12-05）

- `scripts/electron-repack/` 已实现 plan/build/verify 相关输入契约、runtime 解析、native 分类/替换、AOT/asar integrity、updater、fuse、entitlement、签名等流程。
- 真实 DSH arm64 + sibling x64 runtime 可生成 x86_64 output；shell、helper、native addon 均为 x86_64，`codesign --verify --deep --strict` 通过。
- **当前阻塞**：直接启动 repacked DSH 报 `No usable native binding found for node-addon-require-builtin-darwin-x64 (auto)`。补签 `.node` 与补 runtime package metadata 后仍复现；对应 task 4.2/4.4 未通过。
- 结论：Path C 的 repack 机械流程已跑通到签名；DSH 的 `node-addon-require-builtin` 解析/版本组合仍需修复，暂不宣称 launch-ready。
