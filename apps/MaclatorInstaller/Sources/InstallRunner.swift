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
    /// 重新安装：同一 bundle id 已存在（走“替换”流程）
    case reinstall(bundleID: String)

    var description: String {
        switch self {
        case .foreignWrapper(let p):
            return "/Applications 下已有 \(p.lastPathComponent)，但它不是本安装器创建的。请先手动处理（改名或删除），安装器不会覆盖别人的条目。"
        case .storedCopyExists(let p):
            return "受管存储里已有 \(p.lastPathComponent)，请先处理它（或先卸载对应应用），安装器不会静默覆盖。"
        case .ownRecordCollision(let id):
            return "已安装列表里有另一个应用（\(id)）占了同一个外壳名。请先给它换名或卸载，再继续。"
        case .reinstall(let id):
            return "该应用已安装（\(id)）。继续将替换受管副本与外壳，而不是产生第二条记录。"
        }
    }
}

/// 安装编排器：串行跑完 确认 -> 搬运 -> 外壳 -> 注册 -> 写 state。
/// 耗时部分全部在后台线程，UI 只收进度回调（D15：不确定进度条 + 取消）。
final class InstallRunner {
    private let tool: InstallerTool
    private let scriptsDir: URL
    private var cancelled = false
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

    func cancel() { cancelled = true }

    // MARK: - 冲突检测（D22/D25）

