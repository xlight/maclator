# GPU passthrough (Metal → host GPU)


`maclator --gpu ./app` routes the guest's Metal API to the host's real GPU (AMD RX 460 on the test Mac).
Verified: `tests/guest/metaltri` (clear + triangle + readback, `STRESS=1` for ANGLE-like load) and
Chromium 157 with ANGLE-Metal (GPU compositing, rasterization, WebGL, WebGPU, Graphite enabled).

Launch Chromium with acceleration: `~/bin/chromium-gpu [url]` on the test Mac (source: `gpu/chromium-gpu`; uses
`--gpu --gpu-only --type=gpu-process` so only the GPU process loads the bridge — giving every helper the bridge
starved the renderers; flags: `--use-angle=metal --use-gl=angle --enable-gpu --ignore-gpu-blocklist
--disable-gpu-sandbox --disable-gpu-watchdog --no-sandbox`, plus the "lean" flags, see Chromium configuration).
`--gpu` on its own still means every guest process; only a bundle-path launch (`maclator Foo.app`) picks the
GPU-process scope automatically. Only arm64-only helpers are re-launched through maclator, so a universal or
x86_64 helper runs natively and never gets the bridge.

### Results (animated 2D canvas, hack; `bench/gpubench.py`)
| stage | median frame | notes |
|---|---|---|
| software raster/compositing | 1000 ms | |
| bridge v1 (plist RPC per Metal message) | ~100 ms (10 fps) | ~100 bridged calls/frame; ~97 % of the frame was guest-side marshalling of one call: `renderCommandEncoderWithDescriptor:` (22 ms, generic descriptor introspection) |
| bridge v2 (this section) | **16.7 ms (vsync-capped 60 fps)** | still 60 fps with 400 arcs; guest time spent in the bridge fell from ~4300 ms to ~650 ms per 5 s |

### Design (all in `gpu/` + `crates/maclator/src/gpu.rs`)
- `gpu/mclmetal.m` → **guest** arm64 `libmclmetal.dylib`, injected with `DYLD_INSERT_LIBRARIES` (maclator does this
  for `--gpu`, then the shim `unsetenv`s it). It interposes `MTLCreateSystemDefaultDevice/MTLCopyAllDevices` and
  returns `MCLProxy` (NSProxy) objects for host Metal objects.
- `gpu/mclbridge.m` → **host** x86-64 `libmclbridge.dylib`, dlopen'ed by maclator (`gpu.rs`). Handle table of real
  Metal objects; calls executed with `NSInvocation`. Guest and host share one address space, so raw pointers
  (`setVertexBytes`, `getBytes`, `MTLBuffer.contents`) just work.
- `gpu/mclproto.h`: wire format shared by both sides.
- Transport: `svc #0x80` with x16 = `0x4D43` (`SYS_MCL_HOSTCALL`), x0=op x1=request ptr x2=len → x0=reply ptr x1=len.
  Ops: 1 legacy plist RPC, 2 free reply, 3 wait for host event (completion handlers), 4 **batch**, 5 define selector.

**Fast path (op 4).** The first message to a proxy for a selector still goes through `forwardInvocation:` (the
signature comes from the host), but `methodSignatureForSelector:` then builds a *plan* (register classification
per AAPCS64/Apple arm64: ints, floats, HFAs, structs by value/by reference, `const id *`/`const T *` arrays with their
count taken from the `NSRange`/`count`/`length` argument, stack arguments, blocks) and installs a real method on
`MCLProxy` pointing at an assembly trampoline (`mcl_tramp`, saves x0–x7/d0–d7, calls `mcl_fast_dispatch`). No
NSProxy forwarding, no NSInvocation, no plist:
- void calls are appended as a compact binary record to **one global, ordered command queue** (threads encode into
  thread-local scratch and append under a short lock; ordering across threads = order the calls returned);
