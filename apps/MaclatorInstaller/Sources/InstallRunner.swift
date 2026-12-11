// 安装执行（tasks 3.5–3.7）：确认单 -> 搬运 -> 外壳 -> 注册 -> 写 state。
//
// 原则（design）：
// - 所有文件操作走 installer-tool.sh；外壳生成走 build-wrapper.sh（D7：逻辑只有一份）；
// - 注册优先用公开的 LSRegisterURL，lsregister 只是兜底，都不行就依赖 /Applications
//   的自动扫描，绝不因此让安装失败（D7 工具表）；
// - state 的唯一真相是 ~/.maclator/state.json，写操作经 installer-tool 的互斥与原子写（D12/D22）。

import AppKit
import CoreServices
import Foundation

/// 一次安装的确认单：UI 展示与实际执行共用同一份数据。
struct InstallPlan {
    enum Mode { case moveDefault, copy }

    /// 用户选中的候选应用（来源识别阶段的产物）
    let candidate: CandidateApp
    /// 来源归档的路径（`.dmg` 或 `.zip`）；`.app` 来源为空。
    /// 只用于“从归档里取包”（`.dmg`）与记录来源位置（`.zip`），不参与 `.app` 的搬运。
    let archivePath: URL?
    /// 来源类型决定默认选项（D8）：`.app` 默认移动；`.dmg` / `.zip` 只能复制
    let source: InstallCandidate
    var mode: Mode = .moveDefault

    /// 落盘目标（执行前算好，执行时不再猜）。
    /// arm64-only → 受管存储；universal → /Applications 原生位置（D18）。
    let destination: URL
    /// 是否是 universal（原生安装，不生成外壳）
    let isNative: Bool
}

/// 冲突检测的结果（D22/D25）：凡是“不是我建的”，一律不动。
enum InstallConflict: CustomStringConvertible {
    /// /Applications 下已有同名条目，但不是本安装器创建的
    case foreignWrapper(path: URL)
    /// 受管存储里已有同名 .app
    case storedCopyExists(path: URL)
    /// 本安装器的另一条记录已经占了这个外壳路径
    case ownRecordCollision(bundleID: String)

    var description: String {
        switch self {
        case .foreignWrapper(let p):
            return "/Applications 下已有 \(p.path)，但它不是本安装器创建的。请先手动处理（改名或删除），安装器不会覆盖别人的条目。"
        case .storedCopyExists(let p):
            return "受管存储里已有一个没有记录的应用：\(p.path)。安装器不会覆盖它。"
                + "要重新安装，请先在已安装列表里移除它，或手动删除该目录。"
        case .ownRecordCollision(let id):
            return "已安装列表里有另一个应用（\(id)）占了同一个外壳名。请先给它换名或卸载，再继续。"
        }
    }
}

/// 安装编排器：串行跑完 确认 -> 搬运 -> 外壳 -> 注册 -> 写 state。
/// 耗时部分全部在后台线程，UI 只收进度回调（D15：不确定进度条 + 取消）。
final class InstallRunner {
    private let tool: InstallerTool
    private let scriptsDir: URL
    /// 外壳与原生应用的安装根目录。默认 /Applications；测试时注入临时目录，
    /// 避免自检碰到真实系统目录。internal 以便临时驱动构造隔离实例（验证完即删）。 
    internal let applicationsDir: URL

    init(tool: InstallerTool, scriptsDir: URL,
         applicationsDir: URL = URL(fileURLWithPath: "/Applications", isDirectory: true))
    {
        self.tool = tool
        self.scriptsDir = scriptsDir
        self.applicationsDir = applicationsDir
    }

    // MARK: - 冲突检测（D22/D25）

    /// 返回 nil 表示无冲突，可以继续。
    ///
    /// 注意：同一 bundle id 已存在**不是冲突**，是重装（D30），由 install() 走替换流程。
    /// 所以这里不再提前返回，而是继续检查外壳路径——否则显示名变了时，
    /// 新的外壳路径会被漏检（可能正好撞上别人的条目）。
    func checkConflicts(bundleID: String, displayName: String, wrapperName: String,
                        usesStoreCopy: Bool) throws -> InstallConflict?
    {
        // 一次读全部记录，两条检查共用（design D2）。
        var entries: [[String: Any]] = []
        let idsOut = try tool.runText("state-list")
        for line in idsOut.components(separatedBy: "\n") {
            let id = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { continue }
            guard let raw = try? tool.runText("state-get", id),
                  let data = raw.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            entries.append(dict)
        }

        // 1. 别的记录是否占了同一个外壳路径（自己的那条不算）。
        for dict in entries {
            guard let id = dict["bundle_id"] as? String, id != bundleID else { continue }
            guard let wp = dict["wrapper_path"] as? String,
                  (wp as NSString).lastPathComponent == wrapperName + ".app"
            else { continue }
            return .ownRecordCollision(bundleID: id)
        }

        // 2. 受管存储里已有同名包、且没有任何记录认领它（design D2）。
        //    **不排除本 bundle 自己那条**——重装时那份副本就是它自己的。
        if usesStoreCopy {
            let storeURL = InstallerHome.appsDir
                .appendingPathComponent("\(wrapperName).app", isDirectory: true)
            let claimed = entries.contains { dict in
                guard let rel = dict["store_path"] as? String, !rel.isEmpty else { return false }
                return Self.resolveStorePath(rel).path == storeURL.path
            }
            if !claimed, FileManager.default.fileExists(atPath: storeURL.path) {
                return .storedCopyExists(path: storeURL)
            }
        }

        // 3. /Applications 下已有同名但不是本安装器创建的 → 停下
        let wrapperURL = applicationsDir.appendingPathComponent("\(wrapperName).app", isDirectory: true)
        if FileManager.default.fileExists(atPath: wrapperURL.path) {
            let marker = wrapperURL.appendingPathComponent("Contents/Info.plist")
            let owned: Bool
            if let plist = NSDictionary(contentsOf: marker),
               let bid = plist["CFBundleIdentifier"] as? String,
               bid.hasPrefix("com.maclator.wrapper.")
            {
                // 同是外壳：它属于某个已安装条目吗？属于 → 正常覆盖路径（卸载流程会管）；
                // 不属于任何条目 → 视同外来。
                owned = entries.contains { ($0["bundle_id"] as? String) == bid }
            } else {
                owned = false
            }
            if !owned { return .foreignWrapper(path: wrapperURL) }
        }
        return nil
    }

