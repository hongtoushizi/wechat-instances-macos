import AppKit

final class RecoveryReportWindow: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private weak var manager: Controller?
    private let worker = DispatchQueue(label: "local.yuan.WeChatInstances.recovery-report", qos: .userInitiated)
    private let table = NSTableView()
    private let summary = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private lazy var scanButton = NSButton(title: "重新检查", target: self, action: #selector(scanClick))
    private lazy var recoverButton = NSButton(title: "检查并恢复所选…", target: self, action: #selector(recoverClick))
    private var report: MaintenanceJournalReport?
    private var scanToken: UUID?
    private var recovering = false

    init(manager: Controller) {
        self.manager = manager
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 875, height: 500),
                             styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: panel)
        panel.title = "中断恢复检查"
        panel.minSize = NSSize(width: 690, height: 440)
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
        table.setAccessibilityLabel("中断记录检查结果")
        for (title, width) in [("记录文件", CGFloat(355)), ("分身", CGFloat(152)), ("状态", CGFloat(270))] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(title))
            column.title = title
            column.width = width
            table.addTableColumn(column)
        }
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.borderType = .bezelBorder

        summary.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        detail.textColor = .secondaryLabelColor
        detail.isSelectable = true
        detail.maximumNumberOfLines = 4
        detail.lineBreakMode = .byTruncatingTail
        let hint = NSTextField(wrappingLabelWithString: "请保留中断记录、对应应用及备份。恢复前需退出对应分身，管理器会重新核对记录和应用签名。")
        hint.textColor = .secondaryLabelColor
        let reveal = NSButton(title: "查看记录与备份位置", target: self, action: #selector(revealClick))
        let actions = NSStackView(views: [scanButton, reveal, NSView(), recoverButton])
        actions.spacing = 10
        let layout = NSStackView(views: [summary, scroll, detail, hint, actions])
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
            summary.widthAnchor.constraint(equalTo: layout.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: layout.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
            detail.widthAnchor.constraint(equalTo: layout.widthAnchor),
            hint.widthAnchor.constraint(equalTo: layout.widthAnchor),
            actions.widthAnchor.constraint(equalTo: layout.widthAnchor)
        ])
        updateActions()
    }

    func show() {
        let wasVisible = window?.isVisible == true
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        if !wasVisible && !recovering { scan() }
    }

    func windowWillClose(_ notification: Notification) {
        scanToken = nil
    }

    @objc private func scanClick() { scan() }

    @objc private func revealClick() {
        guard let store = manager?.store else { return }
        let locations = [store.transactionsRoot, store.backupsRoot].filter { store.fm.fileExists(atPath: $0.path) }
        NSWorkspace.shared.activateFileViewerSelecting(locations.isEmpty ? [store.support] : locations)
    }

    private func scan(completionMessage: String? = nil) {
        guard let store = manager?.store, window?.isVisible == true, !recovering, scanToken == nil else { return }
        let token = UUID()
        scanToken = token
        report = nil
        summary.stringValue = "正在逐条检查中断记录…"
        showDetail(completionMessage ?? "检查会读取事务记录并列出结果。")
        table.reloadData()
        updateActions()
        worker.async {
            let checked = store.scanMaintenanceJournal()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window?.isVisible == true, self.scanToken == token else { return }
                self.scanToken = nil
                self.report = checked
                self.table.reloadData()
                let readable = checked.rows.filter { $0.transaction != nil }.count
                let issues = checked.rows.filter { $0.issue != nil }.count
                if checked.directoryIssue != nil {
                    self.summary.stringValue = "无法读取中断记录目录。恢复已停用。"
                } else if checked.rows.isEmpty {
                    self.summary.stringValue = "没有待恢复的中断记录。"
                } else if checked.canRecover {
                    self.summary.stringValue = "\(readable) 条可读记录。请选择需要检查并恢复的分身。"
                } else {
                    self.summary.stringValue = "\(readable) 条可读记录 · \(issues) 条记录有异常，恢复已停用。请保留现场，处理异常后重新检查。"
                }
                let guidance: String
                if checked.rows.isEmpty { guidance = "有中断操作时，相关记录会显示在这里。" }
                else if checked.canRecover { guidance = "选择一行查看记录详情。" }
                else { guidance = "存在异常或冲突时，所有恢复操作均停用。选择异常行查看原因。" }
                self.showDetail(completionMessage ?? checked.directoryIssue ?? guidance)
                self.updateActions()
            }
        }
    }

    private var selectedRow: MaintenanceJournalRow? {
        let index = table.selectedRow
        guard let rows = report?.rows, rows.indices.contains(index) else { return nil }
        return rows[index]
    }

    private func showDetail(_ text: String) {
        detail.stringValue = text
        detail.toolTip = text
    }

    private func updateActions() {
        let idle = scanToken == nil && !recovering
        scanButton.isEnabled = idle
        recoverButton.isEnabled = idle && report?.canRecover == true && selectedRow?.transaction != nil
    }

    @objc private func recoverClick() {
        guard let manager, let window, !recovering, scanToken == nil, window.attachedSheet == nil,
              report?.canRecover == true, let row = selectedRow, let transaction = row.transaction else { return }
        guard !manager.busy else { showDetail("管理器正在处理其他任务，请稍后重试。"); return }
        let alert = NSAlert()
        alert.messageText = "检查并恢复“\(transaction.entry.name)”？"
        alert.informativeText = "记录：\(row.filename)\n请先退出对应分身。管理器会再次核对记录和签名，然后按检查结果恢复应用或补齐登记。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "检查并恢复")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn, let self, let manager = self.manager,
                  self.window?.isVisible == true, self.scanToken == nil, !self.recovering else { return }
            guard !manager.busy else { self.showDetail("管理器正在处理其他任务，请稍后重试。"); return }
            self.recovering = true
            self.showDetail("正在重新核对中断记录并检查应用…")
            self.updateActions()
            let store = manager.store
            manager.perform("恢复中断操作", onSuccess: { [weak self] (message: String) in
                self?.finishRecovery(message)
            }, onFailure: { [weak self] error in
                self?.finishRecovery("恢复未完成。\(error.localizedDescription)")
            }) { _ in try store.recover(transaction) }
        }
    }

    private func finishRecovery(_ message: String) {
        recovering = false
        showDetail(message)
        updateActions()
        scan(completionMessage: message)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { report?.rows.count ?? 0 }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if let row = selectedRow {
            let explanation = row.issue ?? (report?.canRecover == true
                ? "记录可读。检查并恢复前会再次核对记录、分身运行状态和应用签名。"
                : "此记录可读。其他记录存在异常，恢复已停用。")
            showDetail(row.filename + "\n" + explanation)
        }
        updateActions()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn, let report, report.rows.indices.contains(row) else { return nil }
        let item = report.rows[row]
        let text: String
        switch column.identifier.rawValue {
        case "记录文件": text = item.filename
        case "分身": text = item.transaction?.entry.name ?? "未知"
        default: text = item.issue ?? (report.canRecover ? "可读 · 待检查" : "可读 · 暂停恢复")
        }
        let label = NSTextField(labelWithString: text)
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = text
        return label
    }
}
