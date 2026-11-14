// 应用来源抽象（design D10）：产出候选应用包 + 来源描述 + 是否可移动。
//
// 本期只有 LocalFileSource（.app / .dmg / .zip）。将来的下载源实现同一协议即可接入，
// docs/ROADMAP.md 指向这个扩展点而不是某个具体下载实现。

import Foundation

/// 一个候选应用：一旦用户确认安装流程，就从它开始。
struct InstallCandidate {
    /// 解包/挂载后找到的 .app 在磁盘上的位置
    let appURL: URL
    /// 展示用：来源的人类可读描述（如文件名）
    let sourceDescription: String
    /// 来源类型：决定确认单上的默认选项（.dmg 只能复制，D8）
    enum Kind { case app, dmg, zip }
    let kind: Kind
    /// 这个来源能不能“移动”（.dmg 在只读挂载点上，移动无意义）
    var movable: Bool {
        switch kind {
        case .app, .zip: return true
        case .dmg: return false
        }
    }
}

/// 来源协议。实现者只负责“给出候选应用包”，怎么装由安装流程决定。
protocol AppSource {
    var id: String { get }
    var displayName: String { get }
    /// 定位候选应用。返回多个时由调用方让用户选（spec：MUST 让用户选择而不是自行挑选）。
    func candidates() throws -> [InstallCandidate]
    /// 清理安装会话的临时产物（卸载的挂载点、解包的临时目录）。
    func cleanup()
}

/// 本地文件来源：接受 .app / .dmg / .zip。
///
/// 实现策略是“探测 + 委托”：扩展名决定走哪条路，真正的文件操作交给 installer-tool.sh
/// 的 mount-dmg / unzip-app / register ——Swift 不重复实现（D7）。
final class LocalFileSource: AppSource {
    let id = "local"
    let displayName = "本地文件"
    let url: URL
    private let tool: InstallerTool

    /// 挂载或解包产生的临时目录，cleanup 时连产物一起删掉。成功安装的落盘副本不在此列。
    private var scratch: [URL] = []

    init(url: URL, tool: InstallerTool) {
        self.url = url
        self.tool = tool
    }

    func candidates() throws -> [InstallCandidate] {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "app":
            return [InstallCandidate(appURL: url, sourceDescription: url.lastPathComponent, kind: .app)]
        case "dmg":
            return try candidatesFromDmg()
        case "zip":
            return try candidatesFromZip()
        default:
            throw InstallerToolError(
                command: ["accept", url.path], exitCode: 1,
                stderr: "不支持的输入：只接受 .app、.dmg 或 .zip（拖入的是 \(url.pathExtension)）")
        }
    }

    func cleanup() {
        for dir in scratch {
            try? FileManager.default.removeItem(at: dir)
        }
        scratch.removeAll()
    }

    // MARK: - private

    private func candidatesFromDmg() throws -> [InstallCandidate] {
        // 挂载点由工具打印，卸载由工具在 copy-from-dmg 里保证；这里只做“看一眼有哪些 app”：
        // mount -> 枚举 -> unmount，复制的事留给确认后的安装阶段。
        let fields = try tool.run("mount-dmg", url.path)
        guard let mount = fields["mount"] else {
            throw InstallerToolError(command: ["mount-dmg", url.path], exitCode: 1,
                                     stderr: "无法读取挂载点")
        }
        defer { _ = try? tool.run("unmount-dmg", mount) }
        let apps = (try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: mount), includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])) ?? []
        let bundles = apps.filter { $0.pathExtension == "app" }
        return bundles.map {
            InstallCandidate(appURL: $0, sourceDescription: "\(url.lastPathComponent) → \($0.lastPathComponent)", kind: .dmg)
        }
    }

    private func candidatesFromZip() throws -> [InstallCandidate] {
        let workdir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maclator-unzip-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try FileManager.default.createDirectory(at: workdir, withIntermediateDirectories: true)
        let fields = try tool.run("unzip-app", url.path, workdir.path)
        guard let rel = fields["extracted"] else {
            throw InstallerToolError(command: ["unzip-app", url.path], exitCode: 1,
                                     stderr: "无法解压 \(url.lastPathComponent)")
        }
        let out = URL(fileURLWithPath: rel)
        scratch.append(out)
        guard let enumerator = FileManager.default.enumerator(at: out, includingPropertiesForKeys: nil) else {
            return []
        }
        var hits: [URL] = []
        while let file = enumerator.nextObject() as? URL {
            if file.pathExtension == "app" { hits.append(file) }
        }
        return hits.map {
            InstallCandidate(appURL: $0, sourceDescription: "\(url.lastPathComponent) → \($0.lastPathComponent)", kind: .zip)
        }
    }
}