    /// 返回 nil 表示无冲突，可以继续。
    func checkConflicts(bundleID: String, displayName: String, wrapperName: String) throws -> InstallConflict? {
        // 1. 查 state：同一 bundle id 已存在 → 走重新安装
        let list = try tool.run("state-list")
        if list.keys.contains(bundleID) {
            return .reinstall(bundleID: bundleID)
        }
        // 2. 查本安装器的其它记录是否占了同一个外壳路径
        let idsOut = try tool.runText("state-list")
        for line in idsOut.components(separatedBy: "\n") {
            let id = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id != bundleID else { continue }
            let raw = try tool.runText("state-get", id)
            if let data = raw.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let wp = dict["wrapper_path"] as? String,
               (wp as NSString).lastPathComponent == wrapperName + ".app"
            {
                return .ownRecordCollision(bundleID: id)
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
                owned = (try? isKnownWrapper(bundleID: bid)) ?? false
            } else {
                owned = false
            }
            if !owned { return .foreignWrapper(path: wrapperURL) }
        }
        return nil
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

    // MARK: - 安装执行（后台线程，报告进度，可取消）

    /// 执行一次安装。progress 收到 0...1 之间的不确定进度（D15）；抛出的错原样展示。
    /// 运行时只解析一次（D17：钉住，各处用同一个）。
    func install(plan plan0: InstallPlan, arch: ArchKind, identity: InstallerIdentity,
                 onProgress: @escaping (Double, String) -> Void) throws
    {
        cancelled = false
        onProgress(0.05, "正在解析运行时…")
        let runtime = try resolveRuntime()
        // 归一化搬运语义：`.zip` 恒为复制（见 effectiveMode），后面所有步骤都用这个结果，
        // 不再各自判断——否则 state 里会记成 moved 而实际是 copy。
        let plan = InstallPlan(candidate: plan0.candidate, archivePath: plan0.archivePath,
                               source: plan0.source, mode: Self.effectiveMode(plan0),
                               destination: plan0.destination, isNative: plan0.isNative)

        onProgress(0.10, "正在准备…")
        let home = FileManager.default.homeDirectoryForCurrentUser
        let storeApps = home.appendingPathComponent(".maclator/apps", isDirectory: true)
        try FileManager.default.createDirectory(at: storeApps, withIntermediateDirectories: true)

        if cancelled { throw InstallError.cancelled }
        onProgress(0.15, "正在搬运应用包…")
        let storeURL = try landSource(plan: plan, to: storeApps)

        if cancelled { cleanupPartial(storeURL: storeURL, plan: plan); throw InstallError.cancelled }

        if arch == .universal {
            // universal 按原生应用装进 /Applications（D18）：没有外壳，没有桥，没有角标。
            // 注意：landSource 已经把它落到 plan.destination（就是 /Applications/<name>.app），
            // 这里不能再搬一次——那会撞上“目标已存在”的冲突，把一次正常安装变成失败。
            try recordState(bundleID: identity.bundleID, plan: plan, storePath: nil,
                            wrapperPath: nil, nativePath: plan.destination.path, arch: arch,
                            runtime: ["sysroot": runtime.sysroot, "dyld": runtime.dyld], badgeState: "ready")
            onProgress(1.0, "安装完成")
            return
        }

        // 状态先判，图标再画，最后才拼外壳：build-wrapper 会 ad-hoc 签名，
        // 签完再往里塞图标会破坏它的资源封印（CodeResources），系统可能拒绝启动。
        onProgress(0.45, "正在判定运行状态…")
        let badge = (try? badgeState(for: storeURL)) ?? "unknown"

        onProgress(0.55, "正在生成外壳…")
        let iconStage = renderBadgeIcon(storeURL: storeURL, state: badge)
        defer { iconStage.map { _ = try? FileManager.default.removeItem(at: $0.deletingLastPathComponent()) } }
        let wrapperURL = try buildWrapper(plan: plan, identity: identity,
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

    // MARK: - 步骤

    private func relativeToHome(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if url.path.hasPrefix(home + "/") { return String(url.path.dropFirst(home.count + 1)) }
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

    /// 落盘：把来源包放到 `plan.destination`。
    /// - `.dmg` 来源只能从只读挂载点复制（重新 mount 一次，由工具保证卸载，D8）
    /// - 其余来源按用户选的移动/复制语义处理
    private func landSource(plan: InstallPlan, to storeApps: URL) throws -> URL {
        _ = storeApps  // 目录已由调用方创建；这里只关心最终目的地
        let src = plan.candidate.bundleURL
        let dst = plan.destination
        let tool = self.tool
        if plan.source.kind == .dmg {
            // .dmg 只能从挂载点复制出来，不可移动（D8）。
            let f = try tool.run("copy-from-dmg", plan.archivePath?.path ?? plan.candidate.bundleURL.path, dst.path)
            guard f["copied"] != nil else {
                throw InstallError.failed("从镜像复制失败：\(f)")
            }
            return dst
        }
        if FileManager.default.fileExists(atPath: dst.path) {
            throw InstallError.conflict("目标已存在：\(dst.lastPathComponent)，安装器不会覆盖")
        }
        // .zip 强制复制：对它“移动”动的只是临时解压目录，原始 zip 始终不动（D8）。
        let mode: InstallPlan.Mode = (plan.source.kind == .zip) ? .copy : plan.mode
        switch mode {
        case .moveDefault:
            let f = try tool.run("move-app", src.path, dst.path)
            guard f["moved"] != nil else { throw InstallError.failed("移动失败：\(f)") }
            return dst
        case .copy:
            let f = try tool.run("copy-app", src.path, dst.path)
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

    /// 按最终落盘路径重算日志基名（D24），完成后写回外壳的 Info.plist。
    /// build-wrapper.sh 已把 --log-base 写进去；这里做的是“搬运后再校准”。
    private func refreshLogBase(wrapper: URL, storePath: String) {
        let f = try? tool.run("log-name", storePath)
        guard let base = f?["log_name"], !base.isEmpty else { return }
        let plistURL = wrapper.appendingPathComponent("Contents/Info.plist")
        guard var dict = NSDictionary(contentsOf: plistURL) as? [String: Any] else { return }
        dict["MaclatorLogBase"] = base
        (dict as NSDictionary).write(to: plistURL, atomically: true)
    }

    private func buildWrapper(plan: InstallPlan, identity: InstallerIdentity,
                             storeURL: URL, runtime: ResolvedRuntime,
                             badgeIcon: URL? = nil) throws -> URL
    {
        // 外壳名：净化过的显示名 + .app，落到安装根目录。
        var wrapperName = identity.wrapperFileName
        var wrapperURL = applicationsDir.appendingPathComponent("\(wrapperName).app", isDirectory: true)
        if FileManager.default.fileExists(atPath: wrapperURL.path) {
            // 同名但不属于任何条目 → 3.6 的冲突检测在前面已经拦过；这里是最后一道保险。
            let alt = "\(wrapperName) (2).app"
            wrapperURL = applicationsDir.appendingPathComponent(alt, isDirectory: true)
            if FileManager.default.fileExists(atPath: wrapperURL.path) {
                throw InstallError.conflict("/Applications 下已有 \(wrapperName).app")
            }
            wrapperName = (alt as NSString).deletingPathExtension
        }

        let builder = scriptsDir.appendingPathComponent("build-wrapper.sh").path
        var args = [builder, wrapperURL.path,
                    "--target=\(storeURL.path)",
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
        // build-wrapper 生成的外壳带了一个占位 logBase；落盘路径已定，按 D24 换成正确的。
        if identity.logBase == "pending" {
            refreshLogBase(wrapper: wrapperURL, storePath: storeURL.path)
        }
        return wrapperURL
    }

    private func resolvedMaclator() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let p = home.appendingPathComponent("bin/maclator").path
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

    private func cleanupPartial(storeURL: URL, plan: InstallPlan) {
        // 取消或中途失败：删掉已落盘的半成品（D15）。复制模式的源文件本来就没动，无需处理。
        if plan.mode == .moveDefault { try? FileManager.default.removeItem(at: storeURL) }
    }
}

enum InstallError: Error, CustomStringConvertible {
    case cancelled
    case conflict(String)
    case failed(String)

    var description: String {
        switch self {
        case .cancelled: return "已取消，半成品已清理"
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
