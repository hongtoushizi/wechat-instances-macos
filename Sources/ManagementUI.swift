import AppKit
import Foundation

extension Controller {
    func managementActions() -> [(String, Selector)] {
        [("检查全部应用", #selector(checkAllClick)), ("操作记录…", #selector(historyClick)),
         ("导入已有分身…", #selector(importClick)), ("批量更新 / 修复…", #selector(batchClick)),
         ("备份保留管理…", #selector(storageClick)), ("导出配置…", #selector(exportClick)),
         ("导入配置…", #selector(importConfigurationClick)), ("恢复管理配置快照…", #selector(registryRecoveryClick)),
         ("恢复中断操作…", #selector(recoveryClick)), ("安装管理器本地更新…", #selector(installManagerClick)),
         ("管理器旧版与图标缓存…", #selector(localStorageClick)), ("查看管理器升级结果…", #selector(upgradeResultClick)),
         ("使用引导…", #selector(firstUseGuideClick))]
    }
    @objc func toggleAdvanced() { showAdvanced.toggle(); render() }
    func refreshBackupSummary() {
        guard !scanningBackups else { return }; scanningBackups = true
        DispatchQueue.global(qos: .utility).async {
            let total = self.store.fm.fileExists(atPath: self.store.backupsRoot.path) ? try? self.store.diskBytes(self.store.backupsRoot) : 0
            DispatchQueue.main.async { self.scanningBackups = false; self.backupTotalBytes = total; if !self.busy { self.refresh() } }
        }
    }
    @objc func selectSuggestedBackups() {
        for (row, check) in zip(backupRows, backupChecks) { check.state = row.suggested ? .on : .off }
    }
    func presentRetention(_ rows: [BackupInventory]) {
        guard !rows.isEmpty else { message("暂无应用备份", "更新或修复后会保留旧应用。管理器不会自动删除备份。"); return }
        backupRows = rows; backupChecks = []
        let stack = FlippedStack(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 9
        var group = ""
        for row in rows {
            let key = row.backup.entry.name + " · " + row.backup.version + " (" + row.backup.build + ")"
            if key != group { stack.addArrangedSubview(label(key, size: 12, weight: .semibold)); group = key }
            let check = NSButton(checkboxWithTitle: "\(displayDate(row.backup.date))  ·  \(readableBytes(row.bytes))\(row.suggested ? "  ·  建议清理" : "  ·  建议保留")", target: nil, action: nil)
            check.state = .off; stack.addArrangedSubview(check); backupChecks.append(check)
        }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: min(320, CGFloat(rows.count * 60 + 30))))
        scroll.hasVerticalScroller = true; scroll.documentView = stack
        stack.frame = NSRect(x: 8, y: 0, width: 460, height: CGFloat(rows.count * 60 + 20))
        let accessory = NSStackView(); accessory.orientation = .vertical; accessory.alignment = .leading; accessory.spacing = 12
        accessory.addArrangedSubview(button("选择建议清理项", symbol: "checklist", action: #selector(selectSuggestedBackups)))
        accessory.addArrangedSubview(scroll); accessory.frame = NSRect(x: 0, y: 0, width: 480, height: scroll.frame.height + 45)
        let total = rows.reduce(Int64(0)) { $0 + $1.bytes }
        let a = NSAlert(); a.messageText = "备份占用 \(readableBytes(total)) · \(rows.count) 份"
        a.informativeText = "建议：每个版本保留最近一份，并保护每个分身最新两份。仅选择重复旧备份，不自动删除。\n勾选后移到废纸篓仍需确认；不会清理聊天数据。移动到废纸篓通常不立即释放空间。\n备份超过 5 GiB 时，主界面会提示检查。"
        a.accessoryView = accessory; a.addButton(withTitle: "关闭"); a.addButton(withTitle: "移除勾选备份…"); a.addButton(withTitle: "查看文件夹")
        let result = a.runModal()
        if result == .alertThirdButtonReturn { NSWorkspace.shared.open(store.backupsRoot); return }
        guard result == .alertSecondButtonReturn else { return }
        let chosen = zip(rows, backupChecks).filter { $0.1.state == .on }.map { $0.0 }
        guard !chosen.isEmpty else { message("没有勾选备份", "未移动任何文件。"); return }
        guard confirm("移除 \(chosen.count) 份应用备份？", "共 \(readableBytes(chosen.reduce(Int64(0)) { $0 + $1.bytes }))。仅将所选备份移到废纸篓，保留当前应用与聊天数据。", button: "移到废纸篓") else { return }
        DispatchQueue.main.async {
            self.perform("批量清理应用备份") { _ in
                let results = self.store.trashSelectedBackups(chosen.map { $0.backup })
                return "备份清理完成 · 成功 \(results.filter { $0.status == "成功" }.count) · 失败 \(results.filter { $0.status == "失败" }.count) · 详见操作记录"
            }
        }
    }
}
