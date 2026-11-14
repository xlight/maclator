// 来源识别与架构判定（tasks 3.4）：接受 .app / .dmg / .zip，输出"这个包能不能装、怎么装"。
//
// 和 AppSource（“怎么拿到候选包”）是前后两段：SourceInspector（本文件）做
// accept -> classify -> 分流；AppSource 做 mount/unzip 和候选枚举。两个都在 Swift 侧做
// 编排，真正的文件搬运与架构解析交给 installer-tool.sh（D7：判断逻辑只有一份，
// 架构判定规则与 crates/maclator::slices::arm64_only 逐字对齐，D23）。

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

/// 一个来源包里（可能多个）候选应用的清单。
struct CandidateApp: Equatable {
    /// 候选的 .app 包路径
    let bundleURL: URL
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
            return "\(u.lastPathComponent) 无法确定主可执行文件，已拒绝安装。maclator 说：\(firstLine(of: why))"
        }
    }
}

/// 主入口：识别一个本地来源包里有哪些可安装的候选应用。
final class SourceInspector {
    private let tool: InstallerTool

    init(tool: InstallerTool) {
        self.tool = tool
    }

    /// 识别来源包，返回候选应用列表。不可安装的输入直接抛 InspectionError（带展示文案）。
    func inspect(url: URL) throws -> [CandidateApp] {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "app":
            return try inspectBundle(url)
        case "dmg":
            return try inspectDmg(url)
        case "zip":
            return try inspectZip(url)
        default:
            throw InspectionError.unsupported(url)
        }
    }

    /// 对单个 .app 做架构判定。返回（架构，主可执行文件路径）。
    /// 包内无法确定主可执行文件时直接抛出 maclator 的原话（D27：安装前就拒绝）。
    func classify(_ bundleURL: URL) throws -> (arch: ArchKind, exe: String) {
        do {
            let f = try tool.run("arch", bundleURL.path)
            guard let raw = f["arch"], let arch = ArchKind(rawValue: raw) else {
                throw InspectionError.unresolvable(bundleURL, "无法判定架构")
            }
            return (arch, f["exe"] ?? "")
        } catch let e as InstallerToolError {
            throw InspectionError.unresolvable(bundleURL, e.stderr)
        }
    }

    func findApps(under root: URL) throws -> [CandidateApp] {
        var hits: [CandidateApp] = []
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return [] }
        for case let file as URL in enumerator {
            if file.pathExtension.lowercased() == "app" {
                hits.append(CandidateApp(bundleURL: file))
                enumerator.skipDescendants()
            }
        }
        if hits.isEmpty { throw InspectionError.noAppInside(root) }
        return hits
    }

    // MARK: - private

    private func inspectBundle(_ url: URL) throws -> [CandidateApp] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue,
              FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/Info.plist").path)
        else { throw InspectionError.notABundle(url) }
        return [CandidateApp(bundleURL: url)]
    }

    private func inspectDmg(_ url: URL) throws -> [CandidateApp] {
        // 这里只做“看一眼里面有几个 app”（mount -> 枚举 -> unmount），真正的复制发生
        // 在用户确认之后，由 copy-from-dmg 一次做完（挂载 -> 复制 -> 卸载，D7/D15）。
        let fields: [String: String]
        do {
            fields = try tool.run("mount-dmg", url.path)
        } catch let e as InstallerToolError {
            throw InspectionError.unreadable(url, e.stderr)
        }
        guard let mount = fields["mount"] else {
            throw InspectionError.unreadable(url, "无法解析挂载点")
        }
        defer { _ = try? tool.run("unmount-dmg", mount) }
        let items = (try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: mount), includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])) ?? []
        let apps = items.filter { $0.pathExtension.lowercased() == "app" }
        if apps.isEmpty {
            throw InspectionError.noAppInside(url)
        }
        return apps.map { CandidateApp(bundleURL: $0) }
    }

    private func inspectZip(_ url: URL) throws -> [CandidateApp] {
        // 解到安装器自己的临时目录（D8：不在用户选中的目录旁边解）。
        let workdir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maclator-unzip-inspect-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.removeItem(at: workdir)
        do {
            let fields = try tool.run("unzip-app", url.path, workdir.path)
            guard let rel = fields["extracted"] else {
                throw InspectionError.unreadable(url, "解压失败")
            }
            return try findApps(under: URL(fileURLWithPath: rel))
        } catch let e as InstallerToolError {
            throw InspectionError.unreadable(url, e.stderr)
        }
    }
}

private func firstLine(of text: String) -> String {
    text.components(separatedBy: "\n").first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        ?? text
}
