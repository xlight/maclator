# 性能测量与本机驱动

**全部在本机直接跑**——不需要另一台开发机，不需要远程目标变量（design D1）。

## 快速开始

```sh
bench/run.sh                                   # 统一入口（环境指纹 + L0 + 基线对比）
bench/run.sh --with-load /Applications/Foo.app   # 在应用运行期间测（推荐）
bench/run.sh --repeat 20 --fail-on-regression    # 更多取样 + 门禁
```

输出三段：环境指纹 → 指标表 → 与基线对比。细节见 [`docs/PERFORMANCE.md`](../docs/PERFORMANCE.md)。

## 文件

| 文件 | 作用 |
|---|---|
| `env.sh` | 采集环境指纹（硬件/系统/maclator/AOT），并派生 `env-id` |
| `run.sh` | 统一入口：运行锁 → 前置检查 → 用例 → 报告 |
| `report.py` | 行协议汇总、噪声底、基线对比、回归判定 |
| `cases/00-cpu.sh` | L0 计算：arm64（模拟）vs x86_64（原生），中位数/倍率/MAD/CV |
| `cases/30-resources.sh` | L3 资源：窗口内等间隔取样，进程数/RSS/线程/load |
| `hotblocks.py` | 只读 JIT/AOT 热 block 剖析：`sample` 窗口 → SIGUSR2 新鲜 snapshot（`MACLATOR_HOTBLOCKS=1` 启动时才生成）→ 按 guest block 归因样本/静态 host 指令/角色；`--json` 输出 |
| `hotblocks_baseline.py` | 固定 workload 热 block 基线（task 1.3）：`freeze`（pinned AOT cache）→ `collect`（独立 session + 预注册 load/warm-up 判定）→ `aggregate`（H=top100、权重、W、分层 bootstrap CI）→ `bench/baseline/hotblocks-<env-id>.json` |
| `hotblocks_gate.py` | task 1.4 静态候选 gate：读 baseline + `MACLATOR_HOTBLOCKS_CODE` 导出的真实 hot host 字节 → sub-role 台账 → 各候选 ΔW 上界与分层 bootstrap CI → `bench/baseline/gate-<env-id>.json` |
| `test_hotblocks.py` / `test_hotblocks_baseline.py` / `test_hotblocks_gate.py` | 上述工具的离线 fixture 测试（合成输入，不依赖真实样本） |

`bench.c` 是计算微基准（fib(36)/qsort/sieve/crc32/list/matmul/memops）；**算法与内核集合不动**，保历史可比。

## 单跑某个用例

```sh
bench/env.sh                                   # 只看环境指纹
bench/cases/00-cpu.sh 10                       # L0，10 次取样
bench/cases/30-resources.sh /Applications/Foo.app 10 10   # L3，10 次 / 10 秒窗口
```

两个用例都输出行协议（`metric=<名称> <字段>=<值>`），由 `report.py` 汇总。

## 历史：远程驱动版

这些脚本以前是从一台开发机经远程执行驱动测试机的（`HACK=user@intel-mac.local` + 拷贝脚本 + 远程执行）。现已全部改为本机直跑，**参数与输出语义不变**：

| 脚本 | 作用 |
|---|---|
| `chromium-cfg.sh <label> <script> "<flags>"` | Chromium 配置实验（进程数/页面加载/RSS） |
| `gpu-exp.sh "ENV=1" [bench-seconds]` | GPU 桥实验（`MCL_STATS=1` + mclbridge/mclguest 日志） |
| `jsbench.sh <binary suffix>` | 两个 maclator 构建的 A/B（canvas + JS） |
| `vscode-run.sh [VSCODE_DIR]` | VS Code 启动 + 按键延迟（优雅关闭以落盘 AOT） |

对应的 Python 驱动（`cfgbench.py` / `gpubench.py` / `typebench.py` / `closebrowser.py` / `ws.py`）本来就是连 `127.0.0.1` 的 DevTools，**未改动**。

## 测试软件包（`apps/`，不入库）

真实负载测试（fallback 直方图采集、启动/页面加载基准）需要 arm64 的应用快照，
放在 `bench/apps/` 下，**不入库**（已在 `.gitignore`）：

