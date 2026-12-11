import AppKit

private enum StorageTableColumn: String, CaseIterable {
    case item = "项目"
    case capacity = "磁盘占用估算"
    case date = "日期"
    case protection = "状态"
}

private struct StorageWindowRow {
    let inventory: StorageInventoryItem
    let isIcon: Bool

    func text(for column: StorageTableColumn) -> String {
        switch column {
        case .item: return inventory.item.title
        case .capacity: return inventory.allocatedBytes.map(readableBytes) ?? "无法测算"
        case .date: return displayDate(inventory.item.modified)
        case .protection: return inventory.protectionReason ?? "可移到废纸篓"
        }
    }
}

final class LocalStorageWindow: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private weak var manager: Controller?
    private let updater = ManagerUpdater()
    private let worker = DispatchQueue(label: "local.yuan.WeChatInstances.storage", qos: .userInitiated)
    private let table = NSTableView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let summary = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private lazy var refreshButton = NSButton(title: "重新扫描", target: self, action: #selector(refreshClick))
    private lazy var trashButton = NSButton(title: "移除所选…", target: self, action: #selector(trashClick))
    private var rows: [StorageWindowRow] = []
    private var scanID: UUID?
    private var removing = false

    init(owner: Controller) {
        self.manager = owner
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 490),
                             styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: panel)
        panel.title = "管理器旧版与图标缓存"
        panel.minSize = NSSize(width: 725, height: 380)
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.center()
        buildContents(in: panel)
    }

    required init?(coder: NSCoder) { nil }

    private func buildContents(in panel: NSWindow) {
        guard let content = panel.contentView else { return }
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 26
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.setAccessibilityLabel("管理器旧版与图标缓存明细")
        let widths: [CGFloat] = [280, 118, 120, 275]
        for (column, width) in zip(StorageTableColumn.allCases, widths) {
            let item = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
            item.title = column.rawValue
            item.width = width
            table.addTableColumn(item)
        }
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.borderType = .bezelBorder

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        status.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        summary.textColor = .secondaryLabelColor
        let top = NSStackView(views: [spinner, status])
        top.spacing = 8

        let hint = NSTextField(wrappingLabelWithString: "磁盘占用为扫描时的估算。文件移到废纸篓后仍可能占用空间。")
        hint.textColor = .secondaryLabelColor
        let openFolder = NSButton(title: "打开管理器备份文件夹", target: self, action: #selector(openFolderClick))
        let actions = NSStackView(views: [refreshButton, openFolder, NSView(), trashButton])
        actions.spacing = 10
        let layout = NSStackView(views: [top, summary, scroll, hint, actions])
        layout.orientation = .vertical
        layout.alignment = .leading
        layout.spacing = 10
        layout.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(layout)
        NSLayoutConstraint.activate([
            layout.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            layout.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            layout.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            layout.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            top.widthAnchor.constraint(equalTo: layout.widthAnchor),
            summary.widthAnchor.constraint(equalTo: layout.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: layout.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
            hint.widthAnchor.constraint(equalTo: layout.widthAnchor),
            actions.widthAnchor.constraint(equalTo: layout.widthAnchor)
        ])
        updateActions()
    }

    func show() {
        let wasVisible = window?.isVisible == true
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        if !wasVisible && !removing { scan() }
    }

    func windowWillClose(_ notification: Notification) {
        scanID = nil
    }

    @objc private func refreshClick() { scan() }

    @objc private func openFolderClick() { manager?.managerBackupsClick() }

    private func scan(message: String? = nil) {
        guard let owner = manager, let window, window.isVisible, scanID == nil, !removing else { return }
        let token = UUID()
        scanID = token
        status.stringValue = message.map { $0 + " 正在更新明细…" } ?? "正在扫描管理器备份和图标…"
        summary.stringValue = "正在核对占用与保护原因。"
        rows.removeAll()
        table.deselectAll(nil)
        table.reloadData()
        spinner.startAnimation(nil)
        updateActions()
        let store = owner.store
        let updater = self.updater
        worker.async {
            var results: [StorageWindowRow] = []
            var warnings: [String] = []
            do { results += try updater.managerBackupInventory().map { StorageWindowRow(inventory: $0, isIcon: false) } }
            catch { warnings.append("管理器备份扫描失败。\n" + error.localizedDescription) }
            do { results += try store.withLock { try store.iconInventory() }.map { StorageWindowRow(inventory: $0, isIcon: true) } }
            catch { warnings.append("图标引用无法核对，本次保留图标。\n" + error.localizedDescription) }
            let scanRows = results
            let scanWarnings = warnings
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scanID == token, self.window?.isVisible == true else { return }
                self.scanID = nil
                self.spinner.stopAnimation(nil)
                self.rows = scanRows
                self.table.reloadData()
                let removable = scanRows.filter { $0.inventory.protectionReason == nil }.count
                let estimate = scanRows.compactMap { $0.inventory.allocatedBytes }.reduce(0, +)
                var details = "\(scanRows.count) 项 · \(removable) 项可移除"
                if !scanRows.isEmpty { details += " · 已测算占用 \(readableBytes(estimate))" }
                self.status.stringValue = message ?? (scanWarnings.isEmpty ? "扫描完成" : "部分项目无法扫描")
                self.summary.stringValue = ([details] + scanWarnings).joined(separator: "\n")
                self.updateActions()
            }
        }
    }

    private var selectedRow: StorageWindowRow? {
        let index = table.selectedRow
        return rows.indices.contains(index) ? rows[index] : nil
    }

    private func updateActions() {
        let idle = scanID == nil && !removing
        refreshButton.isEnabled = idle
        trashButton.isEnabled = idle && selectedRow.map { $0.inventory.protectionReason == nil } == true
    }

    @objc private func trashClick() {
        guard let owner = manager, let window, let row = selectedRow, row.inventory.protectionReason == nil,
              scanID == nil, !removing, window.attachedSheet == nil else { return }
        guard !owner.busy else {
            status.stringValue = "管理器正在处理其他任务，请稍后再移除。"
            return
        }
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = "移除所选项目？"
        confirm.informativeText = row.inventory.item.title + "\n预计占用 \(row.text(for: .capacity))。确认后再次核对状态，再移到废纸篓。"
        confirm.addButton(withTitle: "取消")
        confirm.addButton(withTitle: "移到废纸篓")
        confirm.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn, let self, let owner = self.manager else { return }
            guard !owner.busy, self.scanID == nil, !self.removing else {
                self.status.stringValue = "管理器正在处理其他任务，请稍后再移除。"
                return
            }
            self.removing = true
            self.status.stringValue = "正在核对并移除所选项目…"
            self.updateActions()
            let item = row.inventory.item
            let updater = self.updater
            let success = "已移到废纸篓 · " + item.title
            owner.perform("清理管理器存储", onSuccess: { [weak self] (message: String) in
                self?.finishRemoval(message: message)
            }, onFailure: { [weak self] error in
                self?.finishRemoval(message: "移除未完成 · " + error.localizedDescription)
            }) { _ in
                if row.isIcon { try owner.store.trashUnusedIcon(item) }
                else { try updater.trashManagerBackup(item) }
                return success
            }
        }
    }

    private func finishRemoval(message: String) {
        removing = false
        status.stringValue = message
        updateActions()
        scan(message: message)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableViewSelectionDidChange(_ notification: Notification) { updateActions() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row), let tableColumn,
              let column = StorageTableColumn(rawValue: tableColumn.identifier.rawValue) else { return nil }
        let text = rows[row].text(for: column)
        let label = NSTextField(labelWithString: text)
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = text
        if column == .capacity { label.alignment = .right }
        return label
    }
}

extension Controller {
    @objc func localStorageClick() {
        let storage = localStorageWindow ?? LocalStorageWindow(owner: self)
        localStorageWindow = storage
        storage.show()
    }
}
