import AppKit
import Foundation
import Darwin

struct ManagerUpdateTicket: Codable {
    var token: String
    var stageName: String
    var parentPID: Int32
}
final class ManagerUpdater {
    let fm = FileManager.default
    let target: URL
    let root: URL
    init(base: URL? = nil) {
        target = base?.appendingPathComponent("Installed.app") ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications/微信分身管理器.app")
        root = base?.appendingPathComponent("ManagerUpdates") ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/WeChatInstances/ManagerUpdates")
    }
    func verify(_ app: URL) throws {
        guard app.resolvingSymlinksInPath().path == app.path,
              plist(app)["CFBundleIdentifier"] as? String == "local.yuan.WeChatInstances",
              plist(app)["CFBundleExecutable"] as? String == "WeChatInstances",
              plist(app)["ManagerUpdateProtocol"] as? String == "1" else { throw ManagerError("所选应用不是支持安全升级的微信分身管理器。") }
        _ = try requireCommand("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        #if arch(arm64)
        let architectures = try requireCommand("/usr/bin/lipo", [app.appendingPathComponent("Contents/MacOS/WeChatInstances").path, "-archs"])
        guard architectures.split(whereSeparator: { $0.isWhitespace }).contains("arm64") else { throw ManagerError("候选管理器不包含本机所需的 arm64 架构，未开始升级。") }
        #endif
    }
    func prepare(_ candidate: URL, parentPID: Int32, allowEqual: Bool = false) throws -> URL {
        try verify(candidate)
        guard candidate != target else { throw ManagerError("请选择新版本应用，不能选择当前已安装的应用。") }
        if fm.fileExists(atPath: target.path) {
            guard appVersion(candidate).compare(appVersion(target), options: .numeric) == .orderedDescending || (allowEqual && appVersion(candidate) == appVersion(target)) else { throw ManagerError("候选版本不高于已安装版本，未开始升级。") }
        }
        let token = UUID().uuidString
        let folder = root.appendingPathComponent(token)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let stageName = ".manager-stage-" + token + ".app"
        let stage = target.deletingLastPathComponent().appendingPathComponent(stageName)
        do {
            _ = try requireCommand("/usr/bin/ditto", [candidate.path, stage.path], timeout: 60)
            try verify(stage)
            let ticket = ManagerUpdateTicket(token: token, stageName: stageName, parentPID: parentPID)
            let file = folder.appendingPathComponent("ticket.json")
            try JSONEncoder().encode(ticket).write(to: file, options: .atomic)
            return file
        } catch { try? fm.removeItem(at: stage); try? fm.removeItem(at: folder); throw error }
    }
    func finish(_ file: URL, waitForParent: Bool = true, launch: (URL, String) throws -> Bool) throws {
        let tokenFolder = file.deletingLastPathComponent().lastPathComponent
        let expected = root.resolvingSymlinksInPath().appendingPathComponent(tokenFolder).appendingPathComponent("ticket.json")
        guard file.lastPathComponent == "ticket.json", UUID(uuidString: tokenFolder) != nil,
              file.resolvingSymlinksInPath().path == expected.path else { throw ManagerError("管理器升级记录路径无效。") }
        let lock = open(root.appendingPathComponent("update.lock").path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard lock >= 0 else { throw ManagerError("无法取得管理器升级锁。") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw ManagerError("另一项管理器升级正在进行。") }
        defer { flock(lock, LOCK_UN) }
        let ticket = try JSONDecoder().decode(ManagerUpdateTicket.self, from: Data(contentsOf: file))
        guard UUID(uuidString: ticket.token) != nil, file.deletingLastPathComponent().lastPathComponent == ticket.token,
              ticket.stageName == ".manager-stage-" + ticket.token + ".app" else { throw ManagerError("管理器升级记录无效。") }
        let stage = target.deletingLastPathComponent().appendingPathComponent(ticket.stageName)
        try verify(stage)
        if waitForParent && ticket.parentPID > 1 {
            let until = Date().addingTimeInterval(20)
            while kill(ticket.parentPID, 0) == 0 && Date() < until { Thread.sleep(forTimeInterval: 0.1) }
            guard kill(ticket.parentPID, 0) != 0 else { throw ManagerError("管理器尚未退出，未替换应用。请结束当前操作后重试。") }
        }
        let folder = file.deletingLastPathComponent()
        let old = folder.appendingPathComponent("Previous.app")
        let previousVersion = appVersion(target)
        let requestedVersion = appVersion(stage)
        var backedUp = false; var installed = false
        do {
            if fm.fileExists(atPath: target.path) {
                guard target.resolvingSymlinksInPath().path == target.path, plist(target)["CFBundleIdentifier"] as? String == "local.yuan.WeChatInstances" else { throw ManagerError("现有管理器身份异常，未替换。") }
                try fm.moveItem(at: target, to: old); backedUp = true
            }
            try fm.moveItem(at: stage, to: target); installed = true
            try verify(target)
            guard try launch(target, ticket.token) else { throw ManagerError("新版未完成启动确认。") }
            try? fm.removeItem(at: file)
            saveOutcome(status: "成功", from: previousVersion, to: requestedVersion, detail: "新版已完成启动确认。旧管理器保留在：\(old.path)。微信分身未退出。")
        } catch {
            if installed {
                let failed = folder.appendingPathComponent("Failed.app")
                do { try fm.moveItem(at: target, to: failed) }
                catch { throw ManagerError("新版异常且无法移走。旧版保留在 \(old.path)，请勿删除备份。") }
            }
            if backedUp { try fm.moveItem(at: old, to: target) }
            let detail = "升级未完成：\(error.localizedDescription)\n\(backedUp ? "已恢复旧管理器。" : "未安装新版。")微信分身和聊天数据未更改。"
            saveOutcome(status: "失败", from: previousVersion, to: requestedVersion, detail: detail + "\n保留位置：\(folder.path)")
            throw ManagerError(detail)
        }
    }
}
extension Controller {
    @objc func installManagerClick() {
        guard !busy else { return }
        let panel = NSOpenPanel(); panel.title = "选择新版微信分身管理器"; panel.allowedContentTypes = [.applicationBundle]; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let candidate = panel.url else { return }
        let updater = ManagerUpdater()
        do { try updater.verify(candidate) } catch { message("无法升级", error.localizedDescription); return }
        guard confirm("升级管理器到 \(appVersion(candidate))？", "将验证并暂存新版，然后退出当前管理器。旧版会保留，新版未启动时恢复旧版。\n仅升级管理器，不退出微信，不替换任何分身。请选择你信任的本地应用。", button: "升级管理器") else { return }
        perform("准备管理器升级") { _ in
            let file = try updater.prepare(candidate, parentPID: ProcessInfo.processInfo.processIdentifier)
            let ticket = try JSONDecoder().decode(ManagerUpdateTicket.self, from: Data(contentsOf: file))
            let helper = updater.target.deletingLastPathComponent().appendingPathComponent(ticket.stageName + "/Contents/MacOS/WeChatInstances")
            let process = Process(); process.executableURL = helper; process.arguments = ["--finish-manager-update", file.path]
            let log = file.deletingLastPathComponent().appendingPathComponent("update.log")
            FileManager.default.createFile(atPath: log.path, contents: nil)
            let out = try FileHandle(forWritingTo: log); process.standardOutput = out; process.standardError = out
            try process.run(); try? out.close()
            DispatchQueue.main.async {
                self.upgradeQuitting = true; NSApp.terminate(nil)
            }
            return "新版已暂存，正在重启管理器"
        }
    }
    @objc func managerBackupsClick() {
        let root = ManagerUpdater().root
        do { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true); NSWorkspace.shared.open(root) }
        catch { message("无法打开管理器备份", error.localizedDescription) }
    }
}

extension ManagerUpdater {
    func launchAndConfirm(_ app: URL, token: String) throws -> Bool {
        let ready = root.appendingPathComponent(token + "/ready")
        _ = try requireCommand("/usr/bin/open", ["-n", app.path, "--args", "--manager-update-ready", token])
        let until = Date().addingTimeInterval(12)
        while Date() < until {
            if fm.fileExists(atPath: ready.path) { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        // Close only the replacement manager, never any WeChat instance.
        let replacements = NSRunningApplication.runningApplications(withBundleIdentifier: "local.yuan.WeChatInstances").filter { $0.bundleURL?.standardizedFileURL == app.standardizedFileURL }
        for process in replacements { _ = process.terminate() }
        let deadline = Date().addingTimeInterval(2)
        while replacements.contains(where: { !$0.isTerminated }) && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        for process in replacements where !process.isTerminated { _ = process.forceTerminate() }
        return false
    }
}

struct ManagerUpdateOutcome: Codable {
    var date: Date
    var status: String
    var fromVersion: String
    var toVersion: String
    var detail: String
}
extension ManagerUpdater {
    func saveOutcome(status: String, from: String, to: String, detail: String) {
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let result = ManagerUpdateOutcome(date: Date(), status: status, fromVersion: from, toVersion: to, detail: detail.replacingOccurrences(of: fm.homeDirectoryForCurrentUser.path, with: "~"))
            try JSONEncoder().encode(result).write(to: root.appendingPathComponent("latest-result.json"), options: .atomic)
        } catch { fputs("无法保存升级结果：\(error.localizedDescription)\n", stderr) }
    }
    func lastOutcome() throws -> ManagerUpdateOutcome? {
        let file = root.appendingPathComponent("latest-result.json")
        guard fm.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(ManagerUpdateOutcome.self, from: Data(contentsOf: file))
    }
}
