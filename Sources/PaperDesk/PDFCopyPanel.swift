import AppKit
import PaperCore
import UniformTypeIdentifiers

/// File-only export. The normal PDF reader, its drafts and its recent list are untouched.
@MainActor final class PDFCopyPanel: NSViewController {
    private let storage: AccountSecretStorage
    private let service = (Bundle.main.bundleIdentifier ?? "cn.nankong.pdfmaster") + ".pdf-copy.v1"
    private var pending: [PDFUnencryptedCopy] = []
    private var selected: [PDFUnencryptedCopy] = []
    private var rows: [URL: String] = [:]
    private var order: [URL] = []
    private var folder: URL?
    private var cancellation: LocalToolCancellation?
    private(set) var outputs: [URL] = []
    let status = NSTextField(labelWithString: "")
    let field = NSSecureTextField(string: "")
    let remember = NSButton(checkboxWithTitle: "将验证成功的密码存入本机钥匙串", target: nil, action: nil)
    let useSaved = NSButton(checkboxWithTitle: "使用已存密码", target: nil, action: nil)
    private let forget = NSButton(title: "忘记已存密码", target: nil, action: nil)
    private let files = NSButton(title: "选择 PDF…", target: nil, action: nil)
    private let location = NSButton(title: "更改位置…", target: nil, action: nil)
    private let destination = NSTextField(labelWithString: "保存在各自原件旁边")
    private let reveal = NSButton(title: "在访达中显示", target: nil, action: nil)
    private let submit = NSButton(title: "一键解除加密", target: nil, action: nil)
    private let close = NSButton(title: "关闭", target: nil, action: nil)
    private let progress = NSProgressIndicator()
    private let list = NSTextView()
    private let engine: URL?

    init(engine: URL?, storage: AccountSecretStorage) {
        self.engine = engine
        self.storage = storage
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    @discardableResult static func present(from window: NSWindow?, current: WorkbenchController?) -> Bool {
        guard let window, window.attachedSheet == nil, current?.isLocalToolRunning != true else { return false }
        let engine = Bundle.main.resourceURL?.appendingPathComponent("Engines/qpdf/bin/qpdf")
        let panel = PDFCopyPanel(engine: engine, storage: KeychainAccountSecretStorage())
        let workspace = current?.workspace
        let original = workspace?.isEncryptedSource == true ? workspace?.sourceURL : nil
        _ = panel.view
        let sheet = NSWindow(contentViewController: panel)
        sheet.styleMask = [.titled]
        sheet.setContentSize(panel.view.frame.size)
        window.beginSheet(sheet)
        let expected = workspace?.engineAdmissionDatas.first
        Task {
            if let original, let expected { await panel.prepare([original], expectedSource: expected) }
            else { panel.chooseFiles() }
        }
        return true
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 556, height: 410))
        let title = NSTextField(labelWithString: "一键解除加密")
        title.font = .systemFont(ofSize: 19, weight: .semibold)
        let note = NSTextField(wrappingLabelWithString: "仅处理磁盘上的原件，不含未保存的编辑。副本无需密码即可打开，重名自动编号。\n多份 PDF 可共用一个密码。若文档限制复制或编辑，请输入所有者密码。")
        note.font = .systemFont(ofSize: 12)
        note.textColor = .secondaryLabelColor
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        list.isEditable = false
        list.font = .systemFont(ofSize: 12)
        list.textContainerInset = NSSize(width: 6, height: 5)
        list.autoresizingMask = [.width]
        list.isVerticallyResizable = true
        list.textContainer?.widthTracksTextView = true
        list.setAccessibilityLabel("PDF 文件与处理结果")
        scroll.documentView = list
        field.placeholderString = "输入 PDF 密码"
        field.setAccessibilityLabel("PDF 密码")
        field.target = self
        field.action = #selector(start)
        destination.lineBreakMode = .byTruncatingMiddle
        destination.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.font = .systemFont(ofSize: 12, weight: .medium)
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        submit.keyEquivalent = "\r"
        close.keyEquivalent = "\u{1b}"
        for (button, action) in [(files, #selector(chooseFiles)), (location, #selector(chooseFolder)),
                                 (submit, #selector(start)), (close, #selector(dismissOrCancel)),
                                 (useSaved, #selector(refreshControls)), (forget, #selector(forgetSaved)),
                                 (reveal, #selector(showCopies))] {
            button.target = self
            button.action = action
        }
        let header = NSStackView(views: [title, NSView(), files])
        let path = NSStackView(views: [destination, NSView(), location])
        let credentials = NSStackView(views: [field, useSaved, forget])
        let footer = NSStackView(views: [progress, status, NSView(), reveal, close, submit])
        let stack = NSStackView(views: [header, note, scroll, path, credentials, remember, footer])
        stack.orientation = .vertical
        stack.spacing = 12
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        for row in [header, note, scroll, path, credentials, footer] {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 90),
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 180)
        ])
        view = root
        status.stringValue = "请选择加密 PDF，可多选"
        updateSavedOptions()
        refreshControls()
    }

