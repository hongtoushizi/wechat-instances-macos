import AppKit
import Foundation
import Darwin

struct StorageItem: Equatable {
    let url: URL
    let title: String
    let bytes: Int64
    let modified: Date
}

private extension URL {
    var isDirectPath: Bool { resolvingSymlinksInPath().path == standardizedFileURL.path }
}

extension Store {
    // Unreadable references must block cleanup, including snapshots omitted from the restore picker.
    func unusedIcons() throws -> [StorageItem] {
        var references = try records().compactMap(\.icon)
        let transactions = try pendingTransactions()
        references += transactions.flatMap { [$0.entry.icon, $0.previous?.icon].compactMap { $0 } }

        func children(_ root: URL, extension suffix: String? = nil) throws -> [URL] {
            guard root.isDirectPath else { throw ManagerError("缓存索引路径异常。") }
            guard fm.fileExists(atPath: root.path) else { return [] }
            return try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).map(\.standardizedFileURL).filter {
                suffix == nil || $0.pathExtension == suffix
            }
        }

        for url in try children(registryBackups, extension: "json") {
            guard url.isDirectPath else { throw ManagerError("配置快照路径异常。") }
            references += try decodeRegistry(Data(contentsOf: url)).compactMap(\.icon)
        }
        for folder in try children(backupsRoot) where UUID(uuidString: folder.lastPathComponent) != nil {
            let url = folder.appendingPathComponent("record.json")
            guard url.isDirectPath else { throw ManagerError("应用备份记录路径异常。") }
            let backup = try JSONDecoder().decode(Backup.self, from: Data(contentsOf: url))
            guard backup.token == folder.lastPathComponent else { throw ManagerError("应用备份记录不一致。") }
            if let icon = backup.entry.icon { references.append(icon) }
        }
        let referenced = Set(references.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
        return try children(support.appendingPathComponent("Icons"), extension: "icns").compactMap { url in
            guard url.isDirectPath, UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil,
                  !referenced.contains(url.path) else { return nil }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            guard values.isRegularFile == true, let date = values.contentModificationDate else { return nil }
            return StorageItem(url: url, title: "未引用的图标 · " + url.lastPathComponent, bytes: Int64(values.fileSize ?? 0), modified: date)
        }.sorted { $0.modified > $1.modified }
    }

    func trashUnusedIcon(_ item: StorageItem) throws {
        try withLock {
            guard try unusedIcons().contains(item) else { throw ManagerError("图标状态或引用已改变，请重新检查。") }
            try fm.trashItem(at: item.url, resultingItemURL: nil)
        }
    }
}

extension ManagerUpdater {
    func removableManagerBackups() throws -> [StorageItem] {
        guard root.isDirectPath else { throw ManagerError("管理器备份路径异常。") }
        guard fm.fileExists(atPath: root.path) else { return [] }
        let outcome = try lastOutcome()
        var completed: [StorageItem] = []
        for folder in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).map(\.standardizedFileURL) {
            guard folder.isDirectPath, UUID(uuidString: folder.lastPathComponent) != nil,
                  try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { continue }
            let names = try fm.contentsOfDirectory(atPath: folder.path)
            guard !names.contains("ticket.json"), names.contains("ready"), names.contains("Previous.app") else { continue }
            let previous = folder.appendingPathComponent("Previous.app")
            let ready = folder.appendingPathComponent("ready")
            guard previous.isDirectPath, ready.isDirectPath,
                  plist(previous)["CFBundleIdentifier"] as? String == "local.yuan.WeChatInstances",
                  let date = try ready.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { continue }
            completed.append(StorageItem(url: previous, title: "管理器 " + appVersion(previous), bytes: 0, modified: date))
        }
        completed.sort { $0.modified == $1.modified ? $0.url.path < $1.url.path : $0.modified > $1.modified }
        return completed.dropFirst().filter { item in
            let token = item.url.deletingLastPathComponent().lastPathComponent
            return !(outcome?.detail.contains(token) ?? false) &&
                !NSWorkspace.shared.runningApplications.contains { $0.bundleURL?.standardizedFileURL.path == item.url.path }
        }
    }

    func trashManagerBackup(_ item: StorageItem) throws {
        let lock = open(root.appendingPathComponent("update.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard lock >= 0 else { throw ManagerError("无法打开管理器升级锁。") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw ManagerError("管理器正在升级，请稍后重试。") }
        guard try removableManagerBackups().contains(item) else { throw ManagerError("备份状态已改变，请重新检查。") }
        try fm.trashItem(at: item.url, resultingItemURL: nil)
    }
}

extension Controller {
    @objc func localStorageClick() {
        guard !busy else { return }
        let updater = ManagerUpdater()
        var warnings: [String] = []
        var choices: [(StorageItem, Bool)] = []
        do { choices += try updater.removableManagerBackups().map { ($0, false) } }
        catch { warnings.append("无法核对管理器旧版：" + error.localizedDescription) }
        do { choices += try store.withLock { try store.unusedIcons() }.map { ($0, true) } }
        catch { warnings.append("无法确认图标引用，本次保留图标：" + error.localizedDescription) }
        let hint = (["保留最近一份管理器旧版及升级记录引用的备份。仅列出可移到废纸篓的项目。"] + warnings).joined(separator: "\n\n")
        let alert = NSAlert()
        alert.messageText = choices.isEmpty ? "没有可清理的管理器旧版或图标" : "管理器旧版与图标缓存"
        alert.informativeText = hint
        alert.addButton(withTitle: "关闭")
        if !choices.isEmpty {
            alert.addButton(withTitle: "移除所选…")
            let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 470, height: 30))
            for (item, isIcon) in choices {
                picker.addItem(withTitle: item.title + (isIcon ? " · " + readableBytes(item.bytes) : " · " + displayDate(item.modified)))
            }
            alert.accessoryView = picker
            alert.addButton(withTitle: "打开管理器备份文件夹")
            let response = alert.runModal()
            if response == .alertThirdButtonReturn { managerBackupsClick(); return }
            guard response == .alertSecondButtonReturn else { return }
            let (item, isIcon) = choices[picker.indexOfSelectedItem]
            guard confirm("移到废纸篓？", item.title, button: "移到废纸篓") else { return }
            perform("清理管理器存储") { _ in
                if isIcon { try self.store.trashUnusedIcon(item) }
                else { try updater.trashManagerBackup(item) }
                return "已移到废纸篓 · " + item.title
            }
        } else {
            alert.addButton(withTitle: "打开管理器备份文件夹")
            if alert.runModal() == .alertSecondButtonReturn { managerBackupsClick() }
        }
    }

    @objc func firstUseGuideClick() {
        guard !busy else { return }
        message("使用引导", """
        1. 准备本机官方微信。点击“新建分身”，或从“管理”导入已有分身。
        2. 点击“启动”，在微信窗口登录。管理器显示的是进程状态，以及应用路径和签名检查结果。账号状态请在微信窗口确认。
        3. 改名称和图标用“名称与图标”，它会保留当前微信版本。从官方微信重建用“更新 / 修复”。两项操作都要先退出对应分身。
        4. 在“备份与回退”可恢复应用和外观。聊天数据由微信管理。
        """)
    }
}