    /// 把状态文件里的路径还原成绝对路径，并校验它仍在 `root` 内（design D11）。
    /// 越界返回 nil——调用方拒绝使用并报出来，不静默忽略。
    /// 校验在符号链接解析**之后**做。
    static func safeResolve(_ path: String, root: URL) -> URL? {
        let resolved = path.hasPrefix("/")
            ? URL(fileURLWithPath: path, isDirectory: true)
            : root.appendingPathComponent(path, isDirectory: true)
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
        let target = resolved.standardizedFileURL.resolvingSymlinksInPath().path
        if target == rootPath || target.hasPrefix(rootPath + "/") { return resolved }
        return nil
    }

    /// 把相对 `~/.maclator` 的 store_path 还原成绝对路径（design D11 的路径校验在调用方做）。
    static func resolveStorePath(_ rel: String) -> URL {
        if rel.hasPrefix("/") { return URL(fileURLWithPath: rel, isDirectory: true) }
        return InstallerHome.maclatorDir.appendingPathComponent(rel, isDirectory: true)
    }

    private func isKnownWrapper(bundleID: String) throws -> Bool {
        // 外壳属不属于本安装器，看 state 里有没有一条记录正指着它。
        // bundle id 形式是 com.maclator.wrapper.<原 id>，逐条比对后端部分。
        let prefix = "com.maclator.wrapper."
        let out = try tool.runText("state-list")
        for line in out.components(separatedBy: "\n") {
            let id = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { continue }
            guard let raw = try? tool.runText("state-get", id),
                  let data = raw.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let wp = dict["wrapper_path"] as? String
            else { continue }
            if (wp as NSString).lastPathComponent == (bundleID as NSString).lastPathComponent { return true }
            // 同一栏：如果外壳的标识正好对上这条记录，就算它是我们自己的
            if bundleID.hasPrefix(prefix) {
                let original = String(bundleID.dropFirst(prefix.count))
                if id == original { return true }
            }
        }
        return false
    }

    // MARK: - 降级重打包安装（第 4 路由）