| 目录 | 内容 | 架构 | 用途 |
|---|---|---|---|
| `apps/chromium/` | Chromium 快照（`Chromium.app`） | arm64 | `MACLATOR_FALLBACK_HIST` 采集、页面加载基准 |
| `apps/vscode/` | VS Code（`Visual Studio Code.app`） | arm64 | 启动 + 按键延迟基准、fallback 采集 |
| `apps/alacritty/` | Alacritty（`Alacritty.app`） | universal (arm64) | 轻量非 Electron GUI 测试（终端模拟器） |
| `apps/cli/bin/` | `rg` / `fd` / `jq` | arm64 | 轻量 CLI 测试（搜索 / 查找 / JSON） |

获取方式（本机已放好，换机器时重新获取）：

```sh
# Chromium：从 chrome-mac.zip 解压（约 175MB）
mkdir -p bench/apps/chromium
unzip -q chrome-mac.zip -d bench/apps/chromium

# VS Code：官方 darwin-arm64（约 390MB）
curl -sL -o /tmp/VSCode-darwin-arm64.zip   'https://update.code.visualstudio.com/latest/darwin-arm64/stable'
mkdir -p bench/apps/vscode
unzip -q /tmp/VSCode-darwin-arm64.zip -d bench/apps/vscode

# arm64 二进制必须 ad-hoc 签名才能在 macOS 上执行
codesign -f -s - "bench/apps/chromium/Chromium.app/Contents/MacOS/Chromium"
codesign -f -s - "bench/apps/vscode/Visual Studio Code.app/Contents/MacOS/Code"

# 轻量 CLI（arm64，GitHub release）
curl -sL -o /tmp/rg.tgz 'https://github.com/BurntSushi/ripgrep/releases/download/16.0.0/ripgrep-16.0.0-aarch64-apple-darwin.tar.gz'
curl -sL -o /tmp/fd.tgz 'https://github.com/sharkdp/fd/releases/download/v10.5.2/fd-v10.5.2-aarch64-apple-darwin.tar.gz'
curl -sL -o /tmp/jq 'https://github.com/jqlang/jq/releases/download/jq-1.8.2/jq-macos-arm64'
mkdir -p bench/apps/cli/bin
tar -xzf /tmp/rg.tgz -C /tmp && cp /tmp/ripgrep-16.0.0-aarch64-apple-darwin/rg bench/apps/cli/bin/
tar -xzf /tmp/fd.tgz -C /tmp && cp /tmp/fd-v10.5.2-aarch64-apple-darwin/fd bench/apps/cli/bin/
cp /tmp/jq bench/apps/cli/bin/jq
codesign -f -s - bench/apps/cli/bin/rg bench/apps/cli/bin/fd bench/apps/cli/bin/jq

# 轻量非 Electron GUI：Alacritty（universal dmg，含 arm64）
curl -sL -o /tmp/alacritty.dmg 'https://github.com/alacritty/alacritty/releases/download/v0.17.0/Alacritty-v0.17.0.dmg'
hdiutil attach -nobrowse -mountpoint /tmp/alacritty-mount /tmp/alacritty.dmg
mkdir -p bench/apps/alacritty && cp -R /tmp/alacritty-mount/Alacritty.app bench/apps/alacritty/
hdiutil detach /tmp/alacritty-mount
codesign -f -s - "bench/apps/alacritty/Alacritty.app/Contents/MacOS/alacritty"
```

采集 fallback 直方图（用新编译的 maclator，不碰 `~/bin/maclator`）：

```sh
SYSROOT=$(ls -d ~/maclator-sysroot/*/ | head -1)
MACLATOR_FALLBACK_HIST=1 ./target/release/maclator --sysroot "$SYSROOT"   bench/apps/chromium/Chromium.app/Contents/MacOS/Chromium   --no-sandbox --disable-gpu --user-data-dir=/tmp/maclator-chrom-hist about:blank
# 聚合所有 pid 文件（多进程应用会产生多个 /tmp/maclator-hist-<pid>.txt）
cat /tmp/maclator-hist-*.txt | sort -rn | head -60
```

## 产物（不入库）

- `baseline/<env-id>[-load].json` —— 每个环境指纹一份基线
- `.run.lock/` —— 运行锁（`run.sh` 自动创建/释放）
3. 两个都已在 `.gitignore` 里。

## 回归门禁（2026-12-04）

```sh
MACLATOR_BIN=$PWD/target/release/maclator /bin/sh bench/check_all.sh
```

依次运行 `check_goto_tail.py`（goto 尾跳差分）、`check_mov_fastpath.py`（MOV 快路径）、
`check_ir_struct.py`（IR 结构路径）、`check_compat.py`（7 应用兼容性）。
启动耗时指标由 `cases/05-startup.sh` 接入 `run.sh` 报告与基线。