    @objc private func chooseFiles() {
        guard cancellation == nil, let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "选择"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            if response == .OK { Task { await self.prepare(panel.urls) } }
            else if self.order.isEmpty { self.dismissOrCancel() }
        }
    }

    @objc private func chooseFolder() {
        guard cancellation == nil, let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder ?? pending.first?.url.deletingLastPathComponent()
        panel.prompt = "保存到此处"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.folder = url
            self.destination.stringValue = url.path
            self.destination.toolTip = url.path
        }
    }

    func prepare(_ urls: [URL], expectedSource: Data? = nil) async {
        guard cancellation == nil else { return }
        _ = view
        field.stringValue = ""
        remember.state = .off
        outputs = []
        pending = []
        rows = [:]
        var seen = Set<URL>()
        order = urls.map(\.standardizedFileURL).filter { seen.insert($0).inserted }
        let flag = begin()
        submit.title = "一键解除加密"
        status.stringValue = "正在检查加密状态…"
        renderRows()
        for url in order {
            if flag.isCancelled { break }
            do {
                let file = try await Task.detached(priority: .userInitiated) {
                    try PDFUnencryptedCopy(url, expectedSource: expectedSource)
                }.value
                pending.append(file)
                rows[url] = "已加密"
            } catch { rows[url] = error.localizedDescription }
        }
        if flag.isCancelled { pending = []; rows = [:]; order = [] }
        selected = pending
        status.stringValue = flag.isCancelled ? "已取消" : "可处理 \(pending.count) / \(order.count) 份"
        updateSavedOptions()
        renderRows()
        finish()
        if !pending.isEmpty && useSaved.state == .off { view.window?.makeFirstResponder(field) }
    }

    private func updateSavedOptions() {
        let saved = Set(selected.filter { (try? storage.contains(service: service, account: $0.fingerprint)) == true }.map(\.fingerprint))
        forget.isHidden = saved.isEmpty
        useSaved.isHidden = pending.isEmpty || !pending.allSatisfy { saved.contains($0.fingerprint) }
        useSaved.state = useSaved.isHidden ? .off : .on
    }

    @objc func forgetSaved() {
        guard cancellation == nil else { return }
        do {
            for file in selected { try storage.delete(service: service, account: file.fingerprint) }
            status.stringValue = "已忘记所选 PDF 的密码"
        } catch { status.stringValue = "无法删除，请检查本机钥匙串" }
        updateSavedOptions()
        refreshControls()
    }

    private func begin() -> LocalToolCancellation {
        let flag = LocalToolCancellation()
        cancellation = flag
        progress.startAnimation(nil)
        refreshControls()
        return flag
    }

    private func finish() {
        cancellation = nil
        progress.stopAnimation(nil)
        refreshControls()
    }

    @objc private func refreshControls() {
        let idle = cancellation == nil
        files.isEnabled = idle
        location.isEnabled = idle
        forget.isEnabled = idle
        useSaved.isEnabled = idle
        submit.isEnabled = idle && !pending.isEmpty
        field.isEnabled = submit.isEnabled && useSaved.state == .off
        remember.isEnabled = field.isEnabled
        if useSaved.state == .on { field.stringValue = ""; remember.state = .off }
        close.title = idle ? "关闭" : "取消"
        reveal.isHidden = outputs.isEmpty
        reveal.isEnabled = idle
    }

    private func renderRows() {
        list.string = order.map { "\($0.lastPathComponent)    ·    \(rows[$0] ?? "等待检查")" }.joined(separator: "\n")
    }

    @objc private func start() {
        Task { await export() }
    }

    func export() async {
        guard cancellation == nil, !pending.isEmpty else { return }
        guard let engine, FileManager.default.isExecutableFile(atPath: engine.path) else {
            status.stringValue = "缺少随应用提供的本地引擎"
            return
        }
        let saved = useSaved.state == .on
        let entered = field.stringValue
        guard saved || !entered.isEmpty else {
            status.stringValue = "请输入 PDF 密码"
            view.window?.makeFirstResponder(field)
            return
        }
        field.stringValue = ""
        let save = remember.state == .on && !saved
        let flag = begin()
        let activity = LocalToolActivity.register(flag)
        defer { LocalToolActivity.finish(activity); finish() }
        let batch = pending
        for (i, file) in batch.enumerated() {
            if flag.isCancelled { break }
            status.stringValue = "正在处理 \(i + 1) / \(batch.count)"
            let target = folder ?? file.url.deletingLastPathComponent()
            let value: String
            if saved {
                guard let stored = try? storage.read(service: service, account: file.fingerprint) else {
                    rows[file.url] = "无法读取钥匙串，请手动输入密码"
                    continue
                }
                value = stored
            } else { value = entered }
            do {
                let copy = try await Task.detached(priority: .userInitiated) {
                    try file.export(password: value, to: target, qpdf: engine, cancellation: flag)
                }.value
                outputs.append(copy)
                pending.removeAll { $0.url == file.url }
                rows[file.url] = "已生成 \(copy.lastPathComponent)"
                if save {
                    do { try storage.save(value, service: service, account: file.fingerprint) }
                    catch { rows[file.url, default: ""] += "（钥匙串未保存）" }
                }
            } catch let failure as PDFUnencryptedCopy.Failure {
                rows[file.url] = failure.localizedDescription
                if failure == .signed || failure == .changed { pending.removeAll { $0.url == file.url } }
            } catch { rows[file.url] = "无法生成副本，请检查权限或磁盘空间" }
            renderRows()
        }
        renderRows()
        updateSavedOptions()
        if saved && !pending.isEmpty { useSaved.state = .off }
        remember.state = .off
        let prefix = flag.isCancelled ? "已取消，" : ""
        status.stringValue = "\(prefix)已生成 \(outputs.count) / \(order.count) 份"
        submit.title = pending.isEmpty || outputs.isEmpty ? "一键解除加密" : "重试剩余文件"
    }

    @objc private func showCopies() { NSWorkspace.shared.activateFileViewerSelecting(outputs) }

    @objc func dismissOrCancel() {
        if let cancellation {
            cancellation.cancel()
            status.stringValue = "正在取消，已完成的副本会保留"
            return
        }
        field.stringValue = ""
        if let sheet = view.window { sheet.sheetParent?.endSheet(sheet) }
    }
}
