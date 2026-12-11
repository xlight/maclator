// 安装器的入口：单窗口应用，启动就做 bootstrap（解析运行时 + 读列表 + 对账）。

import AppKit

@main
struct MaclatorInstallerMain {
    static func main() {
        // 无头探测模式：`--inspect <path>` 只跑来源识别，把快照打到 stdout 就退出。
        // 存在的意义是让 .dmg 这类需要挂载的来源能在没有 GUI 交互的情况下端到端验证
        // （挂载 -> 探测 -> 卸载 的时序问题在界面上很难复现）。
        // 带任何其它参数时行为完全不变。
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--compat-plan"), i + 1 < args.count {
            exit(CompatibilityAdvisor.run(path: args[i + 1]))
        }
        if let i = args.firstIndex(of: "--inspect"), i + 1 < args.count {
            exit(runInspect(path: args[i + 1]))
        }
        // 无头安装模式：`--install <path> [--copy] [--apps-dir DIR]`。
        // 存在的意义是让“搬运语义”可以端到端验证——尤其 .zip：
        // 它恒为复制且原始 zip 不动，这件事只看 UI 文案是看不出来的。
        // `--apps-dir` 把外壳落点从 /Applications 换到临时目录，供测试隔离。
        if let i = args.firstIndex(of: "--install"), i + 1 < args.count {
            let appsDir = args.last(where: { $0.hasPrefix("--apps-dir=") })
                .map { String($0.dropFirst("--apps-dir=".count)) }
            exit(runInstall(path: args[i + 1],
                            copy: args.contains("--copy"),
                            appsDir: appsDir))
        }

        // 无头更新指向：`--update-runtime <bundleID>`
        if let i = args.firstIndex(of: "--update-runtime"), i + 1 < args.count {
            exit(runUpdateRuntime(bundleID: args[i + 1]))
        }

        // 无头重建：`--rebuild <bundleID>`，验证 D28 的“只丢了外壳”能修回来。
        if let i = args.firstIndex(of: "--rebuild"), i + 1 < args.count {
            exit(runRebuild(bundleID: args[i + 1],
                            appsDir: args.last(where: { $0.hasPrefix("--apps-dir=") })
                                .map { String($0.dropFirst("--apps-dir=".count)) }))
        }

        let app = NSApplication.shared
        let delegate = AppDelegate(tool: .bundled())
        app.delegate = delegate
        // regular 策略：单窗口工具，Dock 上要有图标，访达里也能看到它在运行。
        app.setActivationPolicy(.regular)
        app.run()
    }

    private static func runInspect(path: String) -> Int32 {
        let inspector = SourceInspector(tool: .bundled())
        defer { inspector.cleanup() }
        do {
            for c in try inspector.inspect(url: URL(fileURLWithPath: path)) {
                print("candidate=\(c.bundleURL.path)")
                print("arch=\(c.arch.rawValue)")
                print("size=\(c.size)")
                print("wrapper=\(c.identity.wrapperFileName)")
                print("display=\(c.identity.displayName)")
                print("bundle_id=\(c.identity.bundleID)")
                print("exe=\(c.exe)")
                print("route=\(c.route)")
                print("reason=\(c.compatReason ?? "")")
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            return 1
        }
    }

    private static func runUpdateRuntime(bundleID: String) -> Int32 {
        let tool = InstallerTool.bundled()
        let runner = InstallRunner(tool: tool, scriptsDir: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts", isDirectory: true))
        do {
            let sysroot = try runner.updateRuntime(bundleID: bundleID)
            print("updated sysroot=" + sysroot)
            return 0
        } catch {
            let msg = "error: " + String(describing: error) + "\n"
            FileHandle.standardError.write(Data(msg.utf8))
            return 1
        }
    }

    private static func runRebuild(bundleID: String, appsDir: String?) -> Int32 {
        let tool = InstallerTool.bundled()

        func scriptsDir() -> URL {
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()      // Sources
                .deletingLastPathComponent()      // MaclatorInstaller
                .deletingLastPathComponent()      // apps
                .deletingLastPathComponent()      // repo root
                .appendingPathComponent("scripts", isDirectory: true)
        }

        let runner = appsDir.map { InstallRunner(tool: tool, scriptsDir: scriptsDir(),
                                                applicationsDir: URL(fileURLWithPath: $0, isDirectory: true)) }
            ?? InstallRunner(tool: tool, scriptsDir: scriptsDir())
        do {
            let wrapper = try runner.rebuildWrapper(bundleID: bundleID) { _, text in
                print("progress: \(text)")
            }
            print("rebuilt=" + wrapper.path)
            return 0
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            return 1
        }
    }

    private static func runInstall(path: String, copy: Bool, appsDir: String?) -> Int32 {
        let tool = InstallerTool.bundled()
        let inspector = SourceInspector(tool: tool)
        defer { inspector.cleanup() }
        let url = URL(fileURLWithPath: path)

        func scriptsDir() -> URL {
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()      // Sources
                .deletingLastPathComponent()      // MaclatorInstaller
                .deletingLastPathComponent()      // apps
                .deletingLastPathComponent()      // repo root
                .appendingPathComponent("scripts", isDirectory: true)
        }

        do {
            let candidates = try inspector.inspect(url: url)
            guard let c = candidates.first else {
                FileHandle.standardError.write(Data("error: no candidate\n".utf8)); return 1
            }
            let identity = c.identity
            // Repack route does not need maclator's guest runtime before building.
            let rt: [String: String] = c.route == "repack" ? [:] : try tool.run("runtime")
            let destination: URL
            if c.arch == .universal || c.route == "repack" {
                destination = URL(fileURLWithPath: appsDir ?? "/Applications", isDirectory: true)
                    .appendingPathComponent("\(identity.wrapperFileName).app", isDirectory: true)
            } else {
                destination = InstallerHome.appsDir
                    .appendingPathComponent("\(identity.wrapperFileName).app", isDirectory: true)
            }

            let runner = appsDir.map { InstallRunner(tool: tool, scriptsDir: scriptsDir(),
                                                    applicationsDir: URL(fileURLWithPath: $0, isDirectory: true)) }
                ?? InstallRunner(tool: tool, scriptsDir: scriptsDir())

            let plan = InstallPlan(
                candidate: c,
                archivePath: (c.kind == .dmg || c.kind == .zip) ? url : nil,
                source: InstallCandidate(appURL: c.bundleURL,
                                         sourceDescription: c.bundleURL.lastPathComponent,
                                         kind: c.kind),
                mode: copy ? .copy : .moveDefault,
                destination: destination,
                isNative: c.arch != .arm64Only)

            print("install arch=\(c.arch.rawValue) kind=\(c.kind) copy=\(copy)")
            try runner.install(plan: plan, arch: c.arch, identity: identity) { _, text in
                print("progress: \(text)")
            }
            print("landed=" + destination.path)
            print("runtime_sysroot=\(rt["sysroot"] ?? "")")
            return 0
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            return 1
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let tool: InstallerTool
    private var mainWindowController: MainWindowController?

    init(tool: InstallerTool) {
        self.tool = tool
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = MainWindowController(tool: tool)
        controller.bootstrap()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        mainWindowController = controller
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
