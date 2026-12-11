import AppKit
import Foundation
import UniformTypeIdentifiers
import Darwin

struct ManagerError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}
struct Instance: Codable, Equatable {
    var id: String
    var name: String
    var path: String
    var icon: String?
    var managed: Bool
    var awaitingApp: Bool? = nil
}
struct CommandResult { var code: Int32; var text: String }
func command(_ executable: String, _ args: [String], timeout: TimeInterval = 120) throws -> CommandResult {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    FileManager.default.createFile(atPath: tmp.path, contents: nil)
    let out = try FileHandle(forWritingTo: tmp)
    defer { try? out.close(); try? FileManager.default.removeItem(at: tmp) }
    let process = Process(); process.executableURL = URL(fileURLWithPath: executable); process.arguments = args
    process.standardOutput = out; process.standardError = out; process.standardInput = FileHandle.nullDevice
    try process.run()
    let until = Date().addingTimeInterval(timeout)
    while process.isRunning && Date() < until { Thread.sleep(forTimeInterval: 0.05) }
    if process.isRunning {
        process.terminate(); Thread.sleep(forTimeInterval: 0.2)
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit(); throw ManagerError("操作超时，已停止：\(URL(fileURLWithPath: executable).lastPathComponent)。原有副本会保留或恢复。")
    }
    process.waitUntilExit(); try out.synchronize()
    return CommandResult(code: process.terminationStatus, text: String(data: (try? Data(contentsOf: tmp)) ?? Data(), encoding: .utf8) ?? "")
}
func requireCommand(_ executable: String, _ args: [String], timeout: TimeInterval = 120) throws -> String {
    let result = try command(executable, args, timeout: timeout)
    guard result.code == 0 else { throw ManagerError("\(URL(fileURLWithPath: executable).lastPathComponent) 失败：\n\(result.text.suffix(3000))") }
    return result.text
}
func plist(_ app: URL) -> [String: Any] {
    guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
          let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else { return [:] }
    return obj
}
func appVersion(_ app: URL) -> String { plist(app)["CFBundleShortVersionString"] as? String ?? "未知" }
func validName(_ value: String) throws -> String {
    let n = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !n.isEmpty, n.count <= 32, !n.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }), !n.contains("/"), !n.contains(":") else {
        throw ManagerError("名称需为 1–32 个字符，不能包含斜杠、冒号或控制字符。")
    }
    return n
}
final class Store {
    let fm = FileManager.default
    let support: URL
    let apps: URL
    let source: URL
    let importRoot: URL
    var spaceOverride: Int64?
    var registry: URL { support.appendingPathComponent("instances.json") }
    init(base: URL? = nil, source: URL = URL(fileURLWithPath: "/Applications/WeChat.app")) throws {
        self.source = source
        importRoot = base ?? fm.homeDirectoryForCurrentUser
        support = base?.appendingPathComponent("Support") ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/WeChatInstances")
        apps = base?.appendingPathComponent("Apps") ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications/微信分身")
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        try fm.createDirectory(at: apps, withIntermediateDirectories: true)
    }
    func records() throws -> [Instance] {
        guard fm.fileExists(atPath: registry.path) else { return [] }
        do { return try decodeRegistry(Data(contentsOf: registry)) }
        catch { throw ManagerError("管理配置无法读取。请在“管理 → 恢复管理配置快照”中选择有效快照。原文件未改动。\n" + error.localizedDescription) }
    }
    func save(_ entries: [Instance]) throws {
        let data = try JSONEncoder().encode(entries)
        _ = try decodeRegistry(data)
        if fm.fileExists(atPath: registry.path) {
            let old = try Data(contentsOf: registry)
            if old == data { return }
            try preserveRegistry(old)
        }
        try data.write(to: registry, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: registry.path)
        try? preserveRegistry(data)
    }
    func withLock<T>(_ body: () throws -> T) throws -> T {
        let fd = open(support.appendingPathComponent("operation.lock").path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw ManagerError("无法取得操作锁。") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ManagerError("另一个管理窗口正在操作，请稍后再试。") }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
    func validate(_ entry: Instance, allowIdentityDrift: Bool = false, importCandidate: Bool = false) throws {
        let u = URL(fileURLWithPath: entry.path).standardizedFileURL
        let own = u.deletingLastPathComponent() == apps.standardizedFileURL && u.pathExtension == "app"
        let imported = u.deletingLastPathComponent().path == "/Applications" && u.lastPathComponent.range(of: "^WeChat[2-9][0-9]*\\.app$", options: .regularExpression) != nil
        let registered = (try records()).contains { $0.id == entry.id && $0.path == entry.path && $0.managed }
        let selected = importCandidate && safeImportLocation(u)
        guard own || imported || registered || selected, u.pathExtension == "app", u.path == entry.path, u.resolvingSymlinksInPath().path == u.path,
              u != source.standardizedFileURL, entry.id != "com.tencent.xinWeChat", entry.id.range(of: "^[A-Za-z0-9.-]+$", options: .regularExpression) != nil else {
            throw ManagerError("副本路径或应用标识不安全，已阻止操作。")
        }
        if fm.fileExists(atPath: u.path) && !allowIdentityDrift {
            guard let id = plist(u)["CFBundleIdentifier"] as? String, id == entry.id else {
                throw ManagerError("副本标识发生变化，已阻止覆盖。请保留此应用并检查更新情况。")
            }
        }
    }
    func discover() throws -> [Instance] {
        var all = try records()
        let urls = (try? fm.contentsOfDirectory(at: URL(fileURLWithPath: "/Applications"), includingPropertiesForKeys: nil)) ?? []
        for u in urls where u.lastPathComponent.range(of: "^WeChat[2-9][0-9]*\\.app$", options: .regularExpression) != nil {
            guard !all.contains(where: { $0.path == u.path }), let id = plist(u)["CFBundleIdentifier"] as? String, id != "com.tencent.xinWeChat" else { continue }
            all.append(Instance(id: id, name: u.deletingPathExtension().lastPathComponent, path: u.path, managed: false))
        }
        return all
    }
    func adopt(_ instance: Instance) throws {
        try withLock {
            try validate(instance)
            var entry = instance; entry.managed = true
            var entries = try records()
            guard !entries.contains(where: { $0.id == entry.id || $0.path == entry.path }) else { throw ManagerError("此分身已纳入管理。") }
            try verify(URL(fileURLWithPath: entry.path), id: entry.id)
            entries.append(entry); try save(entries)
        }
    }
    func verify(_ app: URL, id: String) throws {
        _ = try requireCommand("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        let info = try requireCommand("/usr/bin/codesign", ["-dvv", app.path])
        guard plist(app)["CFBundleIdentifier"] as? String == id,
              info.split(separator: "\n").contains(Substring("Identifier=\(id)")) else { throw ManagerError("签名标识与应用标识不一致，不能使用。") }
    }
    func running(_ path: String) -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.standardizedFileURL.path == path }
    }
    func install(name: String, existing: Instance?, icon: URL?, progress: (String) -> Void, testFailCommit: Bool = false, fixture: Bool = false, restoreIdentity: Bool = false, appearanceOnly: Bool = false, approval: MaintenanceApproval? = nil) throws -> Instance {
        try withLock {
            let name = try validName(name)
            guard !appearanceOnly || (existing != nil && !restoreIdentity) else { throw ManagerError("外观修改只适用于已有且标识正常的分身。") }
            var entries = try records()
            let id = existing?.id ?? "local.yuan.wechat.instance." + UUID().uuidString.lowercased()
            var entry = existing ?? Instance(id: id, name: name, path: apps.appendingPathComponent(UUID().uuidString + ".app").path, managed: true)
            entry.name = name
            entry.awaitingApp = false
            guard existing == nil || entries.contains(where: { $0.id == entry.id && $0.path == entry.path }), entry.managed else { throw ManagerError("请先将此副本纳入管理。") }
            try validate(entry, allowIdentityDrift: restoreIdentity)
            if restoreIdentity {
                let actual = plist(URL(fileURLWithPath: entry.path))["CFBundleIdentifier"] as? String
                guard existing != nil, actual == "com.tencent.xinWeChat" else { throw ManagerError("仅支持恢复被官方更新覆盖的已登记分身。") }
            }
            guard running(entry.path).isEmpty else { throw ManagerError("请先正常退出“\(entry.name)”，再修改或修复。") }
            try requireNoPendingMaintenance(for: entry)
            let source = appearanceOnly ? URL(fileURLWithPath: entry.path) : self.source
            try approval?.validate(store: self, source: source)
            if appearanceOnly {
                guard fm.fileExists(atPath: source.path) else { throw ManagerError("当前分身应用已缺失，请先更新 / 修复或关联已有应用，再修改外观。") }
                progress("检查当前分身，保持微信版本")
                try verify(source, id: entry.id)
            } else {
                guard fm.fileExists(atPath: source.path), plist(source)["CFBundleIdentifier"] as? String == "com.tencent.xinWeChat" else { throw ManagerError("未找到官方微信，请将其安装到 /Applications/WeChat.app。") }
                progress("检查官方微信")
            }
            if !appearanceOnly && !fixture {
                try verify(source, id: "com.tencent.xinWeChat")
                let signature = try requireCommand("/usr/bin/codesign", ["-dvv", source.path])
                guard signature.contains("TeamIdentifier=5A4RE8SF68") else { throw ManagerError("源微信不是预期的腾讯签名，已停止复制。") }
            }
            let destination = URL(fileURLWithPath: entry.path)
            let parent = destination.deletingLastPathComponent()
            let stage = parent.appendingPathComponent(".wechat-stage-" + UUID().uuidString + ".app")
            defer { try? fm.removeItem(at: stage) }
            progress("预检磁盘空间")
            try checkSpace(copying: source, to: parent)
            progress(appearanceOnly ? "复制当前分身，仅修改名称与图标" : "复制微信，保留现有副本")
            _ = try requireCommand("/usr/bin/ditto", [source.path, stage.path], timeout: 180)
            try approval?.validateCopy(store: self, stage: stage, originalID: "com.tencent.xinWeChat")
            var metadata = plist(stage)
            metadata["CFBundleIdentifier"] = id; metadata["CFBundleName"] = name; metadata["CFBundleDisplayName"] = name
            if !appearanceOnly { metadata["SUEnableAutomaticChecks"] = false; metadata["SUAutomaticallyUpdate"] = false }
            let resources = stage.appendingPathComponent("Contents/Resources")
            let chosenIcon = icon ?? entry.icon.map { URL(fileURLWithPath: $0) }
            if let chosenIcon {
                let cache = support.appendingPathComponent("Icons")
                try fm.createDirectory(at: cache, withIntermediateDirectories: true)
                let retained = cache.appendingPathComponent(UUID().uuidString + ".icns")
                try makeIcon(chosenIcon, to: retained)
                let target = resources.appendingPathComponent("PersonalInstance.icns")
                guard resources.resolvingSymlinksInPath().path.hasPrefix(stage.path + "/"),
                      target.resolvingSymlinksInPath().path.hasPrefix(stage.path + "/") else { throw ManagerError("图标目标路径异常，已保留原应用。") }
                try fm.createDirectory(at: resources, withIntermediateDirectories: true)
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                try fm.copyItem(at: retained, to: target)
                metadata["CFBundleIconFile"] = "PersonalInstance"
                metadata.removeValue(forKey: "CFBundleIconName")
                entry.icon = retained.path
            }
            let data = try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
            try data.write(to: stage.appendingPathComponent("Contents/Info.plist"), options: .atomic)
            for language in (try? fm.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil)) ?? [] where language.pathExtension == "lproj" {
                let strings = language.appendingPathComponent("InfoPlist.strings")
                if fm.fileExists(atPath: strings.path) {
                    guard strings.resolvingSymlinksInPath().path.hasPrefix(stage.path + "/") else { throw ManagerError("本地化文件路径异常。") }
                    if let d = try? Data(contentsOf: strings), var m = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Any] {
                        m["CFBundleName"] = name; m["CFBundleDisplayName"] = name
                        try PropertyListSerialization.data(fromPropertyList: m, format: .binary, options: 0).write(to: strings, options: .atomic)
                    } else { throw ManagerError("无法更新本地化名称：\(language.lastPathComponent)") }
                }
            }
            progress("重新签名并校验")
            _ = try? command("/usr/bin/xattr", ["-dr", "com.apple.quarantine", stage.path])
            _ = try requireCommand("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", "--timestamp=none", stage.path], timeout: 180)
            try verify(stage, id: id)
            guard running(entry.path).isEmpty else { throw ManagerError("分身在操作过程中被打开，请退出后重试。") }
            try validate(entry, allowIdentityDrift: restoreIdentity)
            if restoreIdentity && plist(destination)["CFBundleIdentifier"] as? String != "com.tencent.xinWeChat" { throw ManagerError("应用标识在操作过程中变化，已保留原应用。") }
            try approval?.validateDestination(store: self)
            progress("替换已验证的应用")
            if let index = entries.firstIndex(where: { $0.id == id }) { entries[index] = entry } else { entries.append(entry) }
            try commit(stage: stage, entry: entry, entries: entries, testFailCommit: testFailCommit)
            if !fixture && !appearanceOnly {
                _ = try? command("/usr/bin/defaults", ["write", id, "SUEnableAutomaticChecks", "-bool", "NO"])
                _ = try? command("/usr/bin/defaults", ["write", id, "SUAutomaticallyUpdate", "-bool", "NO"])
            }
            return entry
        }
    }
    func remove(_ entry: Instance) throws {
        try withLock {
            try validate(entry)
            guard entry.managed, running(entry.path).isEmpty else { throw ManagerError("请先退出分身，再移除应用。") }
            let entries = try records()
            guard entries.contains(where: { $0.id == entry.id && $0.path == entry.path }) else { throw ManagerError("此应用未纳入管理。") }
            try requireNoPendingMaintenance(for: entry)
            if fm.fileExists(atPath: entry.path) { _ = try fm.trashItem(at: URL(fileURLWithPath: entry.path), resultingItemURL: nil) }
            // Keep identity so the user can restore this app without losing the profile.
            try save(entries)
        }
    }
}
func makeIcon(_ input: URL, to output: URL) throws {
    if input.pathExtension.lowercased() == "icns" { try FileManager.default.copyItem(at: input, to: output); return }
    guard NSImage(contentsOf: input) != nil else { throw ManagerError("请选择有效的 PNG 或 ICNS 图片。") }
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let set = temp.appendingPathComponent("Icon.iconset")
    try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }
    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let suffix = scale == 2 ? "@2x" : ""
            _ = try requireCommand("/usr/bin/sips", ["-s", "format", "png", "-z", "\(size * scale)", "\(size * scale)", input.path, "--out", set.appendingPathComponent("icon_\(size)x\(size)\(suffix).png").path])
        }
    }
    _ = try requireCommand("/usr/bin/iconutil", ["-c", "icns", set.path, "-o", output.path])
}

