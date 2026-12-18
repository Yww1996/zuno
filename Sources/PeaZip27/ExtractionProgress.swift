import Foundation

/// 7-Zip mixes filenames, line-oriented diagnostics and terminal rewrites
/// in one pipe. Only a percentage at the start of a record is progress.
struct ExtractionStream {
    private var partial = ""
    private var percent = -1
    private var currentName: String?
    private var lastDetail = -Double.infinity
    private let report: (Int, String?) -> Void

    init(report: @escaping (Int, String?) -> Void) { self.report = report }

    mutating func consume(_ chunk: String, log: (String) -> Void) {
        partial += chunk
        let records = partial.split(omittingEmptySubsequences: false) {
            $0 == "\u{8}" || $0 == "\n" || $0 == "\r" || $0 == "\r\n"
        }
        partial = String(records.last ?? "")
        for record in records.dropLast() where !record.isEmpty {
            let text = String(record)
            if update(text) || record.allSatisfy({ $0 == " " }) { continue }
            if let name = ArchiveEngine.processedName(text) {
                currentName = name
                // Very large archives can emit thousands of filenames per second.
                // Throttle file detail and log traffic, never errors or progress.
                let now = ProcessInfo.processInfo.systemUptime
                guard now - lastDetail >= 0.2 else { continue }
                lastDetail = now
                report(max(0, percent), name)
            }
            log(text)
        }
        // The next backspace may not arrive until the next progress update.
        if partial.contains("%") { _ = update(partial) }
    }

    private mutating func update(_ text: String) -> Bool {
        guard text.contains("%"), let (value, _) = ArchiveEngine.parseProgress(text) else { return false }
        let next = min(value, 99)
        if next > percent {
            percent = next
            report(next, currentName)
        }
        return true
    }
}

struct ProgressEstimate {
    private var start: TimeInterval?
    private var sample: (time: TimeInterval, percent: Int)?
    private var secondsPerPoint: Double?

    mutating func record(_ percent: Int, at now: TimeInterval) {
        if let sample, percent < sample.percent { self = Self() }
        if start == nil { start = now }
        guard let previous = sample else { sample = (now, percent); return }
        let elapsed = now - previous.time
        guard percent > previous.percent, elapsed >= 0.4 else { return }
        let rate = elapsed / Double(percent - previous.percent)
        secondsPerPoint = secondsPerPoint.map { 0.7 * $0 + 0.3 * rate } ?? rate
        sample = (now, percent)
    }

    func label(at now: TimeInterval) -> String {
        guard let start, let sample, let secondsPerPoint, now - start >= 1.2,
              sample.percent > 0, now - sample.time < max(6, 2 * secondsPerPoint)
        else { return "正在估算剩余时间…" }
        let seconds = max(1, Int(ceil(secondsPerPoint * Double(100 - sample.percent) - (now - sample.time))))
        if seconds < 60 { return "预计还需 \(seconds) 秒" }
        if seconds < 3600 { return "预计还需 \(seconds / 60) 分 \(seconds % 60) 秒" }
        return "预计还需 \(seconds / 3600) 小时 \(seconds % 3600 / 60) 分"
    }
}
