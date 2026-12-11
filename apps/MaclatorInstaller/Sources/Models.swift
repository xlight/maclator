/// 安装器自己的家目录（`~/.maclator`）解析。
///
/// 必须与 `installer-tool.sh` 的 `state_home()` 一致：
/// `MACLATOR_INSTALLER_HOME` 整体替换 `$HOME/.maclator`（测试靠它隔离）。
///
/// 注意区分两件事：
/// - **安装器的状态/受管存储**（本类型）→ 认 `MACLATOR_INSTALLER_HOME`；
/// - **maclator 自己的运行时发现**（`~/.maclator/gpu`、sysroot）→ 工具侧刻意用 `$HOME`，
///   因为 maclator 自己看的是 `$HOME/.maclator`，不走这个环境变量。
enum InstallerHome {
    static var maclatorDir: URL {
        let env = ProcessInfo.processInfo.environment
        if let v = env["MACLATOR_INSTALLER_HOME"], !v.isEmpty {
            return URL(fileURLWithPath: v, isDirectory: true)
        }
        // 优先 $HOME：测试会把 HOME 指到临时目录，而 homeDirectoryForCurrentUser 不理会它。
        let home = env["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        return URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(".maclator", isDirectory: true)
    }

    static var appsDir: URL { maclatorDir.appendingPathComponent("apps", isDirectory: true) }
    static var logsDir: URL { maclatorDir.appendingPathComponent("logs", isDirectory: true) }
}

/// 已安装应用的一条记录：state.json 里的 entry 落到 Swift 侧的模型。
//
// 字段与 design D12 的表一一对应；badge_state 之外还有 computed 的 runtimeState，
// 它是安装器每次打开重算出来的“现在”状态（D28 对账用），与 state.json 里记的“上次”区分开。

import Foundation

/// D28 对账：一条记录在磁盘上缺了什么。两者都缺时按“更外层”的报（外壳先没）。
enum MissingKind {
    case none
    case wrapper          // /Applications 下的外壳没了 -> 可重建
    case store            // 受管存储里的原包没了 -> 只能移除记录
    case native           // 原生安装的包没了 -> 只能移除记录

    var label: String {
        switch self {
        case .none:    return ""
        case .wrapper: return "外壳缺失"
        case .store:   return "原包缺失"
        case .native:  return "应用缺失"
        }
    }

    /// 还能不能重建外壳：只有原包还在、只丢了外壳才行。
    var canRebuild: Bool { self == .wrapper }
}

/// 单个已安装条目。
struct InstalledApp: Identifiable, Hashable {
    var id: String { bundleID }

    var bundleID: String
    var displayName: String
    var arch: String
    var storePath: String?
    var nativePath: String?
    var wrapperPath: String?
    var sourceKind: String
    var sourceMode: String
    var originPath: String
    var runtimeSysroot: String
    var runtimeDyld: String
    var badgeState: String
    var installedAt: String

    /// 打开时重算出来的“现在”状态，可能与 badge_state（“上次渲染时”）不一致。
    var liveState: AppLiveState = .unknown
    /// 4.2 的预警文案：badge-state 的 detail 原样展示（简短版）。
    var liveDetail: String = ""
    /// 4.1 的体积文本。在后台判定阶段算一次（目录体积扫描不能放在 viewFor 里，会卡 UI）。
    var sizeText: String = ""
    /// D28 对账结果：磁盘上的外壳或原包不见了。`.none` 表示一切正常。
    var missing: MissingKind = .none
    /// D17：当前生效的运行时与安装时记录的不一致，提示“更新指向”。
    var runtimeDrifted: Bool = false

    init?(dict: [String: Any]) {
        guard let bundleID = dict["bundle_id"] as? String,
              let displayName = dict["display_name"] as? String,
              let arch = dict["arch"] as? String
        else { return nil }
        self.bundleID = bundleID
        self.displayName = displayName
        self.arch = arch
        self.storePath = dict["store_path"] as? String
        self.nativePath = dict["native_path"] as? String
        self.wrapperPath = dict["wrapper_path"] as? String
        self.sourceKind = dict["source_kind"] as? String ?? ""
        self.sourceMode = dict["source_mode"] as? String ?? ""
        self.originPath = dict["origin_path"] as? String ?? ""
        if let runtime = dict["runtime"] as? [String: Any] {
            self.runtimeSysroot = runtime["sysroot"] as? String ?? ""
            self.runtimeDyld = runtime["dyld"] as? String ?? ""
        } else {
            self.runtimeSysroot = ""
            self.runtimeDyld = ""
        }
        self.badgeState = dict["badge_state"] as? String ?? "unknown"
        self.installedAt = dict["installed_at"] as? String ?? ""
    }

    var isNative: Bool { arch != "arm64-only" }
    var canLaunch: Bool { !isNative || wrapperPath != nil }
}

/// 受管存储里"有包但没有记录"的条目（design D10）。
/// 它不是 InstalledApp（没有 bundle_id、没有记录），所以单独一类，不能塞进 [InstalledApp]。
struct OrphanBundle: Identifiable, Hashable {
    var id: String { path }
    let path: String
    let displayName: String
    let sizeText: String
}

/// 角标状态机（D5/D21）：就绪 / 会退回软件渲染 / 跑不起来 / 无法判定。
enum AppLiveState: String {
    case ready
    case warning
    case error
    case unknown

    init(raw: String) {
        switch raw {
        case "ready": self = .ready
        case "warning": self = .warning
        case "error": self = .error
        default: self = .unknown
        }
    }

    /// 列表里的状态文案：中文，和《界面与交互》保持一致。
    func label(detail: String = "") -> String {
        switch self {
        case .ready: return "就绪"
        case .warning: return detail.isEmpty ? "软件渲染" : "软件渲染（\(detail)）"
        case .error: return detail.isEmpty ? "无法运行" : "无法运行（\(detail)）"
        case .unknown: return detail.isEmpty ? "未知" : "未知（\(detail)）"
        }
    }
}

/// 诊断状态栏的三项（D11/D17）：maclator 可执行文件、sysroot、Metal 桥。
struct RuntimeStatus {
    var maclatorPath: String = ""
    var maclatorFound = false
    var sysroot: String = ""
    var sysrootReady = false
    var guestVersion: String = ""
    var bridgeReady = false
    var bridgeNote = ""
    var dyld: String = ""
}