    private func installRepacked(_ plan: InstallPlan, _ identity: InstallerIdentity,
                                 onProgress: @escaping (Double, String) -> Void) throws
    {
        onProgress(0.05, "正在准备降级重打包…")
        if !FileManager.default.isWritableFile(atPath: applicationsDir.path) {
            throw InstallError.failed("没有 /Applications 的写权限：降级安装需要管理员权限。")
        }
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("zcode-repack-" + UUID().uuidString + ".app", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        _ = try tool.run("repack-app", plan.candidate.bundleURL.path, temporary.path)
        onProgress(0.8, "正在安装降级后的应用…")
        let destination = plan.destination
        if FileManager.default.fileExists(atPath: destination.path) {
            let marker = destination.appendingPathComponent("Contents/Info.plist")
            if let plist = NSDictionary(contentsOfFile: marker.path),
               let bundleID = plist["CFBundleIdentifier"] as? String,
               bundleID == identity.bundleID
            {
                try? FileManager.default.removeItem(at: destination)
            } else {
                throw InstallError.conflict("/Applications 下已有 (destination.path)，但它不是本安装器创建的同名条目")
            }
        }
        _ = try tool.run("copy-app", temporary.path, destination.path)
        register(destination)
        try recordRepackedState(bundleID: identity.bundleID, plan: plan, nativePath: destination.path)
        onProgress(1.0, "安装完成")
    }

    private func recordRepackedState(bundleID: String, plan: InstallPlan, nativePath: String) throws {
        let entry: [String: Any] = [
            "bundle_id": bundleID,
            "display_name": plan.candidate.bundleURL.deletingPathExtension().lastPathComponent,
            "arch": "x64-repacked",
            "store_path": NSNull(),
            "native_path": nativePath,
            "wrapper_path": NSNull(),
            "source_kind": String(describing: plan.source.kind),
            "source_mode": "copied",
            "origin_path": Self.originPath(plan),
            "runtime": ["sysroot": "", "dyld": ""],
            "badge_state": "native",
            "installed_at": ISO8601DateFormatter().string(from: Date()),
        ]
        let data = try JSONSerialization.data(withJSONObject: entry)
        _ = try tool.run("state-put", bundleID, stdin: String(data: data, encoding: .utf8))
    }

    // MARK: - 安装执行（后台线程，报告进度，可取消）

    /// 执行一次安装。progress 收到 0...1 之间的不确定进度（D15）；抛出的错原样展示。
    /// 运行时只解析一次（D17：钉住，各处用同一个）。
    func install(plan plan0: InstallPlan, arch: ArchKind, identity: InstallerIdentity,
                 onProgress: @escaping (Double, String) -> Void) throws
    {
        if plan0.candidate.route == "repack" {
            try installRepacked(plan0, identity, onProgress: onProgress)
            return
        }
        onProgress(0.05, "正在解析运行时…")
        let runtime = try resolveRuntime()
        // 归一化搬运语义：`.zip` 恒为复制（见 effectiveMode），后面所有步骤都用这个结果，
        // 不再各自判断——否则 state 里会记成 moved 而实际是 copy。
        let plan = InstallPlan(candidate: plan0.candidate, archivePath: plan0.archivePath,
                               source: plan0.source, mode: Self.effectiveMode(plan0),
                               destination: plan0.destination, isNative: plan0.isNative)

        // 冲突检测先行（3.6 / design D9）：放在这里而不是 UI 层，
        // 这样无头 `--install` 以及将来任何非图形入口都会执行同一套检查。
        if let conflict = try checkConflicts(bundleID: identity.bundleID,
                                             displayName: identity.displayName,
                                             wrapperName: identity.wrapperFileName,
                                             usesStoreCopy: !plan.isNative)
        {
            throw InstallError.conflict(conflict.description)
        }

        onProgress(0.10, "正在准备…")
        let storeApps = InstallerHome.appsDir
        try FileManager.default.createDirectory(at: storeApps, withIntermediateDirectories: true)

        // 同一 bundle id 已有记录 → 重装（D30）：先落新副本，成功后才动旧的。
        // 全新安装与重装的失败语义不同，所以分成两条路，不混在一起写。
        // universal 没有受管副本也没有外壳，重装就是覆盖 /Applications 下那个原生包。
        let oldEntry = try existingEntry(bundleID: identity.bundleID)

        // 自装自己（D30）：来源就是受管存储里那一份时，重装毫无意义（只会把自己复制给自己），
        // 必须直接拒绝并说明，而不是走一遍替换。
        if let old = oldEntry, let storeRel = old["store_path"] as? String, !storeRel.isEmpty {
            let storeURL = storeRel.hasPrefix("/")
                ? URL(fileURLWithPath: storeRel, isDirectory: true)
                : InstallerHome.maclatorDir.appendingPathComponent(storeRel, isDirectory: true)
            if storeURL.path == plan.candidate.bundleURL.path {
                throw InstallError.failed("这个来源就是已安装的那一份（" + storeRel + "），无需重新安装")
            }
        }

        if plan.isNative {
            // /Applications 是 root:admin drwxrwxr-x，非管理员写不进去（design Risks）。
            // 提前说清楚，而不是让 mv 在暂存之后才抛 EACCES。
            if !FileManager.default.isWritableFile(atPath: applicationsDir.path) {
                throw InstallError.failed("没有 /Applications 的写权限：原生安装需要管理员权限。"
                                          + "可以改用拖入 .app（走受管存储），或以管理员身份运行安装器。")
            }
            if oldEntry != nil {
                if let n = oldEntry?["native_path"] as? String {
                    _ = try? tool.run("unregister", n)
                    try? FileManager.default.removeItem(atPath: n)
                }
            }
            // 写前记录：/Applications 的落盘在跨卷时不是原子的（design D8），所以**先写意图再落盘**。
            // 落盘失败时条目仍在、路径不存在 → 判为"应用缺失、可移除"，
            // 而不是在 /Applications 下留一个没有记录的包。
            try recordState(bundleID: identity.bundleID, plan: plan, storePath: nil,
                            wrapperPath: nil, nativePath: plan.destination.path, arch: arch,
                            runtime: ["sysroot": runtime.sysroot, "dyld": runtime.dyld], badgeState: "ready")

            // 落到 plan.destination（/Applications/<name>.app）——上面已把旧的同名包清掉。
            onProgress(0.15, "正在搬运应用包…")
            let nativeURL = try landSource(plan: plan, at: plan.destination)
            try recordState(bundleID: identity.bundleID, plan: plan, storePath: nil,
                            wrapperPath: nil, nativePath: nativeURL.path, arch: arch,
                            runtime: ["sysroot": runtime.sysroot, "dyld": runtime.dyld], badgeState: "ready")
            onProgress(1.0, "安装完成")
            return
        }
        if let old = oldEntry {
            try reinstall(plan: plan, arch: arch, identity: identity, old: old,
                          runtime: runtime, storeApps: storeApps, onProgress: onProgress)
            return
        }

        onProgress(0.15, "正在搬运应用包…")
        let storeURL = try landSource(plan: plan, at: plan.destination)

        // 写前记录（design D8）：落盘成功后立即写一条最小记录（wrapper_path 为空），
        // 后面任何一步失败都还能恢复成"外壳缺失、可重建"，而不是变成孤儿。
        // 写记录本身失败时把刚落的副本删掉——此时没有任何东西引用它（任务 2.2b）。
        do {
            try recordState(bundleID: identity.bundleID, plan: plan,
                            storePath: relativeToHome(storeURL), wrapperPath: nil,
                            nativePath: nil, arch: arch,
                            runtime: ["sysroot": runtime.sysroot, "dyld": runtime.dyld],
                            badgeState: "unknown")
        } catch {
            try? FileManager.default.removeItem(at: storeURL)
            throw error
        }

        // 走到这里一定是 arm64-only：universal 在上面已提前返回。
        // 状态先判，图标再画，最后才拼外壳：build-wrapper 会 ad-hoc 签名，
        // 签完再往里塞图标会破坏它的资源封印（CodeResources），系统可能拒绝启动。
        onProgress(0.45, "正在判定运行状态…")
        let badge = (try? badgeState(for: storeURL)) ?? "unknown"

        // 日志基名必须在拼外壳**之前**算好（D24：以最终落盘路径为准）。
        // 以前是先给占位、等 build-wrapper 签完名再回改 plist——那会把 ad-hoc 签名的
        // 资源封印改坏（实测 codesign: invalid Info.plist），系统可能拒绝启动。
        onProgress(0.5, "正在算日志名…")
        let finalIdentity = withLogBase(identity, logBase(for: storeURL))

        onProgress(0.55, "正在生成外壳…")
        let iconStage = renderBadgeIcon(storeURL: storeURL, state: badge)
        defer { iconStage.map { _ = try? FileManager.default.removeItem(at: $0.deletingLastPathComponent()) } }
        let wrapperURL = try buildWrapper(plan: plan, identity: finalIdentity,
                                          storeURL: storeURL, runtime: runtime,
                                          badgeIcon: iconStage)

        onProgress(0.8, "正在注册…")
        register(wrapperURL)

        onProgress(0.9, "正在写入状态…")
        try recordState(bundleID: identity.bundleID, plan: plan,
                        storePath: relativeToHome(storeURL), wrapperPath: wrapperURL.path,
                        nativePath: nil, arch: arch,
                        runtime: ["sysroot": runtime.sysroot, "dyld": runtime.dyld], badgeState: badge)
        onProgress(1.0, "安装完成")
    }

    /// 从落盘后的路径算日志基名（与 bundle id 无关，D24）。
    private func logBase(for storeURL: URL) -> String {
        let f = (try? tool.run("log-name", storeURL.path)) ?? [:]
        return f["log_name"] ?? "maclator"
    }

    /// 换掉身份里的日志基名（结构体是不可变的，重建一份）。
    private func withLogBase(_ identity: InstallerIdentity, _ logBase: String) -> InstallerIdentity {
        InstallerIdentity(bundleID: identity.bundleID,
                          wrapperFileName: identity.wrapperFileName,
                          displayName: identity.displayName,
                          wrapperBundleID: identity.wrapperBundleID,
                          logBase: logBase)
    }

    // MARK: - 重装（D30）

    /// 读 state 里同一 bundle id 的旧记录；没有就返回 nil。
    private func existingEntry(bundleID: String) throws -> [String: Any]? {
        guard (try? tool.run("state-get", bundleID)) != nil else { return nil }
        let out = try tool.runText("state-get", bundleID)
        guard let data = out.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return dict
    }

    /// 重装：先把新版本完整落到**暂存路径**，全部成功后才替换旧的（D30）。
    ///
    /// 失败语义：任何一步失败都只删暂存产物，旧外壳与旧副本保持可用；
    /// 报错时明确告知“旧版本未受影响”。这样用户不会遇到“新版本没装上、旧版本也没了”。
    private func reinstall(plan: InstallPlan, arch: ArchKind, identity: InstallerIdentity,
                           old: [String: Any], runtime: ResolvedRuntime,
                           storeApps: URL, onProgress: @escaping (Double, String) -> Void) throws
    {
        let finalStore = plan.destination
        let finalWrapper = applicationsDir.appendingPathComponent("\(identity.wrapperFileName).app", isDirectory: true)
        let tag = "\(ProcessInfo.processInfo.processIdentifier)-" + String(Int(Date().timeIntervalSince1970))
        let stageStore = storeApps.appendingPathComponent(".new-\(tag).app", isDirectory: true)
        let stageWrapper = applicationsDir.appendingPathComponent(".new-\(tag).app", isDirectory: true)
        let fm = FileManager.default
        try? fm.removeItem(at: stageStore)
        try? fm.removeItem(at: stageWrapper)

        var stageWrapperBuilt = false
        var swapStarted = false
        do {
            onProgress(0.15, "正在搬运新版本…")
            _ = try landSource(plan: plan, at: stageStore)
                onProgress(0.45, "正在判定运行状态…")
            let badge = (try? badgeState(for: stageStore)) ?? "unknown"

            onProgress(0.55, "正在生成新外壳…")
            let iconStage = renderBadgeIcon(storeURL: stageStore, state: badge)
            defer { iconStage.map { _ = try? fm.removeItem(at: $0.deletingLastPathComponent()) } }
            // 外壳里的目标写**最终**路径（D16）：包先落在暂存名上，换过去之后指向的最终位置已经存在。
            // 日志基名按**最终**落盘路径算（D24）；外壳先建在暂存名上，但换过去后路径就是 finalStore。
            let reinstallIdentity = withLogBase(identity, logBase(for: finalStore))
            _ = try buildWrapper(plan: plan, identity: reinstallIdentity, storeURL: stageStore,
                                 runtime: runtime, badgeIcon: iconStage,
                                 output: stageWrapper, targetApp: finalStore)
            stageWrapperBuilt = true
                onProgress(0.8, "正在替换旧版本…")
            swapStarted = true
            try swapIn(stageStore: stageStore, stageWrapper: stageWrapper,
                       finalStore: finalStore, finalWrapper: finalWrapper,
                       identity: identity, old: old)

            onProgress(0.9, "正在注册…")
            register(finalWrapper)

            onProgress(0.95, "正在写入状态…")
            try recordState(bundleID: identity.bundleID, plan: plan,
                            storePath: relativeToHome(finalStore), wrapperPath: finalWrapper.path,
                            nativePath: nil, arch: arch,
                            runtime: ["sysroot": runtime.sysroot, "dyld": runtime.dyld], badgeState: badge)
            onProgress(1.0, "重装完成")
        } catch {
            // 只清暂存，不碰旧版本。
            try? fm.removeItem(at: stageStore)
            if stageWrapperBuilt { try? fm.removeItem(at: stageWrapper) }
            // 替换已经开始后再失败，旧版本可能已被删掉一半——不能骗用户说“未受影响”。
            if swapStarted {
                throw InstallError.failed("重装中断：旧版本可能已被部分替换。请查看已安装列表确认状态。\(error)")
            }
            throw InstallError.failed("重装失败，旧版本未受影响：\(error)")
        }
    }

    /// 把暂存的新版本换到最终位置。调用时新版本已完整，因此这里才动旧的。
    private func swapIn(stageStore: URL, stageWrapper: URL, finalStore: URL, finalWrapper: URL,
                        identity: InstallerIdentity, old: [String: Any]) throws
    {
        let fm = FileManager.default

        // 旧外壳必须确认是自己的才能删（D22）：只认带 com.maclator.wrapper. 前缀的标识。
        let oldWrapper = (old["wrapper_path"] as? String).map { URL(fileURLWithPath: $0) }
        var toRemove: [URL] = []
        if fm.fileExists(atPath: finalWrapper.path) {
            guard Self.isOwnWrapper(finalWrapper, expectedID: identity.wrapperBundleID) else {
                throw InstallError.conflict("\(finalWrapper.lastPathComponent) 已存在，但不是本安装器为这个应用创建的外壳。请先手动处理。")
            }
            toRemove.append(finalWrapper)
        } else if let ow = oldWrapper, ow.path != finalWrapper.path, fm.fileExists(atPath: ow.path),
                  Self.isOwnWrapper(ow, expectedID: identity.wrapperBundleID)
        {
            // 显示名变了：旧外壳名字不同，也要清掉，否则会留下一个点不开的残留。
            toRemove.append(ow)
        }

        // 1. 旧受管副本让位（同卷 rename，原子）。
        //    注意要比**旧记录的 store_path**：显示名变了时新路径与旧路径不同，
        //    只删 finalStore 会把旧副本留在存储里占空间（还让“卸载”漏删）。
        // 路径校验（design D11）：越界就不删，宁可留一份垃圾也不能删到受管存储外面。
        let oldStore = (old["store_path"] as? String).flatMap {
            Self.safeResolve($0, root: InstallerHome.maclatorDir)
        }
        if let os = oldStore, os.path != finalStore.path, fm.fileExists(atPath: os.path) {
            try? fm.removeItem(at: os)
        }
        if fm.fileExists(atPath: finalStore.path) { try fm.removeItem(at: finalStore) }
        try fm.moveItem(at: stageStore, to: finalStore)

        // 2. 旧外壳让位，新外壳就位
        for u in toRemove { try? fm.removeItem(at: u) }
        try fm.moveItem(at: stageWrapper, to: finalWrapper)
    }

    // MARK: - 重建外壳（D28）

    /// 重建丢失的外壳：**不搬动**受管存储里的原包，只重新生成 `/Applications` 下的外壳条目。
    /// 运行时、日志基名、身份都从 state 里读回，保证与原来那条外壳等价。
    func rebuildWrapper(bundleID: String,
                        onProgress: @escaping (Double, String) -> Void = { _, _ in }) throws -> URL {
        guard let entry = try existingEntry(bundleID: bundleID) else {
            throw InstallError.failed("没有这个应用的记录，无法重建")
        }
        guard let storeRel = entry["store_path"] as? String, !storeRel.isEmpty else {
            throw InstallError.failed("这条记录没有受管副本（可能是原生安装），不需要重建外壳")
        }
        let storeURL = storeRel.hasPrefix("/")
            ? URL(fileURLWithPath: storeRel, isDirectory: true)
            : InstallerHome.maclatorDir.appendingPathComponent(storeRel, isDirectory: true)
        guard FileManager.default.fileExists(atPath: storeURL.path) else {
            throw InstallError.failed("受管副本也不在了，没有东西可指——只能移除这条记录")
        }

        // 外壳名优先沿用旧外壳的文件名（这样重建后用户看到的还是同一个名字），
        // 旧外壳不存在时才退回净化后的显示名。
        let displayName = (entry["display_name"] as? String) ?? storeURL.deletingPathExtension().lastPathComponent
        let oldWrapperPath = entry["wrapper_path"] as? String
        let wrapperName: String
        if let op = oldWrapperPath, !op.isEmpty {
            wrapperName = URL(fileURLWithPath: op).deletingPathExtension().lastPathComponent
        } else {
            let f = try tool.run("sanitize-name", displayName)
            wrapperName = f["name"] ?? displayName
        }

        let rt = entry["runtime"] as? [String: Any]
        let runtime = ResolvedRuntime(sysroot: (rt?["sysroot"] as? String) ?? "",
                                      dyld: (rt?["dyld"] as? String) ?? "")

        // 日志基名：优先沿用旧外壳里的（它就是原来那一个）；外壳已经没了才重新算。
        let logBase: String
        if let op = oldWrapperPath,
           let plist = NSDictionary(contentsOfFile:
               (op as NSString).appendingPathComponent("Contents/Info.plist")),
           let b = plist["MaclatorLogBase"] as? String, !b.isEmpty
        {
            logBase = b
        } else {
            let f = (try? tool.run("log-name", storeURL.path)) ?? [:]
            logBase = f["log_name"] ?? "maclator"
        }

        let identity = InstallerIdentity(
            bundleID: bundleID,
            wrapperFileName: wrapperName,
            displayName: displayName,
            wrapperBundleID: "com.maclator.wrapper." + bundleID,
            logBase: logBase)

        let archRaw = (entry["arch"] as? String) ?? ""
        let arch: ArchKind
        switch archRaw {
        case "universal": arch = .universal
        case "x64-repacked": arch = .universal
        default: arch = .arm64Only
        }
        let candidate = CandidateApp(bundleURL: storeURL, arch: arch, exe: "",
                                     size: 0, identity: identity, kind: .app)
        let plan = InstallPlan(candidate: candidate, archivePath: nil,
                               source: InstallCandidate(appURL: storeURL,
                                                        sourceDescription: storeURL.lastPathComponent,
                                                        kind: .app),
                               mode: .copy,
                               destination: applicationsDir
                                   .appendingPathComponent("\(wrapperName).app", isDirectory: true),
                               isNative: false)

        onProgress(0.3, "正在判定运行状态…")
        let badge = (try? badgeState(for: storeURL)) ?? "unknown"
        onProgress(0.5, "正在重新生成外壳…")
        let iconStage = renderBadgeIcon(storeURL: storeURL, state: badge)
        defer { iconStage.map { _ = try? FileManager.default.removeItem(at: $0.deletingLastPathComponent()) } }
        let wrapperURL = try buildWrapper(plan: plan, identity: identity, storeURL: storeURL,
                                          runtime: runtime, badgeIcon: iconStage)

        onProgress(0.85, "正在注册…")
        register(wrapperURL)

        // 写回 state：wrapper_path 与 badge_state 都要更新，否则下次打开还会认为外壳缺失。
        var updated = entry
        updated["wrapper_path"] = wrapperURL.path
        updated["badge_state"] = badge
        let data = try JSONSerialization.data(withJSONObject: updated)
        _ = try tool.run("state-put", bundleID, stdin: String(data: data, encoding: .utf8))
        onProgress(1.0, "重建完成")
        return wrapperURL
    }

    private static func isOwnWrapper(_ url: URL, expectedID: String) -> Bool {
        guard let plist = NSDictionary(contentsOfFile:
            url.appendingPathComponent("Contents/Info.plist").path),
              let bid = plist["CFBundleIdentifier"] as? String
        else { return false }
        if !bid.hasPrefix("com.maclator.wrapper.") { return false }
        // 期望的 id 对得上最稳；对不上时只要是本安装器前缀也接受（同一外壳被换过名）。
        return bid == expectedID || expectedID.hasPrefix("com.maclator.wrapper.")
    }

    // MARK: - 步骤

    /// store_path 是相对 `~/.maclator` 的（D12），这里把它还原成绝对路径。
    /// 用 InstallerHome 而不是 homeDirectoryForCurrentUser：前者认 MACLATOR_INSTALLER_HOME，
    /// 与 installer-tool 的 state_home() 保持一致，否则测试隔离会失效。
    private func relativeToHome(_ url: URL) -> String {
        let maclator = InstallerHome.maclatorDir.path
        if url.path.hasPrefix(maclator + "/") { return String(url.path.dropFirst(maclator.count + 1)) }
        return url.path
    }

    /// 实际生效的搬运语义。`.zip` 恒为复制（D8）：对它“移动”动的只是临时解压目录，
    /// 原始 zip 一直都在，用户在文件系统里看不到任何“移动”发生。
    private static func effectiveMode(_ plan: InstallPlan) -> InstallPlan.Mode {
        (plan.source.kind == .zip) ? .copy : plan.mode
    }

    /// 来源位置（只用于展示与诊断）。
    /// `.dmg` / `.zip` 记归档文件本身——`.zip` 若记解压出来的临时包，路径随后就被删了，
    /// 对诊断毫无意义。
    private static func originPath(_ plan: InstallPlan) -> String {
        if plan.source.kind == .dmg || plan.source.kind == .zip {
            return plan.archivePath?.path ?? plan.candidate.bundleURL.path
        }
        return plan.candidate.bundleURL.path
    }

    /// 落盘：把来源包放到 `dst`。
    /// - `.dmg` 来源只能从只读挂载点复制（重新 mount 一次，由工具保证卸载，D8）
    /// - 其余来源按用户选的移动/复制语义处理
    private func landSource(plan: InstallPlan, at dst: URL) throws -> URL {
        let src = plan.candidate.bundleURL
        let tool = self.tool

        // 目标检查先行：任何来源（含 .dmg）都走同一条友好报错。
        // 以前这个检查写在 .dmg 分支之后，而 .dmg 分支提前 return，所以 .dmg 来源永远走不到，
        // 用户看到的是工具的原始报错（design D4）。
        if FileManager.default.fileExists(atPath: dst.path) {
            throw InstallError.conflict("目标已存在：\(dst.lastPathComponent)，安装器不会覆盖")
        }

        // 暂存目录放在受管存储下：与最终路径同卷时 mv 是 rename（原子的）；
        // 不同卷时退化成拷贝+删除，由写前记录兜底（design D6/D8）。
        let staging = InstallerHome.appsDir.path

        if plan.source.kind == .dmg {
            let f = try tool.run("copy-from-dmg", plan.archivePath?.path ?? src.path,
                                 dst.path, "--staging-dir=\(staging)")
            guard f["copied"] != nil else {
                throw InstallError.failed("从镜像复制失败：\(f)")
            }
            return dst
        }

        // .zip 强制复制：对它“移动”动的只是临时解压目录，原始 zip 始终不动（D8）。
        let mode: InstallPlan.Mode = (plan.source.kind == .zip) ? .copy : plan.mode
        switch mode {
        case .moveDefault:
            let f = try tool.run("move-app", src.path, dst.path, "--staging-dir=\(staging)")
            guard f["moved"] != nil else { throw InstallError.failed("移动失败：\(f)") }
            return dst
        case .copy:
            let f = try tool.run("copy-app", src.path, dst.path, "--staging-dir=\(staging)")
            guard f["copied"] != nil else { throw InstallError.failed("复制失败：\(f)") }
            return dst
        }
    }

    /// 用 render-icon.sh 现画一张带状态角标的 .icns，返回临时文件路径；失败返回 nil。
    ///
    /// 图标源的选择有一坑：**不能直接传 .app 给 icon-badger**。icon-badger 对 .app 走的是
    /// NSWorkspace.iconForFile:，而那接口会把系统对“本机跑不起来的应用”的修饰一并渲染进去
    /// （arm64-only 包在 Intel Mac 上就会得到一层半透明白蒙层），于是角标图标天生带着
    /// “不可执行”的外观。改成直接读包里的 .icns，拿到的就是未经修饰的品牌图。
    private func renderBadgeIcon(storeURL: URL, state: String) -> URL? {
        let renderer = scriptsDir.appendingPathComponent("render-icon.sh")
        guard FileManager.default.isExecutableFile(atPath: renderer.path) else { return nil }

        let source = iconSource(in: storeURL)
        // render-icon.sh 不接受已存在的目标，所以先建空目录再让它写进去。
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("maclator-badge-\(ProcessInfo.processInfo.processIdentifier)-\(state)", isDirectory: true)
        try? FileManager.default.removeItem(at: tmp)
        guard (try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)) != nil
        else { return nil }

        let out = tmp.appendingPathComponent("icon.icns")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [renderer.path, out.path, state, source.path]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              FileManager.default.fileExists(atPath: out.path) else { return nil }
        return out
    }

