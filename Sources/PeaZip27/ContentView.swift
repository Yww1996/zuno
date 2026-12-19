import SwiftUI
import QuickLook
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var preview = FileQuickLook()
    @State private var sidebarSel: URL?
    @State private var query = ""
    @State private var sortOrder = [KeyPathComparator(\FileItem.name)]
    @State private var windowTabBarVisible = false
    @AppStorage("showImagePreview") private var showImagePreview = true

    var body: some View {
        let rows = displayed
        NavigationSplitView {
            SidebarView(selection: $sidebarSel)
                .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
        } detail: {
            VStack(spacing: 0) {
                PathBar()
                Divider()
                fileList(rows)
                Divider()
                StatusBar(matchCount: query.isEmpty ? nil : rows.count)
            }
            .background(Color(nsColor: .controlBackgroundColor))
            // Window title = current folder. Gives the window an identity in Mission
            // Control / the window menu, and makes "did a Finder double-click actually
            // navigate?" checkable from outside the process.
            .navigationTitle(model.openArchive?.lastPathComponent ??
                             (model.currentURL.lastPathComponent.isEmpty ? "/" : model.currentURL.lastPathComponent))
            .toolbar { toolbarContent }
        }
        .quickLookPreview($preview.url)
        .background {
            if preview.url != nil {
                PreviewArrowKeys(preview: preview) { down in
                    guard !model.busy, let current = preview.target,
                          let item = FileQuickLook.neighbor(in: displayed, from: current, down: down)
                    else { return }
                    model.selection = [item.url]
                    preview.show(item, archive: model.openArchive) { model.dragFailure = $0 }
                }
                .frame(width: 0, height: 0)
            }
        }
        .onChange(of: model.selection) {
            guard let target = preview.target, model.selection != [target] else { return }
            preview.close()
        }
        .onChange(of: query) {
            preview.close()
            if !query.isEmpty, !model.selection.isEmpty {
                let visible = Set(filtered.map(\.url))
                model.selection.formIntersection(visible)
            }
        }
        .onChange(of: model.archivePath) { query = "" }
        .onDisappear { preview.close() }
        // A single window keeps the seamless unified toolbar. Native window tabs need
        // AppKit's standard chrome instead of the split view's transparent toolbar layout.
        .toolbarBackground(windowTabBarVisible ? .visible : .hidden, for: .windowToolbar)
        .background(WindowTabLayout(tabBarVisible: $windowTabBarVisible).frame(width: 0, height: 0))
        .inspector(isPresented: $showImagePreview) {
            ImagePreviewPane(item: previewItem, archive: model.openArchive,
                             selectionCount: model.selection.count)
                .inspectorColumnWidth(min: 240, ideal: 300, max: 440)
        }
        .searchable(text: $query, placement: .toolbar, prompt: "搜索")
        .onChange(of: sidebarSel) { _, new in if let u = new { model.go(to: u) } }
        .onChange(of: model.currentURL) { _, new in
            if sidebarSel?.path != new.path && !model.favorites.contains(where: { $0.url.path == new.path }) {
                sidebarSel = nil
            }
            // A leftover search term made every freshly opened folder look empty, which
            // reads as "the app is broken" rather than "your filter is still on".
            query = ""
            model.selection.removeAll()
        }
        .onChange(of: model.openArchive) {
            preview.close()
            query = ""
        }
        // These live in the toolbar now, so they have to take effect immediately rather
        // than only at next launch.
        .onChange(of: model.showHidden) { _, _ in model.reload() }
        .sheet(item: $model.opSheet) { sheet in
            if sheet.title.hasPrefix("添加到压缩包") && !model.busy && model.logLines.isEmpty {
                AddArchiveSheet()
            } else {
                OperationLogSheet(sheet: sheet)
            }
        }
        .alert(item: $model.dragFailure) { problem in
            Alert(title: Text(problem.title), message: Text(problem.detail), dismissButton: .default(Text("好")))
        }
        .background(ProgressPopup(active: model.busy && !model.askingForPassword && model.opSheet == nil))
    }

    // MARK: - Toolbar (SF Symbols = vector, crisp at any scale)

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        let inArchive = model.isBrowsingArchive
        let selected = model.selection.count
        let archives = inArchive || selected == 0 ? 0 : model.selectedArchives.count
        ToolbarItemGroup(placement: .navigation) {
            Button("后退", systemImage: "chevron.backward") { model.goBack() }
                .disabled(!model.canGoBack).help("后退")
            Button("前进", systemImage: "chevron.forward") { model.goForward() }
                .disabled(!model.canGoForward).help("前进")
            Button("上一级", systemImage: "arrow.up") { model.goUp() }
                .disabled(!model.canGoUp).help("返回上一级")
        }

        ToolbarItemGroup(placement: .automatic) {
            if inArchive {
                Button("添加文件", systemImage: "plus.circle") { model.addFilesToOpenArchive() }
                    .disabled(!model.canModifyOpenArchive)
                    .help(model.modifyHint ?? "添加文件到当前压缩包")
            } else {
                Button("压缩", systemImage: "archivebox") { model.beginAdd() }
                    .disabled(model.busy || model.isListing)
                    .help(selected == 0 ? "压缩当前文件夹" : "压缩选中的 \(selected) 项")
            }
            Menu {
                if inArchive {
                    Button("解压选中项到…", systemImage: "folder") {
                        model.chooseDestinationForArchiveSelection(model.selection)
                    }.disabled(selected == 0)
                    Button("解压选中项到桌面", systemImage: "desktopcomputer") {
                        model.extractSelectionToDesktop(model.selection)
                    }.disabled(selected == 0)
                    Divider()
                    Button("全部解压", systemImage: "tray.and.arrow.down") {
                        model.extractFromOpenArchive(selectedOnly: false)
                    }
                    Button("全部解压到…", systemImage: "folder.badge.plus") {
                        model.chooseExtractionDestination()
                    }
                } else {
                    if archives == 1 {
                        Button("解压到当前文件夹", systemImage: "folder") {
                            model.beginExtract(toNewFolder: false)
                        }
                    }
                    Button(archives > 1 ? "分别解压到新文件夹" : "解压到新文件夹",
                           systemImage: "folder.badge.plus") {
                        model.beginExtract(toNewFolder: true)
                    }
                    Button("解压到…", systemImage: "ellipsis") { model.chooseExtractionDestination() }
                }
            } label: {
                Label(extractTitle, systemImage: "tray.and.arrow.down")
            } primaryAction: {
                if inArchive { model.extractFromOpenArchive(selectedOnly: selected > 0) }
                else { model.beginExtract(toNewFolder: false) }
            }
            .disabled(model.isListing || (!inArchive && archives == 0))
            .help(inArchive ? extractTitle : (archives > 1 ? "分别解压到独立文件夹" : "解压到当前文件夹"))

            Button("快速查看", systemImage: "eye") {
                if let item = previewItem {
                    preview.show(item, archive: model.openArchive) { model.dragFailure = $0 }
                }
            }
            .disabled(model.busy || model.isListing || preview.loading || previewItem?.isDirectory != false)
            .help("快速查看选中文件（空格）")

            Menu {
                if !inArchive {
                    Button("转换格式", systemImage: "arrow.triangle.2.circlepath") { model.beginConvert() }
                        .disabled(archives == 0)
                    Button("测试完整性", systemImage: "checkmark.seal") { model.beginTest() }
                        .disabled(archives == 0)
                    Divider()
                    Toggle("显示隐藏文件", isOn: $model.showHidden)
                }
                Button("反转当前排序", systemImage: "arrow.up.arrow.down") {
                    guard !sortOrder.isEmpty else { return }
                    sortOrder[0].order = sortOrder[0].order == .forward ? .reverse : .forward
                }
                Button("刷新列表", systemImage: "arrow.clockwise") {
                    inArchive ? model.loadArchiveEntries() : model.reload()
                }.disabled(model.isListing)
                Divider()
                if inArchive {
                    Button("从压缩包删除…", systemImage: "trash", role: .destructive) {
                        model.deleteSelectedFromOpenArchive()
                    }.disabled(selected == 0 || !model.canModifyOpenArchive)
                } else {
                    Button("安全删除…", systemImage: "trash.slash", role: .destructive) {
                        model.beginSecureDelete()
                    }.disabled(selected == 0)
                }
            } label: {
                Label("更多操作", systemImage: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .disabled(model.isListing)
            .help("更多操作与显示选项")
        }
        ToolbarItem(placement: .automatic) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    showImagePreview.toggle()
                }
            } label: {
                Label("图片预览", systemImage: "sidebar.right")
                    .symbolVariant(showImagePreview ? .fill : .none)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            }
            .help(showImagePreview ? "收起图片预览" : "显示图片预览")
            .keyboardShortcut("p", modifiers: [.command, .option])
        }
        if inArchive {
            ToolbarItem(placement: .automatic) {
                Button("关闭压缩包", systemImage: "xmark.circle") { model.exitArchive() }
                    .help("关闭压缩包，回到文件夹")
            }
        }
    }

    private var extractTitle: String {
        if model.isBrowsingArchive {
            return model.selection.isEmpty ? "全部解压" : "解压选中的 \(model.selection.count) 项"
        }
        return "解压"
    }

    // MARK: - File list

    private var filtered: [FileItem] {
        guard !query.isEmpty else { return model.items }
        return model.items.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    private var previewItem: FileItem? {
        guard model.selection.count == 1, let url = model.selection.first else { return nil }
        return model.items.first { $0.url == url }
    }

    /// Clicking a column header re-orders. An explicit sort overrides the folders-first
    /// default, which is what a header click is understood to mean.
    private var displayed: [FileItem] {
        filtered.sorted(using: sortOrder)
    }

    private func fileList(_ rows: [FileItem]) -> some View {
        return Table(rows, selection: $model.selection, sortOrder: $sortOrder) {
            TableColumn("名称", value: \.name) { item in
                HStack(spacing: 7) {
                    FileListIcon(item: item)
                    FileNameLabel(name: item.name, query: query)
                }
                .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                .overlay {
                    FileRowDragSurface(item: item, visibleItems: rows, model: model)
                }
                .help(item.name + (item.fromArchive ? "\n双击打开，拖至访达解压" : "\n双击打开，拖至访达拷贝"))
            }.width(min: 120, ideal: 184)
            TableColumn("类型", value: \.kind) { Text($0.kind).lineLimit(1).foregroundStyle(.secondary) }
                .width(min: 66, ideal: 84)
            TableColumn("大小", value: \.size) { Text($0.sizeText).monospacedDigit().lineLimit(1).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .trailing) }
                .width(min: 58, ideal: 72)
            TableColumn("修改日期", value: \.modified) { Text($0.dateText).monospacedDigit().lineLimit(1).foregroundStyle(.secondary) }
                .width(min: 130, ideal: 134)
        }
        .environment(\.defaultMinListRowHeight, 26)
        .alternatingRowBackgrounds(rows.count > 1 ? .enabled : .disabled)
        .disabled(model.isListing)
        .overlay {
            ListFeedback(loading: model.isListing, empty: rows.isEmpty,
                         archive: model.isBrowsingArchive, query: $query)
        }
        .onKeyPress(.space, phases: [.down]) { key in
            guard key.modifiers.isDisjoint(with: [.command, .option, .control, .shift]) else { return .ignored }
            if preview.loading || preview.url != nil {
                DispatchQueue.main.async { preview.close() }
                return .handled
            }
            guard !model.busy, let item = previewItem, !item.isDirectory,
                  filtered.contains(where: { $0.url == item.url }) else { return .ignored }
            // SwiftUI delivers key presses during view updates.
            DispatchQueue.main.async {
                guard model.selection == [item.url], !model.busy else { return }
                preview.show(item, archive: model.openArchive) { model.dragFailure = $0 }
            }
            return .handled
        }
        .overlay {
            if preview.loading {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("正在准备预览…")
                    Button("取消") { preview.close() }.keyboardShortcut(.cancelAction)
                }
                .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        // Dropping files onto the window adds them into the open archive (the file
        // manager case is deliberately not handled: silently copying files around a
        // folder on a stray drop is not something a user asked for).
        .dropDestination(for: URL.self) { urls, _ in
            guard model.isBrowsingArchive, !urls.isEmpty else { return false }
            model.addItemsToOpenArchive(urls)
            return true
        }
        .contextMenu(forSelectionType: URL.self) { urls in
            if urls.count == 1, let item = model.items.first(where: { urls.contains($0.url) && !$0.isDirectory }) {
                Button("快速查看", systemImage: "eye") {
                    preview.show(item, archive: model.openArchive) { model.dragFailure = $0 }
                }
                .disabled(model.busy || preview.loading)
                Divider()
            }
            if model.isBrowsingArchive {
                if !urls.isEmpty {
                    // A guaranteed way in, independent of double-click semantics.
                    Button("打开 / 进入") {
                        guard let u = urls.first,
                              let item = model.items.first(where: { $0.url == u }) else { return }
                        model.open(item)
                    }
                    Button("解压选中项…") { model.extractFromOpenArchive(selectedOnly: true) }
                    Button("解压选中项到…") { model.chooseDestinationForArchiveSelection(urls) }
                        .disabled(model.busy)
                    Button("解压选中项到桌面") { model.extractSelectionToDesktop(urls) }
                        .disabled(model.busy)
                    Button("从压缩包删除…", role: .destructive) {
                        model.deleteSelectedFromOpenArchive()
                    }
                    .disabled(!model.canModifyOpenArchive)
                    Divider()
                }
                Button("添加文件…") { model.addFilesToOpenArchive() }
                    .disabled(!model.canModifyOpenArchive)
                Button("全部解压…") { model.extractFromOpenArchive(selectedOnly: false) }
                Button("全部解压到…") { model.chooseExtractionDestination() }
                Divider()
                Button("关闭压缩包") { model.exitArchive() }
            } else if !urls.isEmpty {
                Button("打开") {
                    guard let u = urls.first,
                          let item = model.items.first(where: { $0.url == u }) else { return }
                    model.open(item)
                }
                Divider()
                let count = model.items.filter { urls.contains($0.url) && $0.isArchive && !$0.isDirectory }.count
                Button(count > 1 ? "分别解压到新文件夹（\(count) 个）" : "解压到新文件夹") {
                    model.beginExtract(toNewFolder: true, urls: urls)
                }.disabled(count == 0)
                Button("解压到…") { model.chooseExtractionDestination(urls) }.disabled(count == 0)
                Button("测试完整性") { model.beginTest() }
                    .disabled(model.selectedArchives.isEmpty)
                Divider()
                Button("添加到压缩包…") { model.beginAdd() }
                Button("安全删除…", role: .destructive) { model.beginSecureDelete() }
            }
        } primaryAction: { urls in
            guard let u = urls.first, let item = model.items.first(where: { $0.url == u }) else { return }
            model.open(item)
        }
    }

}


