# Architecture

How Maclator is put together. (Older notes call the Intel test machine "the test Mac"; it is simply the Intel Mac the project is developed against.)

## Architecture

Workspace: `crates/core` (CPU state, interpreter, softfloat, mem), `crates/maclator` (runtime),
`crates/difftest`.

- `core/interp/*` — reference AArch64 interpreter (dp, ldst, simd incl. FP16 `fp16.rs`, sys).
  It is the semantic ground truth; JIT falls back to it per instruction (`helper_interp`).
- `maclator/loader.rs, macho.rs` — loads the main Mach-O + arm64 dyld at fixed addresses;
  the *guest's own dyld* then maps the shared cache and dylibs.
- `maclator/cache.rs` — emulates `shared_region_*` syscalls; maps the cache at `0x6_0000_0000`;
  records the mapped cache file path and parses its `dyld_cache_image_info` table/paths for shadow checks.
- `maclator/paths.rs` — redirects `/System/**/dyld` cache paths to `--sysroot`; tracks dirfd
  virtual paths (dyld walks paths with `openat(dirfd,"rel")`); `discover_sysroot()`.
- `maclator/syscalls.rs` — BSD syscall + Mach trap emulation/pass-through (see "Emulation notes");
  hides host x86_64-only system libraries that shadow arm64 cache images from `stat`-family calls.
- `maclator/hostsys.rs` — raw x86-64 Darwin syscall/Mach-trap trampoline (8 args).
- `maclator/workq.rs` — libdispatch workqueue/workloop/kevent emulation (worker threads,
  single event-manager rule, QoS restore, wl monitors).
- `maclator/spawn.rs` — `posix_spawn/execve`: arm64-only Mach-Os are re-launched through
  maclator with forwarded flags (`--dyld --sysroot --interp --trace --dump-on-fault`).
- `maclator/iokit.rs` — `mach_msg2` shim: fake Apple-Silicon-only IOKit services
  (`AppleDiagnosticDataAccessReadOnly`), and thread suspend/resume/get_state neutralisation.
- `maclator/jit/{mod,emit,selftest}.rs` — x86-64 JIT (iced-x86), tiering (interpret cold
  blocks, translate after `MACLATOR_JIT_THRESHOLD`, default 96), block chaining via patchable
  slots, per-thread IBTC (32768 entries), per-unit precise invalidation (`INDEX`).
- `maclator/aot.rs` — persistent translation cache (`MCLAOT05`, 64-byte v2 header, 32-byte index entries); see below.
- `maclator/engine.rs` — run loop, fault/USR1/USR2 dump handlers. `signals.rs`, `threads.rs`.

