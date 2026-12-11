# Usage

## Command line

```
maclator [options] ./arm64-binary [args...]

  --dyld PATH        arm64 dyld to use (default /usr/lib/dyld; $MACLATOR_DYLD)
  --sysroot DIR      directory with the arm64e dyld shared cache (else auto-discovered, see SETUP.md)
  --gpu              route the guest's Metal API to the host GPU
  --gpu-only SUBSTR  give the GPU only to guest processes whose arguments contain SUBSTR
  --gpu-process      same as --gpu --gpu-only --type=gpu-process
  --no-gpu           never load the bridge (overrides automatic detection and $MACLATOR_GPU)
  --print-plan       print the resolved launch plan on stderr, then run
  --dry-run          print the resolved launch plan on stderr and exit
  --interp           interpreter only (no JIT/AOT): slow, useful to rule out JIT bugs
  --no-aot           do not load or save the translation cache
  --aot-build FILE   translate every __text block of FILE ahead of time (full AOT)
                     env: MACLATOR_AOT_MAX_CODE overrides the 512 MiB code cap (bytes)
  MACLATOR_AOT_FULL=1  only load a full-__text AOT build; otherwise translate online
  --trace            log syscalls / Mach messages / path redirections
  --dump-on-fault    on a crash write registers + disassembly to /tmp/maclator-fault-<pid>.log
```

More flags, environment variables and signals: [DEBUGGING.md](DEBUGGING.md).

## The GUI installer

If you prefer clicking to typing, build the GUI installer:

```bash
scripts/build-installer.sh    # builds apps/MaclatorInstaller and assembles the .app bundle
```

Then drag a local `.app`, `.dmg` or `.zip` onto its window, confirm, and done. The installer

- checks the architecture (`arm64-only` goes through maclator, `universal` installs natively
  into `/Applications`, `x86_64`-only is refused with an explanation instead of an install),
- moves the original app into `~/.maclator/apps/` by default (copy is one click away;
  `.dmg` sources can only be copied out),
- puts a same-named wrapper app into `/Applications` whose icon is the original plus a small
  badge. **Always open the wrapper** — from Finder, Launchpad or its Dock icon. Running the
  wrapper's binary directly from a terminal bypasses LaunchServices and macOS will not
  attribute the process to the wrapper.
- uninstalls by deletion only: the wrapper, the stored copy and the state entry are removed;
  the original file is never moved back.

An install that is interrupted (crash, force-quit, power loss) can leave a bundle in
`~/.maclator/apps/` with no entry in the state file. The installer lists such a bundle as
**"未记录"** rather than hiding it, because it cannot tell a leftover from something you put
there yourself — so it never deletes one on its own. Select it and use **移除** to delete that
one copy (the state file and anything in `/Applications` are left alone). Interrupted staging
directories (`.staging-*`) are reclaimed automatically after 24 hours.

The installer needs a working maclator and sysroot first (it reuses the same automatic
sysroot discovery the command line uses, and shows maclator / sysroot / Metal bridge status
in its status bar). Download catalogs are a future project, tracked in [ROADMAP.md](ROADMAP.md).

`maclator /Applications/Foo.app` works as well: a bundle path is resolved to its main executable. For an
arm64-only app whose bundle ships `Contents/Frameworks/<X> Framework.framework` (Electron and the other
Chromium-family apps), the Metal bridge is enabled automatically and one line is printed; `--no-gpu` turns
that off. Passing the executable path (`Foo.app/Contents/MacOS/Foo`) keeps the old behaviour: nothing is
enabled unless you ask for it. `--dry-run` prints the decision (`target`, `gpu`, `source`, `reason`, `shim`,
`argv`) without launching anything, and `--print-plan` prints it and keeps going.

Notes that apply to every app:

- Programs must be **arm64** Mach-Os (`file app` should say `arm64`); arm64e-only or FairPlay-encrypted
  (App Store / iOS-on-Mac) binaries do not work.
- Run **ad-hoc re-signed** copies if a binary complains about signatures: `codesign -f -s - file`.
- First launch of a big app is slow (translation happens on the fly). **Quit apps normally** (Cmd+Q, or a
  graceful `Browser.close` over DevTools): the translation cache (`~/Library/Caches/Maclator/aot/`) is written on
  a normal exit, and subsequent launches are several times faster. A killed process saves nothing.
- Electron/Chromium apps need `--no-sandbox` (the Chromium sandbox cannot initialise under Maclator).
- Every Maclator version bump that changes code generation invalidates the translation cache.

## Chromium (with GPU acceleration)

1. Download a Chromium snapshot for **Mac_Arm** and unzip it, e.g. into `~/Downloads/chromium-arm64`:
   `https://commondatastorage.googleapis.com/chromium-browser-snapshots/Mac_Arm/1706829/chrome-mac.zip`
   (revision 1706829 = Chromium 157.0.8079.0, the one this was developed with; other revisions may work).
