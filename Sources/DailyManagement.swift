import AppKit
import Foundation

struct BatchResult {
    var name: String
    var status: String
    var detail: String
}
extension Store {
    func safeImportLocation(_ app: URL) -> Bool {
        let path = app.standardizedFileURL.path
        let inPersonal = path.hasPrefix(importRoot.standardizedFileURL.path + "/") && !path.hasPrefix(fm.homeDirectoryForCurrentUser.appendingPathComponent("Library").path + "/")
        let inApplications = path.hasPrefix("/Applications/")
        return (inPersonal || inApplications) && !path.hasPrefix(support.path + "/") && !app.lastPathComponent.hasPrefix(".")
    }
    func importInstance(_ app: URL) throws -> Instance {
        try withLock {
            let url = app.standardizedFileURL
            guard url.path == url.resolvingSymlinksInPath().path, safeImportLocation(url), url.pathExtension == "app" else {
                throw ManagerError("请选择个人目录或“应用程序”中的真实分身 App，不支持符号链接或管理器备份目录。")
            }
            let metadata = plist(url)
            guard metadata["CFBundleExecutable"] as? String == "WeChat",
                  let id = metadata["CFBundleIdentifier"] as? String, id != "com.tencent.xinWeChat" else {
                throw ManagerError("所选应用不是独立微信分身。原版微信不能导入为分身。")
            }
            var entries = try records()
            if let index = entries.firstIndex(where: { $0.id == id }), entries[index].awaitingApp == true,
               !fm.fileExists(atPath: entries[index].path) || entries[index].path == url.path {
                var linked = entries[index]; linked.path = url.path; linked.awaitingApp = false
                try validate(linked, importCandidate: true); try verify(url, id: id)
                entries[index] = linked; try save(entries)
                record("关联已有分身", status: "成功", detail: linked.name + " · 原有应用未修改")
                return linked
            }
            guard !entries.contains(where: { $0.id == id || $0.path == url.path }) else { throw ManagerError("此路径或应用标识已登记，无需重复导入。") }
            let proposedName = metadata["CFBundleDisplayName"] as? String ?? metadata["CFBundleName"] as? String ?? url.deletingPathExtension().lastPathComponent
            let entry = Instance(id: id, name: try validName(proposedName), path: url.path, managed: true)
            try validate(entry, importCandidate: true)
            try verify(url, id: id)
            entries.append(entry); try save(entries)
            return entry
        }
    }
    func batchMaintain(_ targets: [Instance], progress: (String) -> Void, fixture: Bool = false, isRunning: ((Instance) -> Bool)? = nil, approvals: [String: MaintenanceApproval] = [:]) -> [BatchResult] {
        var seen = Set<String>()
        return targets.map { entry in
            let result: BatchResult
            if !seen.insert(entry.id).inserted {
                result = BatchResult(name: entry.name, status: "跳过", detail: "同一分身重复选择")
            } else if !entry.managed {
                result = BatchResult(name: entry.name, status: "跳过", detail: "尚未纳入管理")
            } else if isRunning?(entry) ?? !running(entry.path).isEmpty {
                result = BatchResult(name: entry.name, status: "跳过", detail: "正在运行，请先正常退出")
            } else {
                do {
                    progress("处理“\(entry.name)”")
                    _ = try install(name: entry.name, existing: entry, icon: nil, progress: progress, fixture: fixture, approval: approvals[entry.id])
                    result = BatchResult(name: entry.name, status: "成功", detail: "已重建应用，聊天数据保留")
                } catch { result = BatchResult(name: entry.name, status: "失败", detail: error.localizedDescription) }
            }
            record("批量维护 · \(result.name)", status: result.status, detail: result.detail)
            return result
        }
    }
}
extension Controller {
    @objc func showManager() { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    func updateStatusMenu() {
        guard let statusItem, !statusMenuTracking else { return }
        let menu = NSMenu(); menu.autoenablesItems = false; menu.delegate = self
        let open = NSMenuItem(title: "打开微信分身管理器", action: #selector(showManager), keyEquivalent: ""); open.target = self; menu.addItem(open)
        menu.addItem(.separator())
        for e in entries where e.managed {
            let row = NSMenuItem(title: "\(e.name) · \(state(e))", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            let start = NSMenuItem(title: store.running(e.path).isEmpty ? "启动" : "显示窗口", action: #selector(menuStart(_:)), keyEquivalent: "")
            start.target = self; start.representedObject = e.id; start.isEnabled = !busy && healthResults[e.id]?.canLaunch != false; sub.addItem(start)
            let stop = NSMenuItem(title: "正常退出", action: #selector(menuQuit(_:)), keyEquivalent: "")
            stop.target = self; stop.representedObject = e.id; stop.isEnabled = !busy && !store.running(e.path).isEmpty; sub.addItem(stop)
            row.submenu = sub; menu.addItem(row)
        }
        if !entries.contains(where: { $0.managed }) { let empty = NSMenuItem(title: "暂无已管理分身", action: nil, keyEquivalent: ""); empty.isEnabled = false; menu.addItem(empty) }
        menu.addItem(.separator())
        let startAll = NSMenuItem(title: "启动全部已管理分身", action: #selector(startAll), keyEquivalent: ""); startAll.target = self; startAll.isEnabled = !busy; menu.addItem(startAll)
        let quit = NSMenuItem(title: "退出管理器（保留微信运行）", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""); quit.isEnabled = !busy; menu.addItem(quit)
        statusItem.menu = menu
    }
    @objc func menuStart(_ item: NSMenuItem) {
        guard !busy, let id = item.representedObject as? String, let entry = entries.first(where: { $0.id == id }) else { return }
        if let app = store.running(entry.path).first { _ = app.activate(options: [.activateAllWindows]); return }
        launch([entry])
    }
    @objc func menuQuit(_ item: NSMenuItem) {
        guard !busy, let id = item.representedObject as? String, let entry = entries.first(where: { $0.id == id }) else { return }
        for app in store.running(entry.path) { _ = app.terminate() }
        store.record("菜单栏正常退出", status: "已请求", detail: entry.name); refresh()
    }
    @objc func importClick() {
        guard !busy else { return }
        let picker = NSOpenPanel(); picker.title = "导入已有微信分身"; picker.prompt = "检查并导入"
        picker.canChooseFiles = true; picker.canChooseDirectories = false; picker.treatsFilePackagesAsDirectories = false; picker.allowedContentTypes = [.applicationBundle]
        picker.directoryURL = store.fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        guard picker.runModal() == .OK, let app = picker.url else { return }
        perform("导入已有分身") { _ in
            let entry = try self.store.importInstance(app)
            DispatchQueue.main.async { self.profileSearch.stringValue = ""; self.profileFilter.selectItem(at: 0); self.rememberProfileSelection(entry.id) }
            return "“\(entry.name)”已导入 · 应用、登录和聊天数据未更改"
        }
    }
    @objc func batchClick() {
        guard !busy else { return }
        let candidates = entries.filter { $0.managed }
        guard !candidates.isEmpty else { message("暂无可维护的分身", "请先创建分身，或导入已有分身。"); return }
        let choices = NSStackView(); choices.orientation = .vertical; choices.alignment = .leading; choices.spacing = 10
        var checks: [NSButton] = []
        let targetVersion = MaintenanceVersion(store.source)
        for e in candidates {
            let running = !store.running(e.path).isEmpty
            let current = MaintenanceVersion(URL(fileURLWithPath: e.path))
            let order = current.compare(to: targetVersion)
            let versionNote = order == .orderedDescending ? "，将降级" : ""
            let box = NSButton(checkboxWithTitle: "\(e.name) · \(current.label)\(versionNote) · \(running ? "运行中，将跳过" : state(e))", target: nil, action: nil)
            box.state = !running && order != .orderedDescending && (order == .orderedAscending || healthResults[e.id]?.code == "signature" || healthResults[e.id]?.code == "missing") ? .on : .off
            box.isEnabled = !running; choices.addArrangedSubview(box); checks.append(box)
        }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 430, height: min(260, CGFloat(candidates.count * 34 + 18))))
        scroll.hasVerticalScroller = true; scroll.documentView = choices
        choices.frame = NSRect(x: 10, y: 0, width: 410, height: CGFloat(candidates.count * 34 + 10))
        let dialog = NSAlert(); dialog.messageText = "批量更新 / 修复"
        dialog.informativeText = "勾选需要维护的分身，目标为本机官方微信 \(targetVersion.label)。\n逐个保留备份；运行中的分身跳过；一个失败不会中断其余项。\n标识异常需使用单独的“恢复分身身份”入口。"
        dialog.accessoryView = scroll; dialog.addButton(withTitle: "取消"); dialog.addButton(withTitle: "预览所选…")
        guard dialog.runModal() == .alertSecondButtonReturn else { return }
        let targets = zip(candidates, checks).filter { $0.1.state == .on }.map { $0.0 }
        guard !targets.isEmpty else { message("尚未选择分身", "请勾选需要更新或修复的分身。"); return }
        perform("计算批量预览", onSuccess: { (result: (summary: String, approvals: [String: MaintenanceApproval])) in
            guard self.confirm("维护 \(targets.count) 个分身？", result.summary, button: "维护所选") else { return }
            self.performBatchMaintenance(targets, approvals: result.approvals)
        }, describe: { $0.summary }) { progress in
            progress("估算单个分身的复制空间")
            guard self.store.fm.fileExists(atPath: self.store.source.path) else {
                throw ManagerError("找不到本机官方微信。请确认已安装到 /Applications/WeChat.app。")
            }
            let approvals = try Dictionary(uniqueKeysWithValues: targets.map { entry in
                (entry.id, try MaintenanceApproval(store: self.store, source: self.store.source, entry: entry))
            })
            let freshTarget = MaintenanceVersion(self.store.source)
            let required = try self.store.copySpaceRequired(for: self.store.source)
            let downgrades = targets.filter { MaintenanceVersion(URL(fileURLWithPath: $0.path)).compare(to: freshTarget) == .orderedDescending }
            var lines = [
                "目标微信 \(freshTarget.label)。",
                "单个分身预计至少需要 \(readableBytes(required))。逐个检查可用空间，生成的备份会占用空间。",
                "替换前保留现有应用备份，运行中的分身会跳过。"
            ]
            if !downgrades.isEmpty {
                lines.append("\(downgrades.count) 个所选分身会降级。旧版可能无法使用较新版本写入的数据。")
            }
            for approval in approvals.values { try approval.validate(store: self.store, source: self.store.source) }
            return (summary: lines.joined(separator: "\n\n"), approvals: approvals)
        }
    }

    private func performBatchMaintenance(_ targets: [Instance], approvals: [String: MaintenanceApproval]) {
        perform("批量维护") { progress in
            let results = self.store.batchMaintain(targets, progress: progress, approvals: approvals)
            let text = results.map { "[\($0.status)] \($0.name)\n\($0.detail)" }.joined(separator: "\n\n")
            DispatchQueue.main.async { self.message("批量维护结果", text) }
            return "批量维护完成 · 成功 \(results.filter { $0.status == "成功" }.count) · 失败 \(results.filter { $0.status == "失败" }.count) · 跳过 \(results.filter { $0.status == "跳过" }.count)"
        }
    }
}

extension Controller: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) { statusMenuTracking = true }
    func menuDidClose(_ menu: NSMenu) { statusMenuTracking = false; updateStatusMenu() }
}
