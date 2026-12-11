import AppKit
import Foundation

extension Controller {
    @objc func checkAllClick() { if !busy && NSApp.modalWindow == nil { checkHealth(entries) } }
    func checkHealth(_ targets: [Instance]) {
        guard !targets.isEmpty else { footer.stringValue = "暂无分身，创建后可检查"; return }
        perform("健康检查") { progress in
            var checked: [(Instance, Health, String)] = []
            for entry in targets {
                progress("检查“\(entry.name)”的路径、标识和签名")
                let before = self.fingerprint(entry)
                let result = self.store.health(entry)
                // Do not present a result as current if the app changed during the check.
                if before == self.fingerprint(entry) { checked.append((entry, result, before)) }
            }
            let results = checked
            DispatchQueue.main.async {
                for (entry, result, stamp) in results { self.healthResults[entry.id] = result; self.healthFingerprints[entry.id] = stamp }
            }
            let issues = results.filter { $0.1.code != "healthy" }.count
            let updates = results.filter { $0.1.needsUpdate }.count
            return "已检查 \(results.count) 个分身 · \(issues) 项需处理 · \(updates) 个可更新"
        }
    }
    @objc func recoverIdentityClick() {
        guard !busy, let entry = selected else { return }
        previewMaintenance(entry: entry, source: store.source, action: "恢复身份", effect: "使用本机官方微信和登记的应用标识重建，保留原有分身数据目录。") { approval in
            self.perform("恢复分身身份") { progress in
                _ = try self.store.install(name: entry.name, existing: entry, icon: nil, progress: progress, restoreIdentity: true, approval: approval)
                return "“\(entry.name)”身份已恢复 · 请检查后再启动"
            }
        }
    }
    @objc func backupsClick() {
        guard !busy, let entry = selected else { return }
        do {
            let backups = try store.listBackups(for: entry)
            guard !backups.isEmpty else {
                message("尚无应用备份", "第一次更新、修复或修改外观后，会保留替换前的应用供回退。\n备份不包含聊天数据，也不会回退微信数据库。"); return
            }
            let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 410, height: 28))
            for b in backups { picker.addItem(withTitle: "\(displayDate(b.date))  ·  \(b.version) (\(b.build))  ·  \(b.entry.name)") }
            let a = NSAlert(); a.messageText = "“\(entry.name)”的应用备份"
            a.informativeText = "选择需要恢复的版本。当前应用也会另存备份。\n只恢复应用与名称图标，不回退聊天数据；旧版微信可能不兼容新版数据。\n备份保留在本机，尚不自动清理，请留意磁盘空间。"
            a.accessoryView = picker; a.addButton(withTitle: "取消"); a.addButton(withTitle: "恢复所选…"); a.addButton(withTitle: "查看备份文件夹")
            let result = a.runModal()
            if result == .alertThirdButtonReturn { NSWorkspace.shared.open(store.backupsRoot); return }
            guard result == .alertSecondButtonReturn else { return }
            let backup = backups[picker.indexOfSelectedItem]
            let backupApp = try store.backupURL(backup)
            previewMaintenance(entry: entry, source: backupApp, action: "恢复应用", effect: "恢复所选备份的应用和名称图标，聊天数据保持现状。") { approval in
                self.perform("恢复应用备份") { progress in
                    try self.store.restore(backup, for: entry, progress: progress, approval: approval)
                    return "已恢复应用版本 \(backup.version) · 聊天数据未回退"
                }
            }
        } catch { message("无法读取备份", error.localizedDescription) }
    }
    func diagnosticText() -> String {
        var lines = ["微信分身管理器 \(appVersion(Bundle.main.bundleURL))", "本机官方微信：\(appVersion(store.source))", "已发现分身：\(entries.count)", ""]
        for e in entries {
            lines.append("\(e.name) · \(appVersion(URL(fileURLWithPath: e.path))) · \(state(e))")
            if let h = healthResults[e.id] { lines.append("检查时间：\(displayDate(h.checked)) · \(h.detail)") }
        }
        lines.append("\n最近操作（仅本机记录，不含聊天内容）：")
        for item in store.recentRecords() { lines.append("\(displayDate(item.date)) [\(item.status)] \(item.action)\n\(item.detail)\n") }
        return lines.joined(separator: "\n").replacingOccurrences(of: store.fm.homeDirectoryForCurrentUser.path, with: "~")
    }
    @objc func historyClick() {
        if busy { return }
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 730, height: 520), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = "操作记录与诊断"; panel.isReleasedWhenClosed = false; panel.minSize = NSSize(width: 580, height: 360); panel.center()
        let stack = NSStackView(); stack.orientation = .vertical; stack.spacing = 12; stack.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18); stack.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView!.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: panel.contentView!.leadingAnchor), stack.trailingAnchor.constraint(equalTo: panel.contentView!.trailingAnchor), stack.topAnchor.constraint(equalTo: panel.contentView!.topAnchor), stack.bottomAnchor.constraint(equalTo: panel.contentView!.bottomAnchor)])
        stack.addArrangedSubview(label("本地记录，不含聊天内容。复制诊断前可查看内容，不会自动上传。", size: 12, secondary: true))
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        let text = NSTextView(); text.isEditable = false; text.isSelectable = true; text.font = .monospacedSystemFont(ofSize: 12, weight: .regular); text.string = diagnosticText()
        text.textContainerInset = NSSize(width: 12, height: 12); text.isVerticallyResizable = true; text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true; scroll.documentView = text
        stack.addArrangedSubview(scroll); scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36).isActive = true
        stack.addArrangedSubview(button("复制诊断信息", symbol: "doc.on.doc", action: #selector(copyDiagnostic)))
        historyWindow = panel; panel.makeKeyAndOrderFront(nil)
    }
    @objc func copyDiagnostic() {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(diagnosticText(), forType: .string)
        footer.stringValue = "诊断信息已复制，未上传"
    }
}
