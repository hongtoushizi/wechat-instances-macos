import Foundation

struct BackupInventory {
    var backup: Backup
    var bytes: Int64
    var suggested: Bool
}
func suggestedBackupTokens(_ backups: [Backup]) -> Set<String> {
    var result = Set<String>()
    let groups = Dictionary(grouping: backups, by: { $0.entry.id })
    for items in groups.values {
        let sorted = items.sorted { $0.date > $1.date }
        let protected = Set(sorted.prefix(2).map { $0.token })
        var versions = Set<String>()
        for backup in sorted {
            let version = backup.version + "|" + backup.build
            let duplicate = !versions.insert(version).inserted
            if duplicate && !protected.contains(backup.token) { result.insert(backup.token) }
        }
    }
    return result
}
extension Store {
    func backupInventory() throws -> [BackupInventory] {
        let backups = try allBackups(); let recommended = suggestedBackupTokens(backups)
        return try backups.map { b in
            let folder = try backupURL(b).deletingLastPathComponent()
            return BackupInventory(backup: b, bytes: try diskBytes(folder), suggested: recommended.contains(b.token))
        }.sorted {
            if $0.backup.entry.name != $1.backup.entry.name { return $0.backup.entry.name.localizedStandardCompare($1.backup.entry.name) == .orderedAscending }
            if $0.backup.version != $1.backup.version { return $0.backup.version.compare($1.backup.version, options: .numeric) == .orderedDescending }
            return $0.backup.date > $1.backup.date
        }
    }
    func trashSelectedBackups(_ backups: [Backup], testTrash: URL? = nil) -> [BatchResult] {
        var seen = Set<String>()
        return backups.map { b in
            guard seen.insert(b.token).inserted else { return BatchResult(name: b.entry.name, status: "跳过", detail: "重复选择同一备份") }
            do { try trashBackup(b, testTrash: testTrash); return BatchResult(name: b.entry.name, status: "成功", detail: "\(b.version) 已移到废纸篓") }
            catch { record("移除应用备份", status: "失败", detail: error.localizedDescription); return BatchResult(name: b.entry.name, status: "失败", detail: error.localizedDescription) }
        }
    }
}
