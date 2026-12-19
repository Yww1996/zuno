import XCTest
import Combine
@testable import PeaZip27

final class ExtractionWorkflowTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var out: URL!
    private let password = "test pass !&='55"
    private let payload = Data("压缩包内容".utf8)

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        out = root.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        ArchivePassword.browsing(nil)
        try fm.removeItem(at: root)
    }

    private func make(_ name: String, folder: String? = nil, encrypted: Bool = false,
                      sibling: Bool = false) throws -> URL {
        let url = root.appendingPathComponent(name)
        let z = try XCTUnwrap(ArchiveEngine.sevenZip)
        let source = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directory = folder.map { source.appendingPathComponent($0, isDirectory: true) } ?? source
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("数据.txt")
        try payload.write(to: file)
        var args = ["a"]
        if encrypted { args += ["-p", url.pathExtension == "zip" ? "-mem=AES256" : "-mhe=on"] }
        args += [url.path, folder == nil ? file.path : directory.path]
        if sibling {
            let hidden = source.appendingPathComponent(".hidden")
            try payload.write(to: hidden)
            args.append(hidden.path)
        }
        let secret = url.pathExtension == "7z" ? "样本 " + password : password
        let packed = ArchiveEngine.run(z, args, input: encrypted ? secret + "\n" + secret : nil)
        XCTAssertTrue(packed.ok, packed.output)
        return url
    }

    func testPasswordRetryZIPAndHidden7z() throws {
        for name in ["保密.zip", "隐藏.7z"] {
            let archive = try make(name, encrypted: true)
            var prompts = [Bool](), lines = [String](), updates = [Int]()
            let result = ArchivePassword.$prompt.withValue({ url, retry in
                XCTAssertEqual(url, archive)
                prompts.append(retry)
                if prompts.count > 2 { return nil }
                return retry ? (url.pathExtension == "7z" ? "样本 " : "") + self.password : "wrong"
            }) {
                ArchiveEngine.extractForUser(archive, root: out, folder: name, onLine: { lines.append($0) }, onProgress: { pct, _ in updates.append(pct) })
            }
            XCTAssertTrue(result.ok, result.output)
            XCTAssertEqual(prompts, [false, true])
            XCTAssertEqual(updates.filter { $0 == 100 }.count, 1)
            XCTAssertEqual(updates.last, 100)
            XCTAssertFalse((lines.joined() + result.output).contains(password))
            XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent(name + "/数据.txt")), payload)
            XCTAssertNil(ArchivePassword.input(for: archive))
        }
    }

    func testHeaderListingUnlockOnlyWhileBrowsing() throws {
        let archive = try make("加密.7z", encrypted: true)
        ArchivePassword.browsing(archive)
        var prompts = 0
        try ArchivePassword.$prompt.withValue({ _, _ in
            prompts += 1
            return prompts == 1 ? "样本 " + self.password : nil
        }) {
            var streamed: [ArchiveEngine.Entry] = []
            let listing = ArchivePassword.read(archive) {
                let attempt = ArchiveEngine.readListing(archive)
                streamed = attempt.entries
                return attempt.result
            }
            XCTAssertEqual(streamed.map(\.path), ["数据.txt"])
            XCTAssertTrue(listing.ok, listing.output)
            XCTAssertEqual(ArchiveEngine.entries(in: archive, listingResult: ArchiveEngine.listing(archive)).map(\.path), ["数据.txt"])
            try ArchiveEntryExport.withExtractedEntry(archive, path: "数据.txt") { url in
                XCTAssertEqual(try Data(contentsOf: url), payload)
            }
            XCTAssertTrue(ArchiveEngine.test(archive, onLine: nil).ok)
        }
        XCTAssertEqual(prompts, 1)
        XCTAssertNil(ArchivePassword.input(for: root.appendingPathComponent("other.7z")))
        ArchivePassword.browsing(nil)
        XCTAssertNil(ArchivePassword.input(for: archive))
    }

    func testCancelledPasswordLeavesNoFilesAndContinues() throws {
        let first = try make("跳过.zip", encrypted: true)
        let next = try make("继续.zip")
        let outputs = try ArchivePassword.$prompt.withValue({ _, _ in nil }) {
            try FinderExtractionService.perform([first, next], destination: .desktop, desktop: out, downloads: root)
        }
        XCTAssertEqual(outputs.map(\.lastPathComponent), ["继续"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: out.path), ["继续"])
    }

    func testSmartFolderAndCollision() throws {
        let archive = try make("项目.zip", folder: "项目")
        for name in ["项目", "项目 (2)"] {
            let outputs = try FinderExtractionService.perform([archive], destination: .desktop, desktop: out, downloads: root)
            let saved = try XCTUnwrap(outputs.first)
            XCTAssertEqual(saved.lastPathComponent, name)
            XCTAssertEqual(try Data(contentsOf: saved.appendingPathComponent("数据.txt")), payload)
        }
    }

    func testKeepHiddenSiblingsAndDifferentNames() throws {
        let a = try make("项目.zip", folder: "项目", sibling: true)
        let b = try make("其他.zip", folder: "内部")
        _ = try FinderExtractionService.perform([a,b], destination: .desktop, desktop: out, downloads: root)
        for path in ["项目/项目/数据.txt", "项目/.hidden", "其他/内部/数据.txt"] {
            XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent(path)), payload)
        }
    }

    func testDamagedArchiveDoesNotBlockNext() throws {
        let bad = root.appendingPathComponent("损坏.zip")
        try payload.write(to: bad)
        let good = try make("成功.zip")
        XCTAssertThrowsError(try FinderExtractionService.perform([bad,good], destination: .desktop,
                                                                desktop: out, downloads: root)) { error in
            XCTAssertTrue(error.localizedDescription.contains("损坏.zip"))
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: out.path), ["成功"])
    }

    @MainActor
    func testMainWindowBatchUsesIndependentFolders() async throws {
        let a = try make("第一.zip")
        let b = try make("第二.zip")
        let model = AppModel()
        model.items = [a,b].map { FileItem(url: $0, name: $0.lastPathComponent, isDirectory: false,
                                           size: 100, modified: .distantPast) }
        model.selection = [a,b]
        let done = expectation(description: "both jobs complete")
        let observer = model.$busy.dropFirst().filter { !$0 }.sink { _ in done.fulfill() }
        model.beginExtract(destination: out)
        XCTAssertEqual(model.queuedCount, 1)
        await fulfillment(of: [done], timeout: 8)
        withExtendedLifetime(observer) {}
        for folder in ["第一","第二"] {
            XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent(folder + "/数据.txt")), payload)
        }
    }
}