- the queue is sent in a single trap on `commit`/`present*`, on the next call that returns a value, before any legacy
  RPC, or above 96 KB; `waitUntil*` flushes then waits *outside* the lock (no deadlock with other GPU threads), and
  waits until completion handlers of finished work have run;
- `commandBuffer`, `*CommandEncoder…` calls get a **guest-chosen handle** (`≥ 2^40`) and stay asynchronous;
- immutable getters (`MTLBuffer.length/contents`, `MTLTexture.width/…`, `supportsFamily:` …) are cached per proxy;
- `MTLRenderPassDescriptor`/pipeline/sampler/… descriptors use a **binary schema encoding** (`desc_emit`): per class
  the guest defines a schema once (getters/setters, values of a pristine instance) and the host checks *its* defaults
  (it asks for properties whose defaults differ to be always sent); per call only properties that differ from the
  defaults are sent, nested descriptors and unused array elements (8 colour attachments, 31 buffer/attribute slots)
  disappear;
- completion-handler blocks (`addCompletedHandler:` …) are registered as before but travel in the batch;
- host-side **memo**: `newSamplerState/DepthStencilState/Function/RenderPipelineState/Library…` with identical
  arguments return the same object (Chromium recreates identical ones constantly).
- Pointers in batched calls are copied into the stream when small (`setVertexBytes` …); above 4 KB the call is made
  synchronous and the host reads the guest memory directly.

Also fixed on the way: `newTextureWithDescriptor:iosurface:plane:` used to pass the *guest's* IOSurfaceRef pointer to
Metal (a bogus host CF object → crash when the texture was deallocated; this was the "unsupported IOSurface" gap).
The guest now sends `IOSurfaceGetID`, the host does `IOSurfaceLookup`.

Profiling: `MCL_STATS=1` prints, every 5 s, from the guest `[mclguest]` (calls per commit, batched/sync/async/legacy
counts, flushes per commit, top selectors by inclusive time, top legacy selectors) and from the host `[mclstats]`
(messages, per-selector host time, `*` = batched). In steady state on the canvas benchmark: 47 calls and 5.5 flushes
per commit, 0 legacy calls, ~0.6 s of guest time per 5 s.
Debug toggles (guest env): `MCL_NOFAST=1` (everything through `forwardInvocation:`; drops are disabled in this mode),
`MCL_NOASYNC`, `MCL_NOCACHE`, `MCL_NOBATCH` (every call synchronous), `MCL_OLDDESC` (plist descriptors),
`MCL_TRACE=1` (per message, host side also mentions/drops of handles). `MACLATOR_GPU_SPIN=caller,bridge` tunes the
spin-before-park of the thread hand-off in `gpu.rs` (default 20,20 µs; measured: no effect at this call rate).

- `gpu/build.sh` builds everything (also a native arm64 *loopback* build, `out/metaltri_loop`, which runs shim+bridge
  in one process on an Apple Silicon Mac — debug marshalling there first; the fast path works in loopback too).
- Install on the test Mac: `libmclbridge.dylib` + `libmclmetal.dylib` in `~/bin/gpu/` (also searched: next to maclator,
  `~/.maclator/gpu`, `$MACLATOR_GPU_DIR`; the original v1 libraries are in `~/bin/gpu.orig/`).

Hard-won constraints (do not regress):
1. **Host frameworks must never run on a guest thread.** The kernel has one special reply port per thread; guest
   libxpc and host libxpc both cache/recycle it → guest XPC dies with `MACH_RCV_INVALID_NOTIFY` (0x10004007),
   seen as libdispatch "Unexpected error from mach_msg_receive" BRK in LaunchServices/CFPreferences. `gpu.rs` gives
   every guest thread its own bridge thread (persistent hand-off slot, spin then park).
2. Host CoreFoundation/Metal must be initialised **before the guest starts** (`--gpu` preloads the bridge and runs
   `mcl_warmup` on a scratch thread); initialising them mid-run disturbed guest XPC too.
