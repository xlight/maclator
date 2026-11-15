// 应用来源抽象（design D10）：产出候选应用包 + 来源描述 + 是否可移动。
//
// 本期只有 LocalFileSource（.app / .dmg / .zip）。将来的下载源实现同一协议即可接入；
// docs/ROADMAP.md 指向这个扩展点而不是某个具体下载实现。
//
// 生命周期约定（这一条是关键）：candidates() 返回之后，来源必须仍然“活着”，
// 直到 cleanup() 或 releaseVolumes() 被调用。因为 .dmg 的候选路径指向挂载点、
// .zip 的候选路径指向解包目录，提前收摊会让上层拿到一堆失效路径。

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
    /// 这个来源能不能“移动”。移动指的是“让**用户给的那个原始文件**从原处消失”：
    /// - `.app`：可以（`mv` 或复制后删源）。
    /// - `.dmg`：不可以（挂载点只读）。
    /// - `.zip`：**不可以**。安装器是先把 zip 解压到临时目录、再拿解压出来的包；
    ///   对它做“移动”动的只是临时目录，原始 zip 一直都在，用户看不到任何“移动”发生。
    var movable: Bool {
        switch kind {
        case .app: return true
        case .dmg, .zip: return false
        }
    }
}

/// 来源协议。实现者只负责“给出候选应用包”，怎么装由安装流程决定。
protocol AppSource {
    var id: String { get }
    var displayName: String { get }
    /// 定位候选应用。返回多个时由调用方让用户选（spec：MUST 让用户选择而不是自行挑选）。
    /// 返回后来源仍须可用，直到 cleanup()。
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

    /// 已挂载的卷。releaseVolumes() / cleanup() 负责 detach。
    private var mounts: [String] = []
    /// 解包产生的临时目录。cleanup() 负责删除。
    private var scratch: [URL] = []

    init(url: URL, tool: InstallerTool) {
        self.url = url
        self.tool = tool
    }

    func candidates() throws -> [InstallCandidate] {
        switch url.pathExtension.lowercased() {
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

    /// 只卸载卷，保留解包目录。用于“探测做完、还没开始安装”的时点：
    /// .dmg 安装时会用 copy-from-dmg 重新挂载，没必要让卷一直占着。
    func releaseVolumes() {
        for m in mounts { _ = try? tool.run("unmount-dmg", m) }
        mounts.removeAll()
    }

    func cleanup() {
        releaseVolumes()
        for dir in scratch {
            try? FileManager.default.removeItem(at: dir)
        }
        scratch.removeAll()
    }

    // MARK: - private

    private func candidatesFromDmg() throws -> [InstallCandidate] {
        // 挂载点由工具打印。这里**不**在 defer 里卸载：调用方要先在挂载期间探测
        // （arch / identity / 体积），卸载时机交给 releaseVolumes() / cleanup()。
        let fields = try tool.run("mount-dmg", url.path)
        guard let mount = fields["mount"] else {
            throw InstallerToolError(command: ["mount-dmg", url.path], exitCode: 1,
                                     stderr: "无法读取挂载点")
        }
        mounts.append(mount)

        // 只认卷根的 .app：与 copy-from-dmg 实际会复制的东西保持一致，
        // 免得“探测说有、安装时复制不到”。
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: mount), includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])) ?? []
        return entries
            .filter { $0.pathExtension.lowercased() == "app" }
            .map {
                InstallCandidate(appURL: $0,
                                 sourceDescription: "\(url.lastPathComponent) → \($0.lastPathComponent)",
                                 kind: .dmg)
            }
    }

    private func candidatesFromZip() throws -> [InstallCandidate] {
        let workdir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maclator-unzip-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.removeItem(at: workdir)
        try FileManager.default.createDirectory(at: workdir, withIntermediateDirectories: true)
        scratch.append(workdir)

        let fields = try tool.run("unzip-app", url.path, workdir.path)
        guard let rel = fields["extracted"] else {
            throw InstallerToolError(command: ["unzip-app", url.path], exitCode: 1,
                                     stderr: "无法解压 \(url.lastPathComponent)")
        }

        // 递归找：很多发行包把 .app 放在一层目录里。
        let root = URL(fileURLWithPath: rel)
        var hits: [URL] = []
        if let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        {
            for case let file as URL in enumerator where file.pathExtension.lowercased() == "app" {
                hits.append(file)
                enumerator.skipDescendants()
            }
        }
        return hits.map {
            InstallCandidate(appURL: $0,
                             sourceDescription: "\(url.lastPathComponent) → \($0.lastPathComponent)",
                             kind: .zip)
        }
    }
}
