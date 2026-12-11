# Maclator 路线图

本文件记录已决定但尚未立项的工作，按优先级排序。每个条目都是未来的独立 change，不在本 change 范围内。

## 1. 下载源与应用目录（最优先）

现状：`MaclatorInstaller` 只接受本地文件（`.app` / `.dmg` / `.zip`），用户必须自己找包。

目标：

- 内置若干可信来源（一键下载 arm64 应用），至少覆盖测试矩阵里验证过的 Chromium 与 VS Code。
- 一个“应用目录”页：展示哪些应用已验证可跑、哪些已知不行、每个应用的推荐来源与校验和。
- 安装器的来源抽象是稳定的扩展点：实现 `AppSource` 协议即可接入新来源（见 design D10），
  本期 `LocalFileSource` 已经验证了协议边界真实可用。

不做的：不做通用软件商店，不做付费应用分发，不做自动更新推送（更新由各应用自己的更新器完成）。

## 2. per-app 启动配置

现状：外壳以固定参数启动 maclator（包路径 + 自动判定的 Metal 桥作用域）。

目标：允许为单个已安装应用定制 flag（例如强制 `--no-gpu`、透传特定 Chromium 开关），
落在 `state.json` 的每条记录上，安装器提供编辑入口。`app-launch` 能力里已预留该扩展点。

## 3. 安装器自身的更新通道

现状：安装器是本地构建的 `.app`，没有版本概念（`CFBundleShortVersionString` 目前是占位）。

目标：给安装器一个版本号与简单的“有新版”提示。下载源落地后，安装器本身也可以走同一条分发链。

## 4. sysroot 管理向导（候选）

现状：sysroot 靠 `scripts/fetch-sysroot.sh` 手工抓取，安装器只读它。

目标（待定）：让安装器能一键抓取/切换匹配宿主大版本的 sysroot。目前倾向**不做**（保持与 sysroot 解耦，
见 design《Open Questions》），除非用户反馈抓取步骤是主要门槛。

## 5. JIT 膨胀率的结构改造（Tier 2）

现状：`cut-jit-instruction-inflation` 负责把每条 guest 指令的 host 指令数从 3–5 条降下来
（条件码延迟物化、写回寄存器缓存、TBI 掩码条件化、返回地址预测、NaN 快路径、memcpy 族转发）。
那是**单块内**的开销削减；剩下的是结构性上限，需要另立 change。

目标：

- **superblock / 前向延伸组块**：条件分支沿高概率方向继续组块 + side exit，让一次循环迭代落在
  同一个块里，寄存器缓存得以跨迭代存活。参考 box64 的 `BOX64_DYNAREC_FORWARD`（允许跨 128–1024 字节的
  前向空隙继续组块）。
- **跨块寄存器分配**：块出口不落内存，chained 后继按“有效位掩码”接管 host 寄存器。
  `docs/DEVELOPMENT.md` 把它列为“最大的杠杆”——寄存器目前在每块边界全部重载。
  **前提与坑**：`cut-jit-instruction-inflation` 的写回缓存是它的地基，但**单独做写回收益很小**——
  因为块入口缓存是空的（`RegCache::new()`），chaining 是补丁 `jmp` 到目标块入口，缓存**不跨块存活**，
  所以写回实现仍必须在每个块出口 flush 全部脏寄存器，只省下“块内写后即死”那部分。
  真正的跨块交接需要**持久缓存 + 有效位掩码协议**，那才是本条的实质工作。
- **IR + 多 pass**：用 predecessor 分析 → 反向 flags 传播（Kildall 数据流）→ 死代码消除 →
  全块寄存器分配，替代当前 10 条前瞻的启发式。参考 box64 的 pass 结构。
  **额外论据**：QEMU TCG 的经验是**一旦有了 IR，条件码优化就变成普通的死结果消除 pass**
  （`tcg-ops` 原话 “especially useful for condition code optimization”），不必为 flags 单独维护一套逻辑。
- **代码布局 / I-cache**：热块聚簇、冷热分离。 Rosetta 的教训是**膨胀率本身会伤 I-cache**
  （sqlite3 实测 1.64x），优化后必须同时看“host 字节 / guest 指令”，否则收益会被取指抵消。

## 6. 静态 AOT 与激进路线（Tier 3）

目标：

- **全量静态 AOT + PGO**：当前 AOT 是 profile-driven 的按块缓存（只翻译执行过的块）；Rosetta 的做法是
  **全量翻译 `__TEXT`**，再用真实 profile 做布局与优化。目标形态是 1.05–1.15x。
- **库函数语义转发**：把 libSystem / libm 的纯叶子函数转发到宿主 x86-64 实现（box64 / FEX 的 wrapped libs）。
  比 memcpy 族转发范围更大，风险也更高——arm64 与 x86-64 的 libSystem 行为存在差异。
- **多进程 fork 共享**：Chromium / VS Code 各约 10 个进程，各自加载 dyld、各自翻译。
  用 fork 共享已翻译代码与已加载 cache（copy-on-write），主要缩短启动时间。

## 7. AOT 块间 chaining（apply 实测暴露）

`cut-jit-instruction-inflation` 的 bench 改为同时测默认 AOT 配置后，先观察到一次
`fib(36)` AOT 87ms vs `--no-aot` 58ms 的差异，但复测（5 轮交错）显示 TOTAL +0.6%、
各内核差异在 ±3.4% 内，**属于噪声**，不能据此判定 AOT 更慢。

不过 AOT blob 确实用 `StubKind::Plain`：块出口一律回 dispatcher，**不做块间直接跳转/补丁**；
JIT 的 `Patchable` stub 会把 slot 补成直接 `jmp`。bench 的 7 个内核以自循环为主（loop cache
在块内消化），所以差距不显；对块出口频繁的真实应用仍需验证。

目标（待 profile 确认优先级）：给 AOT 索引加“可重定位的 slot 表”，加载时按 `(pc -> host)`
映射回填，让 AOT 块也能 chaining；或者让 AOT 命中后由 dispatcher 热补丁成 Patchable。
验收：AOT 与 `--no-aot` 的 7 内核中位数差距收敛到噪声内（CV < 3%）。
## 关于膨胀率的目标值

即便 Tier 2 与 Tier 3 全部做完，膨胀率也不可能到 1.0：ARM64 是三操作数 load/store 架构，
x86-64 是二操作数破坏性架构（`add x0,x1,x2` 至少 `mov`+`op`）。参照 Rosetta 在 M1 上的实测
（sqlite3 膨胀 1.64x），**1.4–1.6x 是本机 host 上的现实目标**。

Tier 1 完成后的预期是 1.3x 左右（TOTAL 从 2.15x 降下来）。