3. Never pass `DYLD_INSERT_LIBRARIES=<arm64 dylib>` to host processes (`spawn.rs` scrubs it; maclator re-injects).
4. `dispatch_data_t` is toll-free bridged to NSData — check for it before NSData (`newLibraryWithData:`).
5. Reply plists must be parsed from a private copy (parsed objects can reference the source bytes).
6. Chromium's GPU watchdog / objc-zombie crashes look like `str wzr,[xzr]` in the Chromium Framework
   (`--disable-gpu-watchdog`). `--dump-on-fault` survives the guest resetting SIGSEGV and marks the faulting thread.
7. **Command ordering across threads.** A per-thread queue looked natural but breaks as soon as one thread uses an
   object another thread created asynchronously (ANGLE adds handlers to a command buffer from another thread): the
   creation sat unflushed in the creator's queue. Keep the single global queue.
8. Never let a proxy's drop be sent before the queued commands that use the handle (drops are records in the same
   queue; drops raised while a record is being built are deferred until it is appended).
9. Host must not release/adopt inconsistently: new-family results are +1 (the table takes its own reference, the
   host drops its own); memoised objects are shared, the cache holds one reference.
10. `document.visibilityState` of the test Mac's Chromium window is often `hidden` (no display attached to the active
    Space); rAF then runs at 1 fps and *looks* like a GPU/emulator regression. Benchmarks use
    `--disable-backgrounding-occluded-windows --disable-renderer-backgrounding --disable-background-timer-throttling`
    and DevTools focus emulation.

Known gaps / next steps: `CAMetalLayer` (apps that present directly, not via Chromium) is not bridged;
`MTLFunctionConstantValues`, argument buffers, `MTLSharedEvent` listeners and NSURL-based APIs are only partly covered;
`status`/`signaledValue` polling is one synchronous round trip per frame each (~100 µs); pipeline/library compile
caching across launches is left to Metal's own on-disk shader cache (measured: warm `newLibraryWithSource` ≈ 0.3 ms
per call versus ~90 ms cold, ANGLE's big library ~2.7 s once) — a `MTLBinaryArchive` layer was not needed.
Presentation: steady-state per-frame traffic contains no readbacks/uploads (`getBytes`/`replaceRegion` never appear,
only two small buffer-to-buffer blits per frame); output goes to IOSurface-backed textures, i.e. no frame-sized copy.

### IDE/Electron 应用（如 VS Code arm64）自动 ANGLE-Metal 启动

**问题**：对 chromium 系（Electron）GUI 应用，maclator 会自动启用 Metal 桥，但 Electron **默认 GL 路径**在 maclator 下会卡在一个阻塞的 GPU-init IPC syscall（`sample` 显示主线程停在 `syscalls::bsd` 阻塞调用），表现为窗口无响应（`CodeWindow: detected unresponsive`）；若强行 `--disable-gpu`（软件渲染）也会黑屏/卡死。

**修复**：`crates/maclator/src/main.rs` 在「bundle 启动 + arm64-only + chromium 系 + GPU 桥可用」**自动启用 Metal 桥**时，自动向 guest argv 注入一组 Chromium/ANGLE 参数（与 `docs/GPU.md` 里验证过的 Chromium GPU 启动一致）：

```
--use-angle=metal --use-gl=angle --enable-gpu --ignore-gpu-blocklist --disable-gpu-sandbox --disable-gpu-watchdog --disable-hang-monitor --disable-renderer-backgrounding
```

（其中 `--disable-hang-monitor` 用于避免翻译较慢时 Chromium 把窗口误判为 unresponsive。）

**启动耗时**：VS Code 首次冷启动在 maclator 下明显偏慢（软件/GL 初始化 + 翻译开销叠加）：无外部负载时 ~2 分钟内出窗；系统负载高（如 load>50）时可能需要 **5–7 分钟**才出窗（期间进程活着、日志在推进、`--disable-hang-monitor` 保证不被误判；实测最终都会出窗并稳定运行）。等待时可用 `sample <pid>` 确认它只是慢（阻塞在宿主 syscall）而非死锁。

