import AppKit
import Foundation

struct Transaction: Codable, Equatable {
    var token: String
    var entry: Instance
    var previous: Instance?
    var stage: String
    var codeHash: String
}

struct MaintenanceJournalRow {
    let filename: String
    let transaction: Transaction?
    var issue: String?
}

struct MaintenanceJournalReport {
    let rows: [MaintenanceJournalRow]
    let directoryIssue: String?

    var canRecover: Bool { directoryIssue == nil && rows.allSatisfy { $0.issue == nil } }

    func requireReadableTransactions() throws -> [Transaction] {
        if let issue = directoryIssue ?? rows.compactMap(\.issue).first {
            throw ManagerError(issue)
        }
        return rows.compactMap(\.transaction)
    }
}

private func journalDisplayName(_ url: URL) -> String {
    url.lastPathComponent.unicodeScalars.map {
        CharacterSet.controlCharacters.contains($0) ? "�" : String($0)
    }.joined()
}

private func journalPathKey(_ path: String) -> String {
    URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        .precomposedStringWithCanonicalMapping.lowercased()
}

private func journalPathsOverlap(_ lhs: String, _ rhs: String) -> Bool {
    lhs == rhs || lhs.hasPrefix(rhs + "/") || rhs.hasPrefix(lhs + "/")
}

private extension Transaction {
    var affectedJournalPaths: Set<String> {
        Set([entry.path, stage, previous?.path].compactMap { $0 }.map(journalPathKey))
    }

    var affectedJournalIdentifiers: Set<String> {
        Set([entry.id, previous?.id].compactMap { $0 }.map { $0.lowercased() })
    }
}

enum MaintenanceJournalNotice: Equatable {
    case pending(Int)
    case unreadable

    var text: String {
        switch self {
        case .pending(let count):
            return "有 \(count) 项中断操作待恢复。"
        case .unreadable:
            return "无法读取中断记录。请保留相关应用和备份，在「管理 → 恢复中断操作」查看详情。"
        }
    }
}

