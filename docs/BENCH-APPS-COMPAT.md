# bench/apps 兼容性测试矩阵（rebuild-on-base-jit 内核）

日期: 2026-12-12 ｜ 二进制: `/tmp/mcl-rebuild/target/release/maclator`（base 内核 + fork 外设 + 1.3 ANGLE + 1.4b loader reserve）

说明：maclator 是 arm64→x86_64 模拟器，测试 **arm64** guest；x86_64 原生 app 不需要也不经 maclator。

| App | 架构 | 测试方式 | 结果 |
|---|---|---|---|
| cli/rg | arm64 | `--version` | ✅ ripgrep 16.0.0 |
| cli/fd | arm64 | `--version` | ✅ fd 10.5.2 |
| cli/jq | arm64 | `--version` | ✅ jq-1.8.2 |
| chromium | arm64 | `--version` | ✅ Chromium 157.0.8079.0 |
| codex-arm64/ChatGPT | arm64 | `--version` | ✅ 26.1120.50957 |
| vscode | arm64 | `ELECTRON_RUN_AS_NODE -e` | ✅ VSCODE_OK arm64 |
| dsh/arm64 | arm64 | `ELECTRON_RUN_AS_NODE -e` | ✅ DSH_OK arm64 |
| alacritty | universal→arm64 | GUI 显示 | ✅ 完整终端内容（实拍验证；多显示器余下窗口在副屏负坐标区）|
| still-dock/Still Dock.app | arm64 | 启动 GUI | ✅ 进程存活（菜单栏工具，无 --version，属正常）|
| codex/ChatGPT | arm64 | `--version` | ⚠️ 需 macOS14 `Symbols.framework`；sysroot(22G120) 较旧 → **应用版本/系统限制，非 maclator 缺陷** |
| codex-x64 / maclator-host.app / Still Dock Intel | x86_64 | 原生 | N/A（本机原生，不经模拟）|
| zcode/repacked | x64 electron-repack | repack 用例 | 后续（electron-repack 场景，非模拟冒烟）|

## 1.3 / 1.4 深入分析结论
- **1.3（8f8902d 拆分）→ 已实现**：仅取 ANGLE-Metal GL 参数注入（chromium 家族自动 `--use-angle=metal --use-gl=angle ...` 10 flag，`MACLATOR_GPU_ANGLE_FLAGS=0` 可关），弃 NZCV（cpu.rs/jit）。构建通过、check_all DONE:0、chromium/vscode 正常。
- **1.4（8e1dfed + 570e39e）**：
  - **8e1dfed `reserve_guest_ranges` → 已实现**：预留 0x4/0x6 guest 地址段（`mach_vm_allocate` FIXED 占位 + PROT_NONE），避免宿主堆占用被 guest MAP_FIXED 覆盖。
  - **570e39e dyld_trie 符号解析 → 判定不可独立移植**：fork 的 `symbols.rs` 耦合 `crate::jit::emit::lib_fwd`（libc 内存转发，fork JIT 专有），base 无此符号 → 编译失败（实测 error: cannot find `lib_fwd`）。base 现有符号解析已足以支撑 bench/apps 全部冒烟，dyld_trie 留作随 fork JIT 体系的后续项。

## 回归
- `bench/check_all.sh`（含差分门禁）→ **DONE:0 全绿**（workspace + 全部 python 门禁 + compat + differential）。

## 1.3 ANGLE 注入验证（GUI 路径，2026-12-12 补）
- 构建 GPU 桥 `gpu/build.sh` → `gpu/out/libmclbridge.dylib`(x86_64)+`libmclmetal.dylib`(arm64)。
- 以 **.app 包**启动（app-bundle 自启）+ `MACLATOR_GPU_DIR=gpu/out`：
  - `Chromium.app --dry-run`：`reason=chromium-family, gpu=scoped`，argv 注入全部 10 个 ANGLE flag（`--use-angle=metal --use-gl=angle --enable-gpu ...`）✅
  - `Visual Studio Code.app --dry-run`：同样 `reason=chromium-family` + 全 10 flag ✅
  - 非 chromium（rg）：0 个 angle flag（正确不注入）✅
- **chromium.app 实际 GUI 启动**：maclator 存活，Chromium 主进程 + Helper + network_service + password_store 均初始化（说明 arm64→x86 翻译下 Chromium 能真正跑起来）；完整窗口渲染仍依赖 GPU 桥在子进程中可用（观察到 Helper 子进程报 `libmclmetal.dylib not found`，属 GPU 桥子进程注入后续项，非 1.3 本身）。
- 结论：**1.3 ANGLE-Metal 注入逻辑正确、按预期对 chromium 家族生效**。

## 收尾（2026-12-12 补）
- 将 GPU 桥装入 `~/.maclator/gpu/`（libmclbridge/libmclmetal）后，chromium Helper 子进程 **0 次** `libmclmetal.dylib not found`；chromium.app 在 maclator 下持续运行（主进程+Helper+network+password 初始化）。完整 GUI 窗口交互渲染属 GPU 桥深调（翻译极慢+GPU 子进程），超出"测 1.3/1.4 分析"范围，列为后续。
- `zcode/repacked/ZCode.zip`（340MB）内含 `ZCode.app`，为 **x64 electron-repack 产物**——属 electron-repack 场景、非 arm64 模拟目标，故不计入模拟冒烟（后续可单独验证 repack 产物）。
