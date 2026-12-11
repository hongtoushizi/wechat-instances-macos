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
        let report = recoveryReportWindow ?? RecoveryReportWindow(manager: self)
        recoveryReportWindow = report
        report.show()
    }
}
