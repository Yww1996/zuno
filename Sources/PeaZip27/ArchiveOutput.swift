import Foundation
import Darwin

extension ArchiveEngine {
    // Publish completed output without checking and then replacing an existing name.
    // RENAME_EXCL also protects dangling links and empty destination directories.
    static func publish(_ source: URL, as target: URL, directory: Bool = false) throws -> URL {
        let ext = directory ? "" : target.pathExtension
        let base = ext.isEmpty ? target.lastPathComponent : target.deletingPathExtension().lastPathComponent
        for i in 1...10_000 {
            let name = base + (i == 1 ? "" : " (\(i))") + (ext.isEmpty ? "" : ".\(ext)")
            let candidate = target.deletingLastPathComponent().appendingPathComponent(name, isDirectory: directory)
            if renamex_np(source.path, candidate.path, UInt32(RENAME_EXCL)) == 0 { return candidate }
            let code = errno
            if code == EEXIST { continue }
            // External volumes can require a copy. copyItem refuses existing destinations.
            guard code == EXDEV || code == ENOTSUP || code == EINVAL else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            do {
                try FileManager.default.copyItem(at: source, to: candidate)
                return candidate
            } catch CocoaError.fileWriteFileExists { continue }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    private static func staged(in parent: URL = FileManager.default.temporaryDirectory,
                               _ body: (URL) throws -> Result) -> Result {
        let fm = FileManager.default
        let scratch = parent.appendingPathComponent(".zuno-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: scratch, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: scratch) }
            return try body(scratch)
        } catch { return Result(output: error.localizedDescription, status: 2) }
    }

    static func extractForUser(_ archive: URL, paths: [String] = [], root: URL, folder: String?,
                               onLine: ((String) -> Void)? = nil,
                               onProgress: ((Int, String?) -> Void)? = nil) -> Result {
        ArchivePassword.read(archive) {
            extractAttempt(archive, paths: paths, root: root, folder: folder, onLine: onLine, onProgress: onProgress)
        }
    }

    private static func extractAttempt(_ archive: URL, paths: [String], root: URL, folder: String?,
                                       onLine: ((String) -> Void)?,
                                       onProgress: ((Int, String?) -> Void)?) -> Result {
        staged(in: root) { scratch in
            var result = paths.isEmpty
                ? extract(archive, to: scratch, onLine: onLine, onProgress: onProgress)
                : extractEntries(archive, paths: paths, to: scratch, onLine: onLine, onProgress: onProgress)
            guard result.ok else { return result }
            guard ArchiveJob.current?.beginCommit() != false else { throw CancellationError() }
            if let folder {
                let name = ["", ".", ".."].contains(folder) ? "解压文件" : folder
                // Inspect actual output, including hidden siblings. Never flatten a link,
                // a selection, or a differently named folder.
                var source = scratch
                if paths.isEmpty {
                    let children = try FileManager.default.contentsOfDirectory(at: scratch,
                        includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    if children.count == 1, let child = children.first, child.lastPathComponent == name {
                        let values = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                        if values.isDirectory == true && values.isSymbolicLink == false {
                            source = child
                        }
                    }
                }
                result.savedURL = try publish(source, as: root.appendingPathComponent(name), directory: true)
            } else {
                let items = try FileManager.default.contentsOfDirectory(at: scratch, includingPropertiesForKeys: [.isDirectoryKey])
                for child in items {
                    let saved = try publish(child, as: root.appendingPathComponent(child.lastPathComponent),
                                            directory: child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
                    onLine?("已保存 \(saved.lastPathComponent)")
                }
                result.savedURL = root
            }
            onProgress?(100, nil)
            return result
        }
    }

    static func add(sources: [URL], to archive: URL, format: Format,
                    level: Int? = nil, exclusions: [String] = [],
                    encryption: ArchiveEncryption? = nil,
                    onLine: ((String) -> Void)?,
                    onProgress: ((Int, String?) -> Void)? = nil) -> Result {
        staged { scratch in
            let output = scratch.appendingPathComponent("output." + format.ext)
            var result = pack(sources: sources, to: output, format: format, level: level,
                              exclusions: exclusions, encryption: encryption,
                              onLine: onLine, onProgress: onProgress)
            guard result.ok else { return result }
            guard ArchiveJob.current?.beginCommit() != false else { throw CancellationError() }
            result.savedURL = try publish(output, as: archive)
            return result
        }
    }

    static func convert(_ archive: URL, to target: URL, format: Format, level: Int? = nil,
                        onLine: ((String) -> Void)? = nil,
                        onProgress: ((Int, String?) -> Void)? = nil) -> Result {
        guard format.ext != archive.pathExtension.lowercased() else {
            return Result(output: "请选择其他压缩格式。", status: 2)
        }
        return staged { scratch in
            let extracted = extract(archive, to: scratch, onLine: onLine) { pct, detail in
                onProgress?(pct / 2, detail)
            }
            guard extracted.ok else { return extracted }
            let fm = FileManager.default
            var scanError: Error?
            guard let files = fm.enumerator(at: scratch, includingPropertiesForKeys: [.isSymbolicLinkKey],
                                            errorHandler: { _, error in scanError = error; return false }) else {
                throw CocoaError(.fileReadUnknown)
            }
            for case let file as URL in files {
                if try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
                    return Result(output: "压缩包内有符号链接，已停止转换。", status: 2)
                }
            }
            if let scanError { throw scanError }
            let children = try fm.contentsOfDirectory(at: scratch, includingPropertiesForKeys: nil)
            guard !children.isEmpty else { return Result(output: "压缩包为空，无法转换。", status: 2) }
            return add(sources: children, to: target, format: format, level: level,
                       onLine: onLine) { pct, detail in
                onProgress?(50 + pct / 2, detail)
            }
        }
    }
}