// MARK: - Native Finder drag-out

/// A native event surface keeps name-cell dragging independent of SwiftUI's
/// drag recognizer, which consumes the Table's double-click action.
private struct FileRowDragSurface: NSViewRepresentable {
    let item: FileItem
    let visibleItems: [FileItem]
    let model: AppModel

    func makeNSView(context: Context) -> FileRowDragView { FileRowDragView() }
    func updateNSView(_ view: FileRowDragView, context: Context) {
        view.item = item
        view.visibleItems = visibleItems
        view.model = model
    }
}

private final class FileRowDragView: NSView, NSDraggingSource {
    var item: FileItem?
    var visibleItems: [FileItem] = []
    weak var model: AppModel?
    private var mouseStart: NSPoint?
    private var collapseOnClick = false
    // NSFilePromiseProvider's delegate is weak. Retain delegates for the session;
    // queued write operations also retain theirs until delivery completes.
    private var promises: [ArchiveDragPromise] = []

    override func mouseDown(with event: NSEvent) {
        guard let item, let model else { return }
        window?.makeFirstResponder(enclosingTable ?? self)
        mouseStart = event.locationInWindow
        collapseOnClick = false
        if event.modifierFlags.contains(.command) {
            if model.selection.contains(item.url) { model.selection.remove(item.url) }
            else { model.selection.insert(item.url) }
        } else if event.modifierFlags.contains(.shift),
                  let anchor = visibleItems.firstIndex(where: { model.selection.contains($0.url) }),
                  let end = visibleItems.firstIndex(where: { $0.url == item.url }) {
            model.selection.formUnion(visibleItems[min(anchor, end)...max(anchor, end)].map(\.url))
        } else if !model.selection.contains(item.url) {
            model.selection = [item.url]
        } else {
            collapseOnClick = true // keep a multiple selection until we know it isn't a drag
        }
        if event.clickCount == 2 {
            mouseStart = nil
            collapseOnClick = false
            model.open(item)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if collapseOnClick, let item { model?.selection = [item.url] }
        mouseStart = nil
        collapseOnClick = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseStart, let item, let model,
              hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) >= 4 else { return }
        mouseStart = nil
        collapseOnClick = false
        let selected = model.selection.contains(item.url)
            ? visibleItems.filter { model.selection.contains($0.url) } : [item]
        var draggingItems: [NSDraggingItem] = []
        promises = []
        for entry in selected {
            let writer: NSPasteboardWriting
            if entry.fromArchive {
                guard let archive = model.openArchive, let inner = entry.entryPath else { continue }
                let promise = ArchiveDragPromise(archive: archive, inner: inner, item: entry, model: model)
                promises.append(promise)
                writer = RetainedFilePromiseProvider(fileType: ArchiveEntryExport.promiseType(for: entry),
                    promise: promise)
            } else {
                writer = entry.url as NSURL
            }
            let draggingItem = NSDraggingItem(pasteboardWriter: writer)
            let image = FileListIconStore.image(for: entry)
            draggingItem.setDraggingFrame(NSRect(x: 0, y: 0, width: 26, height: 26), contents: image)
            draggingItems.append(draggingItem)
        }
        guard !draggingItems.isEmpty else { return }
        let session = beginDraggingSession(with: draggingItems, event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .pile
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // An archive entry is always copied; dragging never deletes its source.
        context == .outsideApplication ? .copy : []
    }

    private var enclosingTable: NSTableView? {
        var parent = superview
        while let view = parent {
            if let table = view as? NSTableView { return table }
            parent = view.superview
        }
        return nil
    }
}

/// Keep the delegate alive even if the source row disappears during delivery.
private final class RetainedFilePromiseProvider: NSFilePromiseProvider {
    private var promise: ArchiveDragPromise?
    override init() { super.init() }
    convenience init(fileType: String, promise: ArchiveDragPromise) {
        self.init()
        self.promise = promise
        self.fileType = fileType
        self.delegate = promise
    }
    required init?(coder: NSCoder) { fatalError("Not used for archived views") }
}

private final class ArchiveDragPromise: NSObject, NSFilePromiseProviderDelegate {
    let archive: URL
    let inner: String
    let item: FileItem
    weak var model: AppModel?
    init(archive: URL, inner: String, item: FileItem, model: AppModel) {
        self.archive = archive
        self.inner = inner
        self.item = item
        self.model = model
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { ArchiveJob.deliveries }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                             fileNameForType fileType: String) -> String { item.name }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo destination: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        let name = item.name
        let id = UUID()
        DispatchQueue.main.async { [weak model] in model?.beginDelivery(id) }
        defer { DispatchQueue.main.async { [weak model] in model?.endDelivery(id) } }
        let report: (Int, String?) -> Void = { [weak model] percent, detail in
            DispatchQueue.main.async { model?.deliveryProgress(id, percent, detail) }
        }
        report(0, name)
        do {
            try ArchiveEntryExport.withExtractedEntry(archive, path: inner, interactive: true, onProgress: { percent, detail in
                report(min(99, percent), detail)
            }) { source in
                report(99, "正在写入目标文件夹…")
                try ArchiveEntryExport.deliverPromise(source, to: destination)
            }
            completionHandler(nil)
            DispatchQueue.main.async { [weak model] in
                guard model?.busy == false else { return }
                model?.lastResult = "✅ 已复制「\(name)」"
            }
        } catch is CancellationError {
            completionHandler(CocoaError(.userCancelled))
        } catch {
            let detail = error.localizedDescription
            appLog.error("拖出失败: \(detail, privacy: .private)")
            DispatchQueue.main.async { [weak model] in
                model?.dragFailure = OpSheet(title: "无法拖出「\(name)」",
                                            detail: detail + "\n也可以右键选择「解压选中项到…」。")
            }
            completionHandler(error)
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @EnvironmentObject private var model: AppModel
    @Binding var selection: URL?

    var body: some View {
        List(selection: $selection) {
            Section("个人收藏") {
                ForEach(model.favorites) { row($0) }
            }
            Section("位置") {
                ForEach(model.volumes) { row($0) }
            }
            Section("历史") {
                // Identified by URL, not by array offset: an offset changes whenever the
                // list shifts, so SwiftUI rebuilds the rows and the selection is lost.
                ForEach(Array(model.backStack.suffix(6).reversed()), id: \.self) { u in
                    Label {
                        Text(u.lastPathComponent.isEmpty ? "/" : u.lastPathComponent)
                    } icon: {
                        SidebarLocationIcon(url: u, fallbackSymbol: "folder")
                    }
                        .lineLimit(1)
                        .tag(u)
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func row(_ p: Place) -> some View {
        Label {
            Text(p.name)
        } icon: {
            SidebarLocationIcon(url: p.url, fallbackSymbol: p.symbol)
        }
        .tag(p.url)
    }
}

/// Ask macOS for the same folder/volume artwork used by Finder. Icon lookup may
/// touch a protected folder or a mounted share, so keep it out of the UI thread.
private struct SidebarLocationIcon: View {
    let url: URL
    let fallbackSymbol: String
    @State private var icon: NSImage?

    var body: some View {
        Group {
            if let icon {
                Image(nsImage: icon)
                    .renderingMode(.original)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                Image(systemName: fallbackSymbol)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
        .task(id: url) {
            icon = nil
            let location = url
            let loaded = await Task.detached(priority: .utility) {
                NSWorkspace.shared.icon(forFile: location.path)
            }.value
            guard !Task.isCancelled else { return }
            icon = loaded
        }
    }
}

// MARK: - Path bar

struct PathBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: String?
    @EnvironmentObject private var model: AppModel

    var body: some View {
        // Read the crumbs ONCE per body evaluation. Reading `model.crumbs` again
        // inside the row closure (e.g. for `.count`) adds a dependency that keeps
        // invalidating this view.
        let items = model.crumbs
        return ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, c in
                        if idx > 0 {
                            Image(systemName: "chevron.compact.right")
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                        }
                        Button {
                            if let inner = c.innerPath {
                                model.goToArchivePath(inner)
                            } else {
                                model.go(to: c.url)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if idx == 0 {
                                    Image(systemName: "desktopcomputer").font(.system(size: 11))
                                } else if c.innerPath == "" {
                                    Image(systemName: "doc.zipper")
                                        .font(.system(size: 11)).foregroundStyle(Color.accentColor)
                                } else if c.innerPath != nil {
                                    Image(systemName: "folder.fill")
                                        .font(.system(size: 11)).foregroundStyle(Color.accentColor)
                                }
                                Text(c.name)
                                    .font(.system(size: 12.5,
                                                  weight: idx == items.count - 1 ? .semibold : .regular))
                            }
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(idx == items.count - 1 || hovered == c.id
                                        ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear),
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .id(c.id)
                        .onHover { inside in
                            if inside { hovered = c.id }
                            else if hovered == c.id { hovered = nil }
                        }
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered == c.id)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
            }
            .onChange(of: items.last?.id, initial: true) { old, current in
                guard let current else { return }
                withAnimation(reduceMotion || old == current ? nil : .easeOut(duration: 0.18)) {
                    reader.scrollTo(current, anchor: .trailing)
                }
            }
        }
    }
}

// MARK: - Status bar

struct StatusBar: View {
    let matchCount: Int?
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            if let p = model.progress {
                TaskMeter(value: p).frame(width: 100)
                TaskPercent(value: p).font(.system(size: 11.5))
                if let estimate = model.estimate { RemainingTime(estimate: estimate).layoutPriority(1) }
                Text(model.progressDetail ?? model.statusText)
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            } else {
                let summary = model.busy ? model.statusText : matchCount.map {
                    "匹配 \($0) 项，共 \(model.items.count) 项"
                } ?? model.statusText
                Text(summary)
                    .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(summary)
            }
            Spacer(minLength: 4)
            if !model.busy && !model.selection.isEmpty {
                Text("已选 \(model.selection.count) 项")
                    .font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                    .fixedSize().padding(.horizontal, 8).padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }
            // Say WHY this archive cannot be edited, rather than showing greyed-out
            // buttons with no explanation (RAR being the common case).
            if let hint = model.modifyHint {
                Label(hint, systemImage: "lock.fill")
                    .font(.system(size: 11.5)).foregroundStyle(.orange)
                    .lineLimit(1).truncationMode(.middle)
            }
            if !ArchiveEngine.isAvailable {
                Label("未找到 7z 引擎", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5)).foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 12).frame(minHeight: 30)
        .background(Color(nsColor: .windowBackgroundColor))   // flat, not .bar: the material layers
        // a noise dither over it, which reads as a skewed texture in the header band
    }
}

// MARK: - Operation log sheet

struct OperationLogSheet: View {
    @EnvironmentObject private var model: AppModel
    let sheet: OpSheet

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if model.busy { ProgressView().controlSize(.small) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(sheet.title).font(.system(size: 13, weight: .semibold))
                    if !sheet.detail.isEmpty {
                        Text(sheet.detail).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            .padding(14)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(model.logLines.enumerated()), id: \.offset) { i, l in
                            Text(l)
                                .font(.system(size: 11, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(i)
                        }
                    }
                    .padding(12)
                }
                .onChange(of: model.logLines.count) { _, n in
                    withAnimation { proxy.scrollTo(n - 1, anchor: .bottom) }
                }
            }
            .frame(minHeight: 180)
            Divider()
            HStack {
                Spacer()
                TaskCancellationButtons()
                Button(model.busy ? "运行中…" : "关闭") { model.opSheet = nil }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.busy)
            }
            .padding(12)
        }
        .frame(width: 560, height: 380)
    }
}