final class FlippedStack: NSStackView { override var isFlipped: Bool { true } }

final class Controller: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let store: Store
    var window: NSWindow!
    var localStorageWindow: LocalStorageWindow?
    var recoveryReportWindow: RecoveryReportWindow?
    let table = NSTableView()
    let detail = FlippedStack()
    let footer = NSTextField(labelWithString: "就绪")
    let spinner = NSProgressIndicator()
    var entries: [Instance] = []
    var displayedEntries: [Instance] = []
    var displayedProfileRows: [ProfileRowPresentation] = []
    var displayedProfileDetail: ProfileDetailPresentation?
    let profileSearch = NSSearchField()
    let profileFilter = NSPopUpButton()
    var preferredProfileID: String?
    var reloadingProfileList = false
    var selectedID: String?
    var taskFeedback: TaskFeedback?
    var taskTimer: Timer?
    var taskWindow: NSWindow?
    var taskTextView: NSTextView?
    var busy = false
    var timer: Timer?
    var globalButtons: [NSButton] = []
    var healthResults: [String: Health] = [:]
    var healthFingerprints: [String: String] = [:]
    let sourceLabel = NSTextField(wrappingLabelWithString: "")
    let reminder = NSTextField(wrappingLabelWithString: "")
    var historyWindow: NSWindow?
    var statusItem: NSStatusItem?
    var statusMenuTracking = false
    var showAdvanced = false
    var upgradeQuitting = false
    var backupTotalBytes: Int64?
    var scanningBackups = false
    var backupChecks: [NSButton] = []
    var backupRows: [BackupInventory] = []

    init(store: Store) { self.store = store; super.init() }
    func label(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular, secondary: Bool = false) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text); field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = secondary ? .secondaryLabelColor : .labelColor; field.isSelectable = true
        return field
    }
    func button(_ title: String, symbol: String, action: Selector, tag: Int = 0) -> NSButton {
        let b = NSButton(title: title, target: self, action: action); b.bezelStyle = .rounded; b.tag = tag
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title); b.imagePosition = .imageLeading
        b.setAccessibilityLabel(title); b.isEnabled = !busy
        return b
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu(); let appItem = NSMenuItem(); menu.addItem(appItem)
        let appMenu = NSMenu(); appItem.submenu = appMenu
        appMenu.addItem(withTitle: "关于微信分身管理器", action: #selector(about), keyEquivalent: "")
        appMenu.addItem(.separator()); appMenu.addItem(withTitle: "退出微信分身管理器", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = NSMenuItem(); menu.addItem(edit); edit.submenu = NSMenu(title: "编辑")
        for (title, action, key) in [("拷贝", #selector(NSText.copy(_:)), "c"), ("粘贴", #selector(NSText.paste(_:)), "v"), ("全选", #selector(NSText.selectAll(_:)), "a")] {
            edit.submenu?.addItem(withTitle: title, action: action, keyEquivalent: key)
        }
        installNavigationMenu(in: menu)
        NSApp.mainMenu = menu
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1020, height: 690), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "微信分身管理器"; window.minSize = NSSize(width: 900, height: 620)
        if !window.setFrameUsingName("ManagerMainWindow") { window.center() }
        window.setFrameAutosaveName("ManagerMainWindow")
        preferredProfileID = UserDefaults.standard.string(forKey: "SelectedProfileID")
        selectedID = preferredProfileID
        window.isReleasedWhenClosed = false
        let content = window.contentView!
        let outer = NSStackView(); outer.orientation = .vertical; outer.spacing = 0; outer.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(outer)
        NSLayoutConstraint.activate([outer.leadingAnchor.constraint(equalTo: content.leadingAnchor), outer.trailingAnchor.constraint(equalTo: content.trailingAnchor), outer.topAnchor.constraint(equalTo: content.topAnchor), outer.bottomAnchor.constraint(equalTo: content.bottomAnchor)])
        let top = NSStackView(); top.orientation = .horizontal; top.spacing = 10; top.edgeInsets = NSEdgeInsets(top: 18, left: 22, bottom: 18, right: 22)
        top.addArrangedSubview(label("我的微信", size: 21, weight: .semibold)); top.addArrangedSubview(NSView())
        let refreshButton = button("刷新", symbol: "arrow.clockwise", action: #selector(refreshClick))
        let launchAll = button("启动全部", symbol: "play", action: #selector(startAll))
        let create = button("新建分身", symbol: "plus", action: #selector(createClick)); create.keyEquivalent = "n"; create.keyEquivalentModifierMask = .command
        let manage = NSPopUpButton(frame: .zero, pullsDown: true)
        manage.addItem(withTitle: "管理"); manage.menu?.delegate = self
        for (title, action) in managementActions() {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = self; manage.menu?.addItem(item)
        }
        for b in [refreshButton, launchAll, manage, create] { top.addArrangedSubview(b) }
        globalButtons = [refreshButton, launchAll, manage, create]
        outer.addArrangedSubview(top); top.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
        let line = NSBox(); line.boxType = .separator; outer.addArrangedSubview(line); line.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
        let split = NSSplitView(); split.isVertical = true; split.dividerStyle = .thin
        let sidebar = NSView(); sidebar.wantsLayer = true; sidebar.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        let sidebarStack = NSStackView(); sidebarStack.orientation = .vertical; sidebarStack.alignment = .leading; sidebarStack.spacing = 12
        sidebarStack.translatesAutoresizingMaskIntoConstraints = false; sidebar.addSubview(sidebarStack)
        sourceLabel.font = .systemFont(ofSize: 12, weight: .medium); sourceLabel.textColor = .secondaryLabelColor
        sidebarStack.addArrangedSubview(sourceLabel)
        reminder.font = .systemFont(ofSize: 12); reminder.textColor = .secondaryLabelColor
        sidebarStack.addArrangedSubview(reminder)
        reminder.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor).isActive = true
        profileSearch.placeholderString = "搜索分身名称"
        profileSearch.setAccessibilityLabel("搜索分身名称")
        profileSearch.target = self; profileSearch.action = #selector(listFilterChanged)
        profileSearch.sendsWholeSearchString = false; profileSearch.sendsSearchStringImmediately = true
        sidebarStack.addArrangedSubview(profileSearch); profileSearch.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor).isActive = true
        profileFilter.addItems(withTitles: ["全部分身", "进程运行", "未运行", "需处理"])
        profileFilter.target = self; profileFilter.action = #selector(listFilterChanged); profileFilter.menu?.delegate = self
        profileFilter.setAccessibilityLabel("分身状态筛选")
        sidebarStack.addArrangedSubview(profileFilter); profileFilter.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor).isActive = true
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("instance"))); table.headerView = nil
        table.rowHeight = 72; table.delegate = self; table.dataSource = self; table.backgroundColor = .clear; table.style = .sourceList
        table.setAccessibilityLabel("微信分身列表"); scroll.documentView = table
        sidebarStack.addArrangedSubview(scroll); scroll.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor).isActive = true
        sidebarStack.addArrangedSubview(label("管理器不读取聊天内容。\n移除应用始终保留聊天数据。", size: 11, secondary: true))
        NSLayoutConstraint.activate([sidebarStack.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 16), sidebarStack.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -12), sidebarStack.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 18), sidebarStack.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -18)])
        let bodyScroll = NSScrollView(); bodyScroll.hasVerticalScroller = true; bodyScroll.drawsBackground = false
        detail.orientation = .vertical; detail.alignment = .leading; detail.spacing = 18; detail.edgeInsets = NSEdgeInsets(top: 30, left: 30, bottom: 30, right: 30)
        detail.translatesAutoresizingMaskIntoConstraints = false; bodyScroll.documentView = detail
        detail.widthAnchor.constraint(equalTo: bodyScroll.contentView.widthAnchor).isActive = true
        split.addSubview(sidebar); split.addSubview(bodyScroll); sidebar.widthAnchor.constraint(greaterThanOrEqualToConstant: 255).isActive = true
        outer.addArrangedSubview(split); split.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
        let bottomLine = NSBox(); bottomLine.boxType = .separator; outer.addArrangedSubview(bottomLine); bottomLine.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
        let bottom = NSStackView(); bottom.spacing = 10; bottom.edgeInsets = NSEdgeInsets(top: 10, left: 20, bottom: 10, right: 20)
        spinner.style = .spinning; spinner.controlSize = .small; spinner.isDisplayedWhenStopped = false
        footer.font = .systemFont(ofSize: 12); footer.textColor = .secondaryLabelColor; footer.lineBreakMode = .byTruncatingMiddle
        bottom.addArrangedSubview(spinner); bottom.addArrangedSubview(footer); bottom.addArrangedSubview(NSView()); bottom.addArrangedSubview(NSButton(title: "任务详情", target: self, action: #selector(taskDetailsClick))); bottom.addArrangedSubview(button("操作说明", symbol: "questionmark.circle", action: #selector(help)))
        outer.addArrangedSubview(bottom); bottom.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
        split.setPosition(280, ofDividerAt: 0)
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem?.button?.image = NSImage(systemSymbolName: "bubble.left.and.bubble.right", accessibilityDescription: "微信分身")
        statusItem?.button?.toolTip = "微信分身管理器"
        do { try store.ensureRegistrySnapshot() } catch { footer.stringValue = "管理配置快照未生成，可在管理菜单检查恢复选项" }
        refresh()
        DispatchQueue.main.async { self.checkAllClick(); self.refreshBackupSummary() }
        if let i = CommandLine.arguments.firstIndex(of: "--manager-update-ready"), CommandLine.arguments.count > i + 1,
           UUID(uuidString: CommandLine.arguments[i + 1]) != nil {
            let folder = ManagerUpdater().root.appendingPathComponent(CommandLine.arguments[i + 1])
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent("ticket.json").path) {
                try? Data("ready".utf8).write(to: folder.appendingPathComponent("ready"), options: .atomic)
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in if self?.busy == false && NSApp.modalWindow == nil && self?.statusMenuTracking == false { self?.refresh() } }
        if let index = CommandLine.arguments.firstIndex(of: "--snapshot"), CommandLine.arguments.count > index + 1 {
            let output = CommandLine.arguments[index + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.snapshot(output) }
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showManager(); return true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if upgradeQuitting { return .terminateNow }
        if busy { message("操作正在进行", "请等待文件操作完成后退出，避免中断更新。"); return .terminateCancel }; return .terminateNow
    }
    @objc func about() { message("微信分身管理器 \(appVersion(Bundle.main.bundleURL))", "你的本地微信分身管理工具。\n参考 nullbyte、winniesi、cfwy-ai 的功能，使用独立实现。") }
    @objc func help() {
        message("使用说明", "新建分身后，用不同的微信账号扫码登录。\n\n已有副本先点击“纳入管理”。更新、修复或修改外观前，请正常退出对应分身。管理器只替换应用，保持应用标识与数据目录不变。\n\n微信的后续版本可能影响兼容性。副本更新检查仅尽力关闭；出现标识异常时不会强行覆盖。\n\n本地重签改变了官方签名与安全属性。不包含防撤回或其他注入插件。")
    }
    func snapshot(_ path: String) {
        guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) { try? png.write(to: URL(fileURLWithPath: path)); print("SNAPSHOT \(path)"); fflush(stdout) }
    }
    @objc func refreshClick() { guard !busy, NSApp.modalWindow == nil else { return }; refresh(); checkAllClick() }
    func refresh() {
        do { entries = try store.discover() } catch { footer.stringValue = "无法读取分身列表：\(error.localizedDescription)"; return }
        sourceLabel.stringValue = "官方微信  \(appVersion(store.source))"
        let updates = entries.filter { requiresUpdate(installed: URL(fileURLWithPath: $0.path), source: store.source) }.count
        reminder.stringValue = updates > 0 ? "\(updates) 个分身版本较旧\n可按需更新，不会自动执行。" : "已与本机官方微信比较版本"
        let journalNotice = store.maintenanceJournalNotice()
        if let journalNotice { reminder.stringValue += "\n" + journalNotice.text }
        if let outcome = try? ManagerUpdater().lastOutcome(), outcome.status == "失败" { reminder.stringValue += "\n最近升级未完成，可查看升级结果。" }
        if let total = backupTotalBytes, total >= 5 * 1024 * 1024 * 1024 { reminder.stringValue += "\n备份占用 \(readableBytes(total))，建议检查保留情况。" }
        reminder.textColor = updates > 0 || journalNotice != nil ? .labelColor : .secondaryLabelColor
        for e in entries where healthFingerprints[e.id] != fingerprint(e) { healthResults.removeValue(forKey: e.id) }
        updateStatusMenu()
        reloadFilteredList()
    }
    var selected: Instance? { displayedEntries.first { $0.id == selectedID } }
    func numberOfRows(in tableView: NSTableView) -> Int { displayedEntries.count }
    func fingerprint(_ e: Instance) -> String {
        let path = URL(fileURLWithPath: e.path)
        let main = plist(path)["CFBundleExecutable"] as? String ?? "WeChat"
        let a = try? store.fm.attributesOfItem(atPath: path.appendingPathComponent("Contents/Info.plist").path)
        let b = try? store.fm.attributesOfItem(atPath: path.appendingPathComponent("Contents/MacOS/" + main).path)
        let timeA = (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let timeB = (b?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(timeA)|\(a?[.size] ?? 0)|\(timeB)|\(b?[.size] ?? 0)|\(plist(path)["CFBundleIdentifier"] ?? "")|\(plist(store.source)["CFBundleVersion"] ?? "")|\(appVersion(store.source))"
    }
    func state(_ entry: Instance) -> String {
        if !store.fm.fileExists(atPath: entry.path) { return entry.awaitingApp == true ? "待创建 / 关联" : "应用已移除 · 可恢复" }
        let running = !store.running(entry.path).isEmpty
        if let h = healthResults[entry.id], h.code != "healthy" { return (running ? "进程运行 · " : "") + h.title }
        let update = requiresUpdate(installed: URL(fileURLWithPath: entry.path), source: store.source)
        var status = running ? "进程运行" : (healthResults[entry.id] == nil ? "尚未检查" : "应用可启动")
        if !entry.managed { status += " · 待接管" }
        if update { status += " · 可更新" }
        return status
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard displayedProfileRows.indices.contains(row) else { return nil }
        let presentation = displayedProfileRows[row]
        let entry = presentation.entry
        let cell = NSStackView(); cell.orientation = .horizontal; cell.spacing = 12
        let image = NSImageView(image: NSWorkspace.shared.icon(forFile: entry.path)); image.imageScaling = .scaleProportionallyUpOrDown
        image.widthAnchor.constraint(equalToConstant: 38).isActive = true; image.heightAnchor.constraint(equalToConstant: 38).isActive = true
        let texts = NSStackView(); texts.orientation = .vertical; texts.alignment = .leading; texts.spacing = 5
        texts.addArrangedSubview(label(entry.name, weight: .medium)); texts.addArrangedSubview(label(presentation.status, size: 11, secondary: true))
        cell.addArrangedSubview(image); cell.addArrangedSubview(texts); cell.addArrangedSubview(NSView()); return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !reloadingProfileList, table.selectedRow >= 0, table.selectedRow < displayedEntries.count else { return }
        rememberProfileSelection(displayedEntries[table.selectedRow].id)
        render()
    }
    func section(_ title: String, _ text: String) {
        let group = NSStackView(); group.orientation = .vertical; group.alignment = .leading; group.spacing = 7
        group.addArrangedSubview(label(title, size: 12, weight: .medium, secondary: true)); group.addArrangedSubview(label(text))
        detail.addArrangedSubview(group); group.widthAnchor.constraint(equalTo: detail.widthAnchor, constant: -60).isActive = true
    }
    func render() {
        let presentation = currentProfileDetail()
        guard presentation != displayedProfileDetail else { return }
        displayedProfileDetail = presentation
        for v in detail.arrangedSubviews { detail.removeArrangedSubview(v); v.removeFromSuperview() }
        guard let entry = selected else {
            if !entries.isEmpty {
                detail.addArrangedSubview(label("没有匹配的分身", size: 25, weight: .semibold))
                section("调整筛选条件", "试试其他名称或状态。搜索和筛选只影响列表，不会停止、移除或修改任何分身。")
                detail.addArrangedSubview(button("清除搜索与筛选", symbol: "line.3.horizontal.decrease.circle", action: #selector(clearListFilters)))
                return
            }
            detail.addArrangedSubview(label("把工作与生活分开", size: 26, weight: .semibold))
            section("从第一个分身开始", "创建一个独立的微信应用，为它取个容易辨认的名字，再登录另一个账号。")
            detail.addArrangedSubview(button("新建分身", symbol: "plus", action: #selector(createClick)))
            detail.addArrangedSubview(button("使用引导…", symbol: "questionmark.circle", action: #selector(firstUseGuideClick)))
            section("已有双开？", "列表会显示 /Applications 中的 WeChat2 等已有副本。点击“纳入管理”后即可更新和维护。")
            return
        }
        let header = NSStackView(); header.spacing = 18
        let image = NSImageView(image: NSWorkspace.shared.icon(forFile: entry.path)); image.widthAnchor.constraint(equalToConstant: 64).isActive = true; image.heightAnchor.constraint(equalToConstant: 64).isActive = true
        header.addArrangedSubview(image)
        let titles = NSStackView(); titles.orientation = .vertical; titles.alignment = .leading; titles.spacing = 7
        titles.addArrangedSubview(label(entry.name, size: 25, weight: .semibold)); titles.addArrangedSubview(label(presentation.row?.status ?? "", size: 13, secondary: true)); header.addArrangedSubview(titles)
        detail.addArrangedSubview(header)
        section("账号登录", "请在微信窗口确认登录状态。管理器仅检查进程、路径与签名，不读取账号或聊天内容。")
        if entry.awaitingApp == true {
            section("恢复配置", "尚未找到对应应用。可以点击“更新 / 修复”创建应用，或通过“导入已有分身”关联原应用；账号仍需在微信中确认。")
            detail.addArrangedSubview(button("关联已有分身…", symbol: "link", action: #selector(importClick)))
        }
        if entry.managed && showAdvanced {
            let order = NSStackView(); order.spacing = 8
            order.addArrangedSubview(button("上移", symbol: "arrow.up", action: #selector(moveUpClick)))
            order.addArrangedSubview(button("下移", symbol: "arrow.down", action: #selector(moveDownClick)))
            detail.addArrangedSubview(order)
        }
        if let h = healthResults[entry.id] {
            section("应用检查 · \(displayDate(h.checked))", h.detail)
        } else { section("健康检查", "尚未检查或应用已变化。点击“检查全部”获取最新结果。") }
        let actions = NSStackView(); actions.spacing = 9
        let start = button(presentation.running ? "显示窗口" : "启动", symbol: "play.fill", action: #selector(startClick))
        if let h = healthResults[entry.id], !h.canLaunch { start.isEnabled = false }
        actions.addArrangedSubview(start)
        if presentation.running { actions.addArrangedSubview(button("正常退出", symbol: "stop", action: #selector(quitClick))) }
        actions.addArrangedSubview(button("在访达中显示", symbol: "folder", action: #selector(revealClick)))
        detail.addArrangedSubview(actions)
        if !entry.managed {
            section("发现已有副本", "纳入管理只登记此应用，不会重建、退出或更改现有登录。")
            detail.addArrangedSubview(button("纳入管理", symbol: "checkmark.circle", action: #selector(adoptClick)))
        } else {
            let maintenance = NSStackView(); maintenance.spacing = 9
            maintenance.addArrangedSubview(button("更新 / 修复", symbol: "arrow.triangle.2.circlepath", action: #selector(rebuildClick)))
            maintenance.addArrangedSubview(button("名称与图标", symbol: "pencil", action: #selector(editClick)))
            if showAdvanced { maintenance.addArrangedSubview(button("检查签名", symbol: "checkmark.shield", action: #selector(verifyClick))) }
            detail.addArrangedSubview(maintenance)
            let recovery = NSStackView(); recovery.spacing = 9
            recovery.addArrangedSubview(button("备份与回退…", symbol: "arrow.uturn.backward", action: #selector(backupsClick)))
            if healthResults[entry.id]?.code == "identity" {
                recovery.addArrangedSubview(button("恢复分身身份…", symbol: "person.crop.circle.badge.checkmark", action: #selector(recoverIdentityClick)))
            }
            detail.addArrangedSubview(recovery)
        }
        section("版本", "此分身  \(presentation.appVersion ?? "未知")     官方微信  \(presentation.officialVersion ?? "未知")")
        detail.addArrangedSubview(button(showAdvanced ? "收起高级信息" : "高级信息…", symbol: "info.circle", action: #selector(toggleAdvanced)))
        if showAdvanced {
            section("应用位置", entry.path)
            section("应用标识", entry.id)
            section("聊天数据", "数据由微信独立管理。更新、修复和移除应用均不清理聊天记录。")
        }
        if entry.managed && showAdvanced {
            let last = NSStackView(); last.spacing = 9
            last.addArrangedSubview(button("移除应用…", symbol: "trash", action: #selector(removeClick)))
            if presentation.running { last.addArrangedSubview(button("强制退出…", symbol: "xmark.octagon", action: #selector(forceQuitClick))) }
            detail.addArrangedSubview(last)
        }
    }
    func message(_ title: String, _ text: String) { let a = NSAlert(); a.messageText = title; a.informativeText = text; a.addButton(withTitle: "好"); a.runModal() }
    func confirm(_ title: String, _ text: String, button: String) -> Bool {
        let a = NSAlert(); a.messageText = title; a.informativeText = text; a.alertStyle = .warning
        a.addButton(withTitle: "取消"); a.addButton(withTitle: button)
        return a.runModal() == .alertSecondButtonReturn
    }
    func perform<Output>(_ title: String, onSuccess: ((Output) -> Void)? = nil, onFailure: ((Error) -> Void)? = nil, describe: @escaping (Output) -> String = { String(describing: $0) }, work: @escaping (@escaping (String) -> Void) throws -> Output) {
        guard !busy else { return }; busy = true; footer.stringValue = title; spinner.startAnimation(nil)
        taskFeedback = TaskFeedback(title: title)
        let taskToken = taskFeedback!.token
        taskTimer?.invalidate()
        taskTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.updateTaskFeedback() }
        updateTaskFeedback()
        store.record(title, status: "开始", detail: "开始执行")
        for b in globalButtons { b.isEnabled = false }; updateStatusMenu(); render()
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Result<Output, Error> = Result { try work { stage in
                self.store.record(title, status: "进行", detail: stage)
                DispatchQueue.main.async {
                    guard self.taskFeedback?.token == taskToken else { return }
                    self.taskFeedback?.progress(stage); self.updateTaskFeedback()
                }
            } }
            DispatchQueue.main.async {
                self.taskTimer?.invalidate(); self.taskTimer = nil
                self.busy = false; self.spinner.stopAnimation(nil); for b in self.globalButtons { b.isEnabled = true }; self.refresh()
                if title.contains("修复") || title.contains("维护") || title.contains("备份") || title == "修改名称与图标" { self.refreshBackupSummary() }
                switch result {
                case .success(let value):
                    let text = describe(value)
                    self.taskFeedback?.finish(success: true, text: text)
                    self.store.record(title, status: "成功", detail: text)
                    self.footer.stringValue = text
                    self.updateTaskFeedback()
                    self.recheckAfterOperation(title)
                    onSuccess?(value)
                case .failure(let error):
                    self.taskFeedback?.finish(success: false, text: error.localizedDescription)
                    self.store.record(title, status: "失败", detail: error.localizedDescription)
                    self.footer.stringValue = "操作未完成 · 可查看操作记录"
                    self.updateTaskFeedback()
                    if let onFailure { onFailure(error) }
                    else { self.message("操作未完成", error.localizedDescription + "\n\n可在“操作记录”查看结果并复制诊断信息。") }
                }
            }
        }
    }
    func form(existing: Instance?) {
        guard !busy else { return }
        if let existing, !store.running(existing.path).isEmpty { message("请先退出分身", "修改名称和图标需要重新签名。请先正常退出“\(existing.name)”。"); return }
        let field = NSTextField(string: existing?.name ?? "微信工作"); field.placeholderString = "例如：微信生活"; field.frame = NSRect(x: 0, y: 0, width: 350, height: 26)
        var icon: URL?
        while true {
            let a = NSAlert(); a.messageText = existing == nil ? "新建分身" : "名称与图标"
            a.informativeText = "名称用来区分不同账号。\n" + (icon == nil ? "图标：保留现有图标" : "图标：\(icon!.lastPathComponent)") + (existing == nil ? "\n使用本机官方微信创建。" : "\n仅修改外观，保留当前微信版本并备份原应用。") + "\n完成后不会自动登录或启动。"
            let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 350, height: 90))
            let preview = NSImageView(frame: NSRect(x: 0, y: 13, width: 64, height: 64))
            preview.imageScaling = .scaleProportionallyUpOrDown
            preview.image = icon.flatMap { NSImage(contentsOf: $0) } ?? NSWorkspace.shared.icon(forFile: existing?.path ?? store.source.path)
            preview.setAccessibilityLabel("分身图标预览")
            field.frame = NSRect(x: 82, y: 28, width: 265, height: 26)
            let caption = NSTextField(labelWithString: "分身名称"); caption.frame = NSRect(x: 82, y: 59, width: 200, height: 18); caption.textColor = .secondaryLabelColor
            accessory.addSubview(preview); accessory.addSubview(caption); accessory.addSubview(field)
            a.accessoryView = accessory; a.addButton(withTitle: existing == nil ? "创建" : "保存"); a.addButton(withTitle: "取消"); a.addButton(withTitle: "选择图标…")
            let response = a.runModal()
            if response == .alertSecondButtonReturn { return }
            if response == .alertThirdButtonReturn {
                let panel = NSOpenPanel(); panel.allowedContentTypes = [.png, .icns]; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false; panel.title = "选择分身图标"
                if panel.runModal() == .OK { icon = panel.url }; continue
            }
            let name: String
            do { name = try validName(field.stringValue) } catch { message("名称不可用", error.localizedDescription); continue }
            let chosen = icon
            perform(existing == nil ? "准备分身" : "修改名称与图标") { progress in
                let entry = try self.store.install(name: name, existing: existing, icon: chosen, progress: progress, appearanceOnly: existing != nil)
                DispatchQueue.main.async { self.profileSearch.stringValue = ""; self.profileFilter.selectItem(at: 0); self.rememberProfileSelection(entry.id) }
                return existing == nil ? "“\(name)”已创建 · 点击启动后登录另一个账号" : "“\(name)”外观已保存 · 微信版本与聊天数据保留"
            }; return
        }
    }
    @objc func createClick() { form(existing: nil) }
    @objc func editClick() { if let e = selected { form(existing: e) } }
    @objc func rebuildClick() {
        guard !busy, let e = selected else { return }
        previewMaintenance(entry: e, source: store.source, action: "更新 / 修复", effect: "使用本机官方微信重建，保留名称、图标、应用标识和聊天数据。") { approval in
            self.perform("准备修复") { progress in
                _ = try self.store.install(name: e.name, existing: e, icon: nil, progress: progress, approval: approval)
                return "“\(e.name)”已修复 · 聊天数据保留"
            }
        }
    }
    @objc func adoptClick() {
        guard let e = selected else { return }
        perform("检查已有副本") { _ in try self.store.adopt(e); return "“\(e.name)”已纳入管理 · 应用与登录未改动" }
    }
    @objc func verifyClick() {
        guard let e = selected else { return }
        checkHealth([e])
    }
    func launch(_ targets: [Instance]) {
        guard !targets.isEmpty else { message("尚无分身", "请先创建分身，或将已有副本纳入管理。"); return }
        perform("检查并启动") { progress in
            for e in targets {
                progress("检查“\(e.name)”")
                try self.store.validate(e); try self.store.verify(URL(fileURLWithPath: e.path), id: e.id)
            }
            for e in targets where self.store.running(e.path).isEmpty { _ = try requireCommand("/usr/bin/open", ["-n", e.path]) }
            return "已发送启动请求 · 请在微信窗口确认登录状态"
        }
    }
    @objc func startClick() {
        guard !busy, let e = selected else { return }
        if let app = store.running(e.path).first { _ = app.activate(options: [.activateAllWindows]); footer.stringValue = "已请求显示微信窗口 · 请在窗口中确认登录" }
        else { launch([e]) }
    }
    @objc func startAll() { launch(entries.filter { $0.managed }) }
    @objc func quitClick() {
        guard let e = selected else { return }
        for app in store.running(e.path) { _ = app.terminate() }
        store.record("正常退出", status: "已请求", detail: e.name)
        footer.stringValue = "已请求“\(e.name)”正常退出"; refresh()
    }
    @objc func forceQuitClick() {
        guard let e = selected, confirm("强制退出“\(e.name)”？", "未保存的内容可能丢失。仅在正常退出无响应时使用。", button: "强制退出") else { return }
        for app in store.running(e.path) { _ = app.forceTerminate() }
        store.record("强制退出", status: "已请求", detail: e.name); refresh()
    }
    @objc func revealClick() { if let e = selected { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: e.path)]) } }
    @objc func removeClick() {
        guard let e = selected else { return }
        guard confirm("移除“\(e.name)”应用？", "应用将移到废纸篓，聊天数据保留。列表将保留此分身，之后点击“更新 / 修复”即可恢复应用。", button: "移除应用") else { return }
        perform("移除应用") { _ in try self.store.remove(e); return "应用已移到废纸篓 · 聊天数据保留" }
    }
}

func runTests() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("WeChatManagerTests-" + UUID().uuidString)
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    let fixture = base.appendingPathComponent("WeChat.app")
    try fm.createDirectory(at: fixture.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    try fm.createDirectory(at: fixture.appendingPathComponent("Contents/Resources/zh-Hans.lproj"), withIntermediateDirectories: true)
    try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: fixture.appendingPathComponent("Contents/MacOS/WeChat"))
    let meta: [String: Any] = ["CFBundleIdentifier": "com.tencent.xinWeChat", "CFBundleExecutable": "WeChat", "CFBundlePackageType": "APPL", "CFBundleName": "WeChat", "CFBundleShortVersionString": "9.9", "CFBundleVersion": "1"]
    try PropertyListSerialization.data(fromPropertyList: meta, format: .xml, options: 0).write(to: fixture.appendingPathComponent("Contents/Info.plist"))
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleName": "微信", "CFBundleDisplayName": "微信"], format: .binary, options: 0).write(to: fixture.appendingPathComponent("Contents/Resources/zh-Hans.lproj/InfoPlist.strings"))
    let store = try Store(base: base, source: fixture)
    var count = 0
    func check(_ condition: Bool, _ label: String) throws { guard condition else { throw ManagerError("TEST FAILED: \(label)") }; count += 1; print("PASS \(label)") }
    func mustFail(_ label: String, _ body: () throws -> Void) throws {
        do { try body() } catch { count += 1; print("PASS \(label)"); return }
        throw ManagerError("TEST FAILED: \(label)")
    }
    try mustFail("拒绝空名称") { _ = try validName(" ") }
    try mustFail("拒绝路径名称") { _ = try validName("../微信") }
    let name = "微信 工作 ' $()"
    try check(try validName(name) == name, "中文空格与引号无需 shell 插值")
    let sourceBefore = try Data(contentsOf: fixture.appendingPathComponent("Contents/Info.plist"))
    let sentinel = base.appendingPathComponent("chat-data-sentinel")
    try Data("untouched".utf8).write(to: sentinel)
    let entry = try store.install(name: name, existing: nil, icon: nil, progress: { _ in }, fixture: true)
    try check(entry.id != "com.tencent.xinWeChat", "新分身标识唯一")
    try store.verify(URL(fileURLWithPath: entry.path), id: entry.id); count += 1; print("PASS 创建后严格签名校验")
    try check(try store.records().count == 1, "登记持久化")
    let loc = URL(fileURLWithPath: entry.path).appendingPathComponent("Contents/Resources/zh-Hans.lproj/InfoPlist.strings")
    let locMeta = try PropertyListSerialization.propertyList(from: Data(contentsOf: loc), options: [], format: nil) as! [String: Any]
    try check(locMeta["CFBundleDisplayName"] as? String == name, "更新本地化显示名")
    try mustFail("阻止操作原版路径") { try store.validate(Instance(id: entry.id, name: "bad", path: fixture.path, managed: true)) }
    let symlink = store.apps.appendingPathComponent("link.app")
    try fm.createSymbolicLink(at: symlink, withDestinationURL: fixture)
    try mustFail("阻止符号链接目标") { try store.validate(Instance(id: entry.id, name: "bad", path: symlink.path, managed: true)) }
    try mustFail("阻止原版应用标识") { try store.validate(Instance(id: "com.tencent.xinWeChat", name: "bad", path: entry.path, managed: true)) }
    let oldPlist = try Data(contentsOf: URL(fileURLWithPath: entry.path).appendingPathComponent("Contents/Info.plist"))
    try mustFail("替换失败触发恢复") { _ = try store.install(name: "失败名称", existing: entry, icon: nil, progress: { _ in }, testFailCommit: true, fixture: true) }
    try check(try Data(contentsOf: URL(fileURLWithPath: entry.path).appendingPathComponent("Contents/Info.plist")) == oldPlist, "失败后旧应用逐字节恢复")
    try check(try store.records().first?.name == name, "失败后登记不变")
    let updated = try store.install(name: "微信生活", existing: entry, icon: nil, progress: { _ in }, fixture: true)
    try check(updated.id == entry.id && updated.path == entry.path, "重建保留身份与路径")
    try store.verify(URL(fileURLWithPath: updated.path), id: updated.id); count += 1; print("PASS 重建签名有效")
    try check(try Data(contentsOf: fixture.appendingPathComponent("Contents/Info.plist")) == sourceBefore, "原应用未改动")
    try check(try Data(contentsOf: sentinel) == Data("untouched".utf8), "应用外数据未改动")
    try mustFail("进程超时会结束") { _ = try command("/bin/sleep", ["5"], timeout: 0.1) }
    var wrong = updated; wrong.id = "local.wrong"
    try mustFail("阻止标识异常覆盖") { try store.validate(wrong) }
    let leftovers = try fm.contentsOfDirectory(atPath: store.apps.path).filter { $0.hasPrefix(".wechat-stage-") }
    try check(leftovers.isEmpty, "成功与失败均清理临时应用")
    let archives = try store.listBackups(for: updated)
    try check(archives.count == 1, "成功重建保留可选择的应用备份")
    try store.restore(archives[0], for: updated, progress: { _ in })
    var active = try store.records()[0]
    try check(active.name == name && active.id == updated.id, "回退恢复旧名称并保持账号身份")
    try store.verify(URL(fileURLWithPath: active.path), id: active.id)
    try check(try store.listBackups(for: active).count == 2, "回退前的当前应用也保留备份")
    let activeBefore = try Data(contentsOf: URL(fileURLWithPath: active.path).appendingPathComponent("Contents/Info.plist"))
    let archive = try store.listBackups(for: active)[0]
    try mustFail("回退替换失败触发恢复") { try store.restore(archive, for: active, progress: { _ in }, testFailCommit: true) }
    try check(try Data(contentsOf: URL(fileURLWithPath: active.path).appendingPathComponent("Contents/Info.plist")) == activeBefore, "回退失败后当前应用完整保留")
    try check(store.health(active).code == "healthy", "健康检查识别有效签名")
    var sourceMeta = plist(fixture)
    sourceMeta["CFBundleShortVersionString"] = "9.10"; sourceMeta["CFBundleVersion"] = "2"
    try PropertyListSerialization.data(fromPropertyList: sourceMeta, format: .xml, options: 0).write(to: fixture.appendingPathComponent("Contents/Info.plist"))
    try check(store.health(active).needsUpdate, "版本比较按数字识别9.10高于9.9")
    let currentURL = URL(fileURLWithPath: active.path)
    var currentMeta = plist(currentURL)
    currentMeta["CFBundleShortVersionString"] = "10.0"
    try PropertyListSerialization.data(fromPropertyList: currentMeta, format: .xml, options: 0).write(to: currentURL.appendingPathComponent("Contents/Info.plist"))
    try check(!requiresUpdate(installed: currentURL, source: fixture), "较新的分身不会误报需要降级")
    currentMeta["CFBundleShortVersionString"] = "9.10"; currentMeta["CFBundleVersion"] = "1"
    try PropertyListSerialization.data(fromPropertyList: currentMeta, format: .xml, options: 0).write(to: currentURL.appendingPathComponent("Contents/Info.plist"))
    try check(requiresUpdate(installed: currentURL, source: fixture), "同版本号比较构建号")
    try check(store.health(active).code == "signature", "健康检查识别被修改的签名")
    active = try store.install(name: active.name, existing: active, icon: nil, progress: { _ in }, fixture: true)
    currentMeta = plist(currentURL); currentMeta["CFBundleIdentifier"] = "com.tencent.xinWeChat"
    try PropertyListSerialization.data(fromPropertyList: currentMeta, format: .xml, options: 0).write(to: currentURL.appendingPathComponent("Contents/Info.plist"))
    try check(store.health(active).code == "identity", "识别被官方标识覆盖的分身")
    try mustFail("普通修复不能越过标识保护") { _ = try store.install(name: active.name, existing: active, icon: nil, progress: { _ in }, fixture: true) }
    active = try store.install(name: active.name, existing: active, icon: nil, progress: { _ in }, fixture: true, restoreIdentity: true)
    try check(store.health(active).code == "healthy", "专用恢复流程修复身份并重新校验")
    try check(active.id == updated.id, "身份恢复保持原登记标识")
    var badBackup = try store.listBackups(for: active)[0]; badBackup.token = "../escape"
    try mustFail("拒绝非法备份路径") { _ = try store.backupURL(badBackup) }
    var otherEntry = active; otherEntry.id = "local.other"
    try mustFail("拒绝将备份恢复给其他分身") { try store.restore(archive, for: otherEntry, progress: { _ in }) }
    let away = base.appendingPathComponent("temporarily-moved.app")
    try fm.moveItem(at: currentURL, to: away)
    try check(store.health(active).code == "missing", "应用缺失时提示恢复")
    active = try store.install(name: active.name, existing: active, icon: nil, progress: { _ in }, fixture: true)
    try check(active.id == updated.id, "恢复缺失应用仍使用原身份")
    store.record("测试操作", status: "失败", detail: "模拟错误")
    try check(store.recentRecords().contains { $0.action == "测试操作" && $0.status == "失败" }, "操作结果持久记录")
    let reopened = try Store(base: base, source: fixture)
    try check(!reopened.recentRecords().isEmpty && !(try reopened.listBackups(for: active)).isEmpty, "重启后备份和日志可读")
    try check(try Data(contentsOf: sentinel) == Data("untouched".utf8), "备份回退与身份恢复均不修改数据")
    try mustFail("拒绝导入原版微信") { _ = try store.importInstance(fixture) }
    let externalRoot = base.appendingPathComponent("外部副本")
    try fm.createDirectory(at: externalRoot, withIntermediateDirectories: true)
    let external = externalRoot.appendingPathComponent("生活微信.app")
    try fm.copyItem(at: URL(fileURLWithPath: active.path), to: external)
    try mustFail("拒绝导入重复应用标识") { _ = try store.importInstance(external) }
    var externalMeta = plist(external)
    externalMeta["CFBundleIdentifier"] = "local.test.imported.instance"
    externalMeta["CFBundleDisplayName"] = "生活微信"
    try PropertyListSerialization.data(fromPropertyList: externalMeta, format: .xml, options: 0).write(to: external.appendingPathComponent("Contents/Info.plist"))
    _ = try requireCommand("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", external.path])
    let externalBefore = try Data(contentsOf: external.appendingPathComponent("Contents/Info.plist"))
    let imported = try store.importInstance(external)
    try check(imported.managed && imported.name == "生活微信", "支持导入其他目录及中文命名分身")
    try check(try Data(contentsOf: external.appendingPathComponent("Contents/Info.plist")) == externalBefore, "导入不修改已有应用")
    try store.validate(imported); count += 1; print("PASS 导入后的应用通过维护路径检查")
    try mustFail("重复导入给出明确错误") { _ = try store.importInstance(external) }
    let externalLink = externalRoot.appendingPathComponent("链接.app")
    try fm.createSymbolicLink(at: externalLink, withDestinationURL: external)
    try mustFail("拒绝导入符号链接") { _ = try store.importInstance(externalLink) }
    let forbiddenBackup = try store.backupURL(store.listBackups(for: active)[0])
    try mustFail("不能把应用备份当作新分身导入") { _ = try store.importInstance(forbiddenBackup) }
    var failing = active; failing.id = "local.batch.invalid"
    var unmanaged = active; unmanaged.id = "local.batch.unmanaged"; unmanaged.managed = false
    let batch = store.batchMaintain([active, failing, imported, unmanaged, imported], progress: { _ in }, fixture: true, isRunning: { $0.id == active.id })
    try check(batch.map { $0.status } == ["跳过", "失败", "成功", "跳过", "跳过"], "批量逐项处理失败隔离及运行状态保护")
    try check(!store.listBackups(for: imported).isEmpty, "批量维护为已导入应用保留备份")
    try check(store.recentRecords().contains { $0.action.contains("批量维护") && $0.status == "失败" }, "批量失败单独记录")
    try check(try Data(contentsOf: sentinel) == Data("untouched".utf8), "导入及批量维护不修改应用外数据")
    let beforeLowSpace = try Data(contentsOf: URL(fileURLWithPath: active.path).appendingPathComponent("Contents/Info.plist"))
    store.spaceOverride = 0
    try mustFail("空间不足在复制前中止") { _ = try store.install(name: active.name, existing: active, icon: nil, progress: { _ in }, fixture: true) }
    store.spaceOverride = nil
    try check(try Data(contentsOf: URL(fileURLWithPath: active.path).appendingPathComponent("Contents/Info.plist")) == beforeLowSpace, "空间预检失败不替换应用")
    try check(try store.pendingTransactions().isEmpty, "空间预检失败不遗留事务")
    let originalOrder = try store.records().map { $0.id }
    try store.reorder(imported, offset: -1)
    try check(try store.records().first?.id == imported.id, "自定义排序持久化")
    try store.reorder(imported, offset: 1)
    try check(try store.records().map { $0.id } == originalOrder, "排序可恢复且身份不变")
    let png = base.appendingPathComponent("preview.png")
    try generateAppIcon(png.path)
    active = try store.install(name: active.name, existing: active, icon: png, progress: { _ in }, fixture: true)
    try check(active.icon != nil && store.health(active).code == "healthy", "自定义图标转换并重新签名")
    let exportedData = try store.exportConfiguration()
    let exported = try JSONDecoder().decode(ExportedConfiguration.self, from: exportedData)
    try check(exported.profiles.first?.identifier == active.id && exported.profiles.first?.iconBase64 != nil, "配置导出保留顺序身份和图标")
    try check(!String(data: exportedData, encoding: .utf8)!.contains(base.path), "配置导出不包含本机路径")
    let trashChoice = try store.listBackups(for: active)[0]
    let oldCount = try store.listBackups(for: active).count
    try store.trashBackup(trashChoice, testTrash: base.appendingPathComponent("TestTrash"))
    try check(try store.listBackups(for: active).count == oldCount - 1, "只清理用户选择的一份备份")
    try check(fm.fileExists(atPath: active.path), "清理备份不移除当前应用")
    func prepareTransaction(_ entry: Instance) throws -> Transaction {
        let stage = URL(fileURLWithPath: entry.path).deletingLastPathComponent().appendingPathComponent(".wechat-stage-" + UUID().uuidString + ".app")
        try fm.copyItem(at: URL(fileURLWithPath: entry.path), to: stage)
        var metadata = plist(stage)
        metadata["CFBundleName"] = "中断后新应用"; metadata["CFBundleDisplayName"] = "中断后新应用"
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0).write(to: stage.appendingPathComponent("Contents/Info.plist"))
        _ = try requireCommand("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", stage.path])
        var next = entry; next.name = "中断后新应用"
        let transaction = Transaction(token: UUID().uuidString, entry: next, previous: entry, stage: stage.path, codeHash: try store.codeHash(stage))
        try fm.createDirectory(at: store.transactionsRoot, withIntermediateDirectories: true)
        try JSONEncoder().encode(transaction).write(to: store.transactionURL(transaction.token), options: .atomic)
        return transaction
    }
    let untouchedTransaction = try prepareTransaction(active)
    try check(store.maintenanceJournalNotice() == .pending(1), "有效中断记录给出待恢复数量")
    _ = try store.recover(untouchedTransaction)
    try check(try store.records().first?.name == active.name, "中断于替换前时保留旧应用与登记")
    try check(try store.pendingTransactions().isEmpty, "成功恢复后清除事务")
    try check(store.maintenanceJournalNotice() == nil, "清除中断记录后不再提示")
    let unreadableJournal = store.transactionsRoot.appendingPathComponent("broken.json")
    let unreadableContents = Data("{ malformed transaction".utf8)
    let readableJournal = try prepareTransaction(active)
    try unreadableContents.write(to: unreadableJournal)
    try check(store.maintenanceJournalNotice() == .unreadable, "损坏中断记录在主窗口显示恢复提示")
    let mixedJournal = store.scanMaintenanceJournal()
    try check(!mixedJournal.canRecover && mixedJournal.rows.contains { $0.filename == "broken.json" && $0.transaction == nil && $0.issue != nil } && mixedJournal.rows.contains { $0.transaction == readableJournal && $0.issue == nil }, "混合扫描仍显示可读记录并且禁止恢复")
    do {
        _ = try store.pendingTransactions()
        throw ManagerError("TEST FAILED: 损坏记录被当成有效事务")
    } catch {
        try check(error.localizedDescription.contains("broken.json"), "恢复入口诊断包含损坏记录文件名")
    }
    let journalAppInfo = URL(fileURLWithPath: active.path).appendingPathComponent("Contents/Info.plist")
    let beforeBlockedRecovery = try Data(contentsOf: journalAppInfo)
    try mustFail("确认后扫描到损坏记录会拒绝恢复可读事务") { _ = try store.recover(readableJournal) }
    try mustFail("存在损坏记录时拒绝移除分身") { try store.remove(active) }
    try check(try Data(contentsOf: journalAppInfo) == beforeBlockedRecovery && fm.fileExists(atPath: readableJournal.stage), "损坏记录拦截后应用与临时副本均保留")
    try check(try Data(contentsOf: unreadableJournal) == unreadableContents, "扫描损坏中断记录时保留原文件")
    try fm.removeItem(at: unreadableJournal)
    var conflictingJournal = readableJournal
    conflictingJournal.token = UUID().uuidString
    conflictingJournal.entry.id = "local.yuan.conflicting-transaction"
    conflictingJournal.previous = nil
    let conflictURL = try store.transactionURL(conflictingJournal.token)
    try JSONEncoder().encode(conflictingJournal).write(to: conflictURL, options: .atomic)
    let conflictedReport = store.scanMaintenanceJournal()
    try check(!conflictedReport.canRecover && conflictedReport.rows.count == 2 && conflictedReport.rows.allSatisfy { $0.issue?.contains("重叠路径") == true }, "两个可读记录影响重叠路径时逐条标注冲突")
    try mustFail("冲突记录阻止任何一个相关事务恢复") { _ = try store.recover(readableJournal) }
    try fm.removeItem(at: conflictURL)
    try store.requireNoPendingMaintenance(for: imported)
    try mustFail("可读中断记录仅阻止相关分身维护") { try store.requireNoPendingMaintenance(for: active) }
    _ = try store.recover(readableJournal)
    let journalAlias = store.transactionsRoot.appendingPathComponent("linked.json")
    try fm.createSymbolicLink(atPath: journalAlias.path, withDestinationPath: sentinel.path)
    try check(store.maintenanceJournalNotice() == .unreadable, "中断记录扫描拒绝符号链接")
    try fm.removeItem(at: journalAlias)
    let movedTransaction = try prepareTransaction(active)
    func archiveForTransaction(_ transaction: Transaction) throws {
        let folder = store.backupsRoot.appendingPathComponent(transaction.token)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let b = Backup(token: transaction.token, entry: active, version: appVersion(URL(fileURLWithPath: active.path)), build: "2", date: Date())
        try JSONEncoder().encode(b).write(to: folder.appendingPathComponent("record.json"))
        try fm.moveItem(at: URL(fileURLWithPath: active.path), to: folder.appendingPathComponent("Application.app"))
    }
    try archiveForTransaction(movedTransaction)
    _ = try store.recover(movedTransaction)
    try check(store.health(active).code == "healthy", "中断于旧应用移走后可恢复原应用")
    let installedTransaction = try prepareTransaction(active)
    try archiveForTransaction(installedTransaction)
    try fm.moveItem(at: URL(fileURLWithPath: installedTransaction.stage), to: URL(fileURLWithPath: active.path))
    _ = try store.recover(installedTransaction)
    active = try store.records().first { $0.id == active.id }!
    try check(active.name == "中断后新应用", "中断于登记前时验证新应用并补齐登记")
    let unsafeTransaction = try prepareTransaction(active)
    var unsafe = unsafeTransaction; unsafe.stage = fixture.path
    try JSONEncoder().encode(unsafe).write(to: store.transactionURL(unsafe.token), options: .atomic)
    try mustFail("中断恢复拒绝异常临时路径") { _ = try store.recover(unsafe) }
    try fm.removeItem(at: store.transactionURL(unsafe.token)); try fm.removeItem(at: URL(fileURLWithPath: unsafeTransaction.stage))
    try check(try Data(contentsOf: sentinel) == Data("untouched".utf8), "空间预检、排序导出及中断恢复不修改聊天数据哨兵")
    var samples: [Backup] = []
    for i in 0..<5 {
        samples.append(Backup(token: UUID().uuidString, entry: active, version: i < 4 ? "1.0" : "0.9", build: "1", date: Date(timeIntervalSince1970: Double(100 - i))))
    }
    let suggested = suggestedBackupTokens(samples)
    try check(!suggested.contains(samples[0].token) && !suggested.contains(samples[1].token), "备份策略保护每分身最新两份")
    try check(suggested.contains(samples[2].token) && suggested.contains(samples[3].token) && !suggested.contains(samples[4].token), "只建议清理重复旧版本，保护唯一旧版本")
    let recentBackups = try store.listBackups(for: active)
    if let selectedBackup = recentBackups.first {
        let result = store.trashSelectedBackups([selectedBackup, selectedBackup], testTrash: base.appendingPathComponent("PolicyTrash"))
        try check(result.map { $0.status } == ["成功", "跳过"], "批量备份清理去重且逐项返回")
    }
    let managerBase = base.appendingPathComponent("ManagerTest")
    try fm.createDirectory(at: managerBase, withIntermediateDirectories: true)
    let updater = ManagerUpdater(base: managerBase)
    func managerFixture(_ name: String, version: String) throws -> URL {
        let app = managerBase.appendingPathComponent(name + ".app")
        try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try fm.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL, to: app.appendingPathComponent("Contents/MacOS/WeChatInstances"))
        let values: [String: Any] = ["CFBundleIdentifier": "local.yuan.WeChatInstances", "CFBundleExecutable": "WeChatInstances", "CFBundlePackageType": "APPL", "CFBundleShortVersionString": version, "CFBundleVersion": "1", "ManagerUpdateProtocol": "1"]
        try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        _ = try requireCommand("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", app.path])
        return app
    }
    let managerOld = try managerFixture("Old", version: "1.0")
    let managerNew = try managerFixture("New", version: "2.0")
    try fm.copyItem(at: managerOld, to: updater.target)
    try mustFail("管理器升级拒绝降级或同版本") { _ = try updater.prepare(managerOld, parentPID: 0) }
    let failedTicket = try updater.prepare(managerNew, parentPID: 0)
    try mustFail("管理器新版启动未确认时回退") { try updater.finish(failedTicket, waitForParent: false, launch: { _, _ in false }) }
    try check(appVersion(updater.target) == "1.0", "管理器失败升级恢复旧版本")
    let ticket = try updater.prepare(managerNew, parentPID: 0)
    try updater.finish(ticket, waitForParent: false, launch: { app, _ in appVersion(app) == "2.0" })
    try check(appVersion(updater.target) == "2.0", "管理器完成升级并校验版本")
    try check(fm.fileExists(atPath: ticket.deletingLastPathComponent().appendingPathComponent("Previous.app").path), "管理器升级保留旧版备份")
    try mustFail("拒绝非协议管理器应用") { try updater.verify(fixture) }
    try check(try Data(contentsOf: sentinel) == Data("untouched".utf8), "管理器升级不触及微信数据")
    let restoreBase = base.appendingPathComponent("ConfigRestore")
    let restoreStore = try Store(base: restoreBase, source: fixture)
    let plan = try restoreStore.planConfiguration(exportedData)
    try check(plan.additions.count == exported.profiles.count && plan.additions.allSatisfy { $0.awaitingApp == true }, "配置预览将缺失应用标记为待关联")
    try check(try restoreStore.records().isEmpty, "配置预览不写入登记")
    try restoreStore.applyConfiguration(plan)
    let restoredRecords = try restoreStore.records()
    try check(restoredRecords.map { $0.id } == exported.profiles.map { $0.identifier }, "配置恢复保持原标识及顺序")
    try check(restoredRecords.allSatisfy { !fm.fileExists(atPath: $0.path) }, "导入配置不会自动创建或启动微信")
    try check(restoredRecords.first?.icon != nil, "配置恢复携带自定义图标")
    let repeatPlan = try restoreStore.planConfiguration(exportedData)
    try check(repeatPlan.additions.isEmpty && repeatPlan.skipped.count == restoredRecords.count, "重复导入保留已有分身")
    var invalidConfig = exported
    invalidConfig.profiles[0].identifier = "com.tencent.xinWeChat"
    try mustFail("拒绝配置使用原版标识") { _ = try restoreStore.planConfiguration(JSONEncoder().encode(invalidConfig)) }
    invalidConfig = exported; invalidConfig.profiles.append(exported.profiles[0])
    try mustFail("拒绝配置重复标识及排序") { _ = try restoreStore.planConfiguration(JSONEncoder().encode(invalidConfig)) }
    invalidConfig = exported; invalidConfig.formatVersion = 99
    try mustFail("拒绝未知配置格式") { _ = try restoreStore.planConfiguration(JSONEncoder().encode(invalidConfig)) }
    invalidConfig = exported; invalidConfig.profiles[0].iconBase64 = Data("not-an-icon".utf8).base64EncodedString()
    try mustFail("拒绝无效配置图标") { _ = try restoreStore.planConfiguration(JSONEncoder().encode(invalidConfig)) }
    let another = ExportedConfiguration(formatVersion: 1, application: "微信分身管理器", profiles: [ExportedProfile(name: "新配置", identifier: "local.test.additional", order: 0)])
    let stale = try restoreStore.planConfiguration(JSONEncoder().encode(another))
    try restoreStore.reorder(restoredRecords.last!, offset: -1)
    try mustFail("预览后登记变化会阻止导入") { try restoreStore.applyConfiguration(stale) }
    let linkRoot = restoreBase.appendingPathComponent("外部")
    try fm.createDirectory(at: linkRoot, withIntermediateDirectories: true)
    let linkApp = linkRoot.appendingPathComponent("原分身.app")
    // Exported active profile came from the earlier fixture; copy it without changing its identity.
    let profileToLink = restoredRecords.first!
    let sourceRecord = try store.records().first { $0.id == profileToLink.id }!
    try fm.copyItem(at: URL(fileURLWithPath: sourceRecord.path), to: linkApp)
    let linked = try restoreStore.importInstance(linkApp)
    try check(linked.id == profileToLink.id && linked.awaitingApp == false && linked.path == linkApp.path, "缺失配置可关联原分身且保持身份")
    let ownScanRoot = base.appendingPathComponent("ConfigScan")
    let scanStore = try Store(base: ownScanRoot, source: fixture)
    let foundApp = scanStore.apps.appendingPathComponent("Found.app")
    try fm.copyItem(at: URL(fileURLWithPath: sourceRecord.path), to: foundApp)
    let foundPlan = try scanStore.planConfiguration(exportedData)
    try check(foundPlan.additions.first { $0.id == sourceRecord.id }?.path == foundApp.path, "恢复配置能定位管理目录的原应用")
    let sessionA = ManagerSession(); let sessionB = ManagerSession()
    try check(try sessionA.acquire(in: base.appendingPathComponent("Session")), "首个管理器可取得会话锁")
    try check(try !sessionB.acquire(in: base.appendingPathComponent("Session")), "重复管理器会话被阻止")
    sessionA.release()
    try check(try sessionB.acquire(in: base.appendingPathComponent("Session")), "退出后可重新取得会话锁")
    sessionB.release()
    try check(try Data(contentsOf: sentinel) == Data("untouched".utf8), "配置恢复与会话保护不修改聊天数据")
    let recoveryBase = base.appendingPathComponent("RegistryRecovery")
    let recoveryStore = try Store(base: recoveryBase, source: fixture)
    let recoveryEntry = Instance(id: "local.test.registry", name: "配置恢复测试", path: recoveryStore.apps.appendingPathComponent("Profile.app").path, managed: true, awaitingApp: true)
    try recoveryStore.save([recoveryEntry])
    try check(try recoveryStore.listRegistrySnapshots().count == 1, "首次保存即保留有效管理配置快照")
    try recoveryStore.ensureRegistrySnapshot()
    try check(try recoveryStore.listRegistrySnapshots().count == 1, "相同管理配置不重复保存快照")
    let recoverySnapshot = try recoveryStore.listRegistrySnapshots()[0]
    try Data("{ damaged registry".utf8).write(to: recoveryStore.registry)
    try mustFail("损坏管理配置明确拒绝读取") { _ = try recoveryStore.records() }
    try mustFail("普通保存不能覆盖损坏管理配置") { try recoveryStore.save([]) }
    try recoveryStore.restoreRegistry(recoverySnapshot)
    try check(try recoveryStore.records() == [recoveryEntry], "选择有效快照可恢复损坏管理配置")
    let preserved = try fm.contentsOfDirectory(at: recoveryStore.registryBackups, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("BeforeRestore-") }
    try check(!preserved.isEmpty && (try Data(contentsOf: preserved[0])) == Data("{ damaged registry".utf8), "恢复前保留原始损坏文件")
    var maliciousSnapshot = recoverySnapshot; maliciousSnapshot.token = "../outside"
    try mustFail("配置恢复拒绝非法快照标识") { try recoveryStore.restoreRegistry(maliciousSnapshot) }
    let brokenSnapshot = recoveryStore.registryBackups.appendingPathComponent("registry-" + UUID().uuidString + ".json")
    try Data("bad".utf8).write(to: brokenSnapshot)
    try check(try recoveryStore.listRegistrySnapshots().count == 1, "快照列表忽略损坏快照文件")
    var invalidRegistryEntry = recoveryEntry; invalidRegistryEntry.id = "com.tencent.xinWeChat"
    try mustFail("配置快照拒绝原版微信标识") { _ = try recoveryStore.decodeRegistry(JSONEncoder().encode([invalidRegistryEntry])) }
    try check(try updater.lastOutcome()?.status == "成功", "成功升级结果持久保存")
    let managerThird = try managerFixture("Third", version: "3.0")
    let failureOutcomeTicket = try updater.prepare(managerThird, parentPID: 0)
    try mustFail("升级启动失败留下可查询结果") { try updater.finish(failureOutcomeTicket, waitForParent: false, launch: { _, _ in false }) }
    let outcome = try updater.lastOutcome()
    try check(outcome?.status == "失败" && outcome?.detail.contains("已恢复旧管理器") == true, "升级失败结果说明回退状态")
    try check(appVersion(updater.target) == "2.0", "升级记录增强不影响旧版回退")
    try check(try Data(contentsOf: sentinel) == Data("untouched".utf8), "配置快照恢复与升级记录不修改聊天数据")
    let listA = Instance(id: "local.list.a", name: "微信工作", path: "/tmp/a.app", managed: true)
    let listB = Instance(id: "local.list.b", name: "WeChat Life", path: "/tmp/b.app", managed: true)
    let listC = Instance(id: "local.list.c", name: "待恢复", path: "/tmp/c.app", managed: true, awaitingApp: true)
    let list = [listA, listB, listC]
    let isRunning: (Instance) -> Bool = { $0.id == listA.id }
    let attention: (Instance) -> Bool = { $0.id == listC.id }
    try check(filterProfiles(list, query: "工作", filter: .all, running: isRunning, attention: attention) == [listA], "分身搜索支持中文名称")
    try check(filterProfiles(list, query: "wechat", filter: .all, running: isRunning, attention: attention) == [listB], "分身搜索忽略英文大小写")
    try check(filterProfiles(list, query: "   ", filter: .all, running: isRunning, attention: attention) == list, "空搜索保留全部分身及顺序")
    try check(filterProfiles(list, query: "", filter: .running, running: isRunning, attention: attention) == [listA], "运行状态筛选不混入停止分身")
    try check(filterProfiles(list, query: "", filter: .stopped, running: isRunning, attention: attention) == [listB, listC], "未运行状态筛选保持顺序")
    try check(filterProfiles(list, query: "", filter: .attention, running: isRunning, attention: attention) == [listC], "需处理筛选包含待恢复分身")
    try check(filterProfiles(list, query: "Life", filter: .running, running: isRunning, attention: attention).isEmpty, "搜索与状态组合不误匹配")
    try check(list == [listA, listB, listC], "搜索筛选不修改原始登记")
    var task = TaskFeedback(title: "测试任务", now: 100)
    task.progress("复制", now: 102); task.progress("复制", now: 103)
    try check(task.stages.count == 1, "重复阶段不膨胀任务详情")
    task.progress("校验", now: 106)
    try check(task.elapsed(now: 109) == 9 && task.stages.last?.1 == 6, "任务与阶段使用独立于系统日期的耗时")
    task.finish(success: false, text: "失败现场已保留", now: 112)
    try check(task.elapsed(now: 999) == 12 && !task.isRunning, "任务结束后耗时冻结")
    task.progress("不应出现", now: 114); task.finish(success: true, text: "误写", now: 115)
    try check(task.succeeded == false && task.result == "失败现场已保留" && task.stages.count == 2, "结束任务拒绝迟到进度和结果覆盖")
    try check(task.text(now: 999).contains("失败现场已保留") && task.text().contains("未完成"), "失败详情包含可复制的实际结果")
    var many = TaskFeedback(title: "批量任务", now: 0)
    for index in 0..<100 { many.progress("阶段 \(index)", now: Double(index)) }
    try check(many.stages.count == 64 && many.stages.last?.0 == "阶段 99", "任务阶段保留最近64项防止无限增长")
    try check(taskDuration(3661) == "1 小时 1 分 1 秒" && taskDuration(-1) == "0 秒", "耗时格式覆盖长任务及负值保护")
    try check(visibleProfileSelection([listA], preferred: listB.id, current: listB.id) == listA.id, "筛选隐藏原选择时使用可见临时选择")
    try check(visibleProfileSelection(list, preferred: listB.id, current: listA.id) == listB.id, "清除筛选恢复用户原选择")
    try check(visibleProfileSelection([], preferred: listB.id, current: listA.id) == nil, "空结果没有可操作的隐藏分身")
    try check(visibleProfileSelection(list, preferred: "已移除", current: listC.id) == listC.id, "已移除的记忆选择不覆盖有效当前选择")
    try check(visibleProfileSelection(list, preferred: listA.id, current: listB.id) == listA.id, "用户明确选择优先于临时选择")
    let appearanceRoot = base.appendingPathComponent("AppearanceTests")
    try fm.createDirectory(at: appearanceRoot, withIntermediateDirectories: true)
    let appearanceSource = appearanceRoot.appendingPathComponent("WeChat.app")
    try fm.copyItem(at: fixture, to: appearanceSource)
    let appearanceStore = try Store(base: appearanceRoot, source: appearanceSource)
    var appearanceEntry = try appearanceStore.install(name: "外观原名", existing: nil, icon: nil, progress: { _ in }, fixture: true)
    let initialAppearanceApp = URL(fileURLWithPath: appearanceEntry.path)
    var originalAppearanceMeta = plist(initialAppearanceApp)
    originalAppearanceMeta["SUEnableAutomaticChecks"] = true; originalAppearanceMeta["SUAutomaticallyUpdate"] = true
    try PropertyListSerialization.data(fromPropertyList: originalAppearanceMeta, format: .xml, options: 0).write(to: initialAppearanceApp.appendingPathComponent("Contents/Info.plist"))
    _ = try requireCommand("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", "--timestamp=none", initialAppearanceApp.path])
    let originalAppearanceVersion = appVersion(URL(fileURLWithPath: appearanceEntry.path))
    var nextMeta = plist(appearanceSource)
    nextMeta["CFBundleShortVersionString"] = "99.0"
    try PropertyListSerialization.data(fromPropertyList: nextMeta, format: .xml, options: 0).write(to: appearanceSource.appendingPathComponent("Contents/Info.plist"))
    appearanceEntry = try appearanceStore.install(name: "外观新名", existing: appearanceEntry, icon: png, progress: { _ in }, fixture: true, appearanceOnly: true)
    try check(appVersion(URL(fileURLWithPath: appearanceEntry.path)) == originalAppearanceVersion, "修改外观不随官方新版本升级微信")
    try check(plist(URL(fileURLWithPath: appearanceEntry.path))["SUEnableAutomaticChecks"] as? Bool == true && plist(URL(fileURLWithPath: appearanceEntry.path))["SUAutomaticallyUpdate"] as? Bool == true, "外观修改保留原有自动更新元数据")
    try check(appearanceEntry.name == "外观新名" && appearanceEntry.icon != nil && appearanceStore.health(appearanceEntry).code == "healthy", "外观修改保存名称图标并通过签名检查")
    try check(try appearanceStore.listBackups(for: appearanceEntry).count == 1, "仅改外观仍保留原应用备份")
    let appearanceBeforeFailure = try Data(contentsOf: URL(fileURLWithPath: appearanceEntry.path).appendingPathComponent("Contents/Info.plist"))
    try mustFail("外观替换失败触发回退") { _ = try appearanceStore.install(name: "不应保存", existing: appearanceEntry, icon: nil, progress: { _ in }, testFailCommit: true, fixture: true, appearanceOnly: true) }
    try check(try Data(contentsOf: URL(fileURLWithPath: appearanceEntry.path).appendingPathComponent("Contents/Info.plist")) == appearanceBeforeFailure && appearanceStore.records().first?.name == "外观新名", "外观失败后恢复应用及原登记")
    nextMeta["CFBundleShortVersionString"] = "1.0"
    try PropertyListSerialization.data(fromPropertyList: nextMeta, format: .xml, options: 0).write(to: appearanceSource.appendingPathComponent("Contents/Info.plist"))
    appearanceEntry = try appearanceStore.install(name: "不降级", existing: appearanceEntry, icon: nil, progress: { _ in }, fixture: true, appearanceOnly: true)
    try check(appVersion(URL(fileURLWithPath: appearanceEntry.path)) == originalAppearanceVersion, "修改外观不随较旧官方应用降级")
    try fm.moveItem(at: appearanceSource, to: appearanceRoot.appendingPathComponent("Unavailable.app"))
    appearanceEntry = try appearanceStore.install(name: "无官方也可改名", existing: appearanceEntry, icon: nil, progress: { _ in }, fixture: true, appearanceOnly: true)
    try check(appearanceEntry.name == "无官方也可改名", "修改外观不依赖官方应用存在")
    try mustFail("外观模式不能用于新建分身") { _ = try appearanceStore.install(name: "无源", existing: nil, icon: nil, progress: { _ in }, fixture: true, appearanceOnly: true) }
    try mustFail("外观模式不能同时恢复异常身份") { _ = try appearanceStore.install(name: "异常身份", existing: appearanceEntry, icon: nil, progress: { _ in }, fixture: true, restoreIdentity: true, appearanceOnly: true) }
    let appearanceApp = URL(fileURLWithPath: appearanceEntry.path)
    try Data("changed".utf8).write(to: appearanceApp.appendingPathComponent("Contents/Resources/tamper"))
    try mustFail("外观修改拒绝签名已损坏的源应用") { _ = try appearanceStore.install(name: "不能重签掩盖损坏", existing: appearanceEntry, icon: nil, progress: { _ in }, fixture: true, appearanceOnly: true) }
    try fm.removeItem(at: appearanceApp)
    try mustFail("外观修改不能隐式重建缺失应用") { _ = try appearanceStore.install(name: "不能重建", existing: appearanceEntry, icon: nil, progress: { _ in }, fixture: true, appearanceOnly: true) }
    try check(try Data(contentsOf: sentinel) == Data("untouched".utf8), "外观版本保护不修改应用外数据")
    let cleanupBase = base.resolvingSymlinksInPath().appendingPathComponent("CleanupTests")
    let cleanupStore = try Store(base: cleanupBase, source: fixture)
    let iconFolder = cleanupStore.support.appendingPathComponent("Icons")
    try fm.createDirectory(at: iconFolder, withIntermediateDirectories: true)
    let unreferenced = iconFolder.appendingPathComponent(UUID().uuidString + ".icns")
    let referenced = iconFolder.appendingPathComponent(UUID().uuidString + ".icns")
    for icon in [unreferenced, referenced] { try Data("icon fixture".utf8).write(to: icon) }
    var iconEntry = active
    iconEntry.icon = referenced.path
    try cleanupStore.save([iconEntry])
    try cleanupStore.save([])
    try check(try cleanupStore.unusedIcons().map { $0.url.path } == [unreferenced.path], "图标清理保留历史快照引用")
    let iconInventory = try cleanupStore.iconInventory()
    try check(iconInventory.contains { $0.item.url.path == referenced.path && $0.protectionReason == "管理配置快照仍在使用" && ($0.allocatedBytes ?? 0) > 0 }, "图标盘点显示快照保护原因和占用")
    let candidateIcon = try cleanupStore.unusedIcons()[0]
    iconEntry.icon = unreferenced.path
    try cleanupStore.save([iconEntry])
    try mustFail("清理前重新核对图标引用") { try cleanupStore.trashUnusedIcon(candidateIcon) }
    try Data("invalid".utf8).write(to: cleanupStore.registryBackups.appendingPathComponent("BeforeRestore-damaged.json"))
    try mustFail("存在无法解析的快照时保留图标") { _ = try cleanupStore.unusedIcons() }

    let cleanupUpdater = ManagerUpdater(base: cleanupBase)
    func createManagerBackup(offset: TimeInterval, pending: Bool = false) throws -> URL {
        let folder = cleanupUpdater.root.appendingPathComponent(UUID().uuidString)
        let previous = folder.appendingPathComponent("Previous.app")
        let contents = previous.appendingPathComponent("Contents")
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        let metadata = ["CFBundleIdentifier": "local.yuan.WeChatInstances", "CFBundleShortVersionString": "1.0.0"]
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        let ready = folder.appendingPathComponent("ready")
        try Data().write(to: ready)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: offset)], ofItemAtPath: ready.path)
        if pending { try Data().write(to: folder.appendingPathComponent("ticket.json")) }
        return previous
    }
    let oldestManager = try createManagerBackup(offset: 100)
    let referencedManager = try createManagerBackup(offset: 200)
    let latestManager = try createManagerBackup(offset: 300)
    let pendingManager = try createManagerBackup(offset: 400, pending: true)
    cleanupUpdater.saveOutcome(status: "成功", from: "1.0", to: "1.1", detail: referencedManager.path)
    try check(try cleanupUpdater.removableManagerBackups().map { $0.url.path } == [oldestManager.path], "保留最近、升级结果引用及未完成的管理器备份")
    let managerInventory = try cleanupUpdater.managerBackupInventory()
    let managerReasons = Dictionary(uniqueKeysWithValues: managerInventory.map { ($0.item.url.path, $0.protectionReason) })
    try check(managerInventory.count == 4 && managerInventory.allSatisfy { ($0.allocatedBytes ?? 0) > 0 }, "管理器旧版盘点包含受保护项目和实际占用")
    try check(managerReasons[latestManager.path] == .some("最近一次已完成升级的备份") && managerReasons[referencedManager.path] == .some("最近的升级记录仍引用此备份") && managerReasons[pendingManager.path] == .some("升级尚未确认完成"), "管理器旧版盘点逐项说明保留原因")
    let oldestCandidate = try cleanupUpdater.removableManagerBackups()[0]
    cleanupUpdater.saveOutcome(status: "成功", from: "1.0", to: "1.1", detail: oldestManager.path)
    try mustFail("清理前重新核对管理器保留原因") { try cleanupUpdater.trashManagerBackup(oldestCandidate) }
    let approvalBase = base.appendingPathComponent("MaintenanceApprovalTests")
    try fm.createDirectory(at: approvalBase, withIntermediateDirectories: true)
    let approvalSource = approvalBase.appendingPathComponent("WeChat.app")
    try fm.copyItem(at: fixture, to: approvalSource)
    _ = try requireCommand("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", approvalSource.path])
    let approvalStore = try Store(base: approvalBase, source: approvalSource)
    let previewEntry = try approvalStore.install(name: "维护预览", existing: nil, icon: nil, progress: { _ in }, fixture: true)
    let approved = try MaintenanceApproval(store: approvalStore, source: approvalSource, entry: previewEntry)
    let previousSource = approvalBase.appendingPathComponent("PreviousSource.app")
    try fm.moveItem(at: approvalSource, to: previousSource)
    try fm.copyItem(at: previousSource, to: approvalSource)
    try mustFail("目标应用即使版本和签名相同，替换后仍需重新预览") {
        _ = try approvalStore.install(name: previewEntry.name, existing: previewEntry, icon: nil, progress: { _ in }, fixture: true, approval: approved)
    }
    try check(try approvalStore.listBackups(for: previewEntry).isEmpty, "过期预览阻止应用替换及备份变更")
    let refreshed = try MaintenanceApproval(store: approvalStore, source: approvalSource, entry: previewEntry)
    let rebuilt = try approvalStore.install(name: previewEntry.name, existing: previewEntry, icon: nil, progress: { _ in }, fixture: true, approval: refreshed)
    try check(try approvalStore.listBackups(for: rebuilt).count == 1, "重新预览确认后可以正常更新")
    let restoreChoice = try approvalStore.listBackups(for: rebuilt)[0]
    let restoreApproval = try MaintenanceApproval(store: approvalStore, source: approvalStore.backupURL(restoreChoice), entry: rebuilt)
    var renamed = rebuilt
    renamed.name = "登记已变化"
    try approvalStore.save([renamed])
    try mustFail("回退预览拒绝覆盖确认后变化的管理登记") {
        try approvalStore.restore(restoreChoice, for: rebuilt, progress: { _ in }, approval: restoreApproval)
    }
    let idleRow = ProfileRowPresentation(entry: listA, status: "应用可启动", bundleIdentity: 1)
    let runningRow = ProfileRowPresentation(entry: listA, status: "进程运行", bundleIdentity: 1)
    let otherRow = ProfileRowPresentation(entry: listB, status: "应用可启动", bundleIdentity: 2)
    try check(changedProfileRows(from: [idleRow, otherRow], to: [idleRow, otherRow])?.isEmpty == true, "周期检查无变化时不重载列表")
    try check(changedProfileRows(from: [idleRow, otherRow], to: [runningRow, otherRow]) == IndexSet(integer: 0), "进程状态变化只更新受影响行")
    try check(changedProfileRows(from: [idleRow, otherRow], to: [otherRow, idleRow]) == nil, "分身顺序变化时重新同步列表结构")
    print("RESULT: \(count) checks passed. Fake applications only; no real WeChat changes.")
}
func generateAppIcon(_ path: String) throws {
    let image = NSImage(size: NSSize(width: 1024, height: 1024))
    image.lockFocus()
    NSColor(calibratedRed: 0.08, green: 0.46, blue: 0.36, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: 64, y: 64, width: 896, height: 896), xRadius: 195, yRadius: 195).fill()
    NSColor.white.withAlphaComponent(0.36).setFill()
    NSBezierPath(roundedRect: NSRect(x: 190, y: 340, width: 470, height: 410), xRadius: 105, yRadius: 105).fill()
    NSColor.white.setFill()
    NSBezierPath(roundedRect: NSRect(x: 370, y: 225, width: 470, height: 410), xRadius: 105, yRadius: 105).fill()
    let tail = NSBezierPath(); tail.move(to: NSPoint(x: 710, y: 260)); tail.line(to: NSPoint(x: 805, y: 170)); tail.line(to: NSPoint(x: 790, y: 320)); tail.close(); tail.fill()
    NSColor(calibratedRed: 0.08, green: 0.46, blue: 0.36, alpha: 1).setFill()
    for x in [510.0, 690.0] { NSBezierPath(ovalIn: NSRect(x: x - 22, y: 422, width: 44, height: 44)).fill() }
    image.unlockFocus()
    guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else { throw ManagerError("图标生成失败") }
    try png.write(to: URL(fileURLWithPath: path))
}

do {
    if let i = CommandLine.arguments.firstIndex(of: "--finish-manager-update"), CommandLine.arguments.count > i + 1 {
        let updater = ManagerUpdater()
        do { try updater.finish(URL(fileURLWithPath: CommandLine.arguments[i + 1]), launch: { try updater.launchAndConfirm($0, token: $1) }) }
        catch {
            _ = try? command("/usr/bin/open", ["-n", updater.target.path])
            throw error
        }
        exit(0)
    }
    if let i = CommandLine.arguments.firstIndex(of: "--bootstrap-manager-update"), CommandLine.arguments.count > i + 1 {
        let updater = ManagerUpdater()
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "local.yuan.WeChatInstances").allSatisfy({ $0.bundleURL?.standardizedFileURL != updater.target.standardizedFileURL }) else { throw ManagerError("请先退出旧管理器，再升级。") }
        let file = try updater.prepare(URL(fileURLWithPath: CommandLine.arguments[i + 1]), parentPID: 0)
        try updater.finish(file, launch: { try updater.launchAndConfirm($0, token: $1) })
        print("管理器升级并启动确认成功")
        exit(0)
    }
    if CommandLine.arguments.contains("--self-test") { try runTests(); exit(0) }
    if let i = CommandLine.arguments.firstIndex(of: "--make-icon"), CommandLine.arguments.count > i + 1 { try generateAppIcon(CommandLine.arguments[i + 1]); exit(0) }
    let ownBundle = Bundle.main.bundleURL
    let session = ManagerSession()
    let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/WeChatInstances")
    let existing = NSRunningApplication.runningApplications(withBundleIdentifier: "local.yuan.WeChatInstances").first { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && $0.activationPolicy != .prohibited }
    if ownBundle.pathExtension == "app", let existing {
        if let url = existing.bundleURL { _ = try? command("/usr/bin/open", [url.path]) }
        _ = existing.activate(options: [.activateAllWindows]); exit(0)
    }
    guard try session.acquire(in: support) else {
        let until = Date().addingTimeInterval(2)
        while Date() < until {
            if let other = NSRunningApplication.runningApplications(withBundleIdentifier: "local.yuan.WeChatInstances").first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && $0.activationPolicy != .prohibited }) {
                if let url = other.bundleURL { _ = try? command("/usr/bin/open", [url.path]) }
                _ = other.activate(options: [.activateAllWindows]); exit(0)
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw ManagerError("另一个管理器正在启动，请稍后重新打开。")
    }
    let app = NSApplication.shared; app.setActivationPolicy(.regular)
    let store = try Store(); let delegate = Controller(store: store); app.delegate = delegate
    withExtendedLifetime(session) { app.run() }
} catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
