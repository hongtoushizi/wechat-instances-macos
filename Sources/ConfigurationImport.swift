import AppKit
import Foundation
import UniformTypeIdentifiers

struct ConfigurationPlan {
    var additions: [Instance]
    var skipped: [String]
    var icons: [String: Data]
    var snapshot: Data?
}
extension Store {
    func planConfiguration(_ data: Data) throws -> ConfigurationPlan {
        guard data.count <= 50 * 1024 * 1024 else { throw ManagerError("配置文件超过 50 MB，无法导入。") }
        let configuration = try JSONDecoder().decode(ExportedConfiguration.self, from: data)
        guard configuration.formatVersion == 1, configuration.application == "微信分身管理器", configuration.profiles.count <= 50 else { throw ManagerError("配置格式不受支持，或分身数量超过 50。") }
        let current = try records()
        var ids = Set<String>(); var orders = Set<Int>(); var additions: [Instance] = []; var skipped: [String] = []; var icons: [String: Data] = [:]
        let ownedApps = ((try? fm.contentsOfDirectory(at: apps, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? []).filter { (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true }.map { $0.resolvingSymlinksInPath() }
        let legacyApps = ((try? fm.contentsOfDirectory(at: URL(fileURLWithPath: "/Applications"), includingPropertiesForKeys: nil)) ?? []).filter { $0.lastPathComponent.range(of: "^WeChat[2-9][0-9]*\\.app$", options: .regularExpression) != nil }
        var totalIcons = 0
        for profile in configuration.profiles.sorted(by: { $0.order < $1.order }) {
            let name = try validName(profile.name)
            guard profile.identifier != "com.tencent.xinWeChat", profile.identifier != "local.yuan.WeChatInstances",
                  profile.identifier.range(of: "^[A-Za-z0-9]+(?:[.-][A-Za-z0-9]+)+$", options: .regularExpression) != nil,
                  ids.insert(profile.identifier).inserted, profile.order >= 0, orders.insert(profile.order).inserted else { throw ManagerError("配置中有重复或不安全的应用标识、排序。未导入任何配置。") }
            var iconData: Data?
            if let encoded = profile.iconBase64 {
                guard let decoded = Data(base64Encoded: encoded), decoded.count <= 8 * 1024 * 1024,
                      decoded.starts(with: Data("icns".utf8)), NSImage(data: decoded) != nil else { throw ManagerError("“\(name)”的图标不是有效 ICNS 图片。") }
                totalIcons += decoded.count
                guard totalIcons <= 20 * 1024 * 1024 else { throw ManagerError("配置图标总大小超过 20 MB。") }
                iconData = decoded
            }
            if current.contains(where: { $0.id == profile.identifier }) { skipped.append(name); continue }
            let found = (ownedApps + legacyApps).filter { u in
                u.pathExtension == "app" && !u.lastPathComponent.hasPrefix(".") && u.resolvingSymlinksInPath().path == u.path && plist(u)["CFBundleIdentifier"] as? String == profile.identifier
            }
            guard found.count <= 1 else { throw ManagerError("“\(name)”有多个相同标识的应用，请先手动导入正确的分身。") }
            let path = found.first ?? apps.appendingPathComponent(UUID().uuidString + ".app")
            var entry = Instance(id: profile.identifier, name: name, path: path.path, managed: true, awaitingApp: found.isEmpty)
            try validate(entry)
            if let app = found.first { try verify(app, id: entry.id) }
            if let iconData {
                let target = support.appendingPathComponent("Icons").appendingPathComponent(UUID().uuidString + ".icns")
                entry.icon = target.path; icons[target.path] = iconData
            }
            additions.append(entry)
        }
        return ConfigurationPlan(additions: additions, skipped: skipped, icons: icons, snapshot: fm.fileExists(atPath: registry.path) ? try Data(contentsOf: registry) : nil)
    }
    func applyConfiguration(_ plan: ConfigurationPlan) throws {
        try withLock {
            let currentData = fm.fileExists(atPath: registry.path) ? try Data(contentsOf: registry) : nil
            guard currentData == plan.snapshot else { throw ManagerError("预览后管理配置已变化，请重新导入并确认。") }
            var entries = try records()
            for e in plan.additions {
                guard e.managed, !entries.contains(where: { $0.id == e.id || $0.path == e.path }) else { throw ManagerError("配置与现有分身冲突，未导入。") }
                try validate(e)
                if fm.fileExists(atPath: e.path) { try verify(URL(fileURLWithPath: e.path), id: e.id) }
                entries.append(e)
            }
            var created: [URL] = []
            do {
                for (path, data) in plan.icons {
                    let url = URL(fileURLWithPath: path)
                    guard url.deletingLastPathComponent().path == support.appendingPathComponent("Icons").path,
                          plan.additions.contains(where: { $0.icon == path }), !fm.fileExists(atPath: path) else { throw ManagerError("图标目标路径异常。") }
                    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: url, options: .withoutOverwriting); created.append(url)
                }
                try save(entries)
            } catch { for file in created { try? fm.removeItem(at: file) }; throw error }
            record("导入配置", status: "成功", detail: "新增 \(plan.additions.count) 个，保留已有 \(plan.skipped.count) 个；未创建或启动微信应用")
        }
    }
}
extension Controller {
    @objc func importConfigurationClick() {
        guard !busy else { return }
        let panel = NSOpenPanel(); panel.title = "导入分身配置"; panel.allowedContentTypes = [.json]; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
            guard size <= 50 * 1024 * 1024 else { throw ManagerError("配置文件超过 50 MB。") }
            let plan = try store.planConfiguration(Data(contentsOf: file))
            guard !plan.additions.isEmpty else { message("没有需要新增的分身", "配置中的 \(plan.skipped.count) 个分身已登记，现有名称和顺序保持不变。"); return }
            let text = plan.additions.map { "\($0.name) · \($0.awaitingApp == true ? "待创建 / 关联" : "关联已找到的应用")" }.joined(separator: "\n")
            guard confirm("导入 \(plan.additions.count) 个分身配置？", text + "\n\n已有 \(plan.skipped.count) 个分身保持不变。导入只登记名称、标识、顺序和图标，不创建应用、不登录、不复制聊天数据。", button: "导入配置") else { return }
            perform("导入配置") { _ in
                try self.store.applyConfiguration(plan)
                DispatchQueue.main.async { self.profileSearch.stringValue = ""; self.profileFilter.selectItem(at: 0); self.rememberProfileSelection(plan.additions.first?.id) }
                return "配置已导入 · 找不到应用的分身可手动创建或关联"
            }
        } catch { message("无法导入配置", error.localizedDescription) }
    }
}
