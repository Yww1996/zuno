import XCTest
@testable import PeaZip27

final class ExtractionProgressTests: XCTestCase {
    func testSplitPercentAndFilenameDoNotJumpOrRegress() {
        var values: [Int] = [], names: [String] = [], lines: [String] = []
        var stream = ExtractionStream { pct, name in
            values.append(pct)
            if let name { names.append(name) }
        }
        for chunk in ["  0%\u{8}- 文件 9", "8%.txt\n  2", "5%", "\u{8}  7%\u{8} 53% 1",
                      "\u{8}100%\u{8}Everything is Ok\n"] {
            stream.consume(chunk) { lines.append($0) }
        }
        XCTAssertEqual(values, [0, 0, 25, 53, 99])
        XCTAssertEqual(names.last, "文件 98%.txt")
        XCTAssertEqual(lines, ["- 文件 98%.txt", "Everything is Ok"])
    }

    func testEstimateNeedsSamplesExpiresAndRestarts() {
        var eta = ProgressEstimate()
        eta.record(0, at: 0)
        eta.record(10, at: 1)
        XCTAssertTrue(eta.label(at: 1).contains("估算"))
        eta.record(20, at: 2)
        XCTAssertEqual(eta.label(at: 2), "预计还需 8 秒")
        XCTAssertEqual(eta.label(at: 3), "预计还需 7 秒")
        XCTAssertTrue(eta.label(at: 10).contains("估算"))
        eta.record(0, at: 11)
        XCTAssertTrue(eta.label(at: 11).contains("估算"))
    }

    func testSavingCannotBeInterrupted() {
        var commitments = 0
        let job = ArchiveJob { job in
            commitments += 1
            XCTAssertFalse(job.cancel())
        }
        XCTAssertTrue(job.beginCommit())
        XCTAssertTrue(job.beginCommit())
        XCTAssertEqual(commitments, 1)
    }

    @MainActor func testCancelOnlyWaiting() async {
        let model = AppModel()
        model.run(title: "active", cancelSafe: true, extracting: true) { _, report in
            report(20, "active")
            return .init(output: "", status: 0)
        }
        for i in 1...2 {
            model.run(title: "pending-\(i)") { _, _ in
                XCTFail("a discarded operation was started")
                return .init(output: "", status: 0)
            }
        }
        XCTAssertEqual(model.queuedCount, 2)
        model.cancelWaiting()
        XCTAssertEqual(model.queuedCount, 0)
        XCTAssertTrue(model.cancellable)
        await drain()
        XCTAssertFalse(model.busy)
        XCTAssertEqual(model.lastResult, "已完成 1 项，已取消 2 项")
        XCTAssertNil(model.estimate)
    }

    @MainActor func testCancelOnlyCurrent() async {
        let model = AppModel()
        let gate = DispatchSemaphore(value: 0)
        model.run(title: "first", cancelSafe: true, extracting: true) { _, report in
            _ = gate.wait(timeout: .now() + 3)
            report(80, "late")
            return .init(output: "", status: -1)
        }
        model.run(title: "second") { _, _ in .init(output: "", status: 0) }
        model.cancelCurrent()
        XCTAssertFalse(model.cancellable)
        XCTAssertNil(model.estimate)
        XCTAssertEqual(model.queuedCount, 1)
        gate.signal()
        await drain()
        await drain()
        XCTAssertEqual(model.lastResult, "已完成 1 项，已取消 1 项")
        XCTAssertNil(model.progressDetail)
    }

    private func drain() async {
        await withCheckedContinuation { c in
            ArchiveJob.queue.async { DispatchQueue.main.async { c.resume() } }
        }
    }
}
