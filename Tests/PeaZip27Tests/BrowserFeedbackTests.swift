import XCTest
@testable import PeaZip27

final class BrowserFeedbackTests: XCTestCase {
    @MainActor func testFilenameMatchPreservesOriginalText() throws {
        let name = "📂 资料_Quarterly.PDF"
        let range = try XCTUnwrap(FileNameLabel.match("quarterly", in: name))
        XCTAssertEqual(String(name[range]), "Quarterly")
        XCTAssertEqual(String(name[range.upperBound...]), ".PDF")
        XCTAssertNil(FileNameLabel.match("", in: name))
        XCTAssertNil(FileNameLabel.match("xlsx", in: name))
    }

    func testMissingMetadataShowsPlaceholder() {
        let row = FileItem(url: URL(fileURLWithPath: "/sample.zip/folder"), name: "folder",
                           isDirectory: true, size: 0, modified: .distantPast, entryPath: "folder")
        XCTAssertEqual(row.dateText, "—")
        XCTAssertEqual(row.sizeText, "—")
    }

    @MainActor func testMissingArchiveFinishesLoading() async {
        let model = AppModel()
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".zip")
        model.enterArchive(missing)
        XCTAssertTrue(model.isListing)
        await withCheckedContinuation { c in
            ArchiveJob.queue.async { DispatchQueue.main.async { c.resume() } }
        }
        XCTAssertFalse(model.isListing)
        XCTAssertTrue(model.items.isEmpty)
        model.openArchive = nil
    }
}
