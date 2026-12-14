import XCTest
import Combine
@testable import PeaZip27

final class StabilityTests: XCTestCase {
    func testCancelAndPublishAreExclusive() {
        let cancelled = ArchiveJob()
        XCTAssertTrue(cancelled.cancel())
        XCTAssertFalse(cancelled.beginCommit())
        let publishing = ArchiveJob()
        XCTAssertTrue(publishing.beginCommit())
        XCTAssertFalse(publishing.cancel())
        XCTAssertFalse(publishing.cancelled)
    }

    func testCancelledExtractionLeavesNothingBehind() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("file")
        try Data("abc".utf8).write(to: src)
        let archive = root.appendingPathComponent("sample.zip")
        XCTAssertTrue(ArchiveEngine.add(sources: [src], to: archive, format: .zip, onLine: nil).ok)
        let job = ArchiveJob()
        let result = ArchiveJob.$current.withValue(job) {
            ArchiveEngine.extractForUser(archive, root: root, folder: "result",
                                         onLine: { _ in job.cancel() })
        }
        XCTAssertTrue(job.cancelled)
        XCTAssertFalse(result.ok)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["file", "sample.zip"])
    }

    func testCancelRunningProcess() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["10"]
        let job = ArchiveJob()
        try job.launch(p)
        XCTAssertTrue(job.cancel())
        p.waitUntilExit()
        XCTAssertNotEqual(p.terminationStatus, 0)
        XCTAssertThrowsError(try job.launch(Process()))
    }

    @MainActor
    func testQueueStaysBusyAndIgnoresStaleCallbacks() async {
        let model = AppModel()
        let done = expectation(description: "queue idle")
        var transitions: [Bool] = []
        let observation = model.$busy.removeDuplicates().sink { value in
            transitions.append(value)
            if transitions.count > 1 && !value { done.fulfill() }
        }
        var late: ((Int, String?) -> Void)?
        model.run(title: "first") { _, progress in
            late = progress
            return .init(output: "first failure", status: 2)
        }
        model.run(title: "second") { _, progress in
            progress(32, "second")
            late?(88, "stale")
            return .init(output: "", status: 0)
        }
        XCTAssertTrue(model.busy)
        XCTAssertEqual(model.queuedCount, 1)
        var details: [String] = []
        let detail = model.$progressDetail.compactMap { $0 }.sink { details.append($0) }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(transitions, [false, true, false])
        XCTAssertEqual(details, ["second"])
        XCTAssertTrue(model.logLines.joined().contains("first failure"))
        XCTAssertNil(model.progress)
        XCTAssertEqual(model.queuedCount, 0)
        withExtendedLifetime((observation, detail)) {}
    }

    @MainActor
    func testDeliveryBlocksRelaunchUntilLastWrite() {
        let model = AppModel()
        let first = UUID(), second = UUID()
        let gate = UpdateRelaunchGate()
        var calls = 0
        let cancellable = model.$dragCount.sink { gate.setBusy($0 > 0) }
        model.beginDelivery(first)
        model.beginDelivery(second)
        XCTAssertTrue(gate.postponeIfBusy { calls += 1 })
        model.endDelivery(first)
        model.endDelivery(first)
        XCTAssertEqual(calls, 0)
        model.endDelivery(second)
        XCTAssertEqual(calls, 1)
        XCTAssertNil(model.progress)
        withExtendedLifetime(cancellable) {}
    }

    func testDigestRejectsCorruptOrMissingMetadata() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("abc".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let hash = "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        XCTAssertNoThrow(try EngineUpdater.verifyDownload(url, digest: hash))
        XCTAssertThrowsError(try EngineUpdater.verifyDownload(url, digest: ""))
        try Data("abd".utf8).write(to: url)
        XCTAssertThrowsError(try EngineUpdater.verifyDownload(url, digest: hash))
    }

    func testSwapLeavesOriginalIntactOnFailure() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("old"), new = root.appendingPathComponent("new")
        try Data([1]).write(to: old)
        XCTAssertThrowsError(try EngineUpdater.swapVerifiedCopy(new, with: old))
        XCTAssertEqual(try Data(contentsOf: old), Data([1]))
        try Data([2]).write(to: new)
        try EngineUpdater.swapVerifiedCopy(new, with: old)
        XCTAssertEqual(try Data(contentsOf: old), Data([2]))
        XCTAssertEqual(try Data(contentsOf: new), Data([1]))
    }
}
