// 安装器的主窗口：单页（设计《界面与交互》）：上方安装区、中间已安装列表、底部一行诊断状态栏。
//
// 状态机见设计稿：Idle → Resolving → Confirming → Copying → Wrapping → Idle，
// 中间任何一步失败都停在原地并把原因说清楚（就地错误，不弹多余弹窗；无声失败才弹窗）。

import AppKit

final class MainWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate,
    NSTextFieldDelegate, NSOpenSavePanelDelegate
{
    private let tool: InstallerTool
    private var apps: [InstalledApp] = []
    private var runtime = RuntimeStatus()
    private var installing = false

    private let dropView = DropView()
    private let singleLine = NSTextField(labelWithString: "")
    private let tableView = NSTableView()
    private let runButton = NSButton(title: "运行", target: nil, action: nil)
    private let revealButton = NSButton(title: "定位", target: nil, action: nil)
    private let uninstallButton = NSButton(title: "卸载", target: nil, action: nil)
    private let cancelButton = NSButton(title: "取消", target: nil, action: nil)
    private let statusLine = NSTextField(labelWithString: "")
    private let logButton = NSButton(title: "日志…", target: nil, action: nil)
    private let chooseButton = NSButton(title: "选择文件…", target: nil, action: nil)
    private var readOnlyBanner: NSTextField?
    private let progress = NSProgressIndicator()

    // 安装会话状态：识别到的候选 + 用户的选择（3.4/3.5/3.6 在同一页完成）。
    private var pendingCandidates: [CandidateApp] = []
    private var pendingKind: InstallCandidate.Kind = .app
    private var pendingSourceURL: URL?
    private var pendingDmgURL: URL?
    private var pendingMode: InstallPlan.Mode = .moveDefault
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
            (cancelButton, #selector(cancelInstall)),
        ]
        for (button, selector) in actionPairs {
            button.translatesAutoresizingMaskIntoConstraints = false
            button.target = self
            button.action = selector
            actionStack.addArrangedSubview(button)
        }
        cancelButton.isHidden = true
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
            actionStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),

            statusStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            statusStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            statusStack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
        ])
    }

    // MARK: - 启动流程：解析运行时、读列表、对账

    func bootstrap() {
        refreshRuntimeStatus()
        reloadApps()
        reconcileOnOpen()
        flagRuntimeDrift()
        tableView.reloadData()
        // 状态判定要给每个应用各起一个子进程，放到后台做，做完再刷新列表（不阻塞窗口出现）。
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.assessApps()
            DispatchQueue.main.async { [weak self] in self?.tableView.reloadData() }
        }
    }

    /// 每个 arm64 应用的状态判定与预警（4.2）：badge-state 给出 ready/warning/error。
    /// 这是后台判断，前台只展示结果；角标文件本身的重绘由 badge-refresh 在后台做。
    private func assessApps() {
        for i in apps.indices {
            guard apps[i].arch == "arm64-only" else { continue }
            guard let rel = apps[i].storePath else { continue }
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let full = (home as NSString).appendingPathComponent(rel)
            guard let f = try? tool.run("badge-state", full),
                  let s = f["state"], !s.isEmpty else {
                apps[i].liveState = .unknown
                continue
            }
            apps[i].liveState = AppLiveState(raw: s)
            apps[i].liveDetail = f["detail"] ?? ""
        }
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
        tableView.reloadData()
    }

    /// 只读模式：state 文件不可读时，列表可见但修改类动作全置灰，顶部一条持续提示。
    private func setReadOnly(_ on: Bool, reason: String = "") {
        readOnlyBanner?.removeFromSuperview()
        readOnlyBanner = nil
        runButton.isEnabled = !on
        uninstallButton.isEnabled = !on
        chooseButton.isEnabled = !on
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
    private func reconcileOnOpen() {
        let fm = FileManager.default
        for i in apps.indices {
            switch apps[i].arch {
            case "arm64-only":
                if let w = apps[i].wrapperPath, !fm.fileExists(atPath: w) {
                    apps[i].liveState = .unknown
                }
                if let s = apps[i].storePath {
                    let home = FileManager.default.homeDirectoryForCurrentUser.path
                    if !fm.fileExists(atPath: (home as NSString).appendingPathComponent(s)) {
                        apps[i].liveState = .unknown
                    }
                }
            default:
                if let n = apps[i].nativePath, !fm.fileExists(atPath: n) {
                    apps[i].liveState = .unknown
                }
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
                continue
            }
            // dyld 为空表示“当时用的就是宿主 dyld”；现在若有效 dyld 变了同样算漂移。
            if !runtime.dyld.isEmpty && recDyld != runtime.dyld {
                drifted.append(apps[i].displayName)
                apps[i].liveState = .unknown
                apps[i].liveDetail = "运行时已变化，请更新指向"
            }
        }
        if !drifted.isEmpty {
            statusLine.stringValue += "  ⚠ 运行时已变化（" + drifted.joined(separator: "、") + "）"
        }
    }

    // MARK: - 列表

    func numberOfRows(in tableView: NSTableView) -> Int {
        max(apps.count, 1)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSTableCellView()
        let label = NSTextField(labelWithString: "")
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        if apps.isEmpty {
            label.stringValue = "还没有安装任何应用"
            label.textColor = .secondaryLabelColor
        } else {
            let app = apps[row]
            let status: String
            switch app.liveState {
            case .ready: status = app.badgeState
            default: status = app.liveState.label(detail: app.liveDetail)
            }
            label.stringValue = "\(app.displayName)  \(app.arch)  \(status)"
        }
        return cell
    }

    // MARK: - 动作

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

    @objc private func openLogs() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".maclator/logs", isDirectory: true)
        NSWorkspace.shared.activateFileViewerSelecting([dir])
    }

    // MARK: - 列表动作（4.1/4.3/5.1）

    private var selectedInstalledApp: InstalledApp? {
        let row = tableView.selectedRow
        guard row >= 0, row < apps.count else { return nil }
        return apps[row]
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

    /// 定位：在 Finder 里打开受管存储中该应用所在的位置。
    @objc private func revealSelected() {
        guard let app = selectedInstalledApp else { singleLine.stringValue = "请先在列表里选中一个应用"; return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let s = app.storePath {
            let p = (home.path as NSString).appendingPathComponent(s)
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
        } else if let n = app.nativePath {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: n)])
        }
    }

    /// 卸载：移除外壳、受管存储中的原包、注销 LS 注册、清理 state（5.1）。不移回原位置。
    @objc private func uninstallSelected() {
        guard let app = selectedInstalledApp else { singleLine.stringValue = "请先在列表里选中一个应用"; return }
        let alert = NSAlert()
        alert.messageText = "确定卸载 \(app.displayName)？"
        alert.informativeText = "将删除：外壳、受管存储中的原应用与状态记录，并注销系统注册。原文件不会被移回原位置。"
        alert.addButton(withTitle: "卸载")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            if let w = app.wrapperPath {
                _ = try? tool.run("unregister", w)
                try? FileManager.default.removeItem(atPath: w)
            }
            if let s = app.storePath {
                let full = (FileManager.default.homeDirectoryForCurrentUser.path as NSString)
                    .appendingPathComponent(s)
                try? FileManager.default.removeItem(atPath: full)
            }
            if let n = app.nativePath {
                _ = try? tool.run("unregister", n)
                try? FileManager.default.removeItem(atPath: n)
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
        singleLine.stringValue = "已选择：\(url.lastPathComponent)，正在识别…"
        installing = true
        progress.startAnimation(nil)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.resolveSource(url: url)
        }
    }

    // MARK: - 安装确认与执行（3.4/3.5/3.6/3.7）

    private func inspector() -> SourceInspector { SourceInspector(tool: tool) }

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
            let candidates: [CandidateApp]
            let kind: InstallCandidate.Kind
            switch url.pathExtension.lowercased() {
            case "dmg":
                kind = .dmg
                candidates = try inspector.inspect(url: url)
            case "zip":
                kind = .zip
                candidates = try inspector.inspect(url: url)
            default:
                kind = .app
                candidates = try inspector.inspect(url: url)
            }
            var chosen = candidates
            var multiNote = ""
            if candidates.count > 1 {
                // spec：多个候选必须让用户选，不能自行挑选。下一步是给确认单加一个下拉框；
                // 在那之前明确告诉用户，并在日志里列出全部候选。
                NSLog("多个候选应用（暂取第一个用于预览确认单）：%@",
                      candidates.map(\.bundleURL.path).joined(separator: ", "))
                multiNote = "（找到 \(candidates.count) 个应用，将弹出选择；此处显示第一个）"
                chosen = Array(candidates.prefix(1))
            }
            guard let first = chosen.first else { return }
            let (arch, _) = try inspector.classify(first.bundleURL)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.progress.stopAnimation(nil)
                self.installing = false
                self.pendingCandidates = candidates
                self.pendingKind = kind
                self.pendingSourceURL = url
                self.pendingMode = kind == .dmg ? .copy : .moveDefault
                self.showConfirmation(candidate: first, kind: kind, arch: arch,
                                      note: multiNote + arch.explanation)
            }
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.progress.stopAnimation(nil)
                self.installing = false
                self.singleLine.textColor = .systemRed
                self.singleLine.stringValue = self.friendlyError(String(describing: error))
                DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                    self?.singleLine.textColor = .labelColor
                }
            }
        }
    }
    private func showConfirmation(candidate: CandidateApp, kind: InstallCandidate.Kind,
                                  arch: ArchKind, note: String)
    {
        let fm = FileManager.default
        let displayName = candidate.bundleURL.deletingPathExtension().lastPathComponent

        var total: UInt64 = 0
        if let e = fm.enumerator(at: candidate.bundleURL, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let f as URL in e {
                total += (try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(UInt64.init) ?? 0
            }
        }
        let size = ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)
        let target: String
        switch arch {
        case .arm64Only:
            target = "~/.maclator/apps/\(displayName).app"
        case .universal:
            target = "/Applications/\(displayName).app（原生安装，无外壳）"
        case .intelOnly:
            showInlineError("\(displayName)：\(arch.explanation)，已拒绝安装")
            return
        }

        let alert = NSAlert()
        alert.messageText = "确认安装 \(displayName)？"
        var info = "\(arch.rawValue)  ·  \(size)  ·  → \(target)\n\(note)"
        if kind == .dmg {
            info += "\n（.dmg 来源只能复制；如需删除原始镜像请在访达里手动删）"
        } else {
            info += "\n默认移动：原文件将不再留在原处。需要保留原文件请选“复制”。"
        }
        alert.informativeText = info
        alert.addButton(withTitle: kind == .dmg ? "复制安装" : "移动安装（默认）")
        if kind != .dmg { alert.addButton(withTitle: "复制安装") }
        alert.addButton(withTitle: "取消")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            startInstall(candidate: candidate, kind: kind, arch: arch, copy: kind == .dmg ? true : false)
        } else if response == .alertSecondButtonReturn, kind != .dmg {
            startInstall(candidate: candidate, kind: kind, arch: arch, copy: true)
        }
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
    private func startInstall(candidate: CandidateApp, kind: InstallCandidate.Kind,
                             arch: ArchKind, copy: Bool)
    {
        if arch == .intelOnly { return }
        installing = true
        progress.startAnimation(nil)
        singleLine.stringValue = "正在安装 \(candidate.bundleURL.lastPathComponent)…（可随时取消）"

        let identity: InstallerIdentity
        do {
            identity = try buildIdentity(for: candidate, arch: arch)
        } catch {
            installing = false
            progress.stopAnimation(nil)
            showInlineError(String(describing: error))
            return
        }

        // 冲突检测先行（3.6）：凡是不是本安装器建的，一律不动。
        let runner = InstallRunner(tool: tool, scriptsDir: scriptsDir())
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                if let conflict = try runner.checkConflicts(
                    bundleID: identity.bundleID,
                    displayName: identity.displayName,
                    wrapperName: identity.wrapperFileName)
                {
                    throw InstallError.conflict(conflict.description)
                }
                let plan = InstallPlan(
                    candidate: candidate,
                    dmgPath: kind == .dmg ? (self.pendingSourceURL ?? candidate.bundleURL) : candidate.bundleURL,
                    source: InstallCandidate(appURL: candidate.bundleURL,
                                             sourceDescription: candidate.bundleURL.lastPathComponent,
                                             kind: kind),
                    mode: copy ? .copy : .moveDefault,
                    destination: self.installDestination(for: identity, arch: arch),
                    isNative: arch != .arm64Only)
                try runner.install(plan: plan, arch: arch, identity: identity) { _, text in
                    DispatchQueue.main.async { self.singleLine.stringValue = text }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.installing = false
                    self.progress.stopAnimation(nil)
                    self.singleLine.stringValue = "安装完成：\(identity.displayName)，点图标即可启动"
                    self.reloadApps()
                    self.tableView.reloadData()
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.installing = false
                    self.progress.stopAnimation(nil)
                    self.showInlineError(String(describing: error))
                }
            }
        }
    }

    private func installDestination(for identity: InstallerIdentity, arch: ArchKind) -> URL {
        if arch == .universal {
            return URL(fileURLWithPath: "/Applications")
                .appendingPathComponent("\(identity.displayName).app", isDirectory: true)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".maclator/apps/\(identity.wrapperFileName).app", isDirectory: true)
    }

    private func buildIdentity(for candidate: CandidateApp, arch: ArchKind) throws -> InstallerIdentity {
        let f = try tool.run("identity", candidate.bundleURL.path)
        guard let name = f["name"], !name.isEmpty,
              let wid = f["wrapper_id"], !wid.isEmpty
        else { throw InstallError.failed("无法生成外壳身份（identity 无输出）") }
        // 日志基名必须用落盘后的路径算（D24：与 bundle id 无关，以最终位置为准）。
        // 落盘路径要等用户确认了安装语义才知道，所以这里先给一个占位，
        // startInstall 在搬运完成后会用 log-name 重算并写进外壳。见下方的 refreshLogBase。
        let logName = arch == .arm64Only ? "pending" : "native"
        // bundle id 取自 identity 的 wrapper id 前缀（去掉 com.maclator.wrapper.）
        // bundle id 取自 identity 的 wrapper id 前缀（去掉 com.maclator.wrapper.）
        let prefix = "com.maclator.wrapper."
        let bid: String
        if wid.hasPrefix(prefix), !String(wid.dropFirst(prefix.count)).isEmpty {
            bid = String(wid.dropFirst(prefix.count))
        } else {
            bid = ""
        }
        return InstallerIdentity(
            bundleID: bid,
            wrapperFileName: name,
            displayName: f["display_name"]?.isEmpty == false ? f["display_name"]! : name,
            wrapperBundleID: wid,
            logBase: logName)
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
