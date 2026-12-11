// 来源识别与架构判定（tasks 3.4）：接受 .app / .dmg / .zip，输出"这个包能不能装、怎么装"。
//
// 分层：AppSource（AppSource.swift）负责“把候选摆出来”（.dmg 挂载、.zip 解包），
// SourceInspector（本文件）负责“在候选还活着的时候把它探测清楚”（架构 / 身份 / 体积）。
// 真正的文件操作与架构解析交给 installer-tool.sh（D7：判断逻辑只有一份，
// 架构判定规则与 crates/maclator::slices::arm64_only 逐字对齐，D23）。
//
// 核心不变式：**所有探测必须发生在来源还活着的时候**。.dmg 的候选路径指向挂载点，
// unmount 之后整段路径连同内容一起消失；把 arch / identity / 体积统计留到确认单或
// 安装阶段再做，只会得到 "not an application bundle" 这种误导性错误（实测教训）。
// 因此 inspect() 返回的是完整快照，下游不再碰来源路径。

import Foundation

/// 架构判定的三态。与 installer-tool.sh 的 `arch` 输出一一对应。
enum ArchKind: String {
    case arm64Only = "arm64-only"
    case universal
    case intelOnly = "x86_64-only"

    /// 分流说明，直接用在确认单上（3.5）。
    var explanation: String {
        switch self {
        case .arm64Only: return "仅含 arm64 切片，将经 maclator 启动"
        case .universal: return "同时含 arm64 与 x86_64 切片，将按原生应用安装到 /Applications"
        case .intelOnly: return "只有 x86_64 切片，在 Intel Mac 上可直接原生运行，无需安装"
        }
    }
}

/// 一个候选应用的完整探测快照。
///
/// 这些字段全部在“来源还活着”（挂载中 / 解包目录还在）时一次性取齐：
/// .dmg 的 bundleURL 指向挂载点，unmount 之后路径连内容一起消失，
/// 任何延后探测都会失败（D27：安装前就判定完，不拖到确认单）。
struct CandidateApp: Equatable {
    /// 候选 .app 的磁盘位置。.dmg 来源的这份路径是**瞬态**的：
    /// 只可用于展示名与探测期内的操作，不能跨 unmount 使用。
    let bundleURL: URL
    /// 架构判定结果（D23 规则，与 crates/maclator::slices::arm64_only 一致）。
    let arch: ArchKind
    /// 包内主可执行文件路径（诊断与日志用）。
    let exe: String
    /// 包体积快照（卸载后无法再统计）。
    let size: UInt64
    /// 外壳身份快照（identity 同样必须在挂载期间取）。
    let identity: InstallerIdentity
    /// 来源类型（决定确认单默认选项与落盘方式，D8）。
    let kind: InstallCandidate.Kind
    /// 兼容性策略（D14/D19）：maclator / native / repack / refuse。
    var route: String = "native"
    /// 兼容性原因（拒绝或 repack 时展示）。
    var compatReason: String? = nil
}

/// 无法继续的检查结果。description 就是展示给用户的那句话（就地错误，不只写日志）。
enum InspectionError: Error, CustomStringConvertible {
    case unsupported(URL)
    case notABundle(URL)
    case unreadable(URL, String)
    case noAppInside(URL)
    case unresolvable(URL, String)

    var description: String {
        switch self {
        case .unsupported(let u):
            return "不支持的输入：\(u.lastPathComponent) 不是 .app / .dmg / .zip"
        case .notABundle(let u):
            return "\(u.lastPathComponent) 不是一个有效的应用包（缺少 Contents/Info.plist）"
        case .unreadable(let u, let why):
            return "无法读取 \(u.lastPathComponent)：\(firstLine(of: why))"
        case .noAppInside(let u):
            return "\(u.lastPathComponent) 里没有找到 .app（解压产物不可用，终止安装，不留半成品）"
        case .unresolvable(let u, let why):
            return "\(u.lastPathComponent) 无法确定主可执行文件，已拒绝安装。installer-tool 说：\(firstLine(of: why))"
        }
    }
}

/// 主入口：识别一个本地来源包里有哪些可安装的候选应用。
final class SourceInspector {
    private let tool: InstallerTool
    /// 当前会话的来源。它持有挂载点与解包目录，安装结束时回收。
    private var activeSource: LocalFileSource?

    init(tool: InstallerTool) {
        self.tool = tool
    }

