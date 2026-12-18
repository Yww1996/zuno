import Foundation

/// Read-only browsing shortcut for ordinary single-volume ZIPs. Never used
/// to choose extraction destinations or validate archive integrity. Unknown
/// encodings, metadata or layouts fall back to the regular 7-Zip listing.
enum ZipDirectory {
    static func read(_ url: URL, minimumCount: Int = 1000) -> [ArchiveEngine.Entry]? {
        guard url.pathExtension.lowercased() == "zip",
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        do {
            let length = try file.seekToEnd()
            guard length >= 22, length < UInt32.max else { return nil }
            try file.seek(toOffset: length - 22)
            guard let end = try file.read(upToCount: 22), end.count == 22,
                  end.u32(0) == 0x06054b50, end.u32(4) == 0, end.u16(20) == 0 else { return nil }
            let count = end.u16(10), bytes = end.u32(12), offset = end.u32(16)
            guard count >= minimumCount, count < 0xffff, count == end.u16(8),
                  bytes >= count * 46, bytes <= 24 * 1024 * 1024,
                  offset + bytes == Int(length) - 22 else { return nil }
            try file.seek(toOffset: 0)
            guard let header = try file.read(upToCount: 4), header.count == 4,
                  header.u32(0) == 0x04034b50 else { return nil }
            try file.seek(toOffset: UInt64(offset))
            guard let data = try file.read(upToCount: bytes), data.count == bytes else { return nil }
            return parse(data, count: count, offset: offset)
        } catch { return nil }
    }

    private static func parse(_ data: Data, count: Int, offset: Int) -> [ArchiveEngine.Entry]? {
        var result: [ArchiveEngine.Entry] = []
        result.reserveCapacity(count)
        var pos = 0
        var lastDOS = -1
        var lastDate: Date?
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        for _ in 0..<count {
            guard pos + 46 <= data.count, data.u32(pos) == 0x02014b50 else { return nil }
            let flags = data.u16(pos + 8), method = data.u16(pos + 10)
            let packed = data.u32(pos + 20), size = data.u32(pos + 24)
            let nameStart = pos + 46, nameEnd = nameStart + data.u16(pos + 28)
            let extraEnd = nameEnd + data.u16(pos + 30), next = extraEnd + data.u16(pos + 32)
            let attrs = data.u32(pos + 38)
            guard flags & ~0x080e == 0, method == 0 || method == 8,
                  data.u16(pos + 34) == 0, data.u32(pos + 42) + 30 + packed <= offset,
                  size != 0xffffffff, next <= data.count, nameEnd > nameStart,
                  attrs & 0xf0000000 != 0xa0000000 else { return nil }
            let raw = data[nameStart..<nameEnd]
            guard flags & 0x800 != 0 || raw.allSatisfy({ $0 < 128 }),
                  var name = String(bytes: raw, encoding: .utf8),
                  !name.contains("\\"), !name.hasPrefix("/"), !name.utf8.contains(where: { $0 < 32 })
            else { return nil }
            let folder = name.hasSuffix("/") || attrs & 16 != 0 || attrs & 0xf0000000 == 0x40000000
            if name.hasSuffix("/") { name.removeLast() }
            guard !name.isEmpty, !name.split(separator: "/").contains(where: { $0 == ".." || $0 == "." })
            else { return nil }

            var modified: Date?
            var i = nameEnd
            while i < extraEnd {
                guard i + 4 <= extraEnd else { return nil }
                let tag = data.u16(i), length = data.u16(i + 2)
                i += 4
                guard i + length <= extraEnd else { return nil }
                switch tag {
                case 0x5455:
                    guard length >= 5, data[i] & 1 != 0 else { return nil }
                    modified = Date(timeIntervalSince1970: Double(Int32(truncatingIfNeeded: data.u32(i + 1))))
                case 0x7875: break // Unix UID/GID
                default: return nil
                }
                i += length
            }
            if modified == nil {
                // DOS timestamps are local wall time, with two-second precision.
                let dos = data.u32(pos + 12)
                if dos != lastDOS {
                    let month = dos >> 21 & 15, day = dos >> 16 & 31
                    let hour = dos >> 11 & 31, minute = dos >> 5 & 63, second = (dos & 31) * 2
                    guard (1...12).contains(month), day > 0, hour < 24, minute < 60, second < 60 else { return nil }
                    let parts = DateComponents(year: 1980 + (dos >> 25), month: month,
                                               day: day, hour: hour, minute: minute, second: second)
                    guard parts.isValidDate(in: calendar) else { return nil }
                    lastDate = calendar.date(from: parts)
                    lastDOS = dos
                }
                modified = lastDate
            }
            result.append(.init(path: name, isDirectory: folder, size: Int64(size),
                                packed: Int64(packed), modified: modified))
            pos = next
        }
        return pos == data.count ? result : nil
    }
}

private extension Data {
    // Callers check the whole enclosing record before reading fields.
    func u16(_ i: Int) -> Int {
        withUnsafeBytes { Int(UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: i, as: UInt16.self))) }
    }
    func u32(_ i: Int) -> Int {
        withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: i, as: UInt32.self))) }
    }
}
