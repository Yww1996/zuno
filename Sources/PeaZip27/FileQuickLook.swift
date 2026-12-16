import SwiftUI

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
        didSet { if url == nil { copy = nil } }
    }
    @Published private var pending: ArchiveJob?
    private var copy: PreviewCopy?
    var loading: Bool { pending != nil }

    func close() {
        if let pending {
            pending.cancel()
            self.pending = nil
        }
        if url != nil { url = nil }
    }

    func show(_ item: FileItem, archive: URL?, failure: @escaping (OpSheet) -> Void) {
        close()
        guard !item.isDirectory else { return }
        guard let path = item.entryPath else {
            url = item.url
            return
        }
        guard let archive else { return }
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
                case .failure(is CancellationError): break
                case .failure(let error):
                    failure(OpSheet(title: "无法快速查看「\(item.name)」", detail: error.localizedDescription))
                }
            }
        }
    }
}
