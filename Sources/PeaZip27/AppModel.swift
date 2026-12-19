import Foundation
import SwiftUI
import os

/// App-level logging so launch/open/service events are inspectable from outside the
/// process (`log show --predicate 'subsystem == "com.yww.pea27"'`). A GUI app prints
/// nowhere useful, and "did the Finder hand-off actually happen?" is otherwise
/// unanswerable without screen-recording permission. Module-internal so the AppDelegate
/// can log too.
let appLog = Logger(subsystem: "com.yww.pea27", category: "app")

struct FileItem: Identifiable, Hashable {
    let url: URL
    let name: String
    let isDirectory: Bool
    let size: Int64
    let modified: Date

    /// Set when this row came from INSIDE an archive: the path within it. Filesystem
    /// rows leave it nil.
    ///
    /// `url` for such a row is synthetic (archive URL + entry path) and does not exist on
    /// disk, which is exactly why `isArchive` must stay false for them — otherwise the
    /// archive actions would hand 7z a path that isn't there.
    var entryPath: String? = nil
    var packedSize: Int64? = nil

    var id: URL { url }

    var fromArchive: Bool { entryPath != nil }

    /// Genuinely archive formats only. Deliberately NOT including zip-based documents
    /// (odt/ods/epub/docx) or disk images we would only pretend to handle well: taking those
    /// over would steal the default app from LibreOffice / Pages for no benefit.
    static let archiveExtensions: Set<String> = [
        "zip", "7z", "rar", "tar", "gz", "tgz", "bz2", "tbz", "tbz2", "xz", "txz",
        "zst", "zstd", "lzma", "lz", "lz4", "br", "cab", "iso", "jar", "war", "apk",
        "pea", "arc", "arj", "lha", "lzh", "cpio", "deb", "rpm", "xar", "pkg", "wim",
        "chm", "zipx", "z01", "cbz", "cbr", "cb7", "cbt", "ipa", "nupkg", "whl",
        "crx", "xpi"
    ]
    var isArchive: Bool {
        fromArchive ? false : Self.archiveExtensions.contains(url.pathExtension.lowercased())
    }

    var kind: String {
        if isDirectory { return "文件夹" }
        let e = url.pathExtension.lowercased()
        if e.isEmpty { return "文件" }
        if Self.archiveExtensions.contains(e) { return "压缩包" }
        switch e {
        case "docx", "doc": return "Word 文稿"
        case "xlsx", "xls": return "Excel 表格"
        case "pptx", "ppt": return "PowerPoint 演示"
        case "pdf": return "PDF 文稿"
        case "png", "jpg", "jpeg", "gif", "webp", "tiff", "heic": return "图像"
        case "mp4", "mov", "mkv": return "影片"
        case "mp3", "wav", "flac", "m4a": return "音频"
        case "txt", "md", "log": return "纯文本"
        case "app": return "应用程序"
        default: return "\(e.uppercased()) 文件"
        }
    }

