import AppKit
import Foundation
import Darwin

struct StorageItem: Equatable {
    let url: URL
    let title: String
    let bytes: Int64
    let modified: Date
    let fileIdentity: NSNumber?
}

struct StorageInventoryItem {
    let item: StorageItem
    let allocatedBytes: Int64?
    let protectionReason: String?
}

private extension URL {
    var isDirectPath: Bool { resolvingSymlinksInPath().path == standardizedFileURL.path }
}

extension Store {
    // Unreadable references must block cleanup, including snapshots omitted from the restore picker.
    func iconInventory() throws -> [StorageInventoryItem] {
        var references: [String: String] = [:]
        func protect(_ path: String?, because reason: String) {
            guard let path else { return }
            let key = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            if references[key] == nil { references[key] = reason }
        }
        for instance in try records() { protect(instance.icon, because: "当前分身配置仍在使用") }
        for transaction in try pendingTransactions() {
            protect(transaction.entry.icon, because: "未完成的维护事务仍在使用")
            protect(transaction.previous?.icon, because: "未完成的维护事务仍在使用")
        }

        func children(_ root: URL, extension suffix: String? = nil) throws -> [URL] {
            guard root.isDirectPath else { throw ManagerError("缓存索引路径异常。") }
            guard fm.fileExists(atPath: root.path) else { return [] }
            return try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).map(\.standardizedFileURL).filter {
                suffix == nil || $0.pathExtension == suffix
            }
        }

        for url in try children(registryBackups, extension: "json") {
            guard url.isDirectPath else { throw ManagerError("配置快照路径异常。") }
            for instance in try decodeRegistry(Data(contentsOf: url)) {
                protect(instance.icon, because: "管理配置快照仍在使用")
            }
        }
        for folder in try children(backupsRoot) where UUID(uuidString: folder.lastPathComponent) != nil {
            let url = folder.appendingPathComponent("record.json")
            guard url.isDirectPath else { throw ManagerError("应用备份记录路径异常。") }
            let backup = try JSONDecoder().decode(Backup.self, from: Data(contentsOf: url))
            guard backup.token == folder.lastPathComponent else { throw ManagerError("应用备份记录不一致。") }
            protect(backup.entry.icon, because: "分身应用备份仍在使用")
        }
        return try children(support.appendingPathComponent("Icons"), extension: "icns").compactMap { url -> StorageInventoryItem? in
            guard url.isDirectPath, UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil else { return nil }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .totalFileAllocatedSizeKey, .contentModificationDateKey])
            guard values.isRegularFile == true, let date = values.contentModificationDate else { return nil }
            let identity = try fm.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber
            let item = StorageItem(url: url, title: "图标 · " + url.lastPathComponent, bytes: Int64(values.fileSize ?? 0), modified: date, fileIdentity: identity)
            return StorageInventoryItem(item: item, allocatedBytes: values.totalFileAllocatedSize.map(Int64.init), protectionReason: references[url.path])
        }.sorted { $0.item.modified > $1.item.modified }
    }

    func unusedIcons() throws -> [StorageItem] {
        try iconInventory().filter { $0.protectionReason == nil }.map(\.item)
    }

    func trashUnusedIcon(_ item: StorageItem) throws {
        try withLock {
            guard try unusedIcons().contains(item) else { throw ManagerError("图标状态或引用已改变，请重新检查。") }
            try fm.trashItem(at: item.url, resultingItemURL: nil)
        }
    }
}

extension ManagerUpdater {
    func managerBackupInventory() throws -> [StorageInventoryItem] {
        try managerBackupInventory(measureCapacity: true)
    }

    func removableManagerBackups() throws -> [StorageItem] {
        try managerBackupInventory(measureCapacity: false).filter { $0.protectionReason == nil }.map(\.item)
    }

    private func managerBackupInventory(measureCapacity: Bool) throws -> [StorageInventoryItem] {
        guard root.isDirectPath else { throw ManagerError("管理器备份路径异常。") }
        guard fm.fileExists(atPath: root.path) else { return [] }
        let outcome = try lastOutcome()
        let runningPaths = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.standardizedFileURL.path })
        var items: [(item: StorageItem, complete: Bool)] = []
        for folder in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).map(\.standardizedFileURL) {
            guard folder.isDirectPath, UUID(uuidString: folder.lastPathComponent) != nil,
                  try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { continue }
            let names = try fm.contentsOfDirectory(atPath: folder.path)
            guard names.contains("Previous.app") else { continue }
            let previous = folder.appendingPathComponent("Previous.app")
            let ready = folder.appendingPathComponent("ready")
            guard previous.isDirectPath, plist(previous)["CFBundleIdentifier"] as? String == "local.yuan.WeChatInstances" else { continue }
            let attributes = try fm.attributesOfItem(atPath: previous.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { continue }
            let readyDate: Date?
            if names.contains("ready"), ready.isDirectPath {
                let marker = try ready.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
                readyDate = marker.isRegularFile == true ? marker.contentModificationDate : nil
            } else {
                readyDate = nil
            }
            let complete = !names.contains("ticket.json") && readyDate != nil
            let date = readyDate ?? (attributes[.modificationDate] as? Date ?? .distantPast)
            let item = StorageItem(url: previous, title: "管理器 " + appVersion(previous), bytes: 0, modified: date, fileIdentity: attributes[.systemFileNumber] as? NSNumber)
            items.append((item, complete))
        }
        items.sort { $0.item.modified == $1.item.modified ? $0.item.url.path < $1.item.url.path : $0.item.modified > $1.item.modified }
        let latestComplete = items.first { $0.complete }?.item.url
        return items.map { item, complete in
            let token = item.url.deletingLastPathComponent().lastPathComponent
            let protection: String?
            if !complete { protection = "升级尚未确认完成" }
            else if item.url == latestComplete { protection = "最近一次已完成升级的备份" }
            else if outcome?.detail.contains(token) == true { protection = "最近的升级记录仍引用此备份" }
            else if runningPaths.contains(item.url.path) { protection = "此备份正在运行" }
            else { protection = nil }
            let allocated = measureCapacity ? try? allocatedDiskBytes(item.url) : nil
            return StorageInventoryItem(item: item, allocatedBytes: allocated, protectionReason: protection)
        }
    }

    func trashManagerBackup(_ item: StorageItem) throws {
        guard root.isDirectPath else { throw ManagerError("管理器备份路径异常。") }
        let lock = open(root.appendingPathComponent("update.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard lock >= 0 else { throw ManagerError("无法打开管理器升级锁。") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw ManagerError("管理器正在升级，请稍后重试。") }
        guard try removableManagerBackups().contains(item) else { throw ManagerError("备份状态已改变，请重新检查。") }
        try fm.trashItem(at: item.url, resultingItemURL: nil)
    }
}

extension Controller {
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
