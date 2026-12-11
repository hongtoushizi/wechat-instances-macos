import AppKit
import Foundation

/// The app folder identity catches replacement even when the displayed version stays the same.
struct MaintenanceAppStamp: Equatable {
    let inode: UInt64
    let device: UInt64
    let metadata: Data?

    init?(_ url: URL) throws {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: url.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let device = attributes[.systemNumber] as? NSNumber else {
            throw ManagerError("应用路径或文件身份异常。")
        }
        self.inode = inode.uint64Value
        self.device = device.uint64Value
        let info = url.appendingPathComponent("Contents/Info.plist")
        do { metadata = try Data(contentsOf: info) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { metadata = nil }
    }
}

struct MaintenanceApproval {
    let source: MaintenanceAppStamp
    let signature: String
    let destination: MaintenanceAppStamp?
    let entry: Instance

    init(store: Store, source: URL, entry: Instance) throws {
        guard let stamp = try MaintenanceAppStamp(source), stamp.metadata != nil else {
            throw ManagerError("找不到用于维护的完整目标应用。")
        }
        self.source = stamp
        signature = try store.codeHash(source)
        destination = try MaintenanceAppStamp(URL(fileURLWithPath: entry.path))
        self.entry = entry
    }

    func validate(store: Store, source: URL) throws {
        guard try MaintenanceAppStamp(source) == self.source,
              try store.codeHash(source) == signature else {
            throw ManagerError("目标应用自预览后已变化，请重新打开预览并确认。")
        }
        try validateDestination(store: store)
    }

    func validateDestination(store: Store) throws {
        guard try MaintenanceAppStamp(URL(fileURLWithPath: entry.path)) == destination,
              try store.records().contains(entry) else {
            throw ManagerError("当前分身或管理登记自预览后已变化，请重新打开预览并确认。")
        }
    }

    func validateCopy(store: Store, stage: URL, originalID: String) throws {
        guard try MaintenanceAppStamp(stage)?.metadata == source.metadata,
              try store.codeHash(stage) == signature else {
            throw ManagerError("复制的应用与预览时的目标不同，请重新预览。")
        }
        try store.verify(stage, id: originalID)
    }
}

extension Controller {
    func previewMaintenance(entry: Instance, source: URL, action: String, effect: String, proceed: @escaping (MaintenanceApproval) -> Void) {
        guard !busy else { return }
        guard store.running(entry.path).isEmpty else {
            message("请先退出分身", "请正常退出“\(entry.name)”后再执行“\(action)”。")
            return
        }
        let destination = URL(fileURLWithPath: entry.path)
        perform("计算维护预览", onSuccess: { (result: (summary: String, approval: MaintenanceApproval)) in
            if self.confirm("\(action)“\(entry.name)”？", result.summary, button: action) { proceed(result.approval) }
        }, describe: { $0.summary }) { progress in
            progress("估算复制所需空间")
            guard self.store.fm.fileExists(atPath: source.path) else {
                throw ManagerError("找不到用于此操作的目标应用。请检查官方微信或所选备份。")
            }
            let approval = try MaintenanceApproval(store: self.store, source: source, entry: entry)
            let exists = self.store.fm.fileExists(atPath: entry.path)
            let current = MaintenanceVersion(destination)
            let target = MaintenanceVersion(source)
            let required = try self.store.copySpaceRequired(for: source)
            let available = try self.store.availableSpace(at: destination.deletingLastPathComponent())
            guard available >= required else {
                throw ManagerError("磁盘空间不足。预计至少需要 \(readableBytes(required))，当前可用 \(readableBytes(available))。应用尚未替换，请腾出空间后再试。")
            }
            var lines = [
                "当前 \(exists ? current.label : "应用缺失") → 目标 \(target.label)",
                "预计至少需要 \(readableBytes(required))，当前可用 \(readableBytes(available))。",
                exists ? "替换前会保留当前应用备份。" : "当前应用缺失，本次不会生成替换前的应用备份。",
                effect
            ]
            if current.compare(to: target) == .orderedDescending {
                lines.append("此操作会降级微信。旧版可能无法使用较新版本写入的数据。")
            }
            try approval.validate(store: self.store, source: source)
            return (summary: lines.joined(separator: "\n\n"), approval: approval)
        }
    }
}