### AOT cache
Images registered: main exe (fixed base), dyld, shared cache, and **every dyld-loaded arm64
library** (registered when dyld `mmap`s its executable `__TEXT` at file offset 0; key =
`lib-<uuid>-<base>`). Bases are deterministic because `mach_vm_allocate(ANYWHERE)` is served from
a 64 GB arena (`syscalls.rs`, candidate bases tried in order). Every block that executes
(cold-interpreted or JIT-translated) is recorded; on exit `save_profile()` forks a builder that
writes `<key>.aot` (position-independent x86 + index). Loaded by **copying into the JIT code
cache** — do NOT mmap the files PROT_EXEC (macOS Gatekeeper pops "Apple could not verify…"
dialogs for every file). Bump `TRANSLATOR_VERSION` (currently **15**) whenever codegen changes. Every
version bump invalidates the *whole* cache (files are shared between binaries: two builds with different versions on
the same machine keep overwriting each other's cache, so A/B-test translators with `--no-aot`).
Processes that are killed (`kill -9`) do not save profiles; quit gracefully (e.g. DevTools
`Browser.close`, see `wsonly.py`) to build the cache. Rebuilds can take several minutes.

### Emulation notes / important decisions
- **stat vs open for shadowed cache images**: when a host disk copy is x86_64-only but the
  guest cache has an arm64 image, `stat`/`access`/`fstatat`/`getattrlist` report `ENOENT` so dyld
  selects the cache image; `open`/`openat` still succeed deliberately (content access is not blocked).
- **Page size 16 KiB**: `mmap` returns 16K-aligned, 16K-rounded regions (`mmap_16k`), sysctl
  `hw.pagesize` = 16384.
- **Top-byte-ignore**: guest addresses have bits 63:56 masked in `mem::host()` and in the
  JIT's `commpage_fix` (shl/shr 8) — libobjc/libmalloc use tagged pointers.
- **Code-signing fcntls** (`F_ADDFILESIGS*`, `F_CHECK_LV`) accepted (host rejects arm64 sigs).
- **fork** goes through libc `fork()` (raw syscall left the child with a stale `mach_task_self`,
  making the JIT's `mach_vm_read` of guest code fail → empty blocks → infinite loop).
- `bsdthread_ctl(SET_SELF)` accepted (host EINVALs some QoS combos; libdispatch aborts).
- `task_restartable_ranges_register` (mach_msg2 id 8000) reply patched to success.
- Thread suspend/resume/get_state MIG messages (ids 3605/3606/3603) neutralised
  (Chromium's stack-sampling profiler otherwise deadlocks the process).
- Dispatch event manager: host kqueue drops the `qos` (event-manager flag) on fired events →
  Maclator records each knote's QoS at registration and restores it; only one manager thread at
  a time (libdispatch aborts otherwise).
- FP: ARM default NaN vs x86 "real indefinite" fixed up in JIT scalar+vector arithmetic. FPCR
  rounding/DN/FZ modes are ignored by JIT-native FP (assumes defaults). QC (saturation) flag
  not maintained by native saturating ops. sNaN-vs-qNaN operand priority differs (x86 prefers
  qNaN) — 1 in ~15000 random self-test cases, not seen in practice.
- x86 baseline for JIT is SSE2 + selected SSE4.1/SSSE3 (pshufb, pmin/pmax, pmulld, pmovzx…);
  the Haswell hack and Rosetta (dev Mac) both support these.

## IR 管线与回退边界（2026-12-03）

`MACLATOR_JIT_IR=1` 打开 IR 影子路径；**生产代码生成仍使用直接发射器**，IR 只做 lift/passes/统计。
管线顺序：`lift_block`（逐指令，成对访存拆两条 + 写回）→ `opt` pass（copy_prop / const_fold / addr_fold / dce / elide_dead_flags）
→ `lower::lower_unit_cpu`（`r15 = Cpu*`，`[r15+off::xreg(n)]` 寻址）→ 统一出口 `emit_exit()`。
需要槽位的形态（库转发、patchable 出口）由 `lower_unit_cpu()` 返回 `None`，自动回退直接发射器。
Phase 1/2 的 `DST` / `LAZY_FLAGS` / `rc_fixed` / `HANDOFF` 等位在 `flags_word()` 中保留，但 IR 路径尚未接管它们，
因此 `MACLATOR_JIT_IR=1` 时仍以直接发射器行为为准。

确定性诊断命令（均可直接运行）：

```sh
./target/release/maclator --ir-lift 91000420
./target/release/maclator --ir-lower-real 91000420
./target/release/maclator --ir-stats bench/apps/cli/bin/rg
MACLATOR_JIT_IR=1 ./target/release/maclator --selftest-jit irlower 2000
```

## 宿主栈 / 入口块 / AOT 位图约定（2026-12-03）

- **宿主栈不变量**：guest 调用链由 host 栈承载，`r15` 始终指向 `Cpu*`；`[r15+HOST_RSP_BASE]` 保存进入 JIT 前的 host rsp，所有出口必须恢复它再 `jmp [r15+JIT_EXIT]`。
- **入口块约定**：函数入口 PC 由 `LC_FUNCTION_STARTS` 与 `bl` 目标确定；入口块应以宿主 `ret`（经哨兵 stub）结束，普通块走 `jmp [slot]`。此约定尚未实现，当前仍由直接发射器统一处理。
- **AOT 位图**：`MCLAOT05` 头含 index 表（32 字节/项）与紧跟的覆盖位图；`load_file()` 在发布到 `BLOCKS` 前先校验头部与索引，损坏文件回退在线翻译。

上述约定中「宿主栈不变量」与「AOT 位图」已在代码中实现；「入口块约定」属于 `jit-block-structure` 组 2 的未完成部分。

## 翻译调度 / 共享缓存 / AOT 构建模式（2026-12-03）

- **翻译调度**：`lookup_or_translate(pc)` 先查 `BLOCKS`，未命中进入 `translate()`（全局 `TRANSLATE` 锁）；IBTC 未命中会在 dispatcher 触发同一路径，统计见 `MACLATOR_STATS=1` 的 `ibtc probes=` 行。
- **共享缓存**：`MAP_SHARED` / 跨进程失效日志 / 后台编译尚未实现；`MACLATOR_SHARED_CODE=1`、`MACLATOR_BG_TRANSLATE=1` 当前被忽略（降级表实测见 change design D14/D17）。
- **AOT 构建模式**：`--aot-build <binary>` 全量扫描 `__text` 并产出 `MCLAOT05` 文件（头 64B、index 32B/项）；缓存布局校验不通过（版本/flags/index 大小/截断）时静默回退在线翻译，不崩溃。

可复现命令：

```sh
./target/release/maclator --aot-build bench/apps/cli/bin/rg
MACLATOR_STATS=1 ./target/release/maclator --no-aot bench/apps/cli/bin/rg --version
```
