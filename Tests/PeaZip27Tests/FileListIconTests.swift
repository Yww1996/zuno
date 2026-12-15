import XCTest
import UniformTypeIdentifiers
@testable import PeaZip27

final class FileListIconStoreTests: XCTestCase {
    private func item(_ name: String, directory: Bool = false) -> FileItem {
        FileItem(url: URL(fileURLWithPath: "/sample.zip/" + name), name: name, isDirectory: directory,
                 size: 0, modified: .distantPast, entryPath: name)
    }

    func testVirtualTypes() async {
        await MainActor.run {
            XCTAssertEqual(FileListIconStore.type(for: item("数据.pdf", directory: true)), .folder)
            XCTAssertEqual(FileListIconStore.type(for: item("总结.PDF")), .pdf)
            XCTAssertEqual(FileListIconStore.type(for: item("照片.jpg")), .jpeg)
            XCTAssertEqual(FileListIconStore.type(for: item("LICENSE")), .data)
            XCTAssertEqual(FileListIconStore.type(for: item("sample.unknownzunotype")), .data)
            XCTAssertEqual(item("资料.ZIP").kind, "压缩包")
            XCTAssertFalse(item("资料.ZIP").isArchive)
            XCTAssertEqual(item("报告.PPTX").kind, "PowerPoint 演示")
        }
    }

    func testOfficeTypesAndCache() async {
        await MainActor.run {
            let types = ["docx", "xlsx", "pptx"].map { FileListIconStore.type(for: item("文件." + $0)) }
            XCTAssertEqual(Set(types).count, 3)
            let a = FileListIconStore.image(for: item("报告.docx"))
            let b = FileListIconStore.image(for: item("其他目录/文稿.DOCX"))
            XCTAssertTrue(a === b)
            XCTAssertTrue(a.isValid)
        }
    }

    @MainActor
    func testLocalFoldersUsePathArtworkWithoutChangingVirtualIcons() async throws {
        let url = FileManager.default.temporaryDirectory
        let folder = FileItem(url: url, name: url.lastPathComponent, isDirectory: true,
                              size: 0, modified: .distantPast)
        var virtual = folder
        virtual.entryPath = folder.name
        XCTAssertNil(FileListIconStore.localKey(virtual))
        XCTAssertNotNil(FileListIconStore.localKey(folder))
        let original = FileListIconStore.image(for: virtual)
        let local = await FileListIconStore.resolve(folder)
        XCTAssertTrue(local.isValid)
        XCTAssertTrue(FileListIconStore.image(for: folder) === local)
        let other = await FileListIconStore.resolve(virtual)
        XCTAssertTrue(other === original)
        XCTAssertNotEqual(FileListIconStore.localKey(folder), FileListIconStore.localKey(
            FileItem(url: url, name: folder.name, isDirectory: true, size: 0, modified: .now)))
    }
}
