// 安装器的入口：单窗口应用，启动就做 bootstrap（解析运行时 + 读列表 + 对账）。

import AppKit

@main
struct MaclatorInstallerMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate(tool: .bundled())
        app.delegate = delegate
        // regular 策略：单窗口工具，Dock 上要有图标，访达里也能看到它在运行。
        app.setActivationPolicy(.regular)
        app.run()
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