这样**无需手动加参数**，直接 `maclator "Visual Studio Code.app" --user-data-dir=... --no-sandbox` 即可正确启动（窗口标题 “Visual Studio Code”、可响应、无 unresponsive）。

- 仅在 `source=="auto"`（自动检测，非显式 `--gpu`）且 `reason=="chromium-family"` 时注入；已存在同名参数则不重复添加。
- **关闭**：`MACLATOR_GPU_ANGLE_FLAGS=0`。
- 不影响 headless 用法：`ELECTRON_RUN_AS_NODE=1 ... -e script` 或 `--version` 下这些标志作为脚本 argv 传入、被忽略（`check_ir_e_apps` 7 应用仍 PASS）。
- 备注：`osascript ... activate` 可用来判定窗口是否可响应；`sample <pid>` 可看阻塞栈；macOS 未授予「屏幕录制」权限时 `screencapture` 只返回桌面壁纸（无法据此判断窗口内容）。

---

## GL Present Bridge（gl-present-bridge，P0/P1 进行中）

**目标**：让 OpenGL/CGL 应用（alacritty 等）在 maclator 下正常显示。状态：P0 完成（判别实验 + 骨架 + present 拦截验证），P1 进行中。

### 使用
```
MACLATOR_GPU_GL=1 ./target/release/maclator --interp --sysroot $SR bench/apps/alacritty/Alacritty.app/Contents/MacOS/alacritty
```

### 已验证事实（P0）
- guest 经 maclator 创建 IOSurface 成功（sid 分配正常、内容写入 100%）；
- 核心核心 CGL 函数（26 个 extern）经 **CFBundleGetFunctionPointerForName 运行时 dlsym 解析**——静态 `__DATA,__interpose` 拦不到（AppKit 早调用还会崩），拦截点必须为 CFBundle interpose / ObjC swizzle；
- **同进程翻译：guest 的 IOSurfaceRef 就是宿主 CFTypeRef**——桥无需跨进程 lookup，直接用 ref 读写；
- glReadPixels 在 guest 内可读出真实帧内容（checksum 47174 非零 = 渲染内容存在）。

### 已实现（gpu/mclgl.m + gpu/mclglbridge.m + gpu.rs）
- `MACLATOR_GPU_GL` 开关（默认关）+ `inject_gl()` 注入链路（gpu.rs）+ `gl_proxy_show/blit()` 宿主代理窗口调用；
- libmclgl.dylib shim：NSOpenGLContext `flushBuffer` swizzle + **CGImage present 路径**（glReadPixels → 翻转 → CGImage → CALayer contents）+ NSWindow setFrame/orderFront clamp（修正离屏窗口）+ **readback checksum 诊断**（非零=渲染内容存在）；
- libmclglbridge.dylib 宿主桥：NSWindow+CALayer 代理窗口（op1=show、op2=blit sid）。

### 已排除的路径
- alacritty 配置无 renderer/egl 开关（0.17 移除）；
- CGWindowListCreateImage 在 macOS 14 被禁（自动视觉验证不可用——**窗口内容判定需人工**）；
- 跨进程 IOSurfaceLookup 需 Mach port right 传递（Apple MultiGPUIOSurface 先例）；
- `__DATA,__interpose` 对 dlsym 解析无效（见上）。

### 未解问题（P1 剩余）
- CGImage 层 contents 更新未在屏幕生效（层组合出黑色底）——需进一步排查 CALayer contents 刷新机制或改 CAMetalLayer/Metal 呈现；
- 窗口生命周期（创建→在屏→被回收循环）的 AppKit 事件回调完整性。

### 里程碑记录
- P0 判别：sid=354/图案写入/lookup 失败/同进程 ref 可用（R-P0）；
- 0.2：注入成功 + flushBuffer observed ×3（首次 present 拦截）；
- P1-1.2：洋红层绑定执行（无崩溃）但组合不可见；readback checksum 非零证明内容存在；
- 稳定性：解释优先实例 40 分钟+ 稳定、应用评级更新为「运行稳定、显示受限」。

