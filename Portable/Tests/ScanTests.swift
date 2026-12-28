import Foundation
import XCTest
@testable import DiskLensCore

final class ScanTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("DiskLens port " + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try fm.removeItem(at: root) }
    }

    @discardableResult
    private func write(_ name: String, _ count: Int) throws -> URL {
        let file = root.appendingPathComponent(name)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: count).write(to: file)
        return file
    }

    func testTreePagingAndSearch() throws {
        try write("Résumé/inner/first.BIN", 50_000)
        try write(".cache/b.bin", 10_000)
        try write("notes", 12)
        let scan = try DiskScan.scan(root.path, top: 1)
        let r = scan.summary
        XCTAssertEqual(r.root.size, 60_012)
        XCTAssertEqual(r.root.files, 3)
        XCTAssertEqual(r.root.folders, 3)
        XCTAssertEqual(r.root.directFiles, 1)
        XCTAssertEqual(r.root.directSize, 12)
        XCTAssertEqual(r.topFiles.count, 1)
        XCTAssertTrue(r.topFiles[0].path.hasSuffix("/inner/first.BIN"))
        XCTAssertEqual(r.types.first { $0.name == ".bin" }?.count, 2)
        XCTAssertEqual(r.ages.reduce(0) { $0 + $1.count }, 3)
        XCTAssertEqual(scan.children(of: 0).count, 2)
        let first = try XCTUnwrap(scan.children(of: 0, limit: 1).first)
        let second = try XCTUnwrap(scan.children(of: 0, offset: 1, limit: 1).first)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertGreaterThanOrEqual(first.allocated, second.allocated)
        XCTAssertEqual(first.allocated + second.allocated + r.root.directAllocated + r.root.directoryAllocated, r.root.allocated)
        XCTAssertEqual(scan.searchFolders("RESUME").first?.size, 50_000)
        XCTAssertEqual(scan.searchFolders("inner").first?.parent, scan.searchFolders("Résumé").first?.id)
        XCTAssertNil(scan.folder(-1))
        XCTAssertTrue(scan.children(of: 99).isEmpty)
    }

    func testWordOrderAccentsAndSearchLimit() throws {
        try write("Résumé 2025/January report.txt", 500)
        try write("Résumé 2025/February report.txt", 800)
        try write("Résumé 2025/.report.txt", 1000)
        let scan = try DiskScan.scan(root.path, top: 0)
        XCTAssertEqual(scan.searchFolders("2025 ＲＥＳＵＭＥ").first?.files, 3)
        let files = scan.fileMatches("TXT report", startingAt: 1, logical: true)
        XCTAssertEqual(files.count, 3)
        XCTAssertEqual(files.files.map(\.size), [1000, 800, 500])
        XCTAssertEqual(scan.fileMatches("January report", startingAt: 1).count, 1)
    }

    func testHardLinksCountOnce() throws {
        let source = try write("one.txt", 12_345)
        try fm.linkItem(at: source, to: root.appendingPathComponent("second.txt"))
        let scan = try DiskScan.scan(root.path)
        let summary = scan.summary
        var rows: [LargeFile] = []
        XCTAssertTrue(scan.visitFiles(in: 0) { rows.append($0) })
        XCTAssertEqual(rows.filter { $0.counted }.count, 1)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.allocated }, summary.root.directAllocated)
        XCTAssertEqual(scan.fileMatches(".txt", startingAt: 0).files.last?.allocated, 0)
        XCTAssertEqual(summary.root.size, 12_345)
        XCTAssertEqual(summary.root.files, 1)
        XCTAssertEqual(summary.duplicateLinks, 1)
        XCTAssertEqual(summary.topFiles.count, 1)
    }

    func testCancellationAndBadInputs() throws {
        let file = try write("note.txt", 1)
        XCTAssertThrowsError(try DiskScan.scan(root.path, progress: { _ in false }))
        XCTAssertThrowsError(try DiskScan.scan(file.path))
        XCTAssertThrowsError(try DiskScan.scan(root.path + "/missing"))
        XCTAssertThrowsError(try DiskScan.scan(root.path, top: -1))
        XCTAssertThrowsError(try DiskScan.scan(root.path, top: 2001))
        XCTAssertThrowsError(try DiskScan.scan(root.path + "\0"))
    }

    func testOutlineAndFilesOutsideTopList() throws {
        try write("café/Small.txt", 123)
        try write("big.film", 50000)
        let scan = try DiskScan.scan(root.path, top: 1)
        let branches = scan.outline(0..<1024)
        XCTAssertEqual(branches.count, 2)
        XCTAssertEqual(branches[1].parent, 0)
        XCTAssertEqual(branches[1].directSize, 123)
        let found = scan.fileMatches("SMall", startingAt: 0)
        XCTAssertEqual(found.files.first?.parent, 1)
        XCTAssertEqual(found.files.first?.size, 123)
        XCTAssertEqual(found.next, -1)
        let old = root.appendingPathComponent("café")
        try fm.moveItem(at: old, to: root.appendingPathComponent("old"))
        try write("café/unrelated", 888)
        XCTAssertFalse(scan.visitFiles(in: 1) { _ in XCTFail("Read replacement directory") })
    }

    func testEmptyAndBoundedRanking() throws {
        let empty = try DiskScan.scan(root.path)
        XCTAssertEqual(empty.summary.root.files, 0)
        XCTAssertTrue(empty.summary.topFiles.isEmpty)
        for i in 1...24 { try write("item-\(i)", i * 8192) }
        let summary = try DiskScan.scan(root.path, top: 3).summary
        XCTAssertEqual(summary.topFiles.map(\.size), [24, 23, 22].map { Int64($0 * 8192) })
        XCTAssertTrue(try DiskScan.scan(root.path, top: 0).summary.topFiles.isEmpty)
    }

    #if !os(Windows)
    func testSymlinkLoopAndSparseFile() throws {
        let file = try write("nested/sparse", 1)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 32 * 1024 * 1024)
        try handle.close()
        let link = root.appendingPathComponent("nested/loop")
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        let result = try DiskScan.scan(root.path).summary
        XCTAssertEqual(result.root.files, 2)
        XCTAssertEqual(result.root.folders, 1)
        XCTAssertLessThan(result.root.allocated, result.root.size)
        XCTAssertThrowsError(try DiskScan.scan(link.path))
    }
    #endif
}