    /// 识别来源包，返回候选应用快照。不可安装的输入直接抛 InspectionError（带展示文案）。
    func inspect(url: URL) throws -> [CandidateApp] {
        let ext = url.pathExtension.lowercased()
        guard ext == "app" || ext == "dmg" || ext == "zip" else {
            throw InspectionError.unsupported(url)
        }

        let source = LocalFileSource(url: url, tool: tool)
        let candidates: [InstallCandidate]
        do {
            candidates = try source.candidates()
        } catch {
            source.cleanup()
            throw Self.map(error, url: url)
        }
        if candidates.isEmpty {
            source.cleanup()
            throw InspectionError.noAppInside(url)
        }
        activeSource = source

        do {
            let snapshots = try candidates.map { try probe($0) }
            // 探测完成：.dmg 立刻卸载（安装阶段用 copy-from-dmg 重新挂载），
            // .zip 的解包目录要留到安装完成，等 cleanup()。
            source.releaseVolumes()
            return snapshots
        } catch {
            source.cleanup()
            activeSource = nil
            throw Self.map(error, url: url)
        }
    }

    /// 会话结束：卸载遗留挂载点、删掉解包目录。
    func cleanup() {
        activeSource?.cleanup()
        activeSource = nil
    }

    // MARK: - 探测

    /// 对一个还活着的候选包做完整探测：架构、主可执行文件、体积、外壳身份。
    /// 任何一项拿不到都直接抛错——这些值是安装能不能继续的前提（D27）。
    /// 包内无法确定主可执行文件时直接抛出工具的原话（安装前就拒绝）。
    private func probe(_ candidate: InstallCandidate) throws -> CandidateApp {
        let bundleURL = candidate.appURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: bundleURL.path, isDirectory: &isDir), isDir.boolValue,
              FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent("Contents/Info.plist").path)
        else { throw InspectionError.notABundle(bundleURL) }

        let f = try tool.run("arch", bundleURL.path)
        guard let raw = f["arch"], let arch = ArchKind(rawValue: raw) else {
            throw InspectionError.unresolvable(bundleURL, "无法判定架构")
        }

        let identity = try makeIdentity(bundleURL, arch: arch)
        let plan = CompatibilityAdvisor.makePlan(app: bundleURL)
        return CandidateApp(bundleURL: bundleURL, arch: arch, exe: f["exe"] ?? "",
                            size: Self.directorySize(bundleURL), identity: identity,
                            kind: candidate.kind, route: plan.strategy,
                            compatReason: plan.reason)
    }

    /// 外壳身份：文件名净化与 bundle id 推导全交给 installer-tool.sh 的 identity（D7）。
    /// 与 InstallRunner 的约定一致：落盘后的日志名要用最终路径重算（D24），
    /// 这里只给占位，安装阶段会用 log-name 重算。
    private func makeIdentity(_ bundleURL: URL, arch: ArchKind) throws -> InstallerIdentity {
        let f = try tool.run("identity", bundleURL.path)
        guard let name = f["name"], !name.isEmpty,
              let wid = f["wrapper_id"], !wid.isEmpty
        else { throw InspectionError.unreadable(bundleURL, "无法生成外壳身份（identity 无输出）") }
        let logName = arch == .arm64Only ? "pending" : "native"
        let prefix = "com.maclator.wrapper."
        let bid = (wid.hasPrefix(prefix) && !String(wid.dropFirst(prefix.count)).isEmpty)
            ? String(wid.dropFirst(prefix.count))
            : ""
        return InstallerIdentity(
            bundleID: bid,
            wrapperFileName: name,
            displayName: f["display_name"]?.isEmpty == false ? f["display_name"]! : name,
            wrapperBundleID: wid,
            logBase: logName)
    }

    /// 目录总字节数。个别文件读不了按 0 计，不因它让整条流程失败。
    static func directorySize(_ url: URL) -> UInt64 {
        guard let e = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: UInt64 = 0
        for case let f as URL in e {
            total += (try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(UInt64.init) ?? 0
        }
        return total
    }

    /// 把工具/来源层的错误翻译成带展示文案的 InspectionError。
    private static func map(_ error: Error, url: URL) -> InspectionError {
        switch error {
        case let e as InspectionError:
            return e
        case let e as InstallerToolError:
            // 主可执行文件解析不出来时，保留工具原话（D27：转述而不是改写）。
            let msg = e.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if msg.contains("no such file") { return .unreadable(url, msg) }
            if msg.contains("not an application bundle") { return .notABundle(url) }
            return .unresolvable(url, msg)
        default:
            return .unreadable(url, String(describing: error))
        }
    }
}

private func firstLine(of text: String) -> String {
    text.components(separatedBy: "\n").first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        ?? text
}
