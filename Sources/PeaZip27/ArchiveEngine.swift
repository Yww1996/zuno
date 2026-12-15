import Foundation
import Darwin

/// Wraps the archiver back-end. PeaZip already ships a full 7-Zip build inside its
/// bundle, so this front-end drives that rather than reimplementing archive formats
/// (which is the part that would take years).
///
/// That engine is now **copied into our own bundle** at `Contents/Resources/bin`, which
/// is what makes this app standalone: it no longer needs `/Applications/PeaZip.app` to
/// exist, so the original can be replaced or deleted without breaking archiving.
enum ArchiveEngine {

    /// Bundled engine first, then an external PeaZip install, then Homebrew, then PATH.
    /// Resolved once: the status bar asks for this during view body evaluation and
    /// repeated `isExecutableFile` calls there are wasted syscalls on the main thread.
    private static let resolvedSevenZip: URL? = {
        var fixed: [String] = []
        if let res = Bundle.main.resourceURL {
            fixed.append(res.appendingPathComponent("bin/7z/7z").path)
        }
        fixed += [
            // Our own installed layout first: a bare/binary build (or a copy run outside
            // its bundle) still finds the engine the installed app carries. Without this
            // the fallback list only knew the ORIGINAL PeaZip's layout, so the engine
            // looked missing even on a machine where the app was installed.
            "/Applications/Zuno.app/Contents/Resources/bin/7z/7z",
            "/Applications/PeaZip.app/Contents/Resources/bin/7z/7z",
            // original PeaZip / upstream layouts
            "/Applications/PeaZip.app/Contents/MacOS/bin/7z/7z",
            "/Applications/peazip.app/Contents/MacOS/bin/7z/7z",
            "/opt/homebrew/bin/7z",
            "/usr/local/bin/7z",
            "/usr/bin/7z",
        ]
        for p in fixed where FileManager.default.isExecutableFile(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        let env = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        for dir in env.split(separator: ":") {
            let p = "\(dir)/7z"
            if FileManager.default.isExecutableFile(atPath: p) { return URL(fileURLWithPath: p) }
        }
        return nil
    }()

    static var sevenZip: URL? { resolvedSevenZip }

    static var isAvailable: Bool { sevenZip != nil }

    /// `7z` version banner, resolved once (the Settings window shows it).
    ///
    /// 7z prints `7-Zip (z) 26.02 (arm64) : Copyright (c) 1999-2026 Igor Pavlov : ...` —
    /// a long English tail that looks out of place in a Chinese UI, so keep just the
    /// product, version and architecture.
    static let version: String? = {
        guard let z = sevenZip else { return nil }
        let first = run(z, ["i"]).output.split(separator: "\n").first.map(String.init) ?? ""
        guard !first.isEmpty else { return nil }
        var s = first.replacingOccurrences(of: "7-Zip (z) ", with: "7-Zip ")
        if let cut = s.range(of: " : ") { s = String(s[..<cut.lowerBound]) }
        return s.trimmingCharacters(in: .whitespaces)
    }()

    struct Result { var output: String; var status: Int32; var savedURL: URL? = nil; var ok: Bool { status == 0 } }

    /// Runs a tool, streaming stdout+stderr line by line so the UI can show progress.
    ///
    /// `onProgress` reports 7-Zip's own percentage. Those updates are separated by a
    /// CARRIAGE RETURN, not a newline, so a newline-only splitter swallows every one of them
    /// and progress appears to never arrive — the percent is parsed from the \r fragments.
    @discardableResult
    static func run(_ tool: URL, _ arguments: [String], input: String? = nil,
                    onLine: ((String) -> Void)? = nil,
                    onProgress: ((Int, String?) -> Void)? = nil) -> Result {
        let p = Process()
        p.executableURL = tool
        p.arguments = arguments
        // make sure child tools are found by our own sub-processes
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin"
        p.environment = env

        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe

        var collected = ""
        var carry = Data()
        var lineCarry = ""   // unfinished text line across reads
        func consume(_ d: Data) {
            // A multi-byte character can be split across two reads. Decoding each chunk
            // independently returns nil for the whole chunk and silently drops it — which is
            // exactly what happens with Chinese filenames, the normal case here. Keep the
            // incomplete tail and prepend it to the next chunk instead.
            carry.append(d)
            var text: String? = String(data: carry, encoding: .utf8)
            if text == nil {
                for back in 1...3 where back < carry.count {
                    if let head = String(data: carry.dropLast(back), encoding: .utf8) {
                        text = head
                        carry = Data(carry.suffix(back))
                        break
                    }
                }
            } else {
                carry = Data()
            }
            guard let s = text else { return }   // still incomplete: wait for the rest
            collected += s
            if let (pct, detail) = progressInChunk(s) { onProgress?(pct, detail) }
            // A read boundary is NOT a line boundary: "- photos/ima" then "ge.png\n" arrive
            // as two chunks. Emitting both fragments separately loses the "- " prefix that
            // processedName keys on, so progress silently skips that file. Carry the
            // unfinished tail into the next read and emit only complete records.
            lineCarry += s
            let records = lineCarry.split(omittingEmptySubsequences: false,
                                          whereSeparator: { $0 == "\n" || $0 == "\r" })
            lineCarry = records.last.map(String.init) ?? ""
            for fragment in records.dropLast() where !fragment.isEmpty {
                let text = String(fragment)
                // Progress fragments stay out of the log the sheet shows on failure.
                if parseProgress(text) == nil { onLine?(text) }
            }
        }

        // Ignore SIGPIPE before spawning anything. Learned from upstream PeaZip 11.4
        // (fpSignal(SIGPIPE, SIG_IGN)): writing to the stdin of a backend that has already
        // exited must not terminate the GUI — piped passwords for encrypted archives are the
        // realistic path there. macOS default action for SIGPIPE is process termination.
        signal(SIGPIPE, SIG_IGN)

        // Trace the exact argv when diagnosing (PEAZIP_TRACE_ARGV=1): the GBK name pairing
        // hinges on byte-exact strings, and printing them beats guessing.
        if ProcessInfo.processInfo.environment["PEAZIP_TRACE_ARGV"] != nil {
            for (i, a) in arguments.enumerated() {
                let hex = Array(a.utf8).map { String(format: "%02x", $0) }.joined()
                print("  argv[\(i)] hex=\(hex)")
            }
        }
        // Drain on this worker before waiting. No asynchronous reader can race a
        // completion, truncate the tail or publish progress into the next job.
        let job = ArchiveJob.current
        let stdin = input == nil ? nil : Pipe()
        if let stdin { p.standardInput = stdin } else { p.standardInput = FileHandle.nullDevice }
        do {
            if let job { try job.launch(p) } else { try p.run() }
        } catch is CancellationError {
            return Result(output: "已取消", status: -1)
        } catch {
            return Result(output: "无法启动 \(tool.path)：\(error.localizedDescription)", status: -1)
        }
        if let stdin, let input {
            // One bounded line. Close immediately so a second prompt cannot hang.
            try? stdin.fileHandleForWriting.write(contentsOf: Data((input + "\n").utf8))
            try? stdin.fileHandleForWriting.close()
        }
        while true {
            let data = pipe.fileHandleForReading.availableData
            if data.isEmpty { break }
            consume(data)
        }
        p.waitUntilExit()
        job?.didExit()
        if job?.cancelled == true { return Result(output: "已取消", status: -1) }
        if !lineCarry.isEmpty { onLine?(lineCarry) }
        if !carry.isEmpty {
            // a few trailing bytes that never completed a character
            collected += String(decoding: carry, as: UTF8.self)
            carry = Data()
        }
        let out = collected
        return Result(output: out, status: p.terminationStatus)
    }

    /// Byte-weighted progress, derived from 7-Zip's per-file lines.
    ///
    /// 7-Zip suppresses its own percentage when stdout is a pipe rather than a terminal — a
    /// 400 MB extraction still reported a bare "0%", so -bsp1 is useless here. With -bb1 it
    /// does name every file as it goes, and the uncompressed sizes are already parsed out of
    /// the archive, so the percentage is computed locally.
    ///
    /// Known limit: an archive holding ONE huge file therefore moves in one step, since
    /// there is no per-file feedback inside it. Everything else scales by real bytes.
    private static func progressTracker(entries: [Entry], selecting: [String]?,
                                        onProgress: ((Int, String?) -> Void)?) -> (String) -> Void {
        let files: [Entry]
        if let sels = selecting {
            files = entries.filter { e in
                !e.isDirectory && sels.contains { e.path == $0 || e.path.hasPrefix($0 + "/") }
            }
        } else {
            files = entries.filter { !$0.isDirectory }
        }
        // One queue of sizes PER PATH: an archive may legally hold two records with the
        // same name, and -bb1 reports that name once per record. A plain dictionary would
        // collapse them, making the denominator too small and the bar leap to 99% early.
        var sizes: [String: [Int64]] = [:]
        for e in files { sizes[e.path, default: []].append(e.size) }
        let total = sizes.values.flatMap { $0 }.reduce(Int64(0), +)
        var done: Int64 = 0
        var lastPct = -1
        return { line in
            guard total > 0, let name = processedName(line),
                  var queue = sizes[name], !queue.isEmpty else { return }
            let sz = queue.removeFirst()      // consume one size per processed occurrence
            sizes[name] = queue
            done += sz
            let pct = min(99, Int((Double(done) / Double(total) * 100).rounded()))
            guard pct != lastPct else { return }
            lastPct = pct
            onProgress?(pct, name)
        }
    }

    /// "- path/to/name" — the line 7-Zip prints per file under -bb1.
    static func processedName(_ line: String) -> String? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("- ") || t.hasPrefix("+ ") else { return nil }
        let name = String(t.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    /// The percentage out of a raw stdout chunk.
    ///
    /// 7-Zip rewrites its progress with BACKSPACES, not \r or \n: a whole update sequence
    /// arrives inside one chunk looking like "  0%\b\b\b\b 45%\b\b\b\b 91%\b\b\b\b".
    /// Taking the first match pins the bar at 0% for the entire operation — take the last.
    static func progressInChunk(_ chunk: String) -> (Int, String?)? {
        guard chunk.contains("%") else { return nil }
        // erase sequences become separators, so the item name after the last percent is clean
        let cleaned = chunk.replacingOccurrences(of: "\u{08}", with: " ")
        let matches = pctRegex.matches(in: cleaned,
                                       range: NSRange(cleaned.startIndex..., in: cleaned))
        guard let m = matches.last,
              let r = Range(m.range(at: 1), in: cleaned),
              let pct = Int(cleaned[r]), (0...100).contains(pct) else { return nil }
        let after = cleaned[r.upperBound...].dropFirst()          // past the "%"
        let head = after.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        let parts = head.split(separator: " ", omittingEmptySubsequences: true)
        let name = parts.last.map(String.init)?.trimmingCharacters(in: .whitespaces)
        return (pct, (name?.isEmpty ?? true) ? nil : name)
    }

    private static let pctRegex = try! NSRegularExpression(pattern: "([0-9]{1,3})%")

    /// " 45% 12 - some/file.txt" → (45, "some/file.txt").
    /// Only fragments that *begin* with the percentage count, so a compression ratio or a
    /// filename containing "%" is not mistaken for progress.
    static func parseProgress(_ s: String) -> (Int, String?)? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard let pctIdx = t.firstIndex(of: "%") else { return nil }
        let head = String(t[t.startIndex..<pctIdx])
        guard !head.isEmpty, head.count <= 3,
              let pct = Int(head), (0...100).contains(pct) else { return nil }
        let rest = String(t[t.index(after: pctIdx)...]).trimmingCharacters(in: .whitespaces)
        // "12 - name" / "12 + name" / "12" → keep the name only
        guard !rest.isEmpty else { return (pct, nil) }
        let parts = rest.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        if parts.count == 1 { return (pct, nil) }
        return (pct, String(parts[parts.count - 1]))
    }

    // MARK: - Operations

    enum Format: String, CaseIterable, Identifiable {
        case zip, sevenZ = "7z", tar, gz, xz, zstd
        var id: String { rawValue }
        var title: String {
            switch self {
            case .zip: return "ZIP"
            case .sevenZ: return "7z"
            case .tar: return "TAR"
            case .gz: return "GZIP"
            case .xz: return "XZ"
            case .zstd: return "Zstandard"
            }
        }
        var ext: String { self == .sevenZ ? "7z" : rawValue }
    }

    /// Files macOS scatters around that are pure noise in an archive. Verified against
    /// this 7-Zip build: `-xr!<pattern>` applies recursively and several may be combined.
    static let macJunkPatterns = [
        ".DS_Store", "__MACOSX", "._*", ".AppleDouble", ".LSOverride",
        ".Spotlight-V100", ".Trashes", ".fseventsd", ".DocumentRevisions-V100",
        ".TemporaryItems", ".PKInstallSandboxManager",
        ".PKInstallSandboxManager-SystemSoftware",
        ".com.apple.timemachine.donotpresent", ".apdisk", ".Trash",
        "Icon\r", ".VolumeIcon.icns",
    ]

    /// Windows/Office leftovers that accumulate in folders shared across platforms.
    static let windowsJunkPatterns = [
        "Thumbs.db", "ehthumbs.db", "desktop.ini", "$RECYCLE.BIN",
        "System Volume Information", "*.lnk",
    ]

    /// `7z a -t<fmt> -mx<level> [-xr!<pattern>…] <archive> <sources…>`
    ///
    /// Exclusions matter in practice: packing a macOS folder otherwise drags in
    /// `.DS_Store`, `__MACOSX` and `._*` resource forks, which are pure noise to anyone
    /// opening the archive on another platform.
    static func pack(sources: [URL], to archive: URL, format: Format,
                    level: Int? = nil, exclusions: [String] = [],
                    onLine: ((String) -> Void)?,
                    onProgress: ((Int, String?) -> Void)? = nil) -> Result {
        guard let z = sevenZip else { return Result(output: "找不到 7z 引擎", status: -1) }
        var args = ["a", "-t\(format.rawValue)", "-bsp1"]
        // -spd also disables wildcard matching in exclusion patterns.
        if exclusions.isEmpty { args.append("-spd") }
        if let level { args.append("-mx\(max(0, min(9, level)))") }
        for p in exclusions where !p.isEmpty { args.append("-xr!\(p)") }
        args.append(archive.path)
        args.append(contentsOf: sources.map(\.path))
        appLog.notice("7z add t=\(format.rawValue, privacy: .public) mx=\(level.map(String.init) ?? "def", privacy: .public) 排除=\(exclusions.count, privacy: .public) 条 → \(archive.lastPathComponent, privacy: .public)")
        return run(z, args, onLine: onLine, onProgress: onProgress)
    }

    /// `7z x <archive> -o<dir> -y`
    static func extract(_ archive: URL, to dir: URL,
                        onLine: ((String) -> Void)?,
                    onProgress: ((Int, String?) -> Void)? = nil) -> Result {
        if let result = extractLegacyZIP(archive, paths: [], to: dir, onLine: onLine, onProgress: onProgress) {
            return result
        }
        guard let z = sevenZip else { return Result(output: "找不到 7z 引擎", status: -1) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // -bb1, not -bsp1: the engine's own percentage never survives a pipe.
        let track = progressTracker(entries: entries(in: archive), selecting: nil, onProgress: onProgress)
        let res = run(z, ["x", archive.path, "-o\(dir.path)", "-y", "-bb1"], input: ArchivePassword.input(for: archive),
                      onLine: { l in onLine?(l); track(l) }, onProgress: nil)
        if res.ok { renameLegacyOutput(in: dir, archive: archive) }
        return res
    }

    /// `7z t <archive>`
    static func test(_ archive: URL, onLine: ((String) -> Void)?,
                    onProgress: ((Int, String?) -> Void)? = nil) -> Result {
        guard let z = sevenZip else { return Result(output: "找不到 7z 引擎", status: -1) }
        return ArchivePassword.read(archive) {
            run(z, ["t", archive.path, "-bsp1"], input: ArchivePassword.input(for: archive),
                onLine: onLine, onProgress: onProgress)
        }
    }

    /// `7z l` — used to show what is inside without extracting.
    static func list(_ archive: URL) -> Result {
        guard let z = sevenZip else { return Result(output: "找不到 7z 引擎", status: -1) }
        return run(z, ["l", archive.path])
    }

    // MARK: - Browsing inside an archive

    struct Entry {
        let path: String        // full path inside the archive, e.g. "项目/src/main.txt"
        let isDirectory: Bool
        let size: Int64
        let packed: Int64
        let modified: Date?
    }


    /// 7-Zip matches entry names exactly, so a recovered (GBK) display path must be mapped back
    /// to the spelling 7-Zip itself printed. Both lists come from the central directory in the
    /// same order — that index is the only reliable pairing, since the names differ by design.
    private static func engineOperands(_ displayPaths: [String], in archive: URL) -> [String] {
        guard archive.pathExtension.lowercased() == "zip",
              let corrected = LegacyZipNames.correctedNames(in: archive) else { return displayPaths }
        let raw = rawEntryPaths(in: archive)
        guard raw.count == corrected.count else { return displayPaths }
        return displayPaths.map { p in
            guard let i = corrected.firstIndex(of: p) else { return p }
            return raw[i]
        }
    }

    /// Entry paths exactly as 7-Zip prints them (the archive's own record is skipped).
    /// Diagnostic for the GBK name pairing: prints the displayed name next to the one 7-Zip
    /// itself uses, byte for byte. Kept because this pairing was wrong twice and guessing
    /// cost more than the print does.
    static func debugLegacyNames(_ archive: URL) {
        guard let corrected = LegacyZipNames.correctedNames(in: archive) else {
            print("  no correction needed"); return
        }
        let raw = rawEntryPaths(in: archive)
        print("  display=부터\(corrected.count)  engine=\(raw.count)")
        for (i, c) in corrected.enumerated() {
            let r = i < raw.count ? raw[i] : "<missing>"
            print("  [\(i)] display = \(c)")
            print("       engine  = \(r.debugDescription)")
            print("       bytes   = \(Array(r.utf8).map { String(format: "%02x", $0) }.joined())")
            print("       match   = \(c == r ? "same" : "DIFFERENT")")
        }
    }

    private static func rawEntryPaths(in archive: URL) -> [String] {
        guard let z = sevenZip else { return [] }
        let r = run(z, ["l", "-slt", archive.path], onLine: nil, onProgress: nil)
        var paths: [String] = []
        var sawFirst = false
        for line in r.output.split(separator: "\n") where line.hasPrefix("Path = ") {
            // The FIRST record is the archive itself, and its Path is mojibake too, so
            // comparing it against archive.path never matches — skip positionally instead.
            if !sawFirst { sawFirst = true; continue }
            let p = String(line.dropFirst("Path = ".count))
            if !p.isEmpty { paths.append(p) }
        }
        return paths
    }

    /// 7-Zip writes the names it holds, so extracting a GBK zip still lands mojibake
    /// filenames on disk. Rename them to the recovered names once the extraction succeeded.
    /// Deepest paths first: renaming a parent must not invalidate a child's source path.
    static func renameLegacyOutput(in dir: URL, archive: URL) {
        guard archive.pathExtension.lowercased() == "zip",
              let corrected = LegacyZipNames.correctedNames(in: archive) else { return }
        let raw = rawEntryPaths(in: archive)
        guard raw.count == corrected.count else { return }
        let fm = FileManager.default
        for i in raw.indices.sorted(by: { raw[$0].count > raw[$1].count }) where raw[i] != corrected[i] {
            let from = dir.appendingPathComponent(raw[i])
            let to = dir.appendingPathComponent(corrected[i])
            guard fm.fileExists(atPath: from.path) else { continue }
            try? fm.createDirectory(at: to.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
            try? fm.moveItem(at: from, to: to)
            appLog.notice("legacy rename: \(corrected[i], privacy: .public)")
        }
    }

    /// `7z l -slt` — one record per entry as `Key = Value` lines, blank line between
    /// records. The first record describes the archive itself, so it is skipped (it is
    /// the only one carrying a `Type` key and a Path equal to the archive).
    static func listing(_ archive: URL) -> Result {
        guard let z = sevenZip else { return Result(output: "找不到 7z 引擎", status: -1) }
        return run(z, ["l", "-slt", archive.path], input: ArchivePassword.input(for: archive))
    }

    static func entries(in archive: URL, listingResult: Result? = nil) -> [Entry] {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        fmt.locale = Locale(identifier: "en_US_POSIX")

        var out: [Entry] = []
        for block in (listingResult ?? listing(archive)).output
            .components(separatedBy: "\n\n") {
            var dict: [String: String] = [:]
            for line in block.split(separator: "\n") {
                guard let eq = line.firstIndex(of: "=") else { continue }
                let k = line[..<eq].trimmingCharacters(in: .whitespaces)
                let value = line[line.index(after: eq)...]
                // Remove only 7-Zip's separator space for paths. Trimming the
                // filename itself changes the operand used for selected extraction.
                dict[k] = k == "Path"
                    ? String(value.first == " " ? value.dropFirst() : value)
                    : value.trimmingCharacters(in: .whitespaces)
            }
            guard let path = dict["Path"], !path.isEmpty else { continue }
            if dict["Type"] != nil { continue }                  // archive summary block
            if path == archive.path { continue }
            let attrs = dict["Attributes"] ?? ""
            let isDir = dict["Folder"] == "+" || attrs.hasPrefix("D")
            // 7z writes "2026-09-16 12:17:56.5280097" — fractional seconds included, and
            // the fraction is absent on some builds — so take the fixed-width prefix
            // rather than a pattern that only matches one of the two.
            let stamp = dict["Modified"].map { String($0.prefix(19)) }
            out.append(Entry(path: path,
                             isDirectory: isDir,
                             size: Int64(dict["Size"] ?? "0") ?? 0,
                             packed: Int64(dict["Packed Size"] ?? "0") ?? 0,
                             modified: stamp.flatMap { fmt.date(from: $0) }))
        }
        // Chinese Windows zips store GBK names without the UTF-8 flag, so 7-Zip shows mojibake.
        // Restore them for display AND remember what 7-Zip itself calls each entry: every
        // operation must hand 7-Zip its own (broken) spelling — it matches names exactly.
        if archive.pathExtension.lowercased() == "zip",
           let corrected = LegacyZipNames.correctedNames(in: archive),
           corrected.count == out.count {
            var map: [String: String] = [:]
            var fixed: [Entry] = []
            fixed.reserveCapacity(out.count)
            for i in out.indices {
                let e = out[i]
                map[corrected[i]] = e.path          // Entry.path is a let: rebuild, not mutate
                fixed.append(Entry(path: corrected[i], isDirectory: e.isDirectory,
                                   size: e.size, packed: e.packed, modified: e.modified))
            }
            out = fixed
            LegacyNameMap.store(map, for: archive)
            appLog.notice("legacy zip names restored: \(map.count, privacy: .public)")
        }
        appLog.notice("archive list \(archive.lastPathComponent, privacy: .public): \(out.count, privacy: .public) 条")
        return out
    }

    /// `7z x <archive> -o<dir> [-y] [<inner paths…>]`
    /// Empty `paths` extracts everything. Paths must be paths *inside* the archive.
    static func extractEntries(_ archive: URL, paths: [String], to dir: URL,
                               onLine: ((String) -> Void)?,
                    onProgress: ((Int, String?) -> Void)? = nil) -> Result {
        if let result = extractLegacyZIP(archive, paths: paths, to: dir, onLine: onLine, onProgress: onProgress) {
            return result
        }
        guard let z = sevenZip else { return Result(output: "找不到 7z 引擎", status: -1) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var args = ["x", archive.path, "-o\(dir.path)", "-y", "-bb1", "-spd"]
        // "--" so an entry named like "-o/tmp/x" is treated as a path, not a switch.
        // Without it 7-Zip reads such a name as a second -o and aborts with
        // "Multiple instances for switch", i.e. any file whose name starts with "-"
        // becomes impossible to extract.
        if !paths.isEmpty { args.append("--") }
        let operands = engineOperands(paths, in: archive)
        args.append(contentsOf: operands)
        let track = progressTracker(entries: entries(in: archive), selecting: paths, onProgress: onProgress)
        let res = run(z, args, input: ArchivePassword.input(for: archive), onLine: { l in onLine?(l); track(l) }, onProgress: nil)
        if res.ok { renameLegacyOutput(in: dir, archive: archive) }
        return res
    }

    /// The bundled Unix 7z cannot apply CP936/GB18030 even with -mcp. Renaming
    /// afterwards is too late: mojibake can exceed NAME_MAX before extraction ends.
    /// macOS libarchive decodes legacy ZIP names before creating any filesystem item.
    private static func extractLegacyZIP(_ archive: URL, paths: [String], to dir: URL,
                                         onLine: ((String) -> Void)?,
                                         onProgress: ((Int, String?) -> Void)?) -> Result? {
        guard archive.pathExtension.lowercased() == "zip",
              let names = LegacyZipNames.correctedNames(in: archive) else { return nil }
        func safe(_ name: String) -> Bool {
            let path = name.replacingOccurrences(of: "\\", with: "/")
            return !path.hasPrefix("/") && !path.contains("\0")
                && !path.split(separator: "/").contains("..")
                && !(path.split(separator: "/").first?.hasSuffix(":") ?? false)
        }
        guard names.allSatisfy(safe), paths.allSatisfy(safe) else {
            return Result(output: "压缩包包含不安全的文件路径，已停止解压。", status: 2)
        }
        guard LegacyZipNames.canExtractAsGB18030(archive) else { return nil }
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        catch { return Result(output: error.localizedDescription, status: 2) }
        var args = ["-x", "-v", "-f", archive.path, "--options", "hdrcharset=GB18030", "-C", dir.path]
        for path in paths {
            // libarchive's include patterns match a directory and its descendants.
            // Quote glob metacharacters so selecting 图[1].txt cannot extract 图1.txt.
            let literal = path.reduce(into: "") { result, character in
                if "\\*?[]".contains(character) { result.append("\\") }
                result.append(character)
            }
            args += ["--include", literal]
        }
        let track = progressTracker(entries: entries(in: archive), selecting: paths, onProgress: onProgress)
        let result = run(URL(fileURLWithPath: "/usr/bin/tar"), args, onLine: { line in
            onLine?(line)
            if line.hasPrefix("x ") { track("- " + line.dropFirst(2)) }
        })
        if result.ok { onProgress?(100, nil) }
        return result
    }

    // MARK: - Editing an archive in place

    /// Formats 7-Zip can WRITE. Everything else is read-only here:
    /// RAR is proprietary (7-Zip extracts it but cannot update it), and ISO/DMG-style
    /// images are not filesystem-editable by 7z either. gz/xz/bz2/zst are single-stream
    /// containers — "adding a file" would silently replace the whole archive, so they are
    /// deliberately excluded from in-place editing.
    static let writableFormats: Set<String> = ["zip", "7z", "tar"]

    static func canModify(_ archive: URL) -> Bool {
        writableFormats.contains(archive.pathExtension.lowercased())
    }

    /// Human-readable reason an archive cannot be edited, for the UI to show.
    static func modifyRefusal(_ archive: URL) -> String? {
        let e = archive.pathExtension.lowercased()
        if canModify(archive) { return nil }
        switch e {
        case "rar":
            return "RAR 是专有格式，7-Zip 只能读取、无法写入或删除。要编辑请先转为 ZIP 或 7z。"
        case "gz", "xz", "bz2", "zst", "zstd", "lzma":
            return "\(e.uppercased()) 是单文件压缩流，不支持增删条目。要编辑请先转为 ZIP 或 7z。"
        case "iso", "cab":
            return "\(e.uppercased()) 属镜像/只读格式，7-Zip 无法就地修改。"
        default:
            return "该格式不支持就地增删（仅支持 ZIP / 7z / TAR）。"
        }
    }

    /// `7z a <archive> <items…>` — add files into an existing archive.
    /// 7-Zip infers the container format from the archive's extension.
    static func addInto(_ archive: URL, items: [URL],
                        onLine: ((String) -> Void)?,
                    onProgress: ((Int, String?) -> Void)? = nil) -> Result {
        guard let z = sevenZip else { return Result(output: "找不到 7z 引擎", status: -1) }
        guard canModify(archive) else {
            return Result(output: modifyRefusal(archive) ?? "该格式不支持修改", status: 1)
        }
        var args = ["a", "-bsp1", archive.path]
        args.append(contentsOf: items.map(\.path))
        appLog.notice("7z add-into \(archive.lastPathComponent, privacy: .public): \(items.count, privacy: .public) 项")
        return run(z, args, onLine: onLine, onProgress: onProgress)
    }

    /// `7z d <archive> <inner paths…>` — delete entries from an archive.
    static func deleteEntries(_ archive: URL, paths: [String],
                              onLine: ((String) -> Void)?,
                    onProgress: ((Int, String?) -> Void)? = nil) -> Result {
        guard let z = sevenZip else { return Result(output: "找不到 7z 引擎", status: -1) }
        guard canModify(archive) else {
            return Result(output: modifyRefusal(archive) ?? "该格式不支持修改", status: 1)
        }
        guard !paths.isEmpty else { return Result(output: "没有要删除的条目", status: 1) }
        // -spd: "--" stops switch parsing but NOT wildcard matching, so an entry literally
        // named "a*.txt" would also match "abc.txt" and delete it. Verified: without -spd a
        // single delete removed 2 files, with it exactly 1. extractEntries already passes -spd.
        var args = ["d", "-bsp1", "-spd", archive.path]
        if !paths.isEmpty { args.append("--") }   // see extractEntries: entry names are data, not switches
        let operands = engineOperands(paths, in: archive)
        args.append(contentsOf: operands)
        appLog.notice("7z delete \(archive.lastPathComponent, privacy: .public): \(paths.count, privacy: .public) 条")
        return run(z, args, onLine: onLine, onProgress: onProgress)
    }

    /// Overwrite-then-unlink: 7z has no shred, and APFS has no /dev/random trick that
    /// is cheaper. Three passes is what the original "secure delete" promised.
    static func secureDelete(_ url: URL, passes: Int = 3,
                             onLine: ((String) -> Void)?,
                    onProgress: ((Int, String?) -> Void)? = nil) -> Result {
        func failed(_ reason: String) -> Result {
            Result(output: "\(url.lastPathComponent)：\(reason)", status: 1)
        }
        var original = stat()
        guard passes > 0, lstat(url.path, &original) == 0,
              original.st_mode & S_IFMT == S_IFREG, original.st_nlink == 1 else {
            return failed("仅支持没有其他硬链接的普通文件，已跳过。")
        }
        let fd = open(url.path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return failed(String(cString: strerror(errno))) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        func unchanged() -> Bool {
            var current = stat(), path = stat()
            return fstat(fd, &current) == 0 && lstat(url.path, &path) == 0
                && current.st_dev == original.st_dev && current.st_ino == original.st_ino
                && path.st_dev == current.st_dev && path.st_ino == current.st_ino
                && current.st_nlink == 1 && current.st_size == original.st_size
        }
        do {
            var buffer = Data(count: 1 << 20)
            for pass in 1...passes {
                guard unchanged() else { return failed("文件已变化，停止覆写。") }
                try handle.seek(toOffset: 0)
                var left = original.st_size
                while left > 0 {
                    let n = min(buffer.count, Int(left))
                    buffer.withUnsafeMutableBytes { bytes in arc4random_buf(bytes.baseAddress!, n) }
                    try handle.write(contentsOf: buffer.prefix(n))
                    left -= Int64(n)
                }
                try handle.synchronize()
                onLine?("覆写第 \(pass)/\(passes) 遍完成 · \(url.lastPathComponent)")
            }
            guard unchanged() else { return failed("文件已变化，停止删除。") }
            guard unlink(url.path) == 0 else { return failed(String(cString: strerror(errno))) }
            return Result(output: "已覆写并删除：\(url.lastPathComponent)", status: 0)
        } catch { return failed(error.localizedDescription) }
    }
}


/// Display name → the name 7-Zip printed, per archive. Filled in by `entries(in:)` after a
/// GBK legacy zip has had its filenames recovered; empty for everything else, so the lookup
/// is a no-op on normal archives.
enum LegacyNameMap {
    private static let lock = NSLock()
    private static var maps: [String: [String: String]] = [:]

    static func store(_ map: [String: String], for archive: URL) {
        lock.lock(); maps[archive.path] = map; lock.unlock()
    }

    /// Translate a recovered (displayed) name back to the operand 7-Zip understands.
    /// Anything unmapped passes through untouched.
    static func engineName(_ displayPath: String, in archive: URL) -> String {
        lock.lock(); let m = maps[archive.path]; lock.unlock()
        return m?[displayPath] ?? displayPath
    }
}