    /// 包内图标的**未被系统修饰**的来源：优先真实存在的 .icns，找不到才退回 .app。
    private func iconSource(in bundle: URL) -> URL {
        let resources = bundle.appendingPathComponent("Contents/Resources", isDirectory: true)
        var candidates: [String] = []

        // Info.plist 里声明的那个名字优先（它通常就是真实文件名）。
        if let plist = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")),
           let declared = plist["CFBundleIconFile"] as? String, !declared.isEmpty
        {
            candidates.append(declared)
            if !declared.hasSuffix(".icns") { candidates.append(declared + ".icns") }
        }
        candidates += ["AppIcon.icns", "app.icns", "icon.icns"]

        for name in candidates {
            let url = resources.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return bundle  // 实在没有图标文件才交给 NSWorkspace（可能会带修饰，总比空白好）
    }

    // MARK: - 更新运行时指向（D17 / 4.2）

    /// 把已装应用外壳里的运行时指向换成**当前生效**的那一套。
    /// 只改外壳自己的 Info.plist，不动受管存储里的原包。
    ///
    /// 顺序很关键：改完 plist 必须重新 ad-hoc 签名，否则资源封印失效；
    /// 签完再重新注册，让 LaunchServices 看到新的包。
    func updateRuntime(bundleID: String) throws -> String {
        guard let entry = try existingEntry(bundleID: bundleID) else {
            throw InstallError.failed("没有这个应用的记录")
        }
        guard let wrapperPath = entry["wrapper_path"] as? String, !wrapperPath.isEmpty else {
            throw InstallError.failed("这条记录没有外壳（原生安装不需要更新指向）")
        }
        let wrapper = URL(fileURLWithPath: wrapperPath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: wrapper.path) else {
            throw InstallError.failed("外壳也不在了，先用“重建外壳”把它做出来")
        }

        let current = try resolveRuntime()
        let plistURL = wrapper.appendingPathComponent("Contents/Info.plist")
        guard var dict = NSDictionary(contentsOf: plistURL) as? [String: Any] else {
            throw InstallError.failed("读不了外壳的 Info.plist")
        }
        dict["MaclatorSysroot"] = current.sysroot
        dict["MaclatorDyld"] = current.dyld
        guard (dict as NSDictionary).write(to: plistURL, atomically: true) else {
            throw InstallError.failed("写不了外壳的 Info.plist")
        }

        // 改完内容必须重签，否则代码签名把资源封印对不上，系统可能拒绝启动。
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["-f", "-s", "-", wrapper.path]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw InstallError.failed("外壳重签名失败（codesign 退出 \(process.terminationStatus)）")
        }
        register(wrapper)

        var updated = entry
        let rt = updated["runtime"] as? [String: Any] ?? [:]
        var newRt = rt
        newRt["sysroot"] = current.sysroot
        newRt["dyld"] = current.dyld
        updated["runtime"] = newRt
        let data = try JSONSerialization.data(withJSONObject: updated)
        _ = try tool.run("state-put", bundleID, stdin: String(data: data, encoding: .utf8))
        return current.sysroot
    }

