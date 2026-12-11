# REPACK (Electron downgrade to macOS 12)

完整面向使用者的操作手册见 [REPACK-USER-MANUAL.md](REPACK-USER-MANUAL.md)。

Tools and scripts for repacking a macOS 13+ Electron app so it runs on macOS 12
(Monterey). First target: ZCode 4.1.2 (Electron 44.7.0) → Electron 43.9.1.

## Quick start

```sh
# dry-run the whole pipeline (no destructive steps)
scripts/repack/repack-zcode-macos12.sh --stage all --dry-run

# build into bench/apps/zcode/repacked/ZCode.app (ad-hoc signed)
scripts/repack/repack-zcode-macos12.sh --stage all \
  --source bench/apps/zcode/ZCode-4.1.2-mac-x64.dmg \
  --runtime /path/to/Electron-43.9.1.app --out bench/apps/zcode/repacked/ZCode.app

scripts/repack/verify.sh bench/apps/zcode/repacked/ZCode.app --target 12
```

## Stages (task groups 1–7)

| stage | what it does |
|---|---|
| preflight | `electron-repack plan`: ABI/fingerprint/x64 gate/target macOS gate; must be GO |
| runtime | locate and verify the offline Electron 43.9.1 runtime |
| build | runtime-shell copy + app.asar carry + helper identity + integrity + updater + fuses + sign + generic probe |
| sign | `codesign --verify --deep --strict` |
| updater | assert `Contents/Resources/app-update.yml` is absent |
| native | `ELECTRON_RUN_AS_NODE` version check; NAPI addons present; arm64-only `sshcrypto.node` skipped |
| host-baseline | generic stability probe result + `verify.sh --target 12` |

## Rules of thumb

- Inputs are never modified; output is a new bundle (design D2).
- `app.asar` stays byte-identical except for the recorded, same-length D20 compatibility patches
  (currently the Electron 44→43 `ClipboardItem` import and call sites); `asar_native_merge.patched`
  remains false. `Info.plist`, entitlements and `app-update.yml` are also adjusted as documented.
- Output `LSMinimumSystemVersion` = runtime floor (12.0); `ElectronAsarIntegrity`
  is dropped when `EnableEmbeddedAsarIntegrityValidation` is disabled.
- Optional native addons that declare a higher minOS are allowed exceptions
  (`ssh2/sshcrypto.node` is skipped; SSH falls back to pure JS). Bundled
  `Resources/tools/*` binaries are likewise optional.
- Signing: ad-hoc works locally. Do not create or trust a self-signed certificate.
  For distribution use a real Developer ID Application certificate and keep the same identity
  across rebuilds for stable TCC/Keychain grants.

## Known limitations

- Electron 43 reaches EOL in 2027-01; the repacked app then stops receiving upstream fixes.
- Chromium 150 vs 152 renderer differences are possible; validate on a real macOS 12 Intel Mac.
- TCC permissions (Screen Recording / Accessibility / Camera / Mic / AppleEvents)
  must be re-granted after re-signing; `tccutil reset <service> dev.zcode.app` helps during testing.
- The generic probe proves launch stability only, never app-level functional acceptance.

## TCC 权限矩阵与重授权（macOS 12）

| 权限 (TCC service) | ZCode 用途 | 重签后处理 |
|---|---|---|
| Screen Recording (kTCCServiceScreenCapture) | Computer Use / 屏幕捕获 | 系统设置 → 隐私与安全性 → 屏幕录制，重新勾选 ZCode |
| Accessibility (kTCCServiceAccessibility) | UI 自动化 / 输入注入 | 隐私与安全性 → 辅助功能，重新添加 /Applications/ZCode.app |
| Camera / Microphone | 音视频采集 | 首次使用弹窗，或隐私设置中勾选 |
| AppleEvents (kTCCServiceAppleEvents) | 自动化脚本 | 首次自动化时弹窗允许 |
| Bluetooth | 网页蓝牙 | 首次使用时弹窗 |

测试时可用：

    tccutil reset ScreenCapture dev.zcode.app
    tccutil reset Accessibility dev.zcode.app
    tccutil reset All dev.zcode.app
    tccutil reset All dev.zcode.cua-helper

### Keychain / safeStorage 提示

重签后首次读取凭据（@napi-rs/keyring）会弹出“ZCode 想使用钥匙串中储存的机密信息”，选择“始终允许”；旧 token 可能因 Keychain ACL 绑定旧身份而不可读，需要重新登录一次。使用同一签名身份重建可避免反复授权。

### 更新源纵深防御

ZCODE_UPDATE_FEED 可覆盖更新源；构建/测试脚本默认把它指向 http://127.0.0.1:9（不可达），用于验证删除 app-update.yml 后即便应用自带更新逻辑也不会拉回不兼容的官方包。

## Saved Application State（重要）

Electron 应用在 macOS 13+ 上首次启动/退出会写 `~/Library/Saved Application State/<bundle-id>.savedState/`。
如果这份状态是**旧运行时**（例如 Electron 44）写的，**新运行时（43）恢复窗口时可能触发**
`NSPersistentUIRequiresSecureCoding` → `EXC_BAD_INSTRUCTION (SIGILL)` crash。

repack 后首次启动前建议清理：

```sh
rm -rf "$HOME/Library/Saved Application State/dev.zcode.app.savedState"
# 或者把整个目录改名留作备份
```

也可以把清理写进 repack 流水线的最后一步（见 `scripts/repack/repack-zcode-macos12.sh` 的 post 阶段）。
