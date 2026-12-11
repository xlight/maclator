// 安装器的主窗口：单页（设计《界面与交互》）：上方安装区、中间已安装列表、底部一行诊断状态栏。
//
// 状态机见设计稿：Idle → Resolving → Confirming → Copying → Wrapping → Idle，
// 中间任何一步失败都停在原地并把原因说清楚（就地错误，不弹多余弹窗；无声失败才弹窗）。

import AppKit

final class MainWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate,
    NSTextFieldDelegate, NSOpenSavePanelDelegate, NSWindowDelegate
{
    private let tool: InstallerTool
    private var apps: [InstalledApp] = []
    /// 受管存储里"有包但没有记录"的条目（design D10）。不是 InstalledApp，单独一类行。
    private var orphans: [OrphanBundle] = []
    private var runtime = RuntimeStatus()
    private var installing = false

    private let dropView = DropView()
    private let singleLine = NSTextField(labelWithString: "")
    private let tableView = NSTableView()
    /// 外壳与原生应用的安装根目录（与 InstallRunner 的默认值一致）。
    private let applicationsDir = URL(fileURLWithPath: "/Applications", isDirectory: true)
    private let runButton = NSButton(title: "运行", target: nil, action: nil)
    private let revealButton = NSButton(title: "定位", target: nil, action: nil)
    private let uninstallButton = NSButton(title: "卸载", target: nil, action: nil)
    private let cancelButton = NSButton(title: "取消", target: nil, action: nil)
    private let rebuildButton = NSButton(title: "重建外壳", target: nil, action: nil)
    private let updateRuntimeButton = NSButton(title: "更新指向", target: nil, action: nil)
    private let statusLine = NSTextField(labelWithString: "")
    private let logButton = NSButton(title: "日志…", target: nil, action: nil)
    private let chooseButton = NSButton(title: "选择文件…", target: nil, action: nil)
    private var readOnlyBanner: NSTextField?
    private let progress = NSProgressIndicator()
    /// state 不可读时为真：修改类动作全部置灰（D12）。
    private var readOnly = false

    // 安装会话状态：识别到的候选 + 用户的选择（3.4/3.5/3.6 在同一页完成）。
    private var pendingCandidates: [CandidateApp] = []
    private var pendingKind: InstallCandidate.Kind = .app
    private var pendingSourceURL: URL?
    private var pendingDmgURL: URL?
    /// 当前安装会话的探测器。它持有解包临时目录，安装结束时回收（.app / .dmg 无临时产物）。
    private var pendingInspector: SourceInspector?
    private let confirmSheet = NSAlert()

    init(tool: InstallerTool) {
        self.tool = tool
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "Maclator Installer"
        super.init(window: window)
        buildUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - 布局

    private func buildUI() {
        guard let view = window?.contentView else { return }
        view.wantsLayer = true

        dropView.wantsLayer = true
        dropView.layer?.borderColor = NSColor.separatorColor.cgColor
        dropView.layer?.borderWidth = 2
        dropView.layer?.cornerRadius = 8
        dropView.translatesAutoresizingMaskIntoConstraints = false
        dropView.onDrop = { [weak self] url in self?.acceptSource(url: url) }
        view.addSubview(dropView)

        singleLine.translatesAutoresizingMaskIntoConstraints = false
        singleLine.alignment = .center
        singleLine.stringValue = "把 arm64 应用拖到这里（.app / .dmg / .zip）"
        dropView.addSubview(singleLine)

        chooseButton.translatesAutoresizingMaskIntoConstraints = false
        chooseButton.target = self
        chooseButton.action = #selector(chooseFile)
        chooseButton.keyEquivalent = "\r"
        dropView.addSubview(chooseButton)

        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.style = .spinning
        progress.isDisplayedWhenStopped = false
        view.addSubview(progress)

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        tableView.delegate = self
        tableView.dataSource = self
        // NSTableView() 的初始 frame 是零尺寸；直接当 documentView 会得到一个永远看不到的列表。
        // 给一个非零 frame + 宽度跟随，行数为 0 时也不会报错。
        tableView.frame = NSRect(x: 0, y: 0, width: 604, height: 200)
        tableView.autoresizingMask = [.width]
        tableView.rowHeight = 40   // 要放得下 32pt 图标 + 上下留白；26 会让图标约束与行高冲突而被丢弃
        // macOS 11+ 的默认样式会加左右内缩，图标会平白空出一截；要全宽就用 .plain。
        if #available(macOS 11.0, *) { tableView.style = .plain }
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let nameCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        nameCol.title = "已安装应用"
        nameCol.width = 596
        tableView.addTableColumn(nameCol)
        tableView.headerView = nil
        scroll.documentView = tableView
        view.addSubview(scroll)

        let actionStack = NSStackView()
        actionStack.translatesAutoresizingMaskIntoConstraints = false
        actionStack.orientation = .horizontal
        actionStack.spacing = 8
        let actionPairs: [(NSButton, Selector)] = [
            (runButton, #selector(runSelected)),
            (revealButton, #selector(revealSelected)),
            (uninstallButton, #selector(uninstallSelected)),
            (rebuildButton, #selector(rebuildSelected)),
            (updateRuntimeButton, #selector(updateRuntimeSelected)),
            (cancelButton, #selector(cancelInstall)),
        ]
        for (button, selector) in actionPairs {
            button.translatesAutoresizingMaskIntoConstraints = false
            button.target = self
            button.action = selector
            actionStack.addArrangedSubview(button)
        }
        cancelButton.isHidden = true
        rebuildButton.isHidden = true
        updateRuntimeButton.isHidden = true
        view.addSubview(actionStack)

        let statusStack = NSStackView()
        statusStack.translatesAutoresizingMaskIntoConstraints = false
        statusStack.orientation = .horizontal
        statusStack.spacing = 12
        statusLine.translatesAutoresizingMaskIntoConstraints = false
        statusLine.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        statusLine.textColor = .secondaryLabelColor
        logButton.translatesAutoresizingMaskIntoConstraints = false
        logButton.target = self
        logButton.action = #selector(openLogs)
        statusStack.addArrangedSubview(statusLine)
        statusStack.addArrangedSubview(logButton)
        view.addSubview(statusStack)

        NSLayoutConstraint.activate([
            dropView.topAnchor.constraint(equalTo: view.topAnchor, constant: 16),
            dropView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            dropView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            dropView.heightAnchor.constraint(equalToConstant: 120),

            singleLine.centerXAnchor.constraint(equalTo: dropView.centerXAnchor),
            singleLine.topAnchor.constraint(equalTo: dropView.topAnchor, constant: 24),
            singleLine.leadingAnchor.constraint(greaterThanOrEqualTo: dropView.leadingAnchor, constant: 16),

            chooseButton.centerXAnchor.constraint(equalTo: dropView.centerXAnchor),
            chooseButton.topAnchor.constraint(equalTo: singleLine.bottomAnchor, constant: 12),

            progress.topAnchor.constraint(equalTo: dropView.bottomAnchor, constant: 8),
            progress.centerXAnchor.constraint(equalTo: view.centerXAnchor),

            scroll.topAnchor.constraint(equalTo: dropView.bottomAnchor, constant: 32),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            scroll.bottomAnchor.constraint(equalTo: actionStack.topAnchor, constant: -8),
            // actionStack 必须自己钉住上下两端：之前只给了 trailing，导致它的纵向位置
            // 欠定——Auto Layout 把按钮摆到了窗口中间，列表区被挤成一条，列表看起来是空的。
            actionStack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 16),
            actionStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            actionStack.bottomAnchor.constraint(equalTo: statusStack.topAnchor, constant: -8),

            statusStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            statusStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            statusStack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
        ])
        // 状态栏高度由内容决定，它自己钉住底部后，上面的 actionStack 才有可靠的参照。
        statusStack.setContentHuggingPriority(.defaultHigh, for: .vertical)
        actionStack.setContentHuggingPriority(.defaultHigh, for: .vertical)
    }

    // MARK: - 启动流程：解析运行时、读列表、对账

    func bootstrap() {
        refreshRuntimeStatus()
        reloadApps()
        reconcileOnOpen()
        flagRuntimeDrift()
        reloadTable()
        // 状态判定要给每个应用各起一个子进程，放到后台做，做完再刷新列表（不阻塞窗口出现）。
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.assessApps()
            DispatchQueue.main.async { [weak self] in self?.reloadTable() }
        }
    }

    /// 每个 arm64 应用的状态判定与预警（4.2）：badge-state 给出 ready/warning/error。
    /// 这是后台判断，前台只展示结果；角标文件本身的重绘由 badge-refresh 在后台做。
    /// 体积也在这里算（4.1）：目录扫描不能放在 viewFor 里，那会卡 UI。
    private func assessApps() {
        let maclatorHome = InstallerHome.maclatorDir.path
        for i in apps.indices {
            apps[i].sizeText = Self.sizeText(for: apps[i], maclatorHome: maclatorHome)
            guard apps[i].arch == "arm64-only" else { continue }
            guard let rel = apps[i].storePath else { continue }
            let full = (maclatorHome as NSString).appendingPathComponent(rel)
            guard let f = try? tool.run("badge-state", full),
                  let s = f["state"], !s.isEmpty else {
                apps[i].liveState = .unknown
                continue
            }
            apps[i].liveState = AppLiveState(raw: s)
            apps[i].liveDetail = f["detail"] ?? ""

            // 状态与上次渲染的不一致时，让 badge-refresh 重绘外壳图标（design D7）。
            // 只在漂移时调：badge-refresh 内部会重算一次状态，每次都调就白跂一次 --dry-run。
            // 先判外壳存在：badge-refresh 对外壳不存在是 die（非 0 退出），不判会刷屏。
            if let wrapper = apps[i].wrapperPath,
               FileManager.default.fileExists(atPath: wrapper),
               apps[i].liveState.rawValue != apps[i].badgeState {
                _ = try? tool.run("badge-refresh", wrapper)
            }
        }
    }

    /// 体积文本：优先取受管存储里的副本，其次取原生安装位置。
    private static func sizeText(for app: InstalledApp, maclatorHome: String) -> String {
        var url: URL?
        if let rel = app.storePath {
            // store_path 是相对 ~/.maclator 的（D12）；兼容可能出现的绝对路径。
            url = rel.hasPrefix("/")
                ? URL(fileURLWithPath: rel, isDirectory: true)
                : URL(fileURLWithPath: maclatorHome).appendingPathComponent(rel, isDirectory: true)
        } else if let n = app.nativePath {
            url = URL(fileURLWithPath: n, isDirectory: true)
        }
        guard let u = url else { return "" }
        return sizeText(forPath: u.path)
    }

    /// 按路径算目录体积（孤儿行也用它，design D10）。
    private static func sizeText(forPath path: String) -> String {
        let fm = FileManager.default
        let u = URL(fileURLWithPath: path, isDirectory: true)
        guard fm.fileExists(atPath: u.path) else { return "" }
        guard let e = fm.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey]) else { return "" }
        var total: UInt64 = 0
        for case let f as URL in e {
            total += (try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(UInt64.init) ?? 0
        }
        return ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)
    }

    /// 列表图标（4.1）：arm64 用外壳里烤好的角标图标；原生用系统图标。
    /// 不能用 NSWorkspace 取 arm64 原包的图标——那会得到带 `unsupported` 装饰的图标（D5）。
    private static func icon(for app: InstalledApp) -> NSImage? {
        if let w = app.wrapperPath {
            let icns = (w as NSString).appendingPathComponent("Contents/Resources/icon.icns")
            if let img = NSImage(contentsOfFile: icns) { return img }
        }
        if let n = app.nativePath { return NSWorkspace.shared.icon(forFile: n) }
        return nil
    }

    /// 诊断状态栏的三项，走 1.4 的同一套解析（D12：不另写一套）。
    private func refreshRuntimeStatus() {
        do {
            let f = try tool.run("runtime")
            runtime.maclatorPath = f["maclator"] ?? ""
            runtime.maclatorFound = !runtime.maclatorPath.isEmpty
                && FileManager.default.isExecutableFile(atPath: runtime.maclatorPath)
            runtime.sysroot = f["sysroot"] ?? ""
            runtime.sysrootReady = !runtime.sysroot.isEmpty
            runtime.dyld = f["dyld"] ?? ""
            runtime.guestVersion = f["guest_version"] ?? ""
            runtime.bridgeReady = f["shim"] == "ok" && f["bridge"] == "ok"
            runtime.bridgeNote = f["shim"] == "ok" && f["bridge"] != "ok" ? "（桥不全）" : ""
        } catch {
            runtime = RuntimeStatus()
        }
        var parts: [String] = []
        parts.append(runtime.maclatorFound ? "maclator ✓" : "maclator ✗")
        if runtime.sysrootReady {
            let v = runtime.guestVersion.isEmpty ? "" : " (\(runtime.guestVersion))"
            parts.append("sysroot ✓\(v)")
        } else {
            parts.append("sysroot ✗")
        }
        parts.append(runtime.bridgeReady ? "Metal 桥 ✓" : "Metal 桥 ✗\(runtime.bridgeNote)")
        statusLine.stringValue = parts.joined(separator: "  ")
    }

    private func reloadApps() {
        apps = []
        do {
            let text = try tool.runText("state-list")
            for line in text.components(separatedBy: "\n") {
                let id = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty else { continue }
                let out = try tool.runText("state-get", id)
                guard let data = out.data(using: .utf8),
                      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let app = InstalledApp(dict: dict)
                else { continue }
                apps.append(app)
            }
            setReadOnly(false)
        } catch let e as InstallerToolError {
            // state-* 约定：退出码 3 = 损坏或 schema 不认识（D12）。这时不清空不乱写，
            // 列表降级为只读，修改类动作全部置灰，顶部一条持续提示。
            apps = []
            setReadOnly(e.exitCode == 3, reason: e.stderr)
        } catch {
            apps = []
        }
        reconcileStore()
        reloadTable()
    }

    /// 扫受管存储（design D7/D10）：
    /// - 跳过**所有以 "." 开头的条目**（`.DS_Store`、`.staging-*`、重装用的 `.new-*.app`）；
    /// - `.staging-*` 修改时间超过 24 小时的回收掉（未超过的视为"另一个安装正在进行"）；
    /// - 剩下的 `*.app` 若没有任何记录的 `store_path` 指向它 → 孤儿。
    /// 这条扫描同时服务"暂存回收"与"孤儿检测"，共用一次目录遍历（design D7）。
    private func reconcileStore() {
        let fm = FileManager.default
        let store = InstallerHome.appsDir
        let maclatorHome = InstallerHome.maclatorDir.path

        // 被记录认领的受管副本：注意**不排除本 bundle 自己那条**（design D2 的陷阱）。
        var claimed = Set<String>()
        for app in apps {
            guard let rel = app.storePath else { continue }
            claimed.insert(Self.resolve(rel, maclatorHome: maclatorHome))
        }

        guard let entries = try? fm.contentsOfDirectory(
            at: store,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [])
        else {
            orphans = []
            return
        }

        let cutoff = Date(timeIntervalSinceNow: -24 * 60 * 60)
        var found: [OrphanBundle] = []
        for url in entries {
            let name = url.lastPathComponent
            if name.hasPrefix(".") {
                if name.hasPrefix(".staging-"),
                   let m = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                   m < cutoff
                {
                    try? fm.removeItem(at: url)
                }
                continue
            }
            guard name.hasSuffix(".app") else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { continue }
            if claimed.contains(url.path) { continue }
            found.append(OrphanBundle(path: url.path,
                                      displayName: (name as NSString).deletingPathExtension,
                                      sizeText: Self.sizeText(forPath: url.path)))
        }
        orphans = found.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    /// 只读模式：state 文件不可读时，列表可见但修改类动作全置灰，顶部一条持续提示。
    private func setReadOnly(_ on: Bool, reason: String = "") {
        readOnlyBanner?.removeFromSuperview()
        readOnlyBanner = nil
        readOnly = on
        runButton.isEnabled = !on
        uninstallButton.isEnabled = !on
        chooseButton.isEnabled = !on
        // 这两个也写 state，只读模式下点了只会失败，一并置灰。
        // 选中变化时也要看 readOnly，否则选中一行就会把它们重新点亮。
        rebuildButton.isEnabled = !on
        updateRuntimeButton.isEnabled = !on
        guard on, let view = window?.contentView else { return }
        let banner = NSTextField(labelWithString: "状态文件损坏，已进入只读模式：" + friendlyError(reason))
        banner.textColor = .systemOrange
        banner.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        banner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(banner)
        NSLayoutConstraint.activate([
            banner.topAnchor.constraint(equalTo: view.topAnchor, constant: 2),
            banner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        ])
        readOnlyBanner = banner
    }

    /// 打开时对账（D28）：state 说有、磁盘上没有的东西，标出来而不是假装正常。
    /// D28：把 state 里每一条拿去跟磁盘比一遍。**只读**，只更新展示状态；
    /// 真正的修复（重建外壳 / 移除记录）都要用户点确认。
    private func reconcileOnOpen() {
        let fm = FileManager.default
        let maclatorHome = InstallerHome.maclatorDir.path
        for i in apps.indices {
            let app = apps[i]
            switch app.arch {
            case "arm64-only":
                let wrapperGone = app.wrapperPath.map { !fm.fileExists(atPath: $0) } ?? true
                let storeGone = app.storePath.map { !fm.fileExists(atPath: Self.resolve($0, maclatorHome: maclatorHome)) } ?? false
                if wrapperGone && storeGone {
                    apps[i].missing = .store     // 都没了：外壳重建也没东西可指
                } else if wrapperGone {
                    apps[i].missing = .wrapper   // 只丢了外壳：可重建
                } else if storeGone {
                    apps[i].missing = .store
                } else {
                    apps[i].missing = .none
                }
            default:
                let nativeGone = app.nativePath.map { !fm.fileExists(atPath: $0) } ?? true
                apps[i].missing = nativeGone ? .native : .none
            }
        }
    }

    /// 运行时漂移提示（4.2/任务 4.3 的一部分）：安装时记录的 sysroot/dyld
    /// 与当前生效的不一致 → 在状态栏追加提示，并把受影响条目标成未知。
    /// 不自动改写外壳里的指向；更新指向是用户确认后的显式动作（D17）。
    private func flagRuntimeDrift() {
        guard !runtime.sysroot.isEmpty else { return }
        var drifted: [String] = []
        for i in apps.indices {
            let rec = apps[i].runtimeSysroot
            let recDyld = apps[i].runtimeDyld
            if !rec.isEmpty && rec != runtime.sysroot {
                drifted.append(apps[i].displayName)
                apps[i].liveState = .unknown
                apps[i].liveDetail = "运行时已变化，请更新指向"
                apps[i].runtimeDrifted = true
                continue
            }
            // dyld 为空表示“当时用的就是宿主 dyld”；现在若有效 dyld 变了同样算漂移。
            if !runtime.dyld.isEmpty && recDyld != runtime.dyld {
                drifted.append(apps[i].displayName)
                apps[i].liveState = .unknown
                apps[i].liveDetail = "运行时已变化，请更新指向"
                apps[i].runtimeDrifted = true
            }
        }
        if !drifted.isEmpty {
            statusLine.stringValue += "  ⚠ 运行时已变化（" + drifted.joined(separator: "、") + "）"
        }
    }

    /// 把 `store_path`（相对 `~/.maclator`，或已经是绝对路径）还原成磁盘路径。
    private static func resolve(_ rel: String, maclatorHome: String) -> String {
        if rel.hasPrefix("/") { return rel }
        return (maclatorHome as NSString).appendingPathComponent(rel)
    }

    // MARK: - 列表

    /// 列表刷新：重画行，并把表格高度贴合内容。
    /// 不贴合的后果很具体：NSTableView 是 flipped 的，行从 frame 顶部往下画；
    /// frame 太高时第一行会跑到可视区之外，看起来就是“列表是空的”。
    private func reloadTable() {
        tableView.reloadData()
        fitTableHeight()
    }

    private func fitTableHeight() {
        guard let scroll = tableView.enclosingScrollView else { return }
        let rows = CGFloat(numberOfRows(in: tableView))
        let needed = rows * (tableView.rowHeight + tableView.intercellSpacing.height)
        var f = tableView.frame
        f.size.height = max(needed, scroll.contentView.bounds.height)
        f.size.width = scroll.contentView.bounds.width
        tableView.frame = f
    }

    override func windowDidLoad() {
        super.windowDidLoad()
        window?.delegate = self
    }

    func windowDidResize(_ notification: Notification) {
        fitTableHeight()
    }

    /// 列表行（design D10）：记录行 / 孤儿行 / 空态行。
    /// 孤儿不是 InstalledApp，塞不进 [InstalledApp]，所以用行枚举拼。
    private enum Row {
        case record(Int)
        case orphan(Int)
        case empty
    }

    private func row(at i: Int) -> Row {
        if i < apps.count { return .record(i) }
        let j = i - apps.count
        if j < orphans.count { return .orphan(j) }
        return .empty
    }

    private var selectedRowKind: Row? {
        let r = tableView.selectedRow
        guard r >= 0 else { return nil }
        return row(at: r)
    }

    private var selectedOrphan: OrphanBundle? {
        guard case let .orphan(i) = selectedRowKind, i < orphans.count else { return nil }
        return orphans[i]
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        let n = apps.count + orphans.count
        return n == 0 ? 1 : n
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        // 用普通 NSView 当 cell，不用 NSTableCellView：后者的内部布局（内置 imageView/textField
        // outlet、样式内缩）会不可预测地挪动子视图位置，实测图标会平白右移几十 pt。
        let width = max(tableView.bounds.width, 240)
        let cell = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 40))

        switch self.row(at: row) {
        case .empty:
            let label = NSTextField(labelWithString: "还没有安装任何应用")
            label.frame = NSRect(x: 8, y: 0, width: width - 16, height: 40)
            label.autoresizingMask = [.width]
            label.textColor = .secondaryLabelColor
            cell.addSubview(label)
            return cell

        case let .orphan(i):
            // 未记录的包：有文件、没记录。状态列明说，动作只给"移除"。
            guard i < orphans.count else { return cell }
            let orphan = orphans[i]
            let iconView = NSImageView(frame: NSRect(x: 8, y: 4, width: 32, height: 32))
            iconView.imageScaling = .scaleProportionallyUpOrDown
            iconView.image = NSWorkspace.shared.icon(forFile: orphan.path)
            cell.addSubview(iconView)

            var parts = [orphan.displayName, "未记录"]
            if !orphan.sizeText.isEmpty { parts.append(orphan.sizeText) }
            let label = NSTextField(labelWithString: parts.joined(separator: "   "))
            label.frame = NSRect(x: 48, y: 0, width: max(width - 56, 40), height: 40)
            label.lineBreakMode = .byTruncatingTail
            label.textColor = .secondaryLabelColor
            cell.addSubview(label)
            return cell

        case let .record(index):
            guard index < apps.count else { return cell }
            return Self.renderedRecord(cell, app: apps[index], width: width)
        }
    }

    /// 一条已安装记录的渲染（从 viewFor 里抽出来，行类型分派后复用）。
    private static func renderedRecord(_ cell: NSView, app: InstalledApp, width: CGFloat) -> NSView {
        // 图标 32pt（design《界面与交互》）。
        let iconView = NSImageView(frame: NSRect(x: 8, y: 4, width: 32, height: 32))
        iconView.imageScaling = .scaleProportionallyUpOrDown
        if let img = icon(for: app) { iconView.image = img }
        cell.addSubview(iconView)

        // 状态：优先用当前判定（liveState）；还没判完时不要显示"未知"，改说"判定中…"。
        let status: String
        switch app.liveState {
        case .ready:   status = "就绪"
        case .warning: status = app.liveDetail.isEmpty ? "软件渲染" : ("软件渲染（" + app.liveDetail + "）")
        case .error:   status = app.liveDetail.isEmpty ? "无法运行" : ("无法运行（" + app.liveDetail + "）")
        case .unknown: status = "判定中…"
        }
        var parts = [app.displayName, app.arch, status]
        if !app.sizeText.isEmpty { parts.append(app.sizeText) }
        // D28 对账结果优先显示：磁盘上没了就是没了，不能继续显示成"就绪"。
        if app.missing != .none { parts.append("⚠ " + app.missing.label) }

        let label = NSTextField(labelWithString: parts.joined(separator: "   "))
        label.frame = NSRect(x: 48, y: 0, width: max(width - 56, 40), height: 40)
        label.lineBreakMode = .byTruncatingTail
        cell.addSubview(label)
        return cell
    }

    // MARK: - 动作

    /// 选中变化：动作按钮要跟着变（之前一直全亮，选中空行也能点“卸载”）。
    /// “重建外壳”只在“原包还在、只丢了外壳”时才出现（D28）。
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let kind = selectedRowKind else { return resetActionButtons() }
        switch kind {
        case .record:
            let has = selectedInstalledApp != nil
            runButton.isEnabled = has
            revealButton.isEnabled = has
            uninstallButton.isEnabled = has
            let canRebuild = (selectedInstalledApp?.missing.canRebuild ?? false) && !readOnly
            rebuildButton.isHidden = !canRebuild
            rebuildButton.isEnabled = canRebuild
            let drifted = (selectedInstalledApp?.runtimeDrifted ?? false) && !readOnly
            updateRuntimeButton.isHidden = !drifted
            updateRuntimeButton.isEnabled = drifted
        case .orphan:
            // 孤儿没有可启动的入口，只能移除。
            runButton.isEnabled = false
            revealButton.isEnabled = false
            uninstallButton.isEnabled = !readOnly
            rebuildButton.isHidden = true
            updateRuntimeButton.isHidden = true
        case .empty:
            resetActionButtons()
        }
    }

    private func resetActionButtons() {
        runButton.isEnabled = false
        revealButton.isEnabled = false
        uninstallButton.isEnabled = false
        rebuildButton.isHidden = true
        updateRuntimeButton.isHidden = true
    }
    @objc private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.init(filenameExtension: "app")!,
                                    .init(filenameExtension: "dmg")!,
                                    .init(filenameExtension: "zip")!]
        panel.delegate = self
        if panel.runModal() == .OK, let url = panel.url {
            acceptSource(url: url)
        }
    }

    /// 日志入口（4.3）：展示选中应用最近一次外壳启动的输出。
    /// 原来只是打开目录（等于让用户自己去翻），不符合 spec“在窗口内展示内容”。
    @objc private func openLogs() {
        guard let app = selectedInstalledApp else {
            // 没选中任何应用时，退回打开目录（仍然是个有意义的入口）。
            let dir = InstallerHome.logsDir
            NSWorkspace.shared.activateFileViewerSelecting([dir])
            return
        }
        guard let log = Self.latestLog(for: app) else {
            showInlineError("\(app.displayName)：尚无启动记录（日志目录：~/.maclator/logs）")
            return
        }
        let text = (try? String(contentsOf: log, encoding: .utf8))
            ?? (try? String(contentsOf: log, encoding: .isoLatin1)) ?? "（日志无法解码）"

        let alert = NSAlert()
        alert.messageText = "\(app.displayName) 的最近一次启动日志"
        alert.informativeText = log.path
        alert.addButton(withTitle: "关闭")

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 620, height: 340))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 620, height: 340))
        view.isEditable = false
        view.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        view.string = text
        scroll.documentView = view
        alert.accessoryView = scroll
        alert.runModal()
    }

    /// 最近一次日志：按文件名里的时间戳排序（名字是 `<base>-<YYYYmmdd-HHMMSS>-<pid>.log`）。
    /// `base` 不能从外壳文件名推导——它是原包路径的哈希（D24），只能从外壳的 Info.plist 读。
    /// 不用 mtime 排序：复制/恢复备份会把它打乱。
    private static func latestLog(for app: InstalledApp) -> URL? {
        guard let w = app.wrapperPath,
              let plist = NSDictionary(contentsOfFile:
                (w as NSString).appendingPathComponent("Contents/Info.plist")),
              let base = plist["MaclatorLogBase"] as? String, !base.isEmpty
        else { return nil }

        let dir = InstallerHome.logsDir
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))
            ?? [])
            .filter { $0.lastPathComponent.hasPrefix(base + "-") && $0.pathExtension == "log" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        return files.first
    }

    // MARK: - 列表动作（4.1/4.3/5.1）

    private var selectedInstalledApp: InstalledApp? {
        let row = tableView.selectedRow
        guard row >= 0, row < apps.count else { return nil }
        return apps[row]
    }

    /// 卸载进度（5.1 需要“卸载后 `open <外壳路径>` 不再命中”；这里在删除前先终止正在运行的实例）。
    private func terminateIfRunning(_ app: InstalledApp) {
        // 通过 bundle id 找正在运行的实例并请求退出；失败不阻塞卸载。
        let running = NSWorkspace.shared.runningApplications
        let target = app.isNative ? app.nativePath : app.wrapperPath
        for r in running {
            if let u = r.bundleURL?.path, let t = target, u == t {
                r.terminate()
            }
            if let bid = r.bundleIdentifier, bid == "com.maclator.wrapper." + app.bundleID {
                r.terminate()
            }
        }
    }

    /// 运行：必须走系统启动机制（open <外壳路径>），不能直接 exec 外壳可执行文件（D13）。
    @objc private func runSelected() {
        guard let app = selectedInstalledApp else { singleLine.stringValue = "请先在列表里选中一个应用"; return }
        guard let path = app.isNative ? app.nativePath : app.wrapperPath else {
            showInlineError("这个应用没有可启动的入口（\(app.displayName)）")
            return
        }
        guard FileManager.default.fileExists(atPath: path) else {
            showInlineError("入口已不存在：\(path)。请检查是否被手动删除。")
            return
        }
        // 不走 exec，直接交给 LaunchServices（访达/启动台同路），保证系统归属成立。
        // 注意：这里不跟 --args（D20：外壳的命令行只属于 maclator 与外壳启动器）。
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path),
                                           configuration: NSWorkspace.OpenConfiguration(),
                                           completionHandler: nil)
    }

    /// 重建外壳（D28）：只重新生成 `/Applications` 下的条目，不动受管存储里的原包。
    @objc private func rebuildSelected() {
        guard let app = selectedInstalledApp else { singleLine.stringValue = "请先在列表里选中一个应用"; return }
        guard app.missing.canRebuild else {
            showInlineError("\(app.displayName)：原包也不在了，无法重建——只能移除这条记录")
            return
        }
        let alert = NSAlert()
        alert.messageText = "重建 \(app.displayName) 的外壳？"
        alert.informativeText = "受管存储里的应用不会动，只重新生成 /Applications 下的外壳条目。"
        alert.addButton(withTitle: "重建")
        alert.addButton(withTitle: "取消")
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        singleLine.stringValue = "正在重建 \(app.displayName) 的外壳…"
        installing = true
        progress.startAnimation(nil)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let runner = InstallRunner(tool: self.tool, scriptsDir: self.scriptsDir())
            do {
                let wrapper = try runner.rebuildWrapper(bundleID: app.bundleID) { _, text in
                    DispatchQueue.main.async { self.singleLine.stringValue = text }
                }
                DispatchQueue.main.async {
                    self.installing = false
                    self.progress.stopAnimation(nil)
                    self.singleLine.stringValue = "已重建 \(wrapper.lastPathComponent)"
                    self.reloadApps()
                    self.reloadTable()
                }
            } catch {
                DispatchQueue.main.async {
                    self.installing = false
                    self.progress.stopAnimation(nil)
                    self.showInlineError(String(describing: error))
                }
            }
        }
    }

    /// 更新指向（4.2 / D17）：把外壳里的 sysroot / dyld 换成当前生效的那一套。
    /// 只改外壳，不动受管存储里的原包。
    @objc private func updateRuntimeSelected() {
        guard let app = selectedInstalledApp else { singleLine.stringValue = "请先在列表里选中一个应用"; return }
        guard app.wrapperPath != nil else {
            showInlineError(app.displayName + "：原生安装，没有运行时指向可更新")
            return
        }
        let alert = NSAlert()
        alert.messageText = "更新 " + app.displayName + " 的运行时指向？"
        alert.informativeText = "将把外壳里的 sysroot 与 dyld 改成当前生效的运行时：\n\(runtime.sysroot)\n\n受管存储里的应用不会动。"
        alert.addButton(withTitle: "更新")
        alert.addButton(withTitle: "取消")
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        singleLine.stringValue = "正在更新 " + app.displayName + " 的指向…"
        installing = true
        progress.startAnimation(nil)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let runner = InstallRunner(tool: self.tool, scriptsDir: self.scriptsDir())
            do {
                let sysroot = try runner.updateRuntime(bundleID: app.bundleID)
                DispatchQueue.main.async {
                    self.installing = false
                    self.progress.stopAnimation(nil)
                    self.singleLine.stringValue = "已更新 " + app.displayName + " 的指向 → " + sysroot
                    self.reloadApps()
                    self.reloadTable()
                    self.flagRuntimeDrift()
                }
            } catch {
                DispatchQueue.main.async {
                    self.installing = false
                    self.progress.stopAnimation(nil)
                    self.showInlineError(String(describing: error))
                }
            }
        }
    }

    /// 定位：在 Finder 里打开受管存储中该应用所在的位置。
    @objc private func revealSelected() {
        guard let app = selectedInstalledApp else { singleLine.stringValue = "请先在列表里选中一个应用"; return }
        let maclatorHome = InstallerHome.maclatorDir
        if let s = app.storePath {
            let p = (maclatorHome.path as NSString).appendingPathComponent(s)
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
        } else if let n = app.nativePath {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: n)])
        }
    }

    /// 卸载：移除外壳、受管存储中的原包、注销 LS 注册、清理 state（5.1）。不移回原位置。
    @objc private func uninstallSelected() {
        // 孤儿行：没有记录，不能走 state-del，只删受管存储里那一份（design D3/D10）。
        if let orphan = selectedOrphan {
            let alert = NSAlert()
            alert.messageText = "确定移除 \(orphan.displayName)？"
            alert.informativeText = "这个包不在安装记录里，安装器不会自动清理它。移除只删除受管存储里的这一份：不修改状态文件，也不触碰 /Applications 下的任何条目。"
            alert.addButton(withTitle: "移除")
            alert.addButton(withTitle: "取消")
            // 二次确认默认焦点在"取消"上，回车即删是安全隐患。
            alert.buttons.last?.keyEquivalent = "\r"
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            do {
                guard let u = InstallRunner.safeResolve(orphan.path, root: InstallerHome.maclatorDir) else {
                    showInlineError("这个包的路径不在 ~/.maclator 内，已拒绝移除：\(orphan.path)")
                    return
                }
                try FileManager.default.removeItem(atPath: u.path)
                reloadApps()
                reloadTable()
                singleLine.stringValue = "已移除 \(orphan.displayName)"
            } catch {
                showInlineError("移除失败：\(error)")
            }
            return
        }

        guard let app = selectedInstalledApp else { singleLine.stringValue = "请先在列表里选中一个应用"; return }
        let alert = NSAlert()
        alert.messageText = "确定卸载 \(app.displayName)？"
        alert.informativeText = "将删除：外壳、受管存储中的原应用与状态记录，并注销系统注册。原文件不会被移回原位置。"
        alert.addButton(withTitle: "卸载")
        alert.addButton(withTitle: "取消")
        // spec L379：二次确认默认焦点必须在“取消”上，回车即删是安全隐患。
        // NSAlert 默认聚焦第一个按钮，所以把“取消”设成 Return 等价键。
        alert.buttons.last?.keyEquivalent = "\r"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            terminateIfRunning(app)
            // 路径校验（design D11）：状态文件里的路径越界就拒绝删除。
            if let w = app.wrapperPath {
                _ = try? tool.run("unregister", w)
                if let u = InstallRunner.safeResolve(w, root: applicationsDir) {
                    try? FileManager.default.removeItem(atPath: u.path)
                } else {
                    showInlineError("外壳路径不在 /Applications 内，已拒绝删除：\(w)")
                }
            }
            if let rel = app.storePath {
                if let u = InstallRunner.safeResolve(rel, root: InstallerHome.maclatorDir) {
                    try? FileManager.default.removeItem(atPath: u.path)
                } else {
                    showInlineError("受管副本路径不在 ~/.maclator 内，已拒绝删除：\(rel)")
                }
            }
            if let n = app.nativePath {
                _ = try? tool.run("unregister", n)
                if let u = InstallRunner.safeResolve(n, root: applicationsDir) {
                    try? FileManager.default.removeItem(atPath: u.path)
                } else {
                    showInlineError("应用路径不在 /Applications 内，已拒绝删除：\(n)")
                }
            }
            _ = try? tool.run("state-del", app.bundleID)
            reloadApps()
            singleLine.stringValue = "已卸载 \(app.displayName)"
        }
    }

    /// 取消正在进行的安装（D15：终止子进程并清理半成品；InstallRunner 内部处理）。
    @objc private func cancelInstall() {
        // 目前确认单用的是阻塞式 NSAlert，不需要单独的取消按钮；
        // 保留入口供后台安装阶段调用。
        installing = false
        progress.stopAnimation(nil)
    }

    private func acceptSource(url: URL) {
        // 换一个来源就丢掉上一轮的临时产物（.zip 的解包目录）。
        finishInspection()
        singleLine.stringValue = "已选择：\(url.lastPathComponent)，正在识别…"
        installing = true
        progress.startAnimation(nil)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.resolveSource(url: url)
        }
    }

    // MARK: - 安装确认与执行（3.4/3.5/3.6/3.7）

    private func inspector() -> SourceInspector { SourceInspector(tool: tool) }

    /// 回收当前会话的临时产物（.zip 解包目录）。挂载点由 mount/unmount 自己配对。
    private func finishInspection() {
        pendingInspector?.cleanup()
        pendingInspector = nil
    }

    private func scriptsDir() -> URL {
        URL(fileURLWithPath: #file)
            .deletingLastPathComponent()           // Sources
            .deletingLastPathComponent()           // MaclatorInstaller
            .deletingLastPathComponent()           // apps
            .deletingLastPathComponent()           // repo root
            .appendingPathComponent("scripts", isDirectory: true)
    }

    /// 来源识别 + 架构分流：跑在后台线程，结束回主线程出确认单或报错。
    private func resolveSource(url: URL) {
        do {
            let inspector = inspector()
            let candidates = try inspector.inspect(url: url)
            guard let first = candidates.first else { return }
            // 不再二次探测：inspect() 已把 arch / identity / 体积全部快照好。
            // （DMG 在 inspect 返回时已卸载，这里再调 arch 只会得到
            //  “not an application bundle”，这就是之前拖 DMG 失败的根因。）
            let kind = first.kind
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.progress.stopAnimation(nil)
                self.installing = false
                self.pendingInspector = inspector
                self.pendingCandidates = candidates
                self.pendingKind = kind
                self.pendingSourceURL = url
                // 多个候选时确认单里会有下拉框（D29），所以这里传全部候选，
                // 不再自行取第一个、也不再写“将弹出选择”这种说了没做的提示。
                self.showConfirmation(candidates: candidates, kind: kind, note: "")
            }
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.progress.stopAnimation(nil)
                self.installing = false
                self.singleLine.textColor = .systemRed
                self.singleLine.stringValue = self.friendlyError(String(describing: error))
                self.finishInspection()
                DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                    self?.singleLine.textColor = .labelColor
                }
            }
        }
    }
    private func showConfirmation(candidates: [CandidateApp], kind: InstallCandidate.Kind, note: String)
    {
        guard let first = candidates.first else { return }

        // 多候选：确认单里给一个下拉框（D29），详情随选中项实时变化。
        let picker: CandidatePicker? = candidates.count > 1 ? CandidatePicker(candidates: candidates) : nil
        let selected = picker?.selected ?? first
        let displayName = selected.bundleURL.deletingPathExtension().lastPathComponent

        let alert = NSAlert()
        alert.messageText = "确认安装 " + displayName + "？"
        alert.informativeText = Self.confirmationBody(for: selected, kind: kind, note: note)
        if let v = picker?.view { alert.accessoryView = v }
        switch kind {
        case .dmg:
            alert.addButton(withTitle: "复制安装")
        case .zip:
            alert.addButton(withTitle: "安装")
        case .app:
            alert.addButton(withTitle: "移动安装（默认）")
            alert.addButton(withTitle: "复制安装")
        }
        alert.addButton(withTitle: "取消")
        // Escape 就是取消（spec L379：主按钮 Return、取消 Escape）。
        alert.buttons.last?.keyEquivalent = "\u{1b}"

        let response = alert.runModal()
        let chosen = picker?.selected ?? first

        // 架构分流（spec L52 + 第 4 路由）：仅可降级的 x64 Electron 允许 repack。
        if chosen.arch == .intelOnly {
            if chosen.route != "repack" {
                let reason = chosen.compatReason ?? ArchKind.intelOnly.explanation
                showInlineError(chosen.bundleURL.lastPathComponent + "：" + reason + "，已拒绝安装")
                return
            }
        }
        switch (kind, response) {
        case (.dmg, .alertFirstButtonReturn):
            startInstall(candidate: chosen, kind: kind, copy: true)
        case (.zip, .alertFirstButtonReturn):
            // .zip 恒为复制（D8），copy 传什么都一样，这里传 true 只是与文案一致。
            startInstall(candidate: chosen, kind: kind, copy: true)
        case (.app, .alertFirstButtonReturn):
            startInstall(candidate: chosen, kind: kind, copy: false)   // 移动
        case (.app, .alertSecondButtonReturn):
            startInstall(candidate: chosen, kind: kind, copy: true)    // 复制
        default:
            break                                                          // 取消
        }
    }

    /// 确认单的静态正文（不含多候选选择器，那是 accessory view 里的事）。
    private static func confirmationBody(for c: CandidateApp, kind: InstallCandidate.Kind,
                                        note: String) -> String
    {
        let displayName = c.bundleURL.deletingPathExtension().lastPathComponent
        let size = ByteCountFormatter.string(fromByteCount: Int64(c.size), countStyle: .file)
        let target: String
        switch c.arch {
        case .arm64Only:
            target = "~/.maclator/apps/" + displayName + ".app"
        case .universal:
            target = "/Applications/" + displayName + ".app（原生安装，无外壳）"
        case .intelOnly:
            target = c.route == "repack"
                ? "/Applications/" + displayName + ".app（降级重打包后原生安装）"
                : "（无需安装）"
        }
        var info = c.arch.rawValue + "  ·  " + size + "  ·  → " + target + "\n" + note
        if c.route == "repack" {
            info += "\n策略：Electron 43.9.1 降级重打包后原生安装（目标 macOS 12）"
            if let reason = c.compatReason { info += "\n原因：" + reason }
        } else if c.route == "refuse", let reason = c.compatReason {
            info += "\n不可安装：" + reason
        }
        // 搬运语义按来源分三种（D8）。文案必须与实际行为一致：
        // 说“移动”而实际没动过用户的文件，比不说更糟。
        switch kind {
        case .dmg:
            info += "\n（.dmg 来源只能复制；如需删除原始镜像请在访达里手动删）"
        case .zip:
            info += "\n（从 zip 解压后安装到受管存储；原始 zip 会保留在原处）"
        case .app:
            info += "\n默认移动：原文件将不再留在原处。需要保留原文件请选“复制”。"
        }
        return info
    }

    private func showInlineError(_ text: String) {
        singleLine.stringValue = friendlyError(text)
        singleLine.textColor = .systemRed
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            self?.singleLine.textColor = .labelColor
        }
    }

    /// 把工具/系统的原话翻译成用户能看懂的一到两行；原话太长就截断并提示去日志。
    private func friendlyError(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let first = lines.first else { return "操作失败，未知原因。请查看日志。" }
        if first.count <= 160 { return first }
        return String(first.prefix(160)) + "…（详情见日志）"
    }

    /// 落盘执行（3.7）：后台线程 + 进度 + 取消 + 回滚。
    /// arch 与 identity 都取自探测期快照（candidate），这里不再调工具去查。
    private func startInstall(candidate: CandidateApp, kind: InstallCandidate.Kind, copy: Bool)
    {
        let arch = candidate.arch
        if arch == .intelOnly && candidate.route != "repack" { return }
        installing = true
        progress.startAnimation(nil)
        singleLine.stringValue = "正在安装 \(candidate.bundleURL.lastPathComponent)…"

        let identity = candidate.identity

        // 冲突检测先行（3.6）：凡是不是本安装器建的，一律不动。
        let runner = InstallRunner(tool: tool, scriptsDir: scriptsDir())
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                // 冲突检测已下沉到 InstallRunner.install()（design D9），这里不再重复。
                let plan = InstallPlan(
                    candidate: candidate,
                    // 归档路径：.dmg 用它重新挂载，.zip 用它记 origin（诊断用）。
                    // 两者都来自用户拖入的那个文件（pendingSourceURL），不能用候选路径：
                    // .zip 的候选在临时目录里，cleanup 后就没了。
                    archivePath: (kind == .dmg || kind == .zip) ? self.pendingSourceURL : nil,
                    source: InstallCandidate(appURL: candidate.bundleURL,
                                             sourceDescription: candidate.bundleURL.lastPathComponent,
                                             kind: kind),
                    mode: copy ? .copy : .moveDefault,
                    destination: self.installDestination(for: identity, arch: arch, route: candidate.route),
                    isNative: arch != .arm64Only)
                try runner.install(plan: plan, arch: arch, identity: identity) { _, text in
                    DispatchQueue.main.async { self.singleLine.stringValue = text }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.finishInspection()
                    self.installing = false
                    self.progress.stopAnimation(nil)
                    self.singleLine.stringValue = "安装完成：\(identity.displayName)，点图标即可启动"
                    self.reloadApps()
                    self.reloadTable()
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.finishInspection()
                    self.installing = false
                    self.progress.stopAnimation(nil)
                    self.showInlineError(String(describing: error))
                }
            }
        }
    }

    private func installDestination(for identity: InstallerIdentity, arch: ArchKind, route: String) -> URL {
        if arch == .universal || route == "repack" {
            // 用已净化的文件名，而不是 Info.plist 里的原始 displayName：
            // 后者是不可信输入，可能带 "/" 或 ".."，直接拼路径能写到 /Applications 以外。
            return URL(fileURLWithPath: "/Applications")
                .appendingPathComponent("\(identity.wrapperFileName).app", isDirectory: true)
        }
        return InstallerHome.appsDir
            .appendingPathComponent("\(identity.wrapperFileName).app", isDirectory: true)
    }
}