    struct ResolvedRuntime { var sysroot = ""; var dyld = "" }

    private func resolveRuntime() throws -> ResolvedRuntime {
        let f = try tool.run("runtime")
        return ResolvedRuntime(sysroot: f["sysroot"] ?? "", dyld: f["dyld"] ?? "")
    }

    /// 落盘后用 installer-tool 判一次真实状态，写进 state 的 badge_state（D5）。
    /// 用已落盘的包判（不是源包），落盘后源包可能已经不在了。
    private func badgeState(for storeURL: URL) throws -> String {
        let f = try tool.run("badge-state", storeURL.path)
        return f["state"] ?? "unknown"
    }

    /// - `output`：外壳包落在哪（默认为最终路径）。重装时先落到暂存名上，成功后再换到最终位置。
    /// - `targetApp`：写进外壳 Info.plist 的原包路径（默认为 `storeURL`）。重装时必须写**最终**路径，
    ///   因为外壳先建在暂存名上，但换过去之后它指向的是最终位置（D16）。
    private func buildWrapper(plan: InstallPlan, identity: InstallerIdentity,
                             storeURL: URL, runtime: ResolvedRuntime,
                             badgeIcon: URL? = nil,
                             output: URL? = nil,
                             targetApp: URL? = nil) throws -> URL
    {
        // 外壳名：净化过的显示名 + .app，落到安装根目录。
        var wrapperName = identity.wrapperFileName
        var wrapperURL = output ?? applicationsDir.appendingPathComponent("\(wrapperName).app", isDirectory: true)
        if output == nil && FileManager.default.fileExists(atPath: wrapperURL.path) {
            // 同名但不属于任何条目 → 3.6 的冲突检测在前面已经拦过；这里是最后一道保险。
            let alt = "\(wrapperName) (2).app"
            wrapperURL = applicationsDir.appendingPathComponent(alt, isDirectory: true)
            if FileManager.default.fileExists(atPath: wrapperURL.path) {
                throw InstallError.conflict("/Applications 下已有 \(wrapperName).app")
            }
            wrapperName = (alt as NSString).deletingPathExtension
        }

        let builder = scriptsDir.appendingPathComponent("build-wrapper.sh").path
        let target = targetApp ?? storeURL
        var args = [builder, wrapperURL.path,
                    "--target=\(target.path)",
                    "--binary=\(resolvedMaclator())",
                    "--log-base=\(identity.logBase)",
                    "--bundle-id=\(identity.wrapperBundleID)",
                    "--name=\(wrapperName)",
                    "--display-name=\(identity.displayName)",
                    "--target-bundle-id=\(identity.bundleID)",
                    // 图标优先级：带角标的现画图标 > 原应用自带的 .icns 拷贝。
                    // 两者都没有时外壳会用系统通用图标，不报错（build-wrapper 自己 warn）。
                    badgeIcon != nil ? "--icon=\(badgeIcon!.path)" : "--icon-from=\(storeURL.path)"]
        if !runtime.sysroot.isEmpty { args.append("--sysroot=\(runtime.sysroot)") }
        if !runtime.dyld.isEmpty && runtime.dyld != "/usr/lib/dyld" { args.append("--dyld=\(runtime.dyld)") }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = args
        let errPipe = Pipe()
        process.standardError = errPipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw InstallError.failed("生成外壳失败：\(err)")
        }
        return wrapperURL
    }

    /// 与 installer-tool 的 `maclator_bin()` 一致：`$MACLATOR_BIN` → `$HOME/bin/maclator` → /usr/local/bin。
    /// 用 $HOME 而不是 homeDirectoryForCurrentUser：后者不理会环境变量，会让测试拿到真人的路径。
    private func resolvedMaclator() -> String {
        let env = ProcessInfo.processInfo.environment
        if let b = env["MACLATOR_BIN"], !b.isEmpty, FileManager.default.isExecutableFile(atPath: b) {
            return b
        }
        let home = env["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        let p = home + "/bin/maclator"
        if FileManager.default.isExecutableFile(atPath: p) { return p }
        return "/usr/local/bin/maclator"
    }

    private func register(_ wrapper: URL) {
        // 首选公开 API（D7）；失败就走工具的 lsregister 兜底；再失败就依赖自动扫描，不报错。
        let url = wrapper as CFURL
        if LSRegisterURL(url, true) == noErr { return }
        _ = try? tool.run("register", wrapper.path)
    }

    private func recordState(bundleID: String, plan: InstallPlan, storePath: String?,
                            wrapperPath: String?, nativePath: String?, arch: ArchKind,
                            runtime: [String: String], badgeState: String) throws
    {
        let entry: [String: Any] = [
            "bundle_id": bundleID,
            "display_name": plan.candidate.bundleURL.deletingPathExtension().lastPathComponent,
            "arch": arch == .arm64Only ? "arm64-only" : "universal",
            "store_path": storePath as Any,
            "native_path": nativePath as Any,
            "wrapper_path": wrapperPath as Any,
            "source_kind": String(describing: plan.source.kind),
            "source_mode": Self.effectiveMode(plan) == .moveDefault ? "moved" : "copied",
            "origin_path": Self.originPath(plan),
            "runtime": runtime,
            "badge_state": badgeState,
            "installed_at": ISO8601DateFormatter().string(from: Date()),
        ]
        let data = try JSONSerialization.data(withJSONObject: entry)
        _ = try tool.run("state-put", bundleID, stdin: String(data: data, encoding: .utf8))
    }
}

enum InstallError: Error, CustomStringConvertible {
    case conflict(String)
    case failed(String)

    var description: String {
        switch self {
        case .conflict(let s): return s
        case .failed(let s): return s
        }
    }
}

/// 身份信息：安装确认单与外壳生成共用（1.2 净化后的结果）。
struct InstallerIdentity: Equatable {
    /// bundle id（原应用的）
    let bundleID: String
    /// 外壳文件名基（已净化，不含 .app）
    let wrapperFileName: String
    /// 展示名（Info.plist 的 CFBundleDisplayName/CFBundleName）
    let displayName: String
    /// 外壳的 bundle id（com.maclator.wrapper.*）
    let wrapperBundleID: String
    /// 日志基名（路径哈希，与 bundle id 无关）
    let logBase: String
}
