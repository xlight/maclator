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
        if let i = args.firstIndex(of: "--inspect"), i + 1 < args.count {
            exit(runInspect(path: args[i + 1]))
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
            }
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