    var sizeText: String {
        // A filesystem folder has no meaningful size, but an archive folder does: it was
        // aggregated from the entries beneath it, so show it.
        if isDirectory && !(fromArchive && size > 0) { return "—" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    var dateText: String {
        modified == .distantPast ? "—" : Self.dateFormatter.string(from: modified)
    }
}

struct Place: Identifiable, Hashable {
    let name: String
    let url: URL
    let symbol: String
    var id: String { url.path + name }
}

/// One breadcrumb segment. Identifiable + Equatable with a STABLE id (the path):
/// a fresh, non-identifiable collection read inside a view body makes SwiftUI
/// re-invalidate on every pass.
struct Crumb: Identifiable, Equatable {
    let name: String
    let url: URL
    /// Non-nil for a segment INSIDE an open archive: the folder path within it. Clicking
    /// such a crumb must re-list the archive, not navigate the filesystem.
    var innerPath: String? = nil
    var id: String { url.path + "#" + (innerPath ?? "") }
}

struct OpSheet: Identifiable {
    let id = UUID()
    var title: String
    var detail: String = ""
}

@MainActor
final class AppModel: ObservableObject {
    @Published var currentURL: URL
    @Published var items: [FileItem] = []
    @Published var selection: Set<URL> = []
    @Published var backStack: [URL] = []
    /// Bumped by every listing request. A result is published only if it is still the newest:
    /// path equality alone cannot tell two loads of the SAME path apart, so a slow older
    /// listing could overwrite a fresher one (exactly what happens right after deleting
    /// entries — the stale list reappears). codex review #4.
    private var listGeneration = 0
    @Published private(set) var isListing = false
    @Published var forwardStack: [URL] = []
    @Published var ascending = true
    @Published var showHidden = false

    @Published var dragFailure: OpSheet?
    @Published var opSheet: OpSheet?
    @Published var logLines: [String] = []
    @Published private(set) var busy = false
    @Published var askingForPassword = false
    @Published private(set) var queuedCount = 0
    @Published private(set) var cancellable = false
    @Published private(set) var dragCount = 0
    private var pending: [(title: String, start: () -> Void)] = []
    @Published private(set) var estimate: ProgressEstimate?
    @Published private(set) var finishing: String?

    func cancelWaiting() {
        queueSummary += pending.map { "已取消 · " + $0.title }
        pending.removeAll()
        queuedCount = 0
    }

    private func finishPhase(_ message: String) {
        cancellable = false
        estimate = nil
        finishing = message
        progress = nil
        progressDetail = nil
        currentOp = message
    }
    private var activeJob: ArchiveJob?
    private var deliveries = Set<UUID>()
    private var failures: [String] = []
    private var queueSummary: [String] = []

    func cancelCurrent() {
        guard cancellable, let activeJob else { return }
        finishPhase(activeJob.cancel() ? "正在取消…" : "正在保存…")
    }

    func beginDelivery(_ id: UUID) {
        deliveries.insert(id)
        dragCount = deliveries.count
    }

    func deliveryProgress(_ id: UUID, _ percent: Int, _ detail: String?) {
        guard !busy, deliveries.contains(id) else { return }
        setProgress(percent, detail)
    }

    func endDelivery(_ id: UUID) {
        guard deliveries.contains(id) else { return }
        deliveries.remove(id)
        if !busy && deliveries.isEmpty { progress = nil; progressDetail = nil }
        dragCount = deliveries.count
        AppDelegate.finishBackgroundServicesIfIdle()
    }

    /// What is running right now, and how the last one ended. Both go in the status bar:
    /// the modal log panel is reserved for failures.
    @Published var currentOp: String?
    @Published var lastResult: String?
    /// Live progress of the running operation, 0…1. 7-Zip reports percentages far faster
    /// than a view should redraw, so only an integer change is published.
    @Published var progress: Double?
    @Published var progressDetail: String?

    // The sheet drives the "add" form
    @Published var addFormat: ArchiveEngine.Format = .zip
    @Published var addArchiveName: String = ""

    init() {
        PrefKey.register()    // before any Prefs.* read, or defaults come back as 0/false
        showHidden = Prefs.showHidden
        addFormat = Prefs.defaultFormat
        // Start somewhere that is NOT TCC-protected. Reading ~/Desktop, ~/Documents
        // or ~/Downloads triggers a macOS privacy prompt, and doing that synchronously
        // from init() blocks the main thread inside scene construction — the window
        // then never appears at all (no crash, no log, just an app with no window).
        currentURL = FileManager.default.homeDirectoryForCurrentUser
        reload()
        loadPlaces()          // off-thread; never blocks the first body evaluation
        // AppKit builds the delegate before SwiftUI builds us, so hand it a reference —
        // that is how files opened from Finder reach this instance.
        AppDelegate.model = self
        appLog.notice("launched · engine=\(ArchiveEngine.sevenZip?.path ?? "缺失", privacy: .public) · lang=\(Bundle.main.preferredLocalizations.joined(separator: ","), privacy: .public)")
        // A launch triggered by double-clicking an archive delivers the URL before this
        // init runs, so the delegate buffers it.
        if !AppDelegate.pendingOpen.isEmpty {
            let pending = AppDelegate.pendingOpen
            AppDelegate.pendingOpen = []
            appLog.notice("flushing \(pending.count, privacy: .public) 个启动时待打开的 URL")
            openFromFinder(pending)
        }
        let services = AppDelegate.pendingServices
        AppDelegate.pendingServices.removeAll()
        for service in services { service(self) }
    }

    /// Entry point for files opened from Finder (double-click / "Open With").
    ///
    /// Jumps to the containing folder and selects the file, so the window actually shows
    /// where the file lives. Without this a double-click would launch the app and appear
    /// to do nothing at all.
    func openFromFinder(_ urls: [URL]) {
        guard let first = urls.first else { return }
        let target = first.standardizedFileURL
        let isDir = (try? target.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        appLog.notice("open from Finder: \(urls.count, privacy: .public) 项 → \(target.path, privacy: .public) isDir=\(isDir, privacy: .public)")
        if isDir {
            go(to: target)
            return
        }
        go(to: target.deletingLastPathComponent())
        selection = Set(urls.map(\.standardizedFileURL))
        appLog.notice("now at \(self.currentURL.path, privacy: .public), selected \(self.selection.count, privacy: .public)")

        // Opening an archive means "show me what is inside it". Merely landing on the
        // containing folder with the file selected made a Finder double-click look like
        // nothing happened.
        if urls.count == 1,
           FileItem.archiveExtensions.contains(target.pathExtension.lowercased()) {
            enterArchive(target)
        }
    }

    // MARK: - Browsing inside an archive
    //
    // Double-clicking an archive used to extract it immediately, which is destructive
    // when you only wanted to see what is in there. Instead the archive is opened and the
    // list shows its entries, like Bandizip / PeaZip's own browser.

    @Published var openArchive: URL? {
        didSet {
            snapshot = nil
            ArchivePassword.browsing(openArchive)
        }
    }
    private var snapshot: ArchiveSnapshot?
    @Published var archivePath: String = ""

    var isBrowsingArchive: Bool { openArchive != nil }

    func enterArchive(_ url: URL) {
        appLog.notice("enter archive \(url.lastPathComponent, privacy: .public)")
        openArchive = url
        archivePath = ""
        selection.removeAll()
        loadArchiveEntries()
    }

    func exitArchive() {
        guard let a = openArchive else { return }
        openArchive = nil
        archivePath = ""
        currentURL = a.deletingLastPathComponent()
        reload()
        // Retire the session's scratch dirs (previews and drag-out extracts), which otherwise
        // accumulated for the lifetime of the process. Skipped while an operation runs: a
        // drag or preview may still be reading from them.
        if !busy { cleanPreviewDir() }
        DispatchQueue.main.async { [weak self] in self?.selection = [a] }
    }

    func goToArchivePath(_ path: String) {
        // Logged: without this there is no way to tell "the double-click never fired" from
        // "it fired but listed the same level again".
        appLog.notice("archive enter path \(path.isEmpty ? "(根目录)" : path, privacy: .public)")
        archivePath = path
        selection.removeAll()
        loadArchiveEntries(navigating: true)
    }

    func loadArchiveEntries(navigating: Bool = false) {
        if !navigating { snapshot = nil }
        let cached = snapshot
        listGeneration &+= 1
        let generation = listGeneration
        guard let archive = openArchive else { return }
        let inner = archivePath
        isListing = true
        ArchiveJob.queue.async { [weak self] in
            let stamp = ArchiveSnapshot.Stamp(archive)
            if let cached, cached.stamp == stamp {
                let rows = AppModel.children(of: cached.entries, archive: archive, under: inner)
                DispatchQueue.main.async {
                    guard let self, self.listGeneration == generation,
                          self.openArchive == archive, self.archivePath == inner else { return }
                    self.isListing = false
                    self.items = rows
                }
                return
            }
            var entries: [ArchiveEngine.Entry] = []
            let listing = ArchivePassword.$prompt.withValue({ [weak self] url, retry in
                let valid = DispatchQueue.main.sync {
                    self?.listGeneration == generation && self?.openArchive == archive
                }
                guard valid else { return nil }
                return ArchivePassword.ask(url, retry: retry)
            }) {
                ArchivePassword.read(archive) {
                    if let direct = ZipDirectory.read(archive) {
                        entries = direct
                        return ArchiveEngine.Result(output: "", status: 0)
                    }
                    let attempt = ArchiveEngine.readListing(archive)
                    entries = attempt.entries
                    return attempt.result
                }
            }
            if listing.cancelledPassword {
                DispatchQueue.main.async {
                    guard let self, self.listGeneration == generation, self.openArchive == archive else { return }
                    self.exitArchive()
                    self.lastResult = "已取消打开压缩包"
                }
                return
            }
            let fresh = listing.ok ? ArchiveSnapshot(entries, stamp: stamp, archive: archive) : nil
            let items = AppModel.children(of: entries, archive: archive, under: inner)
            // A protected file (inside another app's container — WeChat, QQ) is not an error
            // as far as 7-Zip is concerned: it just reports nothing. An empty listing for a
            // file that clearly has bytes in it means the system blocked the read, and a
            // blank list would look like a broken app.
            let attrs = try? FileManager.default.attributesOfItem(atPath: archive.path)
            let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
            // An empty listing is far more often a corrupt / unsupported / encrypted archive
            // than a permission problem. Claiming Full Disk Access for all of them sent the
            // user chasing the wrong fix, so that claim is now made only when the file really
            // does live inside another app's protected container.
            // archive.path — the FILE SYSTEM path. `inner` is the path inside the archive
            // ("folder/sub"), so testing it here made this branch dead code and the Full Disk
            // Access hint never fired.
            let inProtectedContainer = archive.path.contains("/Library/Containers/")
                || archive.path.contains("/Library/Group Containers/")
            let blocked = entries.isEmpty && size > 4096 && inProtectedContainer
            let unreadable = entries.isEmpty && size > 4096 && !inProtectedContainer
            // The level is part of the log line: "which folder did it actually list" is the
            // only way to diagnose a descent that appears not to happen.
            appLog.notice("archive level \(inner.isEmpty ? "(根目录)" : inner, privacy: .public) → \(items.count, privacy: .public) 项 / 共 \(entries.count, privacy: .public) 条\(blocked ? " · 疑被系统拦截" : "", privacy: .public)")
            DispatchQueue.main.async {
                // Ignore a result that arrived after the user navigated elsewhere.
                guard let self, self.listGeneration == generation,
                      self.openArchive == archive, self.archivePath == inner else { return }
                if unreadable {
                    self.opSheet = OpSheet(
                        title: "这个压缩包读不出来",
                        detail: "\(archive.lastPathComponent) 里没列出任何条目。常见原因：文件损坏、格式不受支持、或加了密码。\n\n具体报错见菜单「归档 ▸ 显示上次操作日志」。")
                    appLog.notice("列表为空且不在受保护目录，已如实提示（不再误报权限）")
                }
                if blocked {
                    self.opSheet = OpSheet(
                        title: "读不到压缩包内容",
                        detail: "\(archive.lastPathComponent) 位于受系统保护的位置（微信 / QQ 等应用的文件夹），Zuno 没有读取权限。\n\n打开「系统设置 → 隐私与安全性 → 完全磁盘访问权限」，点 + 添加 Zuno 并打开开关，之后重新打开这个压缩包。")
                    appLog.notice("读取被系统拦截，已提示用户授权完全磁盘访问")
                }
                self.isListing = false
                self.snapshot = fresh
                self.items = items
            }
        }
    }

    /// Immediate children of `parent` inside the archive. `7z l -slt` emits a flat list,
    /// so deeper paths are folded into the folder that directly contains them (with
    /// sizes aggregated, the way a file manager shows a folder).
    nonisolated static func children(of entries: [ArchiveEngine.Entry],
                                     archive: URL, under parent: String) -> [FileItem] {
        let prefix = parent.isEmpty ? "" : parent + "/"
        struct Agg { var size: Int64 = 0; var modified: Date? }
        var dirAgg: [String: Agg] = [:]
        var emptyDirs: Set<String> = []
        var files: [FileItem] = []

        func item(_ name: String, _ inner: String, _ isDir: Bool,
                  _ size: Int64, _ modified: Date?, _ packed: Int64?) -> FileItem {
            FileItem(url: archive.appendingPathComponent(inner, isDirectory: false), name: name,
                     isDirectory: isDir, size: size, modified: modified ?? .distantPast,
                     entryPath: inner, packedSize: packed)
        }

        for e in entries {
            guard e.path.hasPrefix(prefix) else { continue }
            let rest = parent.isEmpty ? e.path : String(e.path.dropFirst(prefix.count))
            guard !rest.isEmpty else { continue }
            if let slash = rest.firstIndex(of: "/") {
                let dir = String(rest[..<slash])
                var a = dirAgg[dir] ?? Agg()
                a.size += e.size
                if let m = e.modified, a.modified == nil || m > a.modified! { a.modified = m }
                dirAgg[dir] = a
            } else if e.isDirectory {
                emptyDirs.insert(rest)
            } else {
                let inner = prefix + rest
                files.append(item(rest, inner, false, e.size, e.modified, e.packed))
            }
        }

        var out: [FileItem] = []
        for (dir, agg) in dirAgg {
            out.append(item(dir, prefix + dir, true, agg.size, agg.modified, nil))
        }
        for d in emptyDirs where dirAgg[d] == nil {
            out.append(item(d, prefix + d, true, 0, nil, nil))
        }
        out += files
        return out.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// Double-click a file inside the archive: extract just it to a scratch folder and
    /// hand it to the default app. Cleaning happens when the archive is closed.
    @Published var previewDir: URL?

    func previewEntry(_ item: FileItem) {
        guard let archive = openArchive, let inner = item.entryPath else { return }
        let tmp = previewDir ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("peazip27-preview-\(UUID().uuidString)")
        previewDir = tmp
        // quiet: peeking at a file should not throw a modal sheet over the window
        run(title: "打开 \(item.name)", quiet: true) { line, progress in
            let r = ArchivePassword.read(archive) {
                ArchiveEngine.extractEntries(archive, paths: [inner], to: tmp, onLine: line, onProgress: progress)
            }
            if r.ok {
                let f = tmp.appendingPathComponent(inner)
                DispatchQueue.main.async {
                    if FileManager.default.fileExists(atPath: f.path) {
                        NSWorkspace.shared.open(f)
                    }
                }
            }
            return r
        }
    }

    private func cleanPreviewDir() {
        if let d = previewDir { try? FileManager.default.removeItem(at: d) }
        previewDir = nil
    }

    /// Copy (not move) the file dropped from Finder into the open archive's folder first,
    /// so the user sees what is being added. Not used for the drag-out path.
    func importDropped(_ urls: [URL]) {
        addItemsToOpenArchive(urls)
    }

    /// Take the user to the Full Disk Access pane.
    ///
    /// An app cannot grant itself this permission: the list lives in macOS's SIP-protected
    /// TCC database (tccutil only resets entries, never adds them). Opening the pane is the
    /// entire extent of what software is allowed to do here; the switch and the
    /// authentication are the user's.
    /// Marshal 7-Zip's percentage onto the main thread. Publishing on every callback floods
    /// the view; an integer change is enough for a progress bar.
    private func setProgress(_ percent: Int, _ detail: String?) {
        let value = Double(max(0, min(99, percent))) / 100
        if progress != value { progress = value }
        if detail != progressDetail { progressDetail = detail }
    }

    /// Re-open the log panel on demand, for when the summary in the status bar is not
    /// enough and the operation is long gone.
    func showLastLog() {
        opSheet = OpSheet(title: lastResult ?? "上次操作日志")
    }

    static func openFullDiskAccessSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles",
        ]
        for s in candidates {
            if let u = URL(string: s), NSWorkspace.shared.open(u) {
                appLog.notice("已打开完全磁盘访问设置面板")
                return
            }
        }
        appLog.notice("打开完全磁盘访问设置面板失败")
    }

    /// A folder we are actually allowed to write to.
    ///
    /// macOS refuses writes inside another app's container — WeChat and QQ keep received
    /// files in theirs — and Finder only authorises *reading* the file the user opened, not
    /// writing next to it. Extracting there fails with a bare status=2, which is the
    /// "解压不了" case: the archive opens and lists fine, only the write is denied.
    static func writableRoot(for file: URL) -> (url: URL, note: String?) {
        let parent = file.deletingLastPathComponent()
        if FileManager.default.isWritableFile(atPath: parent.path) {
            return (parent, nil)
        }
        let downloads = FileManager.default
            .urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
        return (downloads,
                "原位置受系统保护、不可写入（微信 / QQ 等应用文件夹就是这种），已改到 ~/Downloads")
    }

    /// Extract the whole archive, or just the selected entries, next to the archive.
    func extractFromOpenArchive(selectedOnly: Bool) {
        guard let archive = openArchive else { return }
        let paths = selectedOnly ? selection.compactMap { u in
            items.first(where: { $0.url == u })?.entryPath
        } : []
        guard !selectedOnly || !paths.isEmpty else {
            opSheet = OpSheet(title: "解压", detail: "请先选中要解压的内容")
            return
        }
        let (root, note) = Self.writableRoot(for: archive)
        let folder = FinderExtractionService.folderName(for: archive) + (selectedOnly ? "-选中项" : "")
        run(title: "解压 \(selectedOnly ? "\(paths.count) 项" : archive.lastPathComponent)",
            note: note,
            reveal: Prefs.openAfterExtract, cancelSafe: true, extracting: true) { line, progress in
            ArchiveEngine.extractForUser(archive, paths: paths, root: root, folder: folder, onLine: line, onProgress: progress)
        }
    }

    func chooseDestinationForArchiveSelection(_ urls: Set<URL>) {
        guard let directory = extractionDestination() else { return }
        exportArchiveSelection(urls, to: directory, label: directory.lastPathComponent)
    }

    func extractSelectionToDesktop(_ urls: Set<URL>) {
        guard let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first else { return }
        exportArchiveSelection(urls, to: desktop, label: "桌面")
    }

    private func exportArchiveSelection(_ urls: Set<URL>, to directory: URL, label: String) {
        guard !busy, let archive = openArchive else { return }
        let paths = items.filter { urls.contains($0.url) }.compactMap(\.entryPath)
        guard !paths.isEmpty else { return }

        run(title: "解压 \(paths.count) 项到\(label)", cancelSafe: true, extracting: true) { line, progress in
            do {
                try ArchiveEntryExport.export(archive, paths: paths, to: directory, onProgress: { percent, detail in
                    progress(min(99, percent), detail)
                }) { output in
                    line("已保存：\(output.lastPathComponent)")
                }
                return .init(output: "", status: 0)
            } catch is CancellationError { return .passwordCancelled }
            catch {
                return .init(output: error.localizedDescription, status: 1)
            }
        }
    }

    // MARK: - Editing an archive in place

    var canModifyOpenArchive: Bool {
        guard let a = openArchive else { return false }
        return ArchiveEngine.canModify(a)
    }

    /// Why editing is unavailable, for the UI to show instead of a dead button.
    var modifyHint: String? {
        guard let a = openArchive else { return nil }
        return ArchiveEngine.modifyRefusal(a)
    }

    /// Files dropped onto the window (or picked in the panel) are added into the open
    /// archive. Refused formats say why rather than failing silently in the log.
    func addItemsToOpenArchive(_ urls: [URL]) {
        guard let archive = openArchive else { return }
        guard let refusal = ArchiveEngine.modifyRefusal(archive) else {
            let items = Self.existing(urls)
            guard !items.isEmpty else { return }
            run(title: "添加 \(items.count) 项 → \(archive.lastPathComponent)") { line, progress in
                ArchiveEngine.addInto(archive, items: items, onLine: line, onProgress: progress)
            }
            return
        }
        opSheet = OpSheet(title: "无法添加", detail: refusal)
    }

    func addFilesToOpenArchive() {
        guard let archive = openArchive else { return }
        if let refusal = ArchiveEngine.modifyRefusal(archive) {
            opSheet = OpSheet(title: "无法添加", detail: refusal)
            return
        }
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = true
        p.allowsMultipleSelection = true
        p.prompt = "添加"
        p.message = "选择要添加进 \(archive.lastPathComponent) 的文件或文件夹"
        guard p.runModal() == .OK else { return }
        addItemsToOpenArchive(p.urls)
    }

    func deleteSelectedFromOpenArchive() {
        guard let archive = openArchive else { return }
        if let refusal = ArchiveEngine.modifyRefusal(archive) {
            opSheet = OpSheet(title: "无法删除", detail: refusal)
            return
        }
        let paths = selection.compactMap { u in
            items.first(where: { $0.url == u })?.entryPath
        }
        guard !paths.isEmpty else {
            opSheet = OpSheet(title: "删除", detail: "请先选中要删除的内容")
            return
        }
        // Destructive and irreversible: it rewrites the archive in place.
        let alert = NSAlert()
        alert.messageText = "从压缩包中删除 \(paths.count) 项？"
        alert.informativeText = "将直接修改 \(archive.lastPathComponent) 本身，无法撤销。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        run(title: "从压缩包删除 \(paths.count) 项") { line, progress in
            ArchiveEngine.deleteEntries(archive, paths: paths, onLine: line, onProgress: progress)
        }
    }

    // MARK: - Finder services

    private static func existing(_ urls: [URL]) -> [URL] {
        urls.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Compress the given items into `<name>.<ext>` next to the first one.
    func compressFromService(_ urls: [URL], format: ArchiveEngine.Format) {
        let items = Self.existing(urls)
        guard let first = items.first else { return }
        openFromFinder(items)               // show what is being worked on
        let (dir, note) = Self.writableRoot(for: first)
        let base = items.count == 1
            ? first.deletingPathExtension().lastPathComponent
            : dir.lastPathComponent
        let name = (base.isEmpty ? "archive" : base) + "." + format.ext
        let target = dir.appendingPathComponent(name)
        run(title: "压缩 \(items.count) 个项目 → \(name)", note: note, cancelSafe: true) { line, progress in
            ArchiveEngine.add(sources: items, to: target, format: format,
                              level: Prefs.compressionLevel,
                              exclusions: Prefs.exclusionPatterns,
                              onLine: line, onProgress: progress)
        }
    }

    func testFromService(_ urls: [URL]) {
        let archives = Self.existing(urls).filter {
            FileItem.archiveExtensions.contains($0.pathExtension.lowercased())
        }
        guard !archives.isEmpty else {
            opSheet = OpSheet(title: "测试", detail: "选中的项目里没有压缩包")
            return
        }
        openFromFinder(archives)
        run(title: "测试完整性（\(archives.count) 个）", cancelSafe: true) { line, progress in
            var last = ArchiveEngine.Result(output: "", status: 0)
            for a in archives {
                line("▸ \(a.lastPathComponent)")
                last = ArchiveEngine.test(a, onLine: line, onProgress: progress)
                if !last.ok { break }
            }
            return last
        }
    }

    // MARK: - Navigation

    // Places are pre-loaded OFF the main thread and stored. Computing them inside a
    // view body means `FileManager` calls against ~/Desktop, ~/Documents and
    // ~/Downloads — all TCC-protected — which block on the privacy prompt while
    // SwiftUI is still evaluating the body, so the window never appears.
    @Published var favorites: [Place] = []
    @Published var volumes: [Place] = [
        Place(name: "文件系统", url: URL(fileURLWithPath: "/"), symbol: "internaldrive")
    ]

    /// Standard folders that exist, decided by listing ~ (allowed) instead of
    /// stat-ing each protected folder (which is what triggers the prompt).
    nonisolated static func buildPlaces() -> ([Place], [Place]) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let present = Set((try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? [])
        let wanted: [(String, String, String)] = [
            ("Desktop", "桌面", "desktopcomputer"),
            ("Documents", "文档", "doc.text"),
            ("Downloads", "下载", "arrow.down.circle"),
            ("Movies", "影片", "film"),
            ("Music", "音乐", "music.note"),
            ("Pictures", "图片", "photo"),
        ]
        var fav: [Place] = [
            Place(name: "主目录", url: home, symbol: "house")
        ]
        for (dir, label, sym) in wanted where present.contains(dir) {
            fav.append(Place(name: label, url: home.appendingPathComponent(dir), symbol: sym))
        }

        var vols: [Place] = [
            Place(name: "文件系统", url: URL(fileURLWithPath: "/"), symbol: "internaldrive")
        ]
        if let v = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: "/Volumes"),
                                                               includingPropertiesForKeys: nil) {
            for u in v.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                vols.append(Place(name: u.lastPathComponent, url: u, symbol: "externaldrive"))
            }
        }
        return (fav, vols)
    }

    func loadPlaces() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let (fav, vols) = AppModel.buildPlaces()
            DispatchQueue.main.async {
                self?.favorites = fav
                self?.volumes = vols
            }
        }
    }

    var home: Place {
        Place(name: "主目录", url: FileManager.default.homeDirectoryForCurrentUser, symbol: "house")
    }

    func go(to url: URL, record: Bool = true) {
        let dest = url.standardizedFileURL
        // Any filesystem navigation leaves archive browsing behind.
        let wasBrowsing = isBrowsingArchive
        if wasBrowsing {
            openArchive = nil
            archivePath = ""
            cleanPreviewDir()
        }
        if dest.path == currentURL.path {
            // Leaving an archive without moving: the list must go back to the folder
            // listing, or it would keep showing entries for a closed archive.
            if wasBrowsing { selection.removeAll(); reload() }
            return
        }
        if record { backStack.append(currentURL); forwardStack.removeAll() }
        currentURL = dest
        selection.removeAll()
        reload()
    }

    func goBack() {
        // Inside an archive, "back" steps up ONE level — the same thing 上级 does — and only
        // leaves the archive when already at its root. Exiting from any depth made the button
        // jump straight out of the archive, losing the level the user was working in.
        if isBrowsingArchive { goUp(); return }
        guard let prev = backStack.popLast() else { return }
        forwardStack.append(currentURL)
        currentURL = prev
        selection.removeAll()
        reload()
    }

    func goForward() {
        guard !isBrowsingArchive else { return }
        guard let next = forwardStack.popLast() else { return }
        backStack.append(currentURL)
        currentURL = next
        selection.removeAll()
        reload()
    }

    func goUp() {
        if isBrowsingArchive {
            // Inside the archive: step up one level, or out of the archive at the root.
            if archivePath.isEmpty {
                exitArchive()
            } else if let slash = archivePath.lastIndex(of: "/") {
                goToArchivePath(String(archivePath[..<slash]))
            } else {
                goToArchivePath("")
            }
            return
        }
        let parent = currentURL.deletingLastPathComponent()
        guard parent.path != currentURL.path else { return }
        go(to: parent)
    }

    var canGoBack: Bool { isBrowsingArchive || !backStack.isEmpty }
    var canGoForward: Bool { !isBrowsingArchive && !forwardStack.isEmpty }
    var canGoUp: Bool { isBrowsingArchive || currentURL.path != "/" }

    /// Clickable path components for the breadcrumb bar.
    ///
    /// Built from `pathComponents`, NOT by looping on `deletingLastPathComponent()`:
    /// for a directory URL that call does not actually shorten the path (it keeps a
    /// trailing slash), so `parent.path == u.path` never becomes true and the loop
    /// spins forever — which froze the whole window at 0×0 with the main thread at
    /// 100% CPU. `pathComponents` always terminates.
    var crumbs: [Crumb] {
        let comps = currentURL.standardizedFileURL.pathComponents
        var out: [Crumb] = []
        var url = URL(fileURLWithPath: "/")
        for (i, c) in comps.enumerated() {
            if i == 0 {
                out.append(Crumb(name: "/", url: url))
                continue
            }
            // `c` is never ".." or "." in a standardized URL
            url.appendPathComponent(c)
            out.append(Crumb(name: c, url: url))
        }
        // While browsing, the trail continues through the archive: the archive itself,
        // then each folder inside it.
        if let a = openArchive {
            out.append(Crumb(name: a.lastPathComponent, url: a, innerPath: ""))
            if !archivePath.isEmpty {
                var acc = ""
                for part in archivePath.split(separator: "/") {
                    acc = acc.isEmpty ? String(part) : acc + "/" + part
                    out.append(Crumb(name: String(part), url: a, innerPath: acc))
                }
            }
        }
        return out
    }

    // MARK: - Listing

    /// Never touch the disk on the main thread: a TCC-protected folder (Desktop,
    /// Documents, Downloads) can block for as long as its consent prompt is up,
    /// which stalls the whole UI. Scan off-thread and publish on main.
    func reload() {
        // While an archive is open the list belongs to it; a filesystem rescan would
        // replace archive entries with the containing folder's contents.
        if isBrowsingArchive { return }
        listGeneration &+= 1
        let generation = listGeneration
        isListing = true
        let dir = currentURL
        let hidden = showHidden
        let asc = ascending
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let scanned = AppModel.scan(dir, includeHidden: hidden, ascending: asc)
            DispatchQueue.main.async {
                // Both conditions matter: the user may have entered an archive while this
                // scan was in flight, and publishing afterwards would replace the archive
                // listing with the folder's contents (currentURL is unchanged in that
                // case, so the path check alone is not enough).
                guard let self, !self.isBrowsingArchive, self.listGeneration == generation,
                      self.currentURL.path == dir.path else { return }
                self.isListing = false
                self.items = scanned
            }
        }
    }

    nonisolated static func scan(_ dir: URL, includeHidden: Bool, ascending: Bool) -> [FileItem] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isHiddenKey]
        guard let urls = try? fm.contentsOfDirectory(at: dir,
                                                     includingPropertiesForKeys: keys,
                                                     options: includeHidden ? [] : [.skipsHiddenFiles]) else {
            return []
        }
        var out: [FileItem] = []
        out.reserveCapacity(urls.count)
        for u in urls {
            let rv = try? u.resourceValues(forKeys: Set(keys))
            if !includeHidden, rv?.isHidden == true { continue }
            out.append(FileItem(url: u,
                                name: u.lastPathComponent,
                                isDirectory: rv?.isDirectory ?? false,
                                size: Int64(rv?.fileSize ?? 0),
                                modified: rv?.contentModificationDate ?? .distantPast))
        }
        return out.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            let r = a.name.localizedStandardCompare(b.name)
            return ascending ? r == .orderedAscending : r == .orderedDescending
        }
    }

    var statusText: String {
        // Operations report here instead of in a modal panel.
        if let op = currentOp { return "⏳ \(op)" + (queuedCount > 0 ? " · 等待 \(queuedCount) 项" : "") }
        if let r = lastResult { return r }
        return itemSummary
    }

    private var itemSummary: String {
        // Directories are NOT filtered out of the size sum. A folder item carries its whole
        // subtree's aggregated size (which is why the row can show "507.1 MB"), and its
        // children live in a deeper level rather than in `items`, so summing everything here
        // is correct and cannot double count. Filtering them out made an archive whose root
        // holds a single folder report "解压后 0 KB" right next to that 507.1 MB row.
        let dirs = items.filter(\.isDirectory).count
        let files = items.count - dirs
        let total = items.reduce(Int64(0)) { $0 + $1.size }
        let f = ByteCountFormatter(); f.countStyle = .file
        if isBrowsingArchive {
            let packed = items.compactMap(\.packedSize).reduce(Int64(0), +)
            var s = "压缩包内：\(dirs) 个文件夹，\(files) 个文件，解压后 \(f.string(fromByteCount: total))"
            if packed > 0, total > 0 {
                s += "，压缩后 \(f.string(fromByteCount: packed))（\(Int(Double(packed) / Double(total) * 100))%）"
            }
            return s
        }
        return "\(dirs) 个文件夹，\(files) 个文件，共 \(f.string(fromByteCount: total))"
    }

    var selectedItems: [FileItem] { items.filter { selection.contains($0.url) } }
    var selectedArchives: [FileItem] { selectedItems.filter { $0.isArchive && !$0.isDirectory } }

    // MARK: - Operations

    /// `quiet` operations (double-click previews) do not raise the log sheet — a sheet
    /// popping up every time you peek at a file is worse than no feedback. A failure
    /// still surfaces itself, so nothing is swallowed.
    func run(title: String,
                     note: String? = nil,
                     reveal: Bool = false,
                     quiet: Bool = false, cancelSafe: Bool = false, extracting: Bool = false,
                     _ work: @escaping (@escaping (String) -> Void,
                                        @escaping (Int, String?) -> Void) -> ArchiveEngine.Result) {
        if activeJob != nil {
            pending.append((title, { [weak self] in
                self?.run(title: title, note: note, reveal: reveal, quiet: quiet,
                          cancelSafe: cancelSafe, extracting: extracting, work)
            }))
            queuedCount = pending.count
            return
        }
        let job = ArchiveJob { [weak self] committing in
            DispatchQueue.main.async {
                guard let self, self.activeJob === committing else { return }
                self.finishPhase("正在保存…")
            }
        }
        activeJob = job
        finishing = nil
        estimate = extracting ? ProgressEstimate() : nil
        if !busy { busy = true }
        cancellable = cancelSafe
        logLines = ["▸ \(title)"]
        if let note { logLines.append("⚠️ \(note)") }
        currentOp = quiet ? nil : title
        lastResult = nil
        progress = nil
        progressDetail = nil
        let append: (String) -> Void = { [weak self] line in
            DispatchQueue.main.async {
                guard let self, self.activeJob === job, !job.cancelled else { return }
                if self.logLines.count >= 2000 { self.logLines.removeFirst(500) }
                self.logLines.append(line)
            }
        }
        let report: (Int, String?) -> Void = { [weak self] pct, detail in
            DispatchQueue.main.async {
                guard let self, self.activeJob === job, !job.cancelled, self.finishing == nil else { return }
                if extracting, let previous = self.progress, Double(pct) / 100 < previous { return }
                if extracting {
                    self.estimate?.record(min(99, max(0, pct)), at: ProcessInfo.processInfo.systemUptime)
                }
                self.setProgress(pct, detail)
            }
        }
        ArchiveJob.queue.async {
            let r = ArchiveJob.$current.withValue(cancelSafe ? job : nil) { () -> ArchiveEngine.Result in
                guard !job.cancelled else { return .passwordCancelled }
                return ArchivePassword.interactive { work(append, report) }
            }
            let completed = job.beginCommit(notify: false)
            DispatchQueue.main.async {
                guard self.activeJob === job else { return }
                self.activeJob = nil
                self.estimate = nil
                self.finishing = nil
                self.cancellable = false
                self.currentOp = nil
                self.progress = nil
                self.progressDetail = nil
                if !completed || r.cancelledPassword {
                    self.logLines.append("已取消")
                    self.lastResult = "已取消 \(title)"
                } else if r.ok {
                    self.logLines.append("✅ 完成")
                    if let saved = r.savedURL {
                        self.logLines.append("已保存到 \(saved.path)")
                        if reveal { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                    }
                    if !quiet {
                        self.lastResult = r.savedURL.map { "✅ \(title) · 已保存到 \($0.lastPathComponent)" } ?? "✅ \(title)"
                    }
                } else {
                    self.failures.append("❌ \(title)（退出码 \(r.status)）\n" +
                        r.output.split(separator: "\n").suffix(12).joined(separator: "\n"))
                }
                if !quiet {
                    let state = !completed || r.cancelledPassword ? "已取消" : (r.ok ? "已完成" : "失败")
                    self.queueSummary.append("\(state) · \(title)" + (r.savedURL.map { " → \($0.path)" } ?? ""))
                }
                if !self.pending.isEmpty {
                    let next = self.pending.removeFirst()
                    self.queuedCount = self.pending.count
                    next.start()
                    return
                }
                if self.queueSummary.count > 1 {
                    self.logLines += self.queueSummary
                    let skipped = self.queueSummary.filter { $0.hasPrefix("已取消") }.count
                    let count = self.queueSummary.count - skipped - self.failures.count
                    self.lastResult = "已完成 \(max(0, count)) 项" + (skipped > 0 ? "，已取消 \(skipped) 项" : "")
                }
                self.queueSummary.removeAll()
                if !self.failures.isEmpty {
                    self.logLines += self.failures
                    self.lastResult = "❌ \(self.failures.count) 项操作失败"
                    self.opSheet = OpSheet(title: "操作失败（\(self.failures.count) 项）")
                    self.failures.removeAll()
                }
                if self.isBrowsingArchive { self.loadArchiveEntries() } else { self.reload() }
                self.busy = false
                AppDelegate.finishBackgroundServicesIfIdle()
            }
        }
    }

    func beginAdd() {
        let sources = selectedItems.isEmpty ? [currentURL] : selectedItems.map(\.url)
        let base = sources.count == 1
            ? sources[0].deletingPathExtension().lastPathComponent
            : currentURL.lastPathComponent
        addArchiveName = base.isEmpty ? "archive" : base
        guard !busy else { return }
        logLines = []                     // makes the sheet show the form, not the log
        opSheet = OpSheet(title: "添加到压缩包", detail: "\(sources.count) 个项目")
    }

    /// PeaZip's "Convert": unpack to a scratch dir, repack in the target format,
    /// then drop the scratch. 7z itself has no in-place convert.

    func beginConvert() {
        guard let arc = selectedArchives.first else {
            opSheet = OpSheet(title: "转换", detail: "请先选中一个压缩包")
            return
        }
        let fmt: ArchiveEngine.Format = arc.url.pathExtension.lowercased() == "7z" ? .zip : .sevenZ
        let (root, note) = Self.writableRoot(for: arc.url)
        let target = root.appendingPathComponent(arc.url.deletingPathExtension().lastPathComponent + "." + fmt.ext)
        run(title: "转换 \(arc.name) → \(fmt.title)", note: note, cancelSafe: true) { line, progress in
            ArchiveEngine.convert(arc.url, to: target, format: fmt, level: Prefs.compressionLevel,
                                  onLine: line, onProgress: progress)
        }
    }

    func commitAdd(format: ArchiveEngine.Format, name: String, destination: URL?,
                   encryption: ArchiveEncryption? = nil) {
        let sources = selectedItems.isEmpty ? [currentURL] : selectedItems.map(\.url)
        var fileName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if fileName.isEmpty { fileName = "archive" }
        if !fileName.lowercased().hasSuffix("." + format.ext) { fileName += "." + format.ext }
        guard !fileName.contains("/"), !fileName.contains("\0") else {
            opSheet = OpSheet(title: "文件名无效", detail: "请直接填写文件名，并通过位置选择保存目录。")
            return
        }
        let dir = destination ?? currentURL
        let archive = dir.appendingPathComponent(fileName)
        run(title: "添加 \(sources.count) 个项目 → \(archive.lastPathComponent)", cancelSafe: true) { line, progress in
            ArchiveEngine.add(sources: sources, to: archive, format: format,
                              level: Prefs.compressionLevel,
                              exclusions: Prefs.exclusionPatterns, encryption: encryption,
                              onLine: line, onProgress: progress)
        }
    }

    private func extractionDestination() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "选择解压位置"
        panel.prompt = "解压到此处"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.identifier = NSUserInterfaceItemIdentifier("ZunoExtractionDestination")
        return panel.runModal() == .OK ? panel.url : nil
    }

    func chooseExtractionDestination(_ urls: Set<URL>? = nil) {
        guard openArchive != nil || items.contains(where: {
            (urls ?? selection).contains($0.url) && $0.isArchive && !$0.isDirectory
        }) else {
            opSheet = OpSheet(title: "解压", detail: "请先选中一个或多个压缩包")
            return
        }
        guard let root = extractionDestination() else { return }
        if let archive = openArchive {
            extractArchives([archive], toNewFolder: true, destination: root)
        } else {
            beginExtract(toNewFolder: true, urls: urls, destination: root)
        }
    }

    func beginExtract(toNewFolder: Bool = false, urls: Set<URL>? = nil, destination: URL? = nil) {
        let chosen = urls ?? selection
        let archives = items.filter { chosen.contains($0.url) && $0.isArchive && !$0.isDirectory }.map(\.url)
        guard !archives.isEmpty else {
            opSheet = OpSheet(title: "解压", detail: "请先选中一个或多个压缩包")
            return
        }
        extractArchives(archives, toNewFolder: toNewFolder, destination: destination)
    }

    private func extractArchives(_ archives: [URL], toNewFolder: Bool, destination: URL?) {
        let batch = archives.count > 1
        for (index, archive) in archives.enumerated() {
            let (root, note) = destination.map { ($0, nil as String?) } ?? Self.writableRoot(for: archive)
            let folder = toNewFolder || batch ? FinderExtractionService.folderName(for: archive) : nil
            let prefix = batch ? "\(index + 1)/\(archives.count) · " : ""
            run(title: "解压 \(prefix)\(archive.lastPathComponent)", note: note,
                reveal: Prefs.openAfterExtract && index == archives.count - 1, cancelSafe: true, extracting: true) { line, progress in
                ArchiveEngine.extractForUser(archive, root: root, folder: folder,
                                             onLine: line, onProgress: progress)
            }
        }
    }

    func beginTest() {
        let archives = selectedArchives
        guard !archives.isEmpty else {
            opSheet = OpSheet(title: "测试", detail: "请先选中一个压缩包")
            return
        }
        for arc in archives {
            run(title: "测试完整性 \(arc.name)", cancelSafe: true) { line, progress in
                ArchiveEngine.test(arc.url, onLine: line, onProgress: progress)
            }
        }
    }

    func beginSecureDelete() {
        let targets = selectedItems.map(\.url)
        guard !targets.isEmpty else {
            opSheet = OpSheet(title: "安全删除", detail: "请先选中要删除的项目")
            return
        }
        guard !isBrowsingArchive, !busy else { return }
        let passes = Prefs.securePasses
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "永久删除这 \(targets.count) 个项目？"
        let names = targets.prefix(5).map(\.lastPathComponent).joined(separator: "\n")
        alert.informativeText = names + (targets.count > 5 ? "\n…" : "")
            + "\n\n将覆写 \(passes) 遍后删除，无法撤销。遇到文件夹或链接会停止。此操作无法清除备份或快照中的副本。"
        alert.addButton(withTitle: "取消").keyEquivalent = "\r"
        alert.addButton(withTitle: "永久删除").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        run(title: "安全删除 \(targets.count) 个项目（\(passes) 遍覆写）") { line, progress in
            var last = ArchiveEngine.Result(output: "", status: 0)
            for t in targets {
                last = ArchiveEngine.secureDelete(t, passes: passes, onLine: line, onProgress: progress)
                if !last.ok { break }
            }
            return last
        }
    }

    /// ⌘O / 菜单「打开」: act on the current selection in whichever mode we are in.
    /// Exists so that entering a folder never depends on double-click semantics.
    func openSelection() {
        guard let u = selection.first,
              let item = items.first(where: { $0.url == u }) else { return }
        open(item)
    }

    /// Double-click behaviour.
    func open(_ item: FileItem) {
        // Inside an archive: folders descend, files are extracted to a scratch folder and
        // opened with the default app (a preview, not a permanent extraction).
        if item.fromArchive {
            if item.isDirectory {
                goToArchivePath(item.entryPath ?? "")
            } else {
                previewEntry(item)
            }
            return
        }
        if item.isDirectory {
            go(to: item.url)
        } else if item.isArchive {
            // Browse it — extracting on double-click destroys the "just look inside" case.
            enterArchive(item.url)
        } else {
            NSWorkspace.shared.open(item.url)
        }
    }
}
