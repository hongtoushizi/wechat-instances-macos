import AppKit
import Foundation

// Runtime-only feedback. Elapsed time uses a monotonic clock, independent of wall-clock changes.
struct TaskFeedback {
    let token = UUID()
    let title: String
    let started = Date()
    let uptime: TimeInterval
    var stages: [(String, TimeInterval)] = []
    var ended: TimeInterval?
    var result: String?
    var succeeded: Bool?
    init(title: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.title = title; self.uptime = now
    }
    var isRunning: Bool { ended == nil }
    mutating func progress(_ stage: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard isRunning, stages.last?.0 != stage else { return }
        stages.append((stage, max(0, now - uptime)))
        if stages.count > 64 { stages.removeFirst() }
    }
    mutating func finish(success: Bool, text: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard isRunning else { return }
        ended = max(uptime, now); succeeded = success; result = text
    }
    func elapsed(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval { max(0, (ended ?? now) - uptime) }
    func text(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String {
        var lines = [title, "状态：" + (isRunning ? "进行中" : (succeeded == true ? "已完成" : "未完成")), "开始：" + displayDate(started), "耗时：" + taskDuration(elapsed(now: now)), ""]
        if stages.isEmpty { lines.append(isRunning ? "当前阶段：准备执行" : "此任务未分段记录。") }
        else { lines += stages.map { "\(taskDuration($0.1))  \($0.0)" } }
        if let result = result { lines += ["", "结果：", result] }
        else { lines += ["", "阶段耗时受应用大小和磁盘情况影响。请等待当前操作结束。"] }
        return lines.joined(separator: "\n")
    }
}
func taskDuration(_ seconds: TimeInterval) -> String {
    let total = Int(max(0, seconds))
    if total < 60 { return "\(total) 秒" }
    if total < 3600 { return "\(total / 60) 分 \(total % 60) 秒" }
    return "\(total / 3600) 小时 \(total % 3600 / 60) 分 \(total % 60) 秒"
}

extension Controller {
    func updateTaskFeedback() {
        guard let task = taskFeedback else { return }
        footer.toolTip = task.text()
        if task.isRunning {
            let stage = task.stages.last?.0 ?? task.title
            footer.stringValue = stage + " · 已用 " + taskDuration(task.elapsed())
        }
        // Avoid resetting selection/scroll every second when only the timer changes.
        if let text = taskTextView, taskWindow?.isVisible == true {
            let selection = text.selectedRange()
            let origin = text.enclosingScrollView?.contentView.bounds.origin
            text.string = task.text().replacingOccurrences(of: store.fm.homeDirectoryForCurrentUser.path, with: "~")
            if selection.location + selection.length <= text.string.utf16.count { text.setSelectedRange(selection) }
            if let scroll = text.enclosingScrollView, let origin = origin {
                scroll.contentView.scroll(to: origin); scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
    }
    @objc func taskDetailsClick() {
        if let panel = taskWindow { panel.makeKeyAndOrderFront(nil); updateTaskFeedback(); return }
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 430), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = "当前与最近任务"; panel.isReleasedWhenClosed = false; panel.minSize = NSSize(width: 480, height: 320); panel.center()
        let content = panel.contentView!
        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18), stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18), stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18), stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18)])
        let hint = label("任务详情仅保留在本次管理器会话中；历史结果可在操作记录中查看。", size: 12, secondary: true)
        stack.addArrangedSubview(hint); hint.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        let text = NSTextView(); text.isEditable = false; text.isSelectable = true; text.font = .systemFont(ofSize: 13)
        text.textContainerInset = NSSize(width: 12, height: 12); text.isVerticallyResizable = true; text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true
        text.setAccessibilityLabel("任务阶段与结果"); text.string = "当前没有任务。刷新检查或其他操作开始后，可在这里查看阶段和结果。"
        scroll.documentView = text; stack.addArrangedSubview(scroll); scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        let copy = NSButton(title: "复制任务详情", target: self, action: #selector(copyTaskFeedback)); copy.bezelStyle = .rounded
        stack.addArrangedSubview(copy)
        taskWindow = panel; taskTextView = text; panel.makeKeyAndOrderFront(nil); updateTaskFeedback()
    }
    @objc func copyTaskFeedback() {
        guard let text = taskTextView?.string else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
    }
}