/// 确认单里“多候选”那一段的下拉框（D29）。
///
/// 存在的意义是让确认单上的名称/架构/体积真的跟随选中项变化——否则用户选了 B，
/// 正文却还写着 A 的架构与体积，比不给选择更糟。
private final class CandidatePicker {
    let candidates: [CandidateApp]
    let view: NSView
    private let popup: NSPopUpButton
    private let details: NSTextField

    init(candidates: [CandidateApp]) {
        self.candidates = candidates

        let box = NSStackView()
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 6

        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        let tag = NSTextField(labelWithString: "应用：")
        let p = NSPopUpButton()
        for c in candidates {
            p.addItem(withTitle: c.bundleURL.lastPathComponent + "   —   " + Self.shortDetail(c))
        }
        let d = NSTextField(labelWithString: "")
        d.lineBreakMode = .byWordWrapping
        d.maximumNumberOfLines = 3
        d.preferredMaxLayoutWidth = 400

        row.addArrangedSubview(tag)
        row.addArrangedSubview(p)
        box.addArrangedSubview(row)
        box.addArrangedSubview(d)
        box.frame = NSRect(x: 0, y: 0, width: 420, height: 64)

        // 所有 let 都赋完值再碰 self，否则 Swift 会说 "used before being initialized"。
        self.popup = p
        self.details = d
        self.view = box
        p.target = self
        p.action = #selector(selectionChanged)
        render()
    }

