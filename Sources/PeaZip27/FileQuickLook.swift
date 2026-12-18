import SwiftUI
import QuickLookUI

/// A preview owns only its private directory. Local files never enter this type.
final class PreviewCopy {
    let url: URL
    private let directory: URL

    init(archive: URL, path: String) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zuno-preview-\(UUID())", isDirectory: true)
        let destination = root.appendingPathComponent((path as NSString).lastPathComponent)
        try ArchiveEntryExport.withExtractedEntry(archive, path: path, interactive: true) { source in
            let attributes = try fm.attributesOfItem(atPath: source.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw ArchiveEntryExport.Failure.invalidPath
            }
            try fm.createDirectory(at: root, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
            do {
                try fm.moveItem(at: source, to: destination)
            } catch {
                try? fm.removeItem(at: root)
                throw error
            }
        }
        directory = root
        url = destination
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

@MainActor
final class FileQuickLook: ObservableObject {
    @Published var url: URL? {
        didSet {
            if url == nil {
                copy = nil
                cancelPending()
                target = nil
            }
        }
    }
    @Published private var pending: ArchiveJob?
    private var copy: PreviewCopy?
    var loading: Bool { pending != nil }

    private(set) var target: URL?

    nonisolated static func neighbor(in rows: [FileItem], from current: URL, down: Bool) -> FileItem? {
        guard let index = rows.firstIndex(where: { $0.url == current }) else { return nil }
        let step = down ? 1 : -1
        var i = index + step
        while rows.indices.contains(i) {
            if !rows[i].isDirectory { return rows[i] }
            i += step
        }
        return nil
    }

    private func cancelPending() {
        if let pending {
            pending.cancel()
            self.pending = nil
        }
    }

    func close() {
        cancelPending()
        target = nil
        if url != nil { url = nil }
    }

    func show(_ item: FileItem, archive: URL?, failure: @escaping (OpSheet) -> Void) {
        cancelPending()
        guard !item.isDirectory else { close(); return }
        target = item.url
        guard let path = item.entryPath else {
            copy = nil
            url = item.url
            return
        }
        guard let archive else { close(); return }
        let job = ArchiveJob()
        pending = job
        ArchiveJob.queue.async { [weak self] in
            guard !job.cancelled else { return }
            let result = Result {
                try ArchiveJob.$current.withValue(job) {
                    try PreviewCopy(archive: archive, path: path)
                }
            }
            DispatchQueue.main.async {
                // A selection change can invalidate a result already waiting on the main queue.
                guard let self, self.pending === job else { return }
                self.pending = nil
                switch result {
                case .success(let copy):
                    self.copy = copy
                    self.url = copy.url
                case .failure(is CancellationError): self.close()
                case .failure(let error):
                    self.close()
                    failure(OpSheet(title: "无法快速查看「\(item.name)」", detail: error.localizedDescription))
                }
            }
        }
    }
}


/// Quick Look can take keyboard focus away from the file table.
struct PreviewArrowKeys: NSViewRepresentable {
    let preview: FileQuickLook
    let move: (Bool) -> Void

    final class Host: NSView {
        var monitor: Any?
        var action: ((NSEvent) -> Bool)?
    }

    func makeNSView(context: Context) -> Host {
        let host = Host()
        host.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak host] event in
            host?.action?(event) == true ? nil : event
        }
        return host
    }

    func updateNSView(_ host: Host, context: Context) {
        host.action = { [weak host] event in
            guard event.keyCode == 125 || event.keyCode == 126,
                  event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]),
                  let window = host?.window, window.attachedSheet == nil,
                  let url = preview.url, QLPreviewPanel.sharedPreviewPanelExists(),
                  let panel = QLPreviewPanel.shared(), panel.isVisible,
                  panel.currentPreviewItem?.previewItemURL == url,
                  event.window === panel || (event.window === window && window.firstResponder is NSTableView)
            else { return false }
            move(event.keyCode == 125)
            return true
        }
    }

    static func dismantleNSView(_ host: Host, coordinator: ()) {
        if let monitor = host.monitor { NSEvent.removeMonitor(monitor) }
        host.action = nil
    }
}
