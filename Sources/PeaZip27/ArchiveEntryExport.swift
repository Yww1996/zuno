import Foundation
import UniformTypeIdentifiers

/// Extract away from both the protected source directory and the destination.
enum ArchiveEntryExport {
    static func promiseType(for item: FileItem) -> String {
        if item.isDirectory { return UTType.folder.identifier }
        // Dynamic and third-party types need not conform to public.data, which
        // AppKit requires for a file promise even if the filename has an extension.
        if let type = UTType(filenameExtension: item.url.pathExtension), type.conforms(to: .data) {
            return type.identifier
        }
        return UTType.data.identifier
    }

    enum Failure: LocalizedError {
        case invalidPath
        case extraction(String)
        case missing(String)

        var errorDescription: String? {
            switch self {
            case .invalidPath: return "压缩包里的文件路径不安全。"
            case .extraction(let detail): return "无法从压缩包中提取文件。\n\(detail)"
            case .missing(let path): return "压缩工具未输出选中的项目：\(path)"
            }
        }
    }

    static func withExtractedEntry(_ archive: URL, path: String, interactive: Bool = false,
                                   onProgress: ((Int, String?) -> Void)? = nil,
                                   _ use: (URL) throws -> Void) throws {
        func extract() throws {
            try withExtractedEntries(archive, paths: [path], onProgress: onProgress) { files in
                try use(files[0])
            }
        }
        if interactive { try ArchivePassword.interactive { try extract() } } else { try extract() }
    }

    private static func withExtractedEntries(_ archive: URL, paths: [String],
                                             onProgress: ((Int, String?) -> Void)?,
                                             _ use: ([URL]) throws -> Void) throws {
        guard !paths.isEmpty, paths.allSatisfy({ path in
            !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\") && !path.contains("\0")
                && !path.split(separator: "/").contains("..")
                && !path.split(separator: "/").contains(".")
        }) else { throw Failure.invalidPath }
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("zuno-entry-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        let result = ArchivePassword.read(archive) {
            ArchiveEngine.extractEntries(archive, paths: paths, to: scratch, onLine: nil, onProgress: onProgress)
        }
        if result.cancelledPassword { throw CancellationError() }
        guard result.ok else { throw Failure.extraction(result.output.split(separator: "\n").suffix(10).joined(separator: "\n")) }
        let root = scratch.resolvingSymlinksInPath().path + "/"
        let sources = try paths.map { path in
            let file = scratch.appendingPathComponent(path)
            guard fm.fileExists(atPath: file.path) else { throw Failure.missing(path) }
            guard file.resolvingSymlinksInPath().path.hasPrefix(root) else { throw Failure.invalidPath }
            return file
        }
        try use(sources)
    }

    struct DeliveryTimeout: Error {}

    /// Bound only the wait for Finder to grant access. Once a copy has started,
    /// let it finish, so the caller cannot discard its temporary source mid-write.
    final class PromiseWrite: @unchecked Sendable {
        private enum State { case waiting, writing, finished(Result<Void, Error>), expired }
        private let condition = NSCondition()
        private var state = State.waiting

        func attempt(_ work: () throws -> Void) {
            condition.lock()
            guard case .waiting = state else { condition.unlock(); return }
            state = .writing
            condition.unlock()
            let result = Result { try work() }
            condition.lock()
            state = .finished(result)
            condition.signal()
            condition.unlock()
        }

        func awaitResult(timeout: TimeInterval) throws {
            let deadline = Date().addingTimeInterval(timeout)
            condition.lock()
            defer { condition.unlock() }
            while true {
                switch state {
                case .waiting:
                    if Date() >= deadline { state = .expired; throw DeliveryTimeout() }
                    _ = condition.wait(until: deadline)
                case .writing:
                    condition.wait()
                case .finished(let result):
                    return try result.get()
                case .expired:
                    throw DeliveryTimeout()
                }
            }
        }
    }

    private static let deliveryQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.yww.pea27.finder-delivery"
        queue.qualityOfService = .userInitiated
        return queue
    }()

    static func deliverPromise(_ source: URL, to destination: URL) throws {
        let accessed = destination.startAccessingSecurityScopedResource()
        defer { if accessed { destination.stopAccessingSecurityScopedResource() } }
        let coordinator = NSFileCoordinator()
        let intent = NSFileAccessIntent.writingIntent(with: destination, options: [])
        let write = PromiseWrite()
        coordinator.coordinate(with: [intent], queue: deliveryQueue) { error in
            write.attempt {
                if let error = error as NSError? {
                    // Coordination can be unavailable. Keep the same no-overwrite
                    // copy used on older versions for this specific system error.
                    guard error.domain == NSCocoaErrorDomain,
                          error.code == NSFileWriteUnknownError else { throw error }
                    try FileManager.default.copyItem(at: source, to: destination)
                } else {
                    try FileManager.default.copyItem(at: source, to: intent.url)
                }
            }
        }
        try finishDelivery(write, source: source, destination: destination, timeout: 2) {
            // Cancellation cannot write to the destination, and must not block the
            // delegate. The expired state already prevents a late accessor running.
            DispatchQueue.global(qos: .utility).async { coordinator.cancel() }
        }
    }

    static func finishDelivery(_ write: PromiseWrite, source: URL, destination: URL,
                               timeout: TimeInterval, cancelCoordination: () -> Void) throws {
        do { try write.awaitResult(timeout: timeout) }
        catch is DeliveryTimeout {
            cancelCoordination()
            // Finder already supplied the final destination as part of the drop.
            // If coordination never started the copy, use that same URL and let
            // macOS enforce permissions. copyItem will not replace an existing item.
            try FileManager.default.copyItem(at: source, to: destination)
        }
    }

    static func export(_ archive: URL, paths: [String], to directory: URL,
                       onProgress: ((Int, String?) -> Void)? = nil,
                       didExport: (URL) -> Void) throws {
        try withExtractedEntries(archive, paths: paths, onProgress: onProgress) { sources in
            guard ArchiveJob.current?.beginCommit() != false else { throw CancellationError() }
            for source in sources {
                let fm = FileManager.default
                let values = try source.resourceValues(forKeys: [.isDirectoryKey])
                let ext = values.isDirectory == true ? "" : source.pathExtension
                let base = ext.isEmpty ? source.lastPathComponent : source.deletingPathExtension().lastPathComponent
                var saved = false
                for index in 1...10_000 {
                    let name = base + (index == 1 ? "" : " (\(index))") + (ext.isEmpty ? "" : ".\(ext)")
                    let target = directory.appendingPathComponent(name)
                    do {
                        try fm.copyItem(at: source, to: target)
                        didExport(target)
                        saved = true
                        break
                    } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
                        continue
                    }
                }
                if !saved { throw CocoaError(.fileWriteFileExists) }
            }
        }
    }
}
