import AppKit
import PDFKit
import PaperCore
import XCTest
@testable import PaperDesk

@MainActor final class PDFCopyPanelTests: XCTestCase {
    private final class MemoryStore: AccountSecretStorage {
        var entries: [String: String] = [:]
        var reads = 0
        func contains(service: String, account: String) -> Bool { entries[account] != nil }
        func read(service: String, account: String) -> String? { reads += 1; return entries[account] }
        func save(_ value: String, service: String, account: String) { entries[account] = value }
        func delete(service: String, account: String) { entries.removeValue(forKey: account) }
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func panel(_ storage: MemoryStore) throws -> PDFCopyPanel {
        _ = NSApplication.shared
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["PDFMASTER_TEST_QPDF"])
        return PDFCopyPanel(engine: URL(fileURLWithPath: path), storage: storage)
    }

    private func makeFile(_ url: URL, _ value: String) throws -> URL {
        let workspace = PDFWorkspace()
        try workspace.createBlank()
        try workspace.saveEncryptedCopy(to: url, userPassword: "read-only", ownerPassword: value)
        return url
    }

    func testBatchSingleEntryPartialSuccessRetryAndNoCredentialByDefault() async throws {
        let storage = MemoryStore(), ui = try panel(storage), root = try folder()
        let a = try makeFile(root.appendingPathComponent("甲.pdf"), "shared")
        let b = try makeFile(root.appendingPathComponent("乙.pdf"), "shared")
        let c = try makeFile(root.appendingPathComponent("丙.pdf"), "another")
        let bad = root.appendingPathComponent("bad.pdf")
        try Data("bad".utf8).write(to: bad)
        let original = try Data(contentsOf: a)
        await ui.prepare([a, b, c, bad, a])
        XCTAssertEqual(ui.status.stringValue, "可处理 3 / 4 份")
        XCTAssertEqual(ui.remember.state, .off)
        ui.field.stringValue = "shared"
        await ui.export()
        XCTAssertEqual(ui.outputs.count, 2)
        XCTAssertTrue(ui.field.stringValue.isEmpty)
        XCTAssertEqual(storage.entries.count, 0)
        XCTAssertEqual(storage.reads, 0)
        ui.field.stringValue = "another"
        await ui.export()
        XCTAssertEqual(ui.outputs.count, 3)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 7)
        XCTAssertEqual(try Data(contentsOf: a), original)
        for copy in ui.outputs { XCTAssertFalse(try XCTUnwrap(PDFDocument(url: copy)).isEncrypted) }
    }

    func testRememberIsOptInAndBoundToVerifiedFileAndCanForget() async throws {
        let storage = MemoryStore(), ui = try panel(storage), root = try folder()
        let url = try makeFile(root.appendingPathComponent("说明书.pdf"), "owner1")
        await ui.prepare([url])
        ui.field.stringValue = "wrong"
        ui.remember.state = .on
        await ui.export()
        XCTAssertTrue(storage.entries.isEmpty)
        XCTAssertTrue(ui.outputs.isEmpty)
        ui.field.stringValue = "owner1"
        ui.remember.state = .on
        await ui.export()
        XCTAssertEqual(storage.entries.count, 1)
        XCTAssertFalse(try XCTUnwrap(storage.entries.keys.first).contains(url.lastPathComponent))
        await ui.prepare([url])
        XCTAssertEqual(ui.useSaved.state, .on)
        XCTAssertEqual(storage.reads, 0)
        await ui.export()
        XCTAssertEqual(storage.reads, 1)
        XCTAssertEqual(ui.outputs.count, 1)
        ui.forgetSaved()
        XCTAssertTrue(storage.entries.isEmpty)
    }

    func testPreflightRejectsReplacementAndCancelLeavesNoCopies() async throws {
        let ui = try panel(MemoryStore()), root = try folder()
        let url = try makeFile(root.appendingPathComponent("原件.pdf"), "sample")
        await ui.prepare([url], expectedSource: Data())
        XCTAssertFalse(ui.field.isEnabled)
        await ui.prepare([url])
        ui.field.stringValue = "sample"
        let task = Task { await ui.export() }
        for _ in 0..<100 where ui.field.isEnabled { await Task.yield() }
        ui.dismissOrCancel()
        await task.value
        XCTAssertTrue(ui.outputs.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 1)
    }

    func testOffscreenPanelFitsWithoutExposingPasswords() async throws {
        let ui = try panel(MemoryStore()), root = try folder()
        let first = try makeFile(root.appendingPathComponent("设计说明.pdf"), "test-owner")
        let second = try makeFile(root.appendingPathComponent("施工图.pdf"), "test-owner")
        let window = NSWindow(contentViewController: ui)
        window.setContentSize(NSSize(width: 556, height: 410))
        defer { window.contentViewController = nil }
        await ui.prepare([first, second])
        ui.view.layoutSubtreeIfNeeded()
        let frame = ui.field.convert(ui.field.bounds, to: ui.view)
        XCTAssertTrue(ui.view.bounds.contains(frame))
        XCTAssertGreaterThan(frame.width, 180)
        XCTAssertTrue(ui.field.isEnabled)
        XCTAssertTrue(ui.useSaved.isHidden)
        XCTAssertFalse(window.isVisible)
        if let path = ProcessInfo.processInfo.environment["PDFMASTER_COPY_CAPTURE"] {
            let wrapper = PanelBackground(frame: ui.view.bounds)
            window.contentViewController = nil
            window.contentView = wrapper
            wrapper.addSubview(ui.view)
            wrapper.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(wrapper.bitmapImageRepForCachingDisplay(in: wrapper.bounds))
            wrapper.cacheDisplay(in: wrapper.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }

    func testHomeMenuToolboxAndExportStripAreReachable() throws {
        _ = NSApplication.shared
        let old = NSApp.mainMenu
        let shell = ApplicationShellController(recentStore: RecentDocumentStore(url: try folder().appendingPathComponent("recent.json")))
        XCTAssertFalse(shell.dispatch(toolID: "unprotect", openProvider: { XCTFail("must not open reader"); return nil }))
        let app = AppDelegate(controller: shell, presentation: .background)
        app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        defer {
            for session in app.windowSessions { session.window.delegate = nil; session.window.close() }
            NSApp.mainMenu = old
        }
        let menu = NSApp.mainMenu?.items.first { $0.submenu?.title == "文件" }?.submenu
        let command = try XCTUnwrap(menu?.item(withTitle: "一键解除加密…"))
        XCTAssertTrue(app.validateMenuItem(command))
        XCTAssertEqual(ToolCatalog.descriptor(id: "unprotect")?.group, .toolbox)
        XCTAssertTrue(ReferenceToolStrip.tools(for: .export).contains { $0.id == "unprotect" && $0.available })
        XCTAssertTrue(shell.documentTabs.isEmpty)
    }
}

private final class PanelBackground: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
    }
}