// MARK: - Add form

struct AddArchiveSheet: View {
    @EnvironmentObject private var model: AppModel
    @State private var destination: URL?
    @State private var format: ArchiveEngine.Format = .zip
    @State private var encrypted = false
    @State private var password = ""
    @State private var confirmation = ""
    @State private var hideNames = false

    private var encryption: ArchiveEncryption? {
        encrypted ? ArchiveEncryption(password: password, hideNames: hideNames) : nil
    }

    private var problem: String? {
        encryption?.problem(for: format, confirmation: confirmation)
    }

    private func clearSecrets() {
        password = ""
        confirmation = ""
        hideNames = false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("添加到压缩包").font(.system(size: 13, weight: .semibold))
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("格式").foregroundStyle(.secondary)
                    Picker("", selection: $format) {
                        ForEach(ArchiveEngine.Format.allCases) { option in
                            Text(option.title).tag(option)
                                .disabled((encrypted && !option.supportsEncryption) ||
                                          (hideNames && option != .sevenZ))
                        }
                    }.labelsHidden().frame(width: 200)
                }
                GridRow {
                    Text("文件名").foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("archive", text: $model.addArchiveName).frame(width: 158)
                        Text(".\(format.ext)").foregroundStyle(.secondary)
                    }
                }
                GridRow {
                    Text("位置").foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Text((destination ?? model.currentURL).path)
                            .lineLimit(1).truncationMode(.middle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .frame(width: 250, alignment: .leading)
                        Button("更改…") {
                            let p = NSOpenPanel()
                            p.canChooseFiles = false; p.canChooseDirectories = true
                            p.directoryURL = model.currentURL
                            if p.runModal() == .OK { destination = p.url }
                        }
                    }
                }
            }
            Divider()
            Toggle("加密压缩（AES-256）", isOn: $encrypted)
                .disabled(!format.supportsEncryption)
                .onChange(of: encrypted) { _, enabled in
                    if !enabled { clearSecrets() }
                }
            if encrypted {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow {
                        Text("密码")
                        SecureField("输入密码", text: $password)
                    }
                    GridRow {
                        Text("确认密码")
                        SecureField("再次输入密码", text: $confirmation)
                    }
                }
                if format == .sevenZ {
                    Toggle("隐藏文件名", isOn: $hideNames)
                }
                Text(hideNames ? "查看包内文件列表也需要密码。" :
                     (format == .zip ? "ZIP 的文件名仍可见。需要隐藏文件名时请选择 7z。" : "未隐藏文件名时，无需密码即可查看文件列表。"))
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                if let problem {
                    Label(problem, systemImage: "info.circle")
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if !format.supportsEncryption {
                Text("加密压缩请选择 ZIP 或 7z。").font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            Text("共 \(model.selectedItems.isEmpty ? 1 : model.selectedItems.count) 个项目")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { model.opSheet = nil }
                Button("创建") {
                    guard problem == nil else { return }
                    model.commitAdd(format: format, name: model.addArchiveName,
                                    destination: destination, encryption: encryption)
                }
                .disabled(problem != nil)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 470)
        .onDisappear { clearSecrets() }
        .onAppear { if model.addArchiveName.isEmpty { model.addArchiveName = "archive" } }
    }
}