### 路径 A Runbook（磁盘清理后执行）

```
1. 清理磁盘（需 >30Gi 空闲）
2. cd ~/Projects/maclator && ./scripts/build-angle.sh   # depot_tools 已就位
3. 产出: ~/Projects/angle-src/out/Mac/libEGL.dylib + libGLESv2.dylib
4. CGL interpose 接入: gpu/mclgl.m 路径 B（已设计，26 extern 映射表在 design.md）
5. 验证: MACLATOR_GPU_GL=1 启动 alacritty → 窗口显示终端内容（黑屏修复）
6. 门禁: ./bench/check_all.sh → 18 PASS
```

### 决策矩阵（呈现修复选项，供选择）

| 选项 | 内容 | 成本 | 风险 | 成功先例 |
|---|---|---|---|---|
| (a) ANGLE 自建 + CGL interpose | 构建_ANGLE_（gclient sync 10GB+，实测把 8.1Gi 盘耗尽——**需 >30Gi 磁盘**）+ 26-extern interpose | 磁盘清理 + 1-2 周接入 | Firefox 154 生产先例 | ✅ |
| (b) alacritty fork 补丁 | macOS 分支改 `DisplayApiPreference::Egl` + 链接 ANGLE | 轻（2 处源码 + 重编译） | 需维护 fork | glutin 枚举存在 ✅ |
| (c) NSOpenGLContext surface 手术 | 替换 backing layer NSCGLSurface | 已实测：IOSurface 替换不组合（md5 对照否定） | ❌ 已否定 | 无 |
| (d) 接受现状 | alacritty 运行稳定（40min+），显示受限 | 零 | 无 | — |

**当前推荐**：(b) 最小代价路径（若用户接受 fork 维护）；否则 (d)。
### 选项 (b) 精确补丁规格（若选择 fork 路径）

文件：`alacritty/src/renderer/platform.rs`（0.17，create_gl_display）

```rust
#[cfg(target_os = "macos")]
let preference = if std::env::var("ALACRITTY_ EGL").is_ok() {
    DisplayApiPreference::Egl  // + 需提供 ANGLE libEGL 路径（EGL_ANGLE_platform_angle）
} else {
    DisplayApiPreference::Cgl
};
```

依赖：ANGLE 构建产物 libEGL.dylib（同选项 a 的构建）+ glutin EGL 在 macOS 的可达性验证（glutin 0.32 枚举存在但 macOS CI 未覆盖——**风险点**）。
工作量：补丁 30 分钟 + ANGLE 构建（同 a）+ glutin-macOS-EGL 兼容性验证（未知，可能发现 glutin macOS EGL 后端未实现——需先 grep glutin 源码 cgl 目录确认 egl 后端文件存在与否）。

**glutin EGL 后端实现细节（Round 12 补充）**：`api/egl/mod.rs` 使用 `libloading::Library` **dlopen 加载 libEGL**（非静态链接）——即只要提供 libEGL.dylib（ANGLE 构建产物），glutin EGL 后端即可在 macOS 运行。选项 (b) 的技术可行性**确认**：alacritty 补丁（Egl preference）+ ANGLE libEGL 于 DYLD_INSERT 或 /usr/local/lib。

### 路径 B 实施进度（CGL interpose 脚手架已写入 gpu/mclgl_cgl.m）

- 机制：interpose `CFBundleGetFunctionPointerForName` → "CGL*" 前缀符号返回 ANGLE libEGL 实现（`MACLATOR_ANGLE_DIR/libEGL.dylib`）；
- 前置：ANGLE 构建产物（scripts/build-angle.sh，等磁盘+网络）；
- 合并时机：ANGLE dylib 产出后并入 mclgl.m 一起编译。
