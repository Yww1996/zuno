import XCTest
import SwiftUI
import QuickLookUI
@testable import PeaZip27

final class FileQuickLookTests: XCTestCase {
    func testPrivateCopiesAndCleanup() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("资料")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let name = " 报告 [1].txt"
        let file = folder.appendingPathComponent(name)
        let payload = Data("hello".utf8)
        try payload.write(to: file)
        try payload.write(to: folder.appendingPathComponent("other.txt"))
        let archive = root.appendingPathComponent("test.zip")
        XCTAssertTrue(ArchiveEngine.add(sources: [folder], to: archive, format: .zip, onLine: nil).ok)
        let path = "资料/" + name
        var first: PreviewCopy? = try PreviewCopy(archive: archive, path: path)
        let url = try XCTUnwrap(first?.url)
        let second = try PreviewCopy(archive: archive, path: path)
        XCTAssertNotEqual(url, second.url)
        let parent = url.deletingLastPathComponent()
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: parent.path), [name])
        XCTAssertEqual(try fm.attributesOfItem(atPath: parent.path)[.posixPermissions] as? Int, 0o700)
        first = nil
        XCTAssertFalse(fm.fileExists(atPath: parent.path))
        XCTAssertEqual(try Data(contentsOf: second.url), payload)
        XCTAssertEqual(try Data(contentsOf: file), payload)
        XCTAssertThrowsError(try PreviewCopy(archive: archive, path: "../bad"))
    }

    @MainActor func testCancelledRequestCannotReplaceLocalFile() async throws {
        let preview = FileQuickLook()
        let file = URL(fileURLWithPath: #filePath)
        var item = FileItem(url: file, name: file.lastPathComponent, isDirectory: false,
                            size: 1, modified: Date(), entryPath: "../bad")
        preview.show(item, archive: file) { _ in XCTFail() }
        item.entryPath = nil
        preview.show(item, archive: nil) { _ in XCTFail() }
        await withCheckedContinuation { c in ArchiveJob.queue.async { DispatchQueue.main.async { c.resume() } } }
        XCTAssertEqual(preview.url, file)
        XCTAssertFalse(preview.loading)
        preview.close()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    @MainActor func testRapidArchiveSwitchAndDismissal() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let archive = root.appendingPathComponent("preview.zip")
        let rows = try ["a.txt", "b.txt", "c.txt"].map { name in
            try Data(name.utf8).write(to: root.appendingPathComponent(name))
            return FileItem(url: archive.appendingPathComponent(name), name: name, isDirectory: false,
                            size: 5, modified: Date(), entryPath: name)
        }
        let files = rows.map { root.appendingPathComponent($0.name) }
        XCTAssertTrue(ArchiveEngine.add(sources: files, to: archive, format: .zip, onLine: nil).ok)
        let preview = FileQuickLook()
        func show(_ index: Int) {
            preview.show(rows[index], archive: archive) { XCTFail($0.detail) }
        }
        func drain() async {
            await withCheckedContinuation { c in
                ArchiveJob.queue.async { DispatchQueue.main.async { c.resume() } }
            }
        }
        show(0)
        await drain()
        let first = try XCTUnwrap(preview.url)
        show(1)
        show(0)
        show(2)
        XCTAssertEqual(preview.url, first)
        await drain()
        let last = try XCTUnwrap(preview.url)
        XCTAssertEqual(try Data(contentsOf: last), Data("c.txt".utf8))
        XCTAssertFalse(fm.fileExists(atPath: first.path))
        show(1)
        preview.url = nil
        await drain()
        XCTAssertNil(preview.url)
        XCTAssertNil(preview.target)
        XCTAssertFalse(preview.loading)
        XCTAssertFalse(fm.fileExists(atPath: last.path))
    }

    func testNeighborRespectsVisibleOrderAndSkipsFolders() {
        func row(_ name: String, folder: Bool = false) -> FileItem {
            FileItem(url: URL(fileURLWithPath: "/" + name), name: name,
                     isDirectory: folder, size: 0, modified: Date())
        }
        let z = row("z"), a = row("a")
        let rows = [z, row("folder", folder: true), a]
        XCTAssertEqual(FileQuickLook.neighbor(in: rows, from: z.url, down: true), a)
        XCTAssertEqual(FileQuickLook.neighbor(in: rows, from: a.url, down: false), z)
        XCTAssertNil(FileQuickLook.neighbor(in: rows, from: a.url, down: true))
        XCTAssertNil(FileQuickLook.neighbor(in: rows, from: z.url, down: false))
        XCTAssertNil(FileQuickLook.neighbor(in: [a], from: z.url, down: true))
    }

    @MainActor func testSpaceInFileTable() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ZUNO_PREVIEW_UI_TEST"] == "1")
        _ = NSApplication.shared
        let model = AppModel()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: ContentView().environmentObject(model))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(500))
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("01.txt")
        try Data("preview".utf8).write(to: file)
        let archive = root.appendingPathComponent("test.zip")
        let next = root.appendingPathComponent("02.txt")
        try Data("second".utf8).write(to: next)
        XCTAssertTrue(ArchiveEngine.add(sources: [file, next], to: archive, format: .zip, onLine: nil).ok)
        model.enterArchive(archive)
        for _ in 0..<40 {
            if model.items.contains(where: { $0.entryPath == file.lastPathComponent }) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let row = try XCTUnwrap(model.items.first { $0.entryPath == file.lastPathComponent })
        model.selection = [row.url]
        try await Task.sleep(for: .milliseconds(400))
        func table(_ view: NSView) -> NSTableView? {
            if let t = view as? NSTableView, t.numberOfColumns == 4 { return t }
            return view.subviews.compactMap(table).first
        }
        let list = try XCTUnwrap(table(host))
        XCTAssertTrue(window.makeFirstResponder(list))
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        NSApp.sendEvent(event)
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible)
        let panel = try XCTUnwrap(QLPreviewPanel.shared())
        let item = try XCTUnwrap(panel.currentPreviewItem)
        let url = try XCTUnwrap(item.previewItemURL)
        XCTAssertEqual(url.lastPathComponent, file.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: url), Data("preview".utf8))
        func arrow(_ down: Bool) throws {
            let key = down ? "\u{F701}" : "\u{F700}"
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [.function, .numericPad], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: false, keyCode: down ? 125 : 126))
            NSApp.sendEvent(event)
        }
        try arrow(true)
        try await Task.sleep(for: .seconds(1))
        let second = try XCTUnwrap(panel.currentPreviewItem?.previewItemURL)
        XCTAssertEqual(try Data(contentsOf: second), Data("second".utf8))
        XCTAssertFalse(fm.fileExists(atPath: url.path))
        try arrow(false)
        try arrow(true)
        try arrow(false)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(model.selection, [row.url])
        let last = try XCTUnwrap(panel.currentPreviewItem?.previewItemURL)
        XCTAssertEqual(last.lastPathComponent, file.lastPathComponent)
        panel.close()
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertFalse(fm.fileExists(atPath: last.path))
    }
}
