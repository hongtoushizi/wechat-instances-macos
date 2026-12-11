import AppKit
import Foundation

struct RegistrySnapshot {
    var token: String
    var date: Date
    var entries: [Instance]
}
extension Store {
    var registryBackups: URL { support.appendingPathComponent("RegistryBackups") }
    func decodeRegistry(_ data: Data) throws -> [Instance] {
        guard data.count <= 8 * 1024 * 1024 else { throw ManagerError("管理配置超过大小限制，请先保留文件并检查。") }
        let entries = try JSONDecoder().decode([Instance].self, from: data)
        guard entries.count <= 1000 else { throw ManagerError("管理配置条目过多。") }
        var ids = Set<String>(); var paths = Set<String>()
        for entry in entries {
            _ = try validName(entry.name)
            guard entry.id != "com.tencent.xinWeChat", entry.id != "local.yuan.WeChatInstances",
                  entry.id.range(of: "^[A-Za-z0-9]+(?:[.-][A-Za-z0-9]+)+$", options: .regularExpression) != nil,
                  entry.path.hasPrefix("/"), entry.path.count <= 4096, URL(fileURLWithPath: entry.path).pathExtension == "app",
                  entry.path != source.path, ids.insert(entry.id).inserted, paths.insert(entry.path).inserted else {
                throw ManagerError("管理配置有重复条目或不安全的标识、路径。请通过管理菜单恢复配置快照。")
            }
        }
        return entries
    }
    func registrySnapshotURL(_ token: String) throws -> URL {
        guard UUID(uuidString: token) != nil else { throw ManagerError("配置快照标识无效。") }
        return registryBackups.appendingPathComponent("registry-" + token + ".json")
    }
    func preserveRegistry(_ data: Data) throws {
        _ = try decodeRegistry(data)
        try fm.createDirectory(at: registryBackups, withIntermediateDirectories: true)
        // The payload is small; compare only the newest valid snapshot to avoid duplicate files.
        if let latest = try listRegistrySnapshots().first,
           let previous = try? Data(contentsOf: registrySnapshotURL(latest.token)), previous == data { return }
        let output = try registrySnapshotURL(UUID().uuidString)
        try data.write(to: output, options: [.atomic])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
    }
    func ensureRegistrySnapshot() throws {
        try withLock {
            guard fm.fileExists(atPath: registry.path) else { return }
            try preserveRegistry(Data(contentsOf: registry))
        }
    }
    func listRegistrySnapshots() throws -> [RegistrySnapshot] {
        guard fm.fileExists(atPath: registryBackups.path) else { return [] }
        return try fm.contentsOfDirectory(at: registryBackups, includingPropertiesForKeys: [.creationDateKey, .isSymbolicLinkKey]).compactMap { url in
            guard url.lastPathComponent.hasPrefix("registry-"), url.pathExtension == "json",
                  (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { return nil }
            let token = String(url.deletingPathExtension().lastPathComponent.dropFirst(9))
            guard UUID(uuidString: token) != nil, let data = try? Data(contentsOf: url), let entries = try? decodeRegistry(data) else { return nil }
            let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return RegistrySnapshot(token: token, date: date, entries: entries)
        }.sorted { $0.date > $1.date }
    }
    func restoreRegistry(_ snapshot: RegistrySnapshot) throws {
        try withLock {
            guard (try pendingTransactions()).isEmpty else { throw ManagerError("存在未完成的应用维护，请先恢复中断操作，再恢复管理配置。") }
            let url = try registrySnapshotURL(snapshot.token)
            guard url.resolvingSymlinksInPath().path == url.path else { throw ManagerError("配置快照路径异常。") }
            let data = try Data(contentsOf: url)
            let entries = try decodeRegistry(data)
            guard entries == snapshot.entries else { throw ManagerError("快照内容已变化，请重新选择。") }
            if fm.fileExists(atPath: registry.path) {
                let before = registryBackups.appendingPathComponent("BeforeRestore-" + UUID().uuidString + ".json")
                try Data(contentsOf: registry).write(to: before, options: .atomic)
            }
            try data.write(to: registry, options: .atomic)
            record("恢复管理配置", status: "成功", detail: "恢复 \(entries.count) 个登记；恢复前文件已保留，微信应用及聊天数据未改动")
        }
    }
}
extension Controller {
    @objc func registryRecoveryClick() {
        guard !busy else { return }
        do {
            let snapshots = try store.listRegistrySnapshots()
            guard !snapshots.isEmpty else { message("暂无可用配置快照", "快照会在修改管理配置前自动保留。若已有导出的配置文件，可通过“导入配置”恢复登记。"); return }
            let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 460, height: 28))
            for snapshot in snapshots {
                let names = snapshot.entries.prefix(3).map { $0.name }.joined(separator: "、")
                picker.addItem(withTitle: "\(displayDate(snapshot.date)) · \(snapshot.entries.count) 个 · \(names)")
            }
            let alert = NSAlert(); alert.messageText = "恢复管理配置快照"
            alert.informativeText = "只恢复分身登记、名称、顺序和图标路径，不恢复或删除应用与聊天数据。恢复前的当前配置会单独保存。\n快照之后新登记的分身会从列表中消失，应用文件仍在，可以再次导入。"
            alert.accessoryView = picker; alert.addButton(withTitle: "取消"); alert.addButton(withTitle: "预览恢复…")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
            let snapshot = snapshots[picker.indexOfSelectedItem]
            let names = snapshot.entries.map { $0.name }.joined(separator: "\n")
            guard confirm("恢复这份管理配置？", names + "\n\n恢复前配置会保留；微信进程和聊天数据不受此操作影响。", button: "恢复登记") else { return }
            perform("恢复管理配置") { _ in try self.store.restoreRegistry(snapshot); return "管理配置已恢复 · 微信应用及聊天数据未改动" }
        } catch { message("无法恢复管理配置", error.localizedDescription) }
    }
    @objc func upgradeResultClick() {
        do {
            guard let result = try ManagerUpdater().lastOutcome() else { message("暂无管理器升级记录", "后续通过本地升级流程更新时，会保留结果与旧版位置。"); return }
            message("管理器升级：\(result.status)", "\(displayDate(result.date))\n\(result.fromVersion) → \(result.toVersion)\n\n\(result.detail)")
        } catch { message("无法读取升级结果", error.localizedDescription + "\n可通过“查看管理器旧版备份”核对保留文件。") }
    }
}