    /// 用户当前选中的候选（下拉框至少有一项，索引不会越界）。
    var selected: CandidateApp {
        candidates[min(max(popup.indexOfSelectedItem, 0), candidates.count - 1)]
    }

    @objc private func selectionChanged() { render() }

    private func render() {
        details.stringValue = Self.detail(selected)
    }

    /// 下拉项右侧的简短说明：体积 + 架构。
    private static func shortDetail(_ c: CandidateApp) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(c.size), countStyle: .file)
            + "  " + c.arch.rawValue
    }

    /// 详情行：架构解释 + 体积 + 目标位置；x86_64-only 直接说清楚它会被拒绝。
    private static func detail(_ c: CandidateApp) -> String {
        let name = c.bundleURL.deletingPathExtension().lastPathComponent
        let size = ByteCountFormatter.string(fromByteCount: Int64(c.size), countStyle: .file)
        switch c.arch {
        case .arm64Only:
            return c.arch.explanation + "\n" + size + "  ·  → ~/.maclator/apps/" + name + ".app"
        case .universal:
            return c.arch.explanation + "\n" + size + "  ·  → /Applications/" + name + ".app"
        case .intelOnly:
            return c.arch.explanation + "\n" + size + "  ·  会被拒绝"
        }
    }
}
/// 接受拖放的区域：只收文件 URL，别的类型直接拒绝（spec：不支持的输入当场拒绝）。
final class DropView: NSView {
    var onDrop: ((URL) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: nil) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
              let first = urls.first
        else { return false }
        onDrop?(first)
        return true
    }
}
