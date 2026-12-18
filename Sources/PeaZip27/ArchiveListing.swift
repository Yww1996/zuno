import Foundation

/// 7-Zip -slt records. Keep unfinished bytes across reads so even a split
/// UTF-8 scalar or CRLF cannot change the filename used for extraction.
final class ArchiveListing {
    private var tail = Data()
    private var path = ""
    private var summary = false
    private var directory = false
    private var size: Int64 = 0
    private var packed: Int64 = 0
    private var modified: Date?
    private var lastStamp = ""
    private var lastDate: Date?
    private let formatter = DateFormatter()
    private let archivePath: String
    private var entries: [ArchiveEngine.Entry] = []

    init(_ archive: URL) {
        archivePath = archive.path
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    }

    func consume(_ data: Data) {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var start = 0
            for i in bytes.indices where bytes[i] == 10 {
                let line = bytes[start..<i]
                if tail.isEmpty {
                    parse(String(decoding: line, as: UTF8.self))
                } else {
                    tail.append(contentsOf: line)
                    parse(String(decoding: tail, as: UTF8.self))
                    tail.removeAll(keepingCapacity: true)
                }
                start = i + 1
            }
            if start < bytes.count { tail.append(contentsOf: bytes[start...]) }
        }
    }

    private func parse(_ raw: String) {
        let line = raw.last == "\r" ? raw.dropLast() : raw[...]
        if line.isEmpty { flush(); return }
        if line.hasPrefix("Path = ") { path = String(line.dropFirst(7)) }
        else if line.hasPrefix("Type = ") { summary = true }
        else if line.hasPrefix("Folder = +") || line.hasPrefix("Attributes = D") { directory = true }
        else if line.hasPrefix("Size = ") { size = Int64(line.dropFirst(7)) ?? 0 }
        else if line.hasPrefix("Packed Size = ") { packed = Int64(line.dropFirst(14)) ?? 0 }
        else if line.hasPrefix("Modified = ") {
            let stamp = line.dropFirst(11).prefix(19)
            if stamp != lastStamp {
                lastStamp = String(stamp)
                lastDate = formatter.date(from: lastStamp)
            }
            modified = lastDate
        }
    }

    private func flush() {
        if !summary, !path.isEmpty, path != archivePath {
            entries.append(.init(path: path, isDirectory: directory, size: size,
                                 packed: packed, modified: modified))
        }
        path = ""
        summary = false
        directory = false
        size = 0
        packed = 0
        modified = nil
    }

    func finish() -> [ArchiveEngine.Entry] {
        if !tail.isEmpty { parse(String(decoding: tail, as: UTF8.self)); tail = Data() }
        flush()
        return entries
    }
}

/// Shared only by navigation within one open archive. A reload or mutation
/// always requests a fresh listing. Stat both before and after the initial read.
struct ArchiveSnapshot {
    struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanos: Int
        let changed: Int
        let changedNanos: Int

        init?(_ archive: URL) {
            var info = stat()
            guard stat(archive.path, &info) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
        }
    }

    let stamp: Stamp
    let entries: [ArchiveEngine.Entry]

    init?(_ entries: [ArchiveEngine.Entry], stamp: Stamp?, archive: URL) {
        guard let stamp, entries.count <= 150_000, entries.contains(where: { $0.path.contains("/") }),
              stamp == Stamp(archive) else { return nil }
        // Bound retained metadata independently of the uncompressed payload.
        var budget = 24 * 1024 * 1024
        for entry in entries {
            budget -= MemoryLayout<ArchiveEngine.Entry>.stride + entry.path.utf8.count + 32
            if budget < 0 { return nil }
        }
        self.entries = entries
        self.stamp = stamp
    }
}