// MARK: - Operation progress

/// Shows an operation's progress as a popup instead of only in the corner status bar.
///
/// Held back ~0.7 s on purpose: nearly every extraction finishes in a blink, and a sheet
/// flashing on each quick one is worse than the quiet status line it replaces. A 500 MB
/// folder, on the other hand, deserves to be impossible to miss.
private struct ProgressPopup: View {
    let active: Bool
    @State private var show = false

    var body: some View {
        Color.clear
            .sheet(isPresented: $show) { ProgressSheet() }
            .task(id: active) {
                guard active else { show = false; return }
                try? await Task.sleep(nanoseconds: 700_000_000)
                if !Task.isCancelled { show = true }
            }
    }
}

private struct RemainingTime: View {
    let estimate: ProgressEstimate
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            Text(estimate.label(at: ProcessInfo.processInfo.systemUptime))
                .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

private struct TaskCancellationButtons: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        if model.queuedCount > 0 {
            Button("取消等待中的 \(model.queuedCount) 项") { model.cancelWaiting() }
                .help("继续当前任务，取消所有尚未开始的任务")
        }
        if model.cancellable {
            Button("取消当前任务") { model.cancelCurrent() }
                .keyboardShortcut(.cancelAction)
                .help("取消当前任务，等待中的任务仍会继续")
        }
    }
}

