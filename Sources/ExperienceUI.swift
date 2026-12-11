import AppKit
import Foundation
import UniformTypeIdentifiers

extension Controller {
    @objc func moveUpClick() { moveSelected(-1) }
    @objc func moveDownClick() { moveSelected(1) }
    func moveSelected(_ offset: Int) {
        guard !busy, let entry = selected else { return }
        do { try store.reorder(entry, offset: offset); refresh(); footer.stringValue = "排序已保存，菜单栏同步更新" }
        catch { message("无法排序", error.localizedDescription) }
    }
    @objc func exportClick() {
        guard !busy else { return }
        let panel = NSSavePanel(); panel.title = "导出分身配置"; panel.allowedContentTypes = [.json]; panel.nameFieldStringValue = "微信分身配置.json"
        panel.message = "仅包含名称、应用标识、排序和自定义图标；不包含登录凭据、聊天数据或本机路径。"
        guard panel.runModal() == .OK, let output = panel.url else { return }
        perform("导出分身配置") { _ in
            try self.store.exportConfiguration().write(to: output, options: .atomic)
            return "配置已导出 · 不含登录凭据或聊天数据"
        }
    }
    @objc func storageClick() {
        guard !busy else { return }
        perform("计算备份容量") { _ in
            let rows = try self.store.backupInventory()
            DispatchQueue.main.async { self.presentRetention(rows) }
            return "备份容量已计算 · \(rows.count) 份"
        }
    }
    @objc func recoveryClick() {
        guard !busy else { return }
        do {
            let pending = try store.pendingTransactions()
            guard !pending.isEmpty else { message("没有待恢复的中断操作", "维护事务均已结束，无需恢复。管理器不会自动覆盖未知应用。"); return }
            let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 410, height: 28))
            for t in pending { picker.addItem(withTitle: t.entry.name + " · " + t.token.prefix(8)) }
            let a = NSAlert(); a.messageText = "恢复中断的维护操作"
            a.informativeText = "先退出对应分身。恢复会校验签名与事务记录：新应用已完成时补齐登记；旧应用已移走时恢复有效备份。\n遇到文件不一致时会停止，不覆盖未知应用。聊天数据不参与恢复。"
            a.accessoryView = picker; a.addButton(withTitle: "取消"); a.addButton(withTitle: "检查并恢复")
            guard a.runModal() == .alertSecondButtonReturn else { return }
            let transaction = pending[picker.indexOfSelectedItem]
            perform("恢复中断操作") { _ in try self.store.recover(transaction) }
        } catch { message("无法读取中断记录", error.localizedDescription + "\n请保留现有文件和备份。") }
    }
}
