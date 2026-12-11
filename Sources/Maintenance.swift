import AppKit
import Foundation

struct Health {
    var code: String
    var title: String
    var detail: String
    var checked: Date
    var needsUpdate: Bool
    var canLaunch: Bool { code == "healthy" }
}
struct Backup: Codable {
    var token: String
    var entry: Instance
    var version: String
    var build: String
    var date: Date
}
struct OperationRecord: Codable {
    var date: Date
    var action: String
    var status: String
    var detail: String
}
func displayDate(_ date: Date) -> String {
    let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss"; return f.string(from: date)
}
struct MaintenanceVersion {
    let version: String?
    let build: String?

    init(_ app: URL) {
        let info = plist(app)
        version = info["CFBundleShortVersionString"] as? String
        build = info["CFBundleVersion"] as? String
    }

    var label: String {
        guard let version else { return "未知" }
        if let build { return "\(version)（构建 \(build)）" }
        return version
    }

    func compare(to other: Self) -> ComparisonResult? {
        guard let version, let otherVersion = other.version else { return nil }
        let order = version.compare(otherVersion, options: .numeric)
        if order != .orderedSame { return order }
        guard let build, let otherBuild = other.build else { return nil }
        return build.compare(otherBuild, options: .numeric)
    }
}

func requiresUpdate(installed: URL, source: URL) -> Bool {
    MaintenanceVersion(installed).compare(to: MaintenanceVersion(source)) == .orderedAscending
}
private let logQueue = DispatchQueue(label: "local.yuan.wechat.operation-log")
extension Store {
    var backupsRoot: URL { support.appendingPathComponent("Backups") }
    var logURL: URL { support.appendingPathComponent("operations.jsonl") }
    func record(_ action: String, status: String, detail: String) {
        logQueue.sync {
            do {
                let safe = detail.replacingOccurrences(of: fm.homeDirectoryForCurrentUser.path, with: "~")
                let item = OperationRecord(date: Date(), action: action, status: status, detail: String(safe.prefix(4000)))
                var data = try JSONEncoder().encode(item); data.append(10)
                if let size = (try? fm.attributesOfItem(atPath: logURL.path)[.size]) as? NSNumber, size.intValue > 2_000_000 {
                    let rotated = support.appendingPathComponent("operations.previous.jsonl")
                    if fm.fileExists(atPath: rotated.path) { try fm.removeItem(at: rotated) }
                    try fm.moveItem(at: logURL, to: rotated)
                }
                if !fm.fileExists(atPath: logURL.path) { fm.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
                let file = try FileHandle(forWritingTo: logURL); defer { try? file.close() }
                try file.seekToEnd(); try file.write(contentsOf: data)
            } catch { fputs("操作记录写入失败：\(error.localizedDescription)\n", stderr) }
        }
    }
    func recentRecords() -> [OperationRecord] {
        logQueue.sync {
            let files = [support.appendingPathComponent("operations.previous.jsonl"), logURL]
            return files.flatMap { url -> [OperationRecord] in
                guard let data = try? Data(contentsOf: url) else { return [] }
                return data.split(separator: 10).compactMap { try? JSONDecoder().decode(OperationRecord.self, from: Data($0)) }
            }.suffix(100).map { $0 }
        }
    }
    func health(_ entry: Instance) -> Health {
        func result(_ code: String, _ title: String, _ detail: String, update: Bool = false) -> Health {
            Health(code: code, title: title, detail: detail, checked: Date(), needsUpdate: update)
        }
        do { try validate(entry, allowIdentityDrift: true) }
        catch { return result("unsafe", "路径异常", "已阻止启动与覆盖。\(error.localizedDescription)") }
        let url = URL(fileURLWithPath: entry.path)
        guard fm.fileExists(atPath: entry.path) else { return result("missing", "应用已移除", "管理记录和聊天数据仍保留。点击“更新 / 修复”恢复应用。") }
        guard plist(url)["CFBundleIdentifier"] as? String == entry.id else {
            let actual = plist(url)["CFBundleIdentifier"] as? String
            return result(actual == "com.tencent.xinWeChat" && entry.managed ? "identity" : "unsafe", "应用标识异常", actual == "com.tencent.xinWeChat" ? "副本可能被官方更新覆盖。可确认恢复登记的分身身份，保留原数据目录。" : "此路径的应用与登记信息不一致，请保留应用并检查来源。")
        }
        do { try verify(url, id: entry.id) }
        catch { return result("signature", "签名需修复", "签名校验失败。请退出此分身，然后点击“更新 / 修复”。") }
        let update = requiresUpdate(installed: url, source: source)
        return result("healthy", update ? "可更新" : "检查通过", update ? "本机官方微信版本更高，可更新此分身。不会自动执行更新。" : "路径、应用标识和签名均已检查；登录与消息功能仍由微信窗口确认。", update: update)
    }
    func listBackups(for entry: Instance) throws -> [Backup] {
        guard fm.fileExists(atPath: backupsRoot.path) else { return [] }
        let folders = try fm.contentsOfDirectory(at: backupsRoot, includingPropertiesForKeys: nil)
        return folders.compactMap { folder -> Backup? in
            guard folder.resolvingSymlinksInPath().path == backupsRoot.resolvingSymlinksInPath().appendingPathComponent(folder.lastPathComponent).path,
                  let data = try? Data(contentsOf: folder.appendingPathComponent("record.json")),
                  let backup = try? JSONDecoder().decode(Backup.self, from: data), backup.token == folder.lastPathComponent,
                  backup.entry.id == entry.id, backup.entry.path == entry.path else { return nil }
            return backup
        }.sorted { $0.date > $1.date }
    }
    func backupURL(_ backup: Backup) throws -> URL {
        guard UUID(uuidString: backup.token) != nil else { throw ManagerError("备份标识无效。") }
        let folder = backupsRoot.appendingPathComponent(backup.token)
        let app = folder.appendingPathComponent("Application.app")
        guard folder.resolvingSymlinksInPath().path == backupsRoot.resolvingSymlinksInPath().appendingPathComponent(folder.lastPathComponent).path, app.resolvingSymlinksInPath().path == app.path else { throw ManagerError("备份路径异常。") }
        return app
    }
    // A backup record is durable before replacement. Registry-save failures restore the original.
    func commit(stage: URL, entry: Instance, entries: [Instance], testFailCommit: Bool = false) throws {
        try requireNoPendingMaintenance(for: entry)
        let destination = URL(fileURLWithPath: entry.path)
        let token = UUID().uuidString
        let folder = backupsRoot.appendingPathComponent(token)
        let archived = folder.appendingPathComponent("Application.app")
        let previous = (try records()).first { $0.id == entry.id } ?? (fm.fileExists(atPath: destination.path) ? entry : nil)
        let transaction = Transaction(token: token, entry: entry, previous: previous, stage: stage.path, codeHash: try codeHash(stage))
        try fm.createDirectory(at: transactionsRoot, withIntermediateDirectories: true)
        let journal = try transactionURL(token)
        try JSONEncoder().encode(transaction).write(to: journal, options: .atomic)
        var backedUp = false; var committed = false
        do {
            if fm.fileExists(atPath: destination.path) {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let backup = Backup(token: token, entry: previous ?? entry, version: appVersion(destination), build: plist(destination)["CFBundleVersion"] as? String ?? "", date: Date())
                try JSONEncoder().encode(backup).write(to: folder.appendingPathComponent("record.json"), options: .atomic)
                try fm.moveItem(at: destination, to: archived); backedUp = true
            }
            if testFailCommit { throw ManagerError("测试：模拟替换失败") }
            try fm.moveItem(at: stage, to: destination); committed = true
            try save(entries)
        } catch {
            let originalError = error
            if committed {
                do { try fm.removeItem(at: destination) }
                catch { throw ManagerError("替换失败且无法移除未完成的新应用。旧应用保留在：\(archived.path)。请勿删除备份。") }
            }
            if backedUp {
                do { try fm.moveItem(at: archived, to: destination) }
                catch { throw ManagerError("自动恢复失败。旧应用完整保留在：\(archived.path)。请在访达中核对；不要删除备份。") }
            }
            try? fm.removeItem(at: folder)
            try? fm.removeItem(at: journal)
            throw ManagerError("\(originalError.localizedDescription)\n\n\(backedUp ? "旧应用已恢复。" : "未替换原应用。")聊天数据未清理。可以查看操作记录后重试。")
        }
        try? fm.removeItem(at: journal)
        if backedUp { record("保留应用备份", status: "成功", detail: "\(entry.name) · \(folder.path)") }
    }
    func restore(_ backup: Backup, for entry: Instance, progress: (String) -> Void, testFailCommit: Bool = false, approval: MaintenanceApproval? = nil) throws {
        try withLock {
            try validate(entry)
            guard entry.managed, (try records()).contains(where: { $0.id == entry.id && $0.path == entry.path }),
                  backup.entry.id == entry.id, backup.entry.path == entry.path else { throw ManagerError("备份与登记的分身不匹配。") }
            guard running(entry.path).isEmpty else { throw ManagerError("请先正常退出“\(entry.name)”再回退。") }
            try requireNoPendingMaintenance(for: entry)
            let app = try backupURL(backup)
            try approval?.validate(store: self, source: app)
            progress("检查所选备份")
            try verify(app, id: entry.id)
            let stage = URL(fileURLWithPath: entry.path).deletingLastPathComponent().appendingPathComponent(".wechat-stage-" + UUID().uuidString + ".app")
            defer { try? fm.removeItem(at: stage) }
            progress("预检磁盘空间")
            try checkSpace(copying: app, to: stage.deletingLastPathComponent())
            progress("准备恢复应用")
            _ = try requireCommand("/usr/bin/ditto", [app.path, stage.path], timeout: 180)
            if let approval { try approval.validateCopy(store: self, stage: stage, originalID: entry.id) }
            else { try verify(stage, id: entry.id) }
            guard running(entry.path).isEmpty else { throw ManagerError("分身已被打开，请退出后重试。") }
            try validate(entry)
            var entries = try records()
            guard let i = entries.firstIndex(where: { $0.id == entry.id && $0.path == entry.path }) else { throw ManagerError("找不到分身登记。") }
            entries[i] = backup.entry
            try approval?.validateDestination(store: self)
            progress("恢复备份并保留当前应用")
            try commit(stage: stage, entry: backup.entry, entries: entries, testFailCommit: testFailCommit)
        }
    }
}
