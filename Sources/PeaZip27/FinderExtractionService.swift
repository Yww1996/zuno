import AppKit
import Foundation

/// Finder extraction owns its work independently of the browser model: neither
/// an open main window nor the progress/error sheets are needed for success.
@MainActor
final class FinderExtractionService: ObservableObject {
    enum Destination: Equatable { case besideArchive, currentFolder, desktop }
    static let shared = FinderExtractionService()
    @Published private(set) var pendingCount = 0
    private let queue = ArchiveJob.queue

    func extract(_ urls: [URL], destination: Destination) {
        pendingCount += 1
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first!
        #if DEBUG
        let desktopRoot = ServiceLaunchProbe.configuration["PEAZIP_TEST_DESKTOP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? desktop
        #else
        let desktopRoot = desktop
        #endif
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
        queue.async {
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated,
                                                                 reason: "访达后台解压")
            let outcome = Result {
                try ArchivePassword.interactive {
                    try Self.perform(urls, destination: destination, desktop: desktopRoot, downloads: downloads)
                }
            }
            ProcessInfo.processInfo.endActivity(activity)
            DispatchQueue.main.async {
                if case .failure(let error) = outcome {
                    let alert = NSAlert()
                    alert.messageText = "解压未完成"
                    alert.informativeText = error.localizedDescription
                    alert.addButton(withTitle: "好")
                    NSApp.activate(ignoringOtherApps: true)
                    alert.runModal()
                }
                self.pendingCount -= 1
                AppDelegate.finishBackgroundServicesIfIdle()
            }
        }
    }

    nonisolated static func folderName(for archive: URL) -> String {
        let name = archive.lastPathComponent
        for suffix in [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst"] where name.lowercased().hasSuffix(suffix) {
            return String(name.dropLast(suffix.count))
        }
        let base = archive.deletingPathExtension().lastPathComponent
        return base.isEmpty ? "解压文件" : base
    }

    @discardableResult
    nonisolated static func perform(_ urls: [URL], destination: Destination,
                                   desktop: URL, downloads: URL) throws -> [URL] {
        let manager = FileManager.default
        let archives = urls.filter {
            guard FileItem.archiveExtensions.contains($0.pathExtension.lowercased()) else { return false }
            var folder: ObjCBool = false
            return manager.fileExists(atPath: $0.path, isDirectory: &folder) && !folder.boolValue
        }
        guard !archives.isEmpty else {
            throw NSError(domain: "com.yww.pea27.extract", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "选中的项目里没有可解压的压缩包。"])
        }
        var results: [URL] = []
        var failures: [String] = []
        for archive in archives {
            let parent = archive.deletingLastPathComponent()
            let root: URL
            switch destination {
            case .currentFolder: root = parent
            case .besideArchive: root = manager.isWritableFile(atPath: parent.path) ? parent : downloads
            case .desktop: root = desktop
            }
            let folder = destination == .currentFolder ? nil : folderName(for: archive)
            let result = ArchiveEngine.extractForUser(archive, root: root, folder: folder)
            if result.cancelledPassword { continue }
            if result.ok, let folder = result.savedURL {
                results.append(folder)
            } else {
                let detail = result.output.split(separator: "\n").suffix(6).joined(separator: "\n")
                failures.append("\(archive.lastPathComponent) 解压失败。\n\(detail)")
            }
        }
        if !failures.isEmpty {
            let summary = "已完成 \(results.count) 个，失败 \(failures.count) 个。"
            throw NSError(domain: "com.yww.pea27.extract", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: ([summary] + failures).joined(separator: "\n\n")])
        }
        return results
    }
}