2. Launch (installed to `~/bin` by `scripts/install.sh`):

```bash
chromium-gpu [url]                       # arm64 Chromium, GPU bridge, DevTools on 127.0.0.1:9333
CHROMIUM_DIR=/path/to/Chromium.app/Contents/MacOS chromium-gpu   # if it is somewhere else
```

The launcher (`gpu/chromium-gpu`) runs:

```bash
maclator --gpu --gpu-only --type=gpu-process ./Chromium --no-sandbox --disable-gpu-sandbox --disable-gpu-watchdog \
  --use-angle=metal --use-gl=angle --enable-gpu --ignore-gpu-blocklist \
  --renderer-process-limit=1 --disable-extensions --disable-sync --disable-background-networking --disable-component-update \
  --disable-features=Translate,OptimizationHints,MediaRouter,AutofillServerCommunication,SpareRendererForSitePerProcess,GlobalMediaControls \
  --user-data-dir=~/chromium-data --no-first-run --no-default-browser-check --remote-debugging-port=9333
```

Why these flags: only the GPU process loads the bridge (giving every helper process the bridge starved the
renderers); `--disable-gpu-watchdog` because long first-time shader compiles trip Chromium's watchdog; the
"lean" flags cut the process count from 13 to 10 and page load time by ~40 % on a 4-core machine.
Without a GPU: `maclator ./Chromium --no-sandbox --disable-gpu --user-data-dir=/tmp/chromium-data …`.

Check acceleration through DevTools: open `http://127.0.0.1:9333/json/version`, or in the browser `chrome://gpu`
(should report "Metal" ANGLE, hardware accelerated compositing/rasterization).

## VS Code

Download the **darwin-arm64** zip (`https://update.code.visualstudio.com/latest/darwin-arm64/stable`), unzip into
`~/vscode-arm64`, then:

```bash
vscode-gpu   # also installed as `code`; by scripts/install.sh; VSCODE_DIR / VSCODE_DATA override locations
# software rendering variant:
cd ~/vscode-arm64 && maclator "./Visual Studio Code.app/Contents/MacOS/Code" --no-sandbox --disable-gpu \
    --user-data-dir=$HOME/vscode-data --disable-workspace-trust
```

`vscode-gpu` runs with V8's JIT enabled (in-page 3e6 loop 51 ms vs 545 ms with `--js-flags=--jitless`, median frame after a keystroke 23 ms vs 38 ms). Add `--js-flags=--jitless` if you hit V8 JIT stability problems.
The integrated terminal may warn "unable to resolve shell environment"; that only affects its environment.

## balenaEtcher

```bash
etcher-gpu        # runs /Applications/balenaEtcher.app (arm64) with the GPU bridge and --no-sandbox
```

Without `--gpu` the app aborts ("GPU … usable. Goodbye"): Electron cannot start its GPU process without a Metal
device, so either use the launcher or add `--disable-gpu`. Flashing drives (raw disk access) has not been tested.

## Any other Electron/Chromium app

```bash
maclator /Applications/Foo.app             # bundle resolution + Metal bridge, chosen automatically
maclator --dry-run /Applications/Foo.app   # show what would be used without launching anything
```

If the automatic decision is wrong, or the bridge makes rendering worse, `--no-gpu` turns it off. The
explicit form still works and is the thing to reach for when debugging:

```bash
maclator --gpu --gpu-only --type=gpu-process ./App --no-sandbox --disable-gpu-sandbox --disable-gpu-watchdog \
  --use-angle=metal --use-gl=angle --enable-gpu --ignore-gpu-blocklist
```

## Plain command line tools

```bash
maclator ./fastfetch
ELECTRON_RUN_AS_NODE=1 maclator "…/Code" -e "console.log(process.version)"
```

## 安装器自动识别与选型（compat-plan）

安装器通过 `installer-tool.sh compat-plan <app>` 调用内置 Swift 兼容性顾问（`MaclatorInstaller --compat-plan`），
输出与 `electron-repack plan` 同一契约的 JSON：架构、Electron 版本、最低 macOS、宿主版本、运行时可可用性与策略
（`native` / `maclator` / `repack` / `refuse`）。默认只展示计划；`x86_64-only + 最低版本 > 宿主 + Electron + 降级运行时可用` 时
选择 `repack`，其余情形按既有规则原生安装、经 maclator 启动或拒绝。

```sh
scripts/installer-tool.sh compat-plan /Applications/Foo.app
build/Maclator\ Installer.app/Contents/MacOS/Maclator\ Installer --compat-plan /Applications/Foo.app
```