struct ExportedProfile: Codable {
    var name: String
    var identifier: String
    var order: Int
    var iconBase64: String?
}
struct ExportedConfiguration: Codable {
    var formatVersion: Int
    var application: String
    var profiles: [ExportedProfile]
}
func readableBytes(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
func allocatedDiskBytes(_ url: URL) throws -> Int64 {
    let output = try requireCommand("/usr/bin/du", ["-sk", url.path], timeout: 30)
    guard let first = output.split(whereSeparator: { $0.isWhitespace }).first, let blocks = Int64(first), blocks >= 0, blocks < Int64.max / 2048 else { throw ManagerError("无法估算项目磁盘占用。") }
    return blocks * 1024
}

extension Store {
    var transactionsRoot: URL { support.appendingPathComponent("Transactions") }
    func diskBytes(_ directory: URL) throws -> Int64 { try allocatedDiskBytes(directory) }
    func copySpaceRequired(for app: URL) throws -> Int64 {
        let size = try diskBytes(app)
        return size + size / 4 + 256 * 1024 * 1024
    }
    func availableSpace(at parent: URL) throws -> Int64 {
        let free: Int64
        if let override = spaceOverride { free = override }
        else { free = ((try fm.attributesOfFileSystem(forPath: parent.path)[.systemFreeSize]) as? NSNumber)?.int64Value ?? 0 }
        return free
    }
    func checkSpace(copying app: URL, to parent: URL) throws {
        let required = try copySpaceRequired(for: app)
        let free = try availableSpace(at: parent)
        guard free >= required else { throw ManagerError("磁盘空间不足：预计需至少 \(readableBytes(required))，当前可用 \(readableBytes(free))。\n未开始复制或替换。请腾出空间，或在“备份管理”确认清理不需要的应用备份后再试。") }
    }
    func reorder(_ entry: Instance, offset: Int) throws {
        try withLock {
            var entries = try records()
            guard let from = entries.firstIndex(where: { $0.id == entry.id && $0.path == entry.path }) else { throw ManagerError("请先纳入管理再排序。") }
            let to = from + offset
            guard entries.indices.contains(to) else { return }
            entries.swapAt(from, to); try save(entries)
        }
    }
    func exportConfiguration() throws -> Data {
        let profiles = try records().enumerated().map { index, entry -> ExportedProfile in
            var icon: String?
            if let path = entry.icon {
                let u = URL(fileURLWithPath: path)
                guard u.deletingLastPathComponent().standardizedFileURL == support.appendingPathComponent("Icons").standardizedFileURL,
                      u.resolvingSymlinksInPath().path == u.path else { throw ManagerError("自定义图标路径异常，无法导出。") }
                let data = try Data(contentsOf: u)
                guard data.count <= 8 * 1024 * 1024 else { throw ManagerError("图标过大，请选择较小图标后导出。") }
                icon = data.base64EncodedString()
            }
            return ExportedProfile(name: entry.name, identifier: entry.id, order: index, iconBase64: icon)
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(ExportedConfiguration(formatVersion: 1, application: "微信分身管理器", profiles: profiles))
    }
    func allBackups() throws -> [Backup] {
        try records().flatMap { try listBackups(for: $0) }.sorted { $0.date > $1.date }
    }
    func trashBackup(_ backup: Backup, testTrash: URL? = nil) throws {
        try withLock {
            guard (try records()).contains(where: { $0.id == backup.entry.id && $0.path == backup.entry.path }),
                  (try pendingTransactions()).isEmpty else { throw ManagerError("请先处理未完成的维护事务，再清理备份。") }
            let app = try backupURL(backup)
            let folder = app.deletingLastPathComponent()
            let stored = try JSONDecoder().decode(Backup.self, from: Data(contentsOf: folder.appendingPathComponent("record.json")))
            guard stored.token == backup.token, stored.entry.id == backup.entry.id else { throw ManagerError("备份登记不一致，未移动文件。") }
            if let testTrash {
                guard importRoot.path.hasPrefix(fm.temporaryDirectory.path), testTrash.path.hasPrefix(importRoot.path + "/") else { throw ManagerError("测试路径无效。") }
                try fm.createDirectory(at: testTrash, withIntermediateDirectories: true)
                try fm.moveItem(at: folder, to: testTrash.appendingPathComponent(backup.token))
            } else { _ = try fm.trashItem(at: folder, resultingItemURL: nil) }
            record("移除应用备份", status: "成功", detail: "\(backup.entry.name) · \(backup.version) · 已移到废纸篓")
        }
    }
    func codeHash(_ app: URL) throws -> String {
        let output = try requireCommand("/usr/bin/codesign", ["-dvvv", app.path])
        guard let line = output.split(separator: "\n").first(where: { $0.hasPrefix("CDHash=") }) else { throw ManagerError("无法读取应用签名摘要。") }
        return String(line.dropFirst(7))
    }
    func transactionURL(_ token: String) throws -> URL {
        guard UUID(uuidString: token) != nil else { throw ManagerError("中断事务标识无效。") }
        return transactionsRoot.appendingPathComponent(token + ".json")
    }
    func maintenanceJournalNotice() -> MaintenanceJournalNotice? {
        do {
            let pending = try pendingTransactions()
            return pending.isEmpty ? nil : .pending(pending.count)
        } catch {
            return .unreadable
        }
    }

    func pendingTransactions() throws -> [Transaction] {
        try scanMaintenanceJournal().requireReadableTransactions()
    }

    func scanMaintenanceJournal() -> MaintenanceJournalReport {
        let urls: [URL]
        do { urls = try journalFiles() }
        catch { return MaintenanceJournalReport(rows: [], directoryIssue: error.localizedDescription) }

        var rows = urls.map { url in
            let filename = journalDisplayName(url)
            do { return MaintenanceJournalRow(filename: filename, transaction: try readTransaction(url), issue: nil) }
            catch { return MaintenanceJournalRow(filename: filename, transaction: nil, issue: error.localizedDescription) }
        }
        var identityOwners: [String: Int] = [:]
        var pathOwners: [String: Int] = [:]
        func markConflict(_ first: Int, _ second: Int) {
            guard first != second else { return }
            for (index, other) in [(first, second), (second, first)] where rows[index].issue == nil {
                rows[index].issue = "中断记录「\(rows[index].filename)」与「\(rows[other].filename)」影响同一分身或重叠路径，请保留现场。"
            }
        }
        for index in rows.indices {
            guard let transaction = rows[index].transaction else { continue }
            for id in transaction.affectedJournalIdentifiers.sorted() {
                if let existing = identityOwners[id] { markConflict(index, existing) }
                else { identityOwners[id] = index }
            }
            for path in transaction.affectedJournalPaths.sorted() {
                if let existing = pathOwners[path] { markConflict(index, existing) }
                else { pathOwners[path] = index }
            }
        }
        for path in pathOwners.keys.sorted() {
            guard let index = pathOwners[path] else { continue }
            var ancestor = path
            while ancestor != "/" && !ancestor.isEmpty {
                ancestor = (ancestor as NSString).deletingLastPathComponent
                if let existing = pathOwners[ancestor] { markConflict(index, existing) }
            }
        }
        return MaintenanceJournalReport(rows: rows, directoryIssue: nil)
    }

    func requireNoPendingMaintenance(for entry: Instance) throws {
        let path = journalPathKey(entry.path)
        let id = entry.id.lowercased()
        let pending = try pendingTransactions()
        guard !pending.contains(where: { transaction in
            transaction.affectedJournalIdentifiers.contains(id) ||
                transaction.affectedJournalPaths.contains { journalPathsOverlap(path, $0) }
        }) else {
            throw ManagerError("该分身有未完成的维护，请先检查中断记录。")
        }
    }

    private func journalFiles() throws -> [URL] {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try fm.attributesOfItem(atPath: transactionsRoot.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return [] }
        catch { throw ManagerError("无法检查中断记录目录。\n" + error.localizedDescription) }

        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw ManagerError("中断记录目录不是普通文件夹。")
        }
        let urls: [URL]
        do { urls = try fm.contentsOfDirectory(at: transactionsRoot, includingPropertiesForKeys: nil) }
        catch { throw ManagerError("无法读取中断记录目录。\n" + error.localizedDescription) }

        return urls.filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func readTransaction(_ url: URL) throws -> Transaction {
        let name = journalDisplayName(url)
        let attributes: [FileAttributeKey: Any]
        do { attributes = try fm.attributesOfItem(atPath: url.path) }
        catch { throw ManagerError("无法读取中断记录「\(name)」。\n" + error.localizedDescription) }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              size.uint64Value <= 1024 * 1024 else {
            throw ManagerError("中断记录「\(name)」的文件类型或大小异常。")
        }

        let item: Transaction
        do { item = try JSONDecoder().decode(Transaction.self, from: Data(contentsOf: url)) }
        catch { throw ManagerError("无法读取中断记录「\(name)」，文件可能损坏。\n" + error.localizedDescription) }

        guard UUID(uuidString: item.token) != nil,
              item.token + ".json" == url.lastPathComponent else {
            throw ManagerError("中断记录「\(name)」与事务标识不匹配。")
        }
        return item
    }

    func recover(_ transaction: Transaction) throws -> String {
        try withLock {
            let pending = try pendingTransactions()
            guard pending.contains(transaction) else { throw ManagerError("事务信息已变化，请重新检查。") }
            let entry = transaction.entry
            try validate(entry, allowIdentityDrift: true)
            guard running(entry.path).isEmpty else { throw ManagerError("请先退出“\(entry.name)”再恢复中断操作。") }
            let file = try transactionURL(transaction.token)
            guard try readTransaction(file) == transaction else { throw ManagerError("事务信息已变化，请重新检查。") }
            let target = URL(fileURLWithPath: entry.path)
            let stage = URL(fileURLWithPath: transaction.stage)
            let stageName = stage.deletingPathExtension().lastPathComponent
            guard stage.deletingLastPathComponent() == target.deletingLastPathComponent(), stage.pathExtension == "app",
                  stageName.hasPrefix(".wechat-stage-"), UUID(uuidString: String(stageName.dropFirst(14))) != nil,
                  stage.resolvingSymlinksInPath().path == stage.path else { throw ManagerError("临时应用路径异常，请保留现场。") }
            let backupFolder = backupsRoot.appendingPathComponent(transaction.token)
            let backupApp = backupFolder.appendingPathComponent("Application.app")
            func saveEntry(_ value: Instance) throws {
                var entries = try records()
                if let i = entries.firstIndex(where: { $0.id == value.id }) { entries[i] = value } else { entries.append(value) }
                try save(entries)
            }
            var result: String
            if fm.fileExists(atPath: target.path) {
                try verify(target, id: entry.id)
                if try codeHash(target) == transaction.codeHash {
                    try saveEntry(entry); result = "已确认新应用有效，完成登记"
                } else if !fm.fileExists(atPath: backupApp.path), let previous = transaction.previous {
                    try verify(target, id: previous.id)
                    try saveEntry(previous); result = "原应用仍完整，已取消未完成的替换"
                } else { throw ManagerError("当前应用与中断事务不一致，未覆盖。请查看备份文件夹并保留当前文件。") }
            } else if fm.fileExists(atPath: backupApp.path), let previous = transaction.previous {
                let backup = try JSONDecoder().decode(Backup.self, from: Data(contentsOf: backupFolder.appendingPathComponent("record.json")))
                guard backup.token == transaction.token, backup.entry == previous else { throw ManagerError("备份与事务不匹配。") }
                _ = try backupURL(backup); try verify(backupApp, id: previous.id)
                try fm.moveItem(at: backupApp, to: target)
                try saveEntry(previous); result = "旧应用已恢复，可重新维护"
            } else {
                try verify(stage, id: entry.id)
                guard try codeHash(stage) == transaction.codeHash else { throw ManagerError("临时应用签名摘要不符，未替换任何文件。") }
                try fm.moveItem(at: stage, to: target)
                try saveEntry(entry); result = "已完成首次创建的登记"
            }
            // Remove only the verified transaction's own temporary application.
            if fm.fileExists(atPath: stage.path) {
                try verify(stage, id: entry.id)
                guard try codeHash(stage) == transaction.codeHash else { throw ManagerError("应用已恢复，但临时应用有变化，已保留文件和事务供核对。") }
                try fm.removeItem(at: stage)
            }
            try fm.removeItem(at: file)
            if fm.fileExists(atPath: backupFolder.path) && !fm.fileExists(atPath: backupApp.path) { try? fm.removeItem(at: backupFolder) }
            record("恢复中断操作", status: "成功", detail: "\(entry.name) · \(result)")
            return result
        }
    }
}
