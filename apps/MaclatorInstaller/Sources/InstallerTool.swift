// installer-tool.sh 的 Swift 封装：子进程调 shell、解析 key=value、锁住出口。
//
// 约定与工具保持一致：
// - 读 `key=value` 行，忽略其它 stderr 行（D27：--dry-run 的混杂输出同理）
// - 失败 = 非零退出码 + stderr 原文（安装器的报错就地展示它，D15/D27）
// - 每个调用都是幂等、无副作用的查询，除非它本来就是写操作

import Foundation

/// 子进程调用失败。message 里是工具 stderr 的原文，方便直接展示给用户。
struct InstallerToolError: Error, CustomStringConvertible {
    let command: [String]
    let exitCode: Int32
    let stderr: String

    var description: String {
        "installer-tool \(command.joined(separator: " ")) exited \(exitCode): \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
    }
}

/// installer-tool.sh 的调用器。param：MACLATOR_INSTALLER_HOME 沿用进程环境（测试可隔离）。
final class InstallerTool {
    let toolPath: String

    init(toolPath: String) {
        self.toolPath = toolPath
    }

    /// repo 根目录下 scripts/installer-tool.sh 的默认位置。installer.locate 默认指向它。
    static func bundled() -> InstallerTool {
        if let resources = Bundle.main.resourceURL {
            let bundled = resources.appendingPathComponent("scripts/installer-tool.sh").path
            if FileManager.default.fileExists(atPath: bundled) {
                return InstallerTool(toolPath: bundled)
            }
        }
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()          // Sources
            .deletingLastPathComponent()          // MaclatorInstaller
            .deletingLastPathComponent()          // apps
            .deletingLastPathComponent()          // repo root
        return InstallerTool(toolPath: repo.appendingPathComponent("scripts/installer-tool.sh").path)
    }

    /// 运行一条子命令，返回解析好的 key=value。stderr 出错就抛，调用方展示原文。
    @discardableResult
    func run(_ args: String..., stdin input: String? = nil) throws -> [String: String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [toolPath] + args

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let inputPipe = Pipe()
        if input != nil { process.standardInput = inputPipe }

        try process.run()
        if let input { inputPipe.fileHandleForWriting.write(Data(input.utf8)) }
        inputPipe.fileHandleForWriting.closeFile()

        process.waitUntilExit()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let stdout = String(data: outData, encoding: .utf8) ?? ""
        let stderr = String(data: errData, encoding: .utf8) ?? ""

        guard process.terminationStatus == 0 else {
            throw InstallerToolError(command: args, exitCode: process.terminationStatus, stderr: stderr)
        }

        var fields: [String: String] = [:]
        for line in stdout.components(separatedBy: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq])
            let value = String(line[line.index(after: eq)...])
            if fields[key] == nil { fields[key] = value }
        }
        return fields
    }

    /// 运行一条输出整段文本的子命令（state-read 那种），只管退出码，不管键值。
    @discardableResult
    func runText(_ args: String..., stdin input: String? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [toolPath] + args

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let inputPipe = Pipe()
        if input != nil { process.standardInput = inputPipe }

        try process.run()
        if let input { inputPipe.fileHandleForWriting.write(Data(input.utf8)) }
        inputPipe.fileHandleForWriting.closeFile()

        process.waitUntilExit()
        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw InstallerToolError(command: args, exitCode: process.terminationStatus, stderr: err)
        }
        return out
    }
}