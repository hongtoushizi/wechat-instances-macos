import AppKit
import Foundation

enum ProfileListFilter: Int { case all, running, stopped, attention }
func filterProfiles(_ entries: [Instance], query: String, filter: ProfileListFilter, running: (Instance) -> Bool, attention: (Instance) -> Bool) -> [Instance] {
    let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return entries.filter { entry in
        guard query.isEmpty || entry.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil else { return false }
        switch filter {
        case .all: return true
        case .running: return running(entry)
        case .stopped: return !running(entry)
        case .attention: return attention(entry)
        }
    }
}
// A temporary filter must not replace the user's remembered selection.
func visibleProfileSelection(_ entries: [Instance], preferred: String?, current: String?) -> String? {
    if let preferred = preferred, entries.contains(where: { $0.id == preferred }) { return preferred }
    if let current = current, entries.contains(where: { $0.id == current }) { return current }
    return entries.first?.id
}
struct ProfileRowPresentation: Equatable {
    let entry: Instance
    let status: String
    let bundleIdentity: NSNumber?
}

struct ProfileDetailPresentation: Equatable {
    let row: ProfileRowPresentation?
    let hasEntries: Bool
    let busy: Bool
    let advanced: Bool
    let running: Bool
    let checked: Date?
    let healthDetail: String?
    let healthCode: String?
    let canLaunch: Bool?
    let appVersion: String?
    let officialVersion: String?
}

/// A nil result signals that rows were inserted, removed or reordered.
func changedProfileRows(from old: [ProfileRowPresentation], to new: [ProfileRowPresentation]) -> IndexSet? {
    guard old.map({ $0.entry.id }) == new.map({ $0.entry.id }) else { return nil }
    return IndexSet(new.indices.filter { old[$0] != new[$0] })
}

extension Controller {
    func rememberProfileSelection(_ id: String?) {
        guard let id = id else { return }
        selectedID = id; preferredProfileID = id
        UserDefaults.standard.set(id, forKey: "SelectedProfileID")
    }

    func reloadFilteredList() {
        let filter = ProfileListFilter(rawValue: profileFilter.indexOfSelectedItem) ?? .all
        let visible = filterProfiles(entries, query: profileSearch.stringValue, filter: filter, running: { !self.store.running($0.path).isEmpty }, attention: { entry in
            !entry.managed || entry.awaitingApp == true || !self.store.fm.fileExists(atPath: entry.path) || self.healthResults[entry.id]?.code != "healthy" || requiresUpdate(installed: URL(fileURLWithPath: entry.path), source: self.store.source)
        })
        let rows = visible.map { profileRow(for: $0) }
        let changedRows = changedProfileRows(from: displayedProfileRows, to: rows)
        displayedProfileRows = rows
        displayedEntries = visible
        selectedID = visibleProfileSelection(visible, preferred: preferredProfileID, current: selectedID)
        reloadingProfileList = true
        defer { reloadingProfileList = false }
        if let changedRows {
            if !changedRows.isEmpty {
                table.reloadData(forRowIndexes: changedRows, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
            }
        } else {
            table.reloadData()
        }
        let desired = visible.firstIndex(where: { $0.id == selectedID })
        if let desired, table.selectedRowIndexes != IndexSet(integer: desired) {
            table.selectRowIndexes(IndexSet(integer: desired), byExtendingSelection: false)
        } else if desired == nil, table.selectedRow != -1 {
            table.deselectAll(nil)
        }
        render()
    }
    func profileRow(for entry: Instance) -> ProfileRowPresentation {
        let attributes = try? store.fm.attributesOfItem(atPath: entry.path)
        return ProfileRowPresentation(entry: entry, status: state(entry), bundleIdentity: attributes?[.systemFileNumber] as? NSNumber)
    }

    func currentProfileDetail() -> ProfileDetailPresentation {
        let entry = selected
        let health = entry.flatMap { healthResults[$0.id] }
        return ProfileDetailPresentation(
            row: entry.map { profileRow(for: $0) },
            hasEntries: !entries.isEmpty, busy: busy, advanced: showAdvanced,
            running: entry.map { !store.running($0.path).isEmpty } ?? false,
            checked: health?.checked, healthDetail: health?.detail, healthCode: health?.code,
            canLaunch: health?.canLaunch,
            appVersion: entry.map { appVersion(URL(fileURLWithPath: $0.path)) },
            officialVersion: entry.map { _ in appVersion(store.source) }
        )
    }

    @objc func listFilterChanged() { reloadFilteredList() }
    @objc func clearListFilters() {
        profileSearch.stringValue = ""; profileFilter.selectItem(at: 0); reloadFilteredList()
    }
    func recheckAfterOperation(_ title: String) {
        let operations: Set<String> = ["准备分身", "修改名称与图标", "准备修复", "恢复应用备份", "恢复分身身份", "导入已有分身", "导入配置", "恢复管理配置", "恢复中断操作", "批量维护"]
        guard operations.contains(title) else { return }
        DispatchQueue.main.async {
            guard !self.busy, NSApp.modalWindow == nil else { return }
            let affected = self.entries.filter { self.healthResults[$0.id] == nil || $0.id == self.selectedID }
            if !affected.isEmpty { self.checkHealth(affected) }
        }
    }
}

extension Controller: NSMenuItemValidation {
    func installNavigationMenu(in menu: NSMenu) {
        let viewItem = NSMenuItem(); let viewMenu = NSMenu(title: "显示"); viewItem.submenu = viewMenu; menu.addItem(viewItem)
        for (title, action, key) in [("搜索分身", #selector(focusProfileSearch), "f"), ("刷新并检查", #selector(refreshClick), "r"), ("显示全部分身", #selector(showAllProfiles), "0")] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key); item.target = self; viewMenu.addItem(item)
        }
        viewMenu.addItem(.separator())
        let tasks = NSMenuItem(title: "任务详情", action: #selector(taskDetailsClick), keyEquivalent: "t"); tasks.keyEquivalentModifierMask = [.command, .shift]; tasks.target = self; viewMenu.addItem(tasks)
        let windowItem = NSMenuItem(); let windowMenu = NSMenu(title: "窗口"); windowItem.submenu = windowMenu; menu.addItem(windowItem)
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        NSApp.windowsMenu = windowMenu
    }
    @objc func focusProfileSearch() {
        guard NSApp.modalWindow == nil else { return }
        showManager(); window.makeFirstResponder(profileSearch); profileSearch.selectText(nil)
    }
    @objc func showAllProfiles() {
        guard NSApp.modalWindow == nil else { return }
        showManager(); clearListFilters(); window.makeFirstResponder(table)
        if table.selectedRow >= 0 { table.scrollRowToVisible(table.selectedRow) }
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(refreshClick) { return !busy && NSApp.modalWindow == nil }
        if [#selector(focusProfileSearch), #selector(showAllProfiles), #selector(taskDetailsClick)].contains(menuItem.action) { return NSApp.modalWindow == nil }
        return true
    }
}
