import Foundation

/// Only work confined to scratch space or read-only checks can be cancelled.
/// Starting publication and accepting cancellation are mutually exclusive.
final class ArchiveJob: @unchecked Sendable {
    @TaskLocal static var current: ArchiveJob?
    static let queue = DispatchQueue(label: "com.yww.pea27.archive-work", qos: .userInitiated)
    static let deliveries: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.yww.pea27.drag-out"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        q.underlyingQueue = queue
        return q
    }()
    private let lock = NSLock()
    private enum Phase { case working, cancelled, committing }
    private var phase = Phase.working
    private var child: Process?
    private let onCommit: ((ArchiveJob) -> Void)?

    init(onCommit: ((ArchiveJob) -> Void)? = nil) { self.onCommit = onCommit }
    var cancelled: Bool { lock.withLock { phase == .cancelled } }

    @discardableResult
    func cancel() -> Bool {
        lock.withLock {
            guard phase == .working else { return false }
            phase = .cancelled
            if let child, child.isRunning { child.terminate() }
            return true
        }
    }

    func launch(_ process: Process) throws {
        try lock.withLock {
            guard phase != .cancelled else { throw CancellationError() }
            try process.run()
            child = process
        }
    }

    func didExit() { lock.withLock { child = nil } }

    func beginCommit(notify: Bool = true) -> Bool {
        let first = lock.withLock {
            guard phase == .working else { return false }
            phase = .committing
            return true
        }
        if first && notify { onCommit?(self) }
        return !cancelled
    }
}
