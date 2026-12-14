import XCTest
@testable import PeaZip27

final class ArchiveSafetyTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private func file(_ name: String) -> URL { root.appendingPathComponent(name) }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    @discardableResult
    private func write(_ name: String, _ text: String) throws -> URL {
        try Data(text.utf8).write(to: file(name))
        return file(name)
    }

    private func archive() throws -> URL {
        let src = try write("报告.txt", "original")
        let result = ArchiveEngine.add(sources: [src], to: file("报告.zip"), format: .zip, onLine: nil)
        XCTAssertTrue(result.ok, result.output)
        return try XCTUnwrap(result.savedURL)
    }

    func testDeleteRefusesLinksAndDirectories() throws {
        let src = try write("original", "unchanged")
        try fm.createSymbolicLink(at: file("link"), withDestinationURL: src)
        XCTAssertFalse(ArchiveEngine.secureDelete(file("link"), onLine: nil).ok)
        try fm.linkItem(at: src, to: file("hardlink"))
        XCTAssertFalse(ArchiveEngine.secureDelete(src, onLine: nil).ok)
        XCTAssertFalse(ArchiveEngine.secureDelete(root, onLine: nil).ok)
        XCTAssertEqual(try Data(contentsOf: file("link")), Data("unchanged".utf8))
    }

    func testDeleteRegularAndEmptyFiles() throws {
        for text in ["", "hello"] {
            let src = try write("file", text)
            XCTAssertTrue(ArchiveEngine.secureDelete(src, passes: 1, onLine: nil).ok)
            XCTAssertFalse(fm.fileExists(atPath: src.path))
        }
    }

    func testDeleteStopsIfFileReplaced() throws {
        let src = try write("file", "old")
        let replacement = try write("replacement", "new")
        let result = ArchiveEngine.secureDelete(src, passes: 1, onLine: { _ in
            do {
                try self.fm.moveItem(at: src, to: self.file("old"))
                try self.fm.moveItem(at: replacement, to: src)
            } catch { XCTFail(error.localizedDescription) }
        })
        XCTAssertFalse(result.ok)
        XCTAssertEqual(try Data(contentsOf: src), Data("new".utf8))
    }

    func testCreateDoesNotUpdateExistingArchive() throws {
        let first = try archive()
        let before = try Data(contentsOf: first)
        let second = ArchiveEngine.add(sources: [try write("next.txt", "new")], to: first,
                                       format: .zip, onLine: nil)
        XCTAssertEqual(second.savedURL?.lastPathComponent, "报告 (2).zip")
        XCTAssertEqual(try Data(contentsOf: first), before)
        let names = ArchiveEngine.entries(in: try XCTUnwrap(second.savedURL)).map(\.path)
        XCTAssertEqual(names, ["next.txt"])
    }

    func testCurrentFolderDoesNotOverwriteOrFollowLinks() throws {
        let arc = try archive()
        try write("报告.txt", "edited")
        try fm.createSymbolicLink(at: file("报告 (2).txt"), withDestinationURL: file("missing"))
        let result = ArchiveEngine.extractForUser(arc, root: root, folder: nil)
        XCTAssertTrue(result.ok, result.output)
        XCTAssertEqual(try Data(contentsOf: file("报告.txt")), Data("edited".utf8))
        XCTAssertFalse(fm.fileExists(atPath: file("missing").path))
        XCTAssertEqual(try Data(contentsOf: file("报告 (3).txt")), Data("original".utf8))
    }

    func testNewFolderAndSelectionNeverMerge() throws {
        let arc = try archive()
        try fm.createDirectory(at: file("报告"), withIntermediateDirectories: false)
        for (i, paths) in [[], ["报告.txt"]].enumerated() {
            let result = ArchiveEngine.extractForUser(arc, paths: paths, root: root, folder: "报告")
            XCTAssertTrue(result.ok, result.output)
            XCTAssertEqual(result.savedURL?.lastPathComponent, "报告 (\(i+2))")
            XCTAssertEqual(try Data(contentsOf: file("报告 (\(i+2))/报告.txt")), Data("original".utf8))
        }
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: file("报告").path).isEmpty)
    }

    func testRoundTripPreservesTreeAndOriginals() throws {
        let arc = try archive()
        try fm.createDirectory(at: file("sub"), withIntermediateDirectories: false)
        try write("sub/.hidden", "nested")
        XCTAssertTrue(ArchiveEngine.addInto(arc, items: [file("sub")], onLine: nil).ok)
        let before = try Data(contentsOf: arc)
        XCTAssertFalse(ArchiveEngine.convert(arc, to: arc, format: .zip).ok)
        let converted = ArchiveEngine.convert(arc, to: file("报告.7z"), format: .sevenZ)
        XCTAssertTrue(converted.ok, converted.output)
        let back = ArchiveEngine.convert(try XCTUnwrap(converted.savedURL), to: arc, format: .zip)
        XCTAssertEqual(back.savedURL?.lastPathComponent, "报告 (2).zip")
        XCTAssertEqual(try Data(contentsOf: arc), before)
        let result = ArchiveEngine.extractForUser(try XCTUnwrap(back.savedURL), root: root, folder: "out")
        XCTAssertTrue(result.ok, result.output)
        XCTAssertEqual(try Data(contentsOf: file("out/sub/.hidden")), Data("nested".utf8))
        XCTAssertEqual(try Data(contentsOf: file("out/报告.txt")), Data("original".utf8))
    }

    func testExclusionPatternsStillApply() throws {
        try fm.createDirectory(at: file("src"), withIntermediateDirectories: false)
        try write("src/report.txt", "keep")
        try write("src/private.log", "exclude")
        try write("src/.hidden", "exclude")
        let result = ArchiveEngine.add(sources: [file("src")], to: file("out.zip"), format: .zip,
                                       exclusions: [".*", "*.log"], onLine: nil)
        let names = ArchiveEngine.entries(in: try XCTUnwrap(result.savedURL)).map(\.path)
        XCTAssertTrue(names.contains("src/report.txt"))
        XCTAssertFalse(names.contains("src/private.log"))
        XCTAssertFalse(names.contains("src/.hidden"))
    }

    func testFailedExtractionLeavesNoOutput() throws {
        let broken = try write("broken.zip", "not an archive")
        let result = ArchiveEngine.extractForUser(broken, root: root, folder: "broken")
        XCTAssertFalse(result.ok)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), ["broken.zip"])
    }
}