private struct ProgressSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let title = model.finishing ?? model.currentOp.map { "正在\($0)…" } ?? "正在处理…"
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: model.estimate == nil ? "archivebox" : "tray.and.arrow.down")
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 30, height: 30)
                    .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(2, reservesSpace: true).truncationMode(.middle)
                    .help(title)
                Spacer(minLength: 0)
                if let value = model.progress {
                    TaskPercent(value: value).font(.system(size: 13, weight: .semibold))
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Group {
                    if let value = model.progress {
                        TaskMeter(value: value)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
                .frame(height: 8)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: model.progress != nil)
                HStack(spacing: 8) {
                    if let detail = model.progressDetail, !detail.isEmpty {
                        Text(detail).lineLimit(1).truncationMode(.middle).help(detail)
                    } else if model.finishing == nil && model.progress == nil {
                        Text("正在准备…")
                    }
                    Spacer(minLength: 0)
                    if let estimate = model.estimate, model.progress != nil {
                        RemainingTime(estimate: estimate).fixedSize()
                    }
                }
                .font(.system(size: 11.5)).foregroundStyle(.secondary)
                .frame(height: 18)
            }
            Divider()
            HStack(spacing: 8) {
                if model.queuedCount == 0 {
                    Text(model.finishing == nil ? "完成后自动关闭" : "请稍候")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                TaskCancellationButtons()
            }
            .frame(height: 26)
        }
        .frame(width: 340)
        .padding(22)
        .frame(width: 384)
        .interactiveDismissDisabled()
    }
}
