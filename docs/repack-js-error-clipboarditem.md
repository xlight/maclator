# repacked ZCode JS 报错定位：Electron 43 缺少 `ClipboardItem` 导出

## 症状

双击 repacked `ZCode.app`，启动即弹 `Uncaught Exception:`，代码位置 `.../app.asar/out/main/index.js:423`；
该行是压缩后的单行，界面上只显示代码片段，没有可读的错误消息。

## 根因

ZCode 4.1.2 的主进程代码包含：

```js
import { BrowserWindow, clipboard, ClipboardItem, ... } from "electron";
```

`ClipboardItem` 是 **Electron 44** 才加入的 API；Electron 43.9.1 的 `electron` 模块没有该导出。
ESM 在**模块链接阶段**就会抛：

```text
SyntaxError: The requested module 'electron' does not provide an export named 'ClipboardItem'
```

因此应用在业务代码运行前就启动失败，Electron 默认的未捕获异常框显示的是压缩后的整行代码。

## 复现证据（本地）

用 Electron 43.9.1 运行一个最小 ESM app：

```js
import { ClipboardItem } from 'electron';
```

`ELECTRON_RUN_AS_NODE` 下得到：

```text
SyntaxError: The requested module 'electron' does not provide an export named 'ClipboardItem'
```

## 修复

构建阶段做两处**同长度、可审计**的 ASAR 字节补丁（`scripts/electron-repack/electron_repack.py`）：

1. 命名导入：`ClipboardItem as tG` → `nativeImage as tG`；
2. 调用点：`clipboard.write([new ClipboardItem({...})])` → `clipboard.write({image: NativeImage})`。

构建报告记录在 `app_resources.compat_patches`。

## 社区参考

- Electron Breaking Changes（`ClipboardItem` 属于 44+ 的 W3C 剪贴板 API）：https://www.electronjs.org/docs/latest/breaking-changes
- 同类 Electron 44 clipboard 迁移记录：https://github.com/lodyai/lody/blob/8dd70a67205603268546721b018bc6c8570b976f/.agents/notes/implemented/bug-fix/2026-10-10-dsh-electron-runtime.zh.md
- Electron 主进程未捕获异常弹 native box 的处理参考：https://github.com/ChisaAlter/WhaleIsle/pull/369

## 验证

- 输出 ASAR：`ClipboardItem as tG` 0 处、`nativeImage as tG` 1 处、旧调用 0 处、新调用 1 处。
- 启动日志：`[main] [arms] electron initialized env=prod version=4.1.2`。
- 主窗口出现：`1200x800 @ (360,84)`。