extension ExtractionWorkflowTests {
    func testCreateEncryptedArchives() throws {
        let z = try XCTUnwrap(ArchiveEngine.sevenZip)
        let file = root.appendingPathComponent("保密资料.txt")
        try payload.write(to: file)
        for (format, hidden) in [(ArchiveEngine.Format.zip, false), (.sevenZ, false), (.sevenZ, true)] {
            let secret = format == .zip ? password : "中文 " + password
            let options = ArchiveEncryption(password: secret, hideNames: hidden)
            let name = (hidden ? "hidden." : "visible.") + format.ext
            let archive = root.appendingPathComponent(name)
            var lines = [String]()
            let result = ArchiveEngine.add(sources: [file], to: archive, format: format,
                                           encryption: options, onLine: { lines.append($0) })
            XCTAssertTrue(result.ok, result.output)
            XCTAssertFalse((result.output + lines.joined()).contains(secret))
            let list = ArchiveEngine.run(z, ["l", "-slt", archive.path])
            XCTAssertEqual(list.ok, !hidden)
            XCTAssertEqual(list.output.contains(file.lastPathComponent), !hidden)
            if format == .zip { XCTAssertTrue(list.output.contains("AES-256")) }
            XCTAssertFalse(ArchiveEngine.run(z, ["t", archive.path], input: "wrong").ok)
            let extracted = ArchivePassword.$prompt.withValue({ _, retry in retry ? nil : secret }) {
                ArchiveEngine.extractForUser(archive, root: out, folder: name, onLine: nil)
            }
            XCTAssertTrue(extracted.ok, extracted.output)
            XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent(name).appendingPathComponent(file.lastPathComponent)), payload)
        }
    }

    func testEncryptionValidation() throws {
        let valid = ArchiveEncryption(password: " abc ", hideNames: false)
        XCTAssertNil(valid.problem(for: .zip, confirmation: " abc "))
        XCTAssertNotNil(valid.problem(for: .zip, confirmation: "abc"))
        XCTAssertNotNil(valid.problem(for: .tar))
        XCTAssertNotNil(ArchiveEncryption(password: password, hideNames: true).problem(for: .zip))
        XCTAssertNotNil(ArchiveEncryption(password: "中文", hideNames: false).problem(for: .zip))
        XCTAssertNotNil(ArchiveEncryption(password: String(repeating: "a", count: 100), hideNames: false).problem(for: .zip))
        for value in ["", "   ", "a\r\nb", "a\0b", String(repeating: "a", count: 257)] {
            let invalid = ArchiveEncryption(password: value, hideNames: false)
            let archive = root.appendingPathComponent("invalid.7z")
            let result = ArchiveEngine.add(sources: [out], to: archive, format: .sevenZ,
                                           encryption: invalid, onLine: nil)
            XCTAssertFalse(result.ok)
            XCTAssertFalse(fm.fileExists(atPath: archive.path))
        }
    }
}
