import XCTest
@testable import QLaunchpadCore

final class ApplicationCatalogSnapshotTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ApplicationCatalogSnapshotTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
    }

    func testUnchangedPathsMatchDisk() throws {
        let path = tempDirectory.appendingPathComponent("App.app").path
        try Data("bundle".utf8).write(to: URL(fileURLWithPath: path))

        var snapshot = ApplicationCatalogSnapshot()
        snapshot.record(path)

        XCTAssertTrue(snapshot.matchesDisk())
    }

    func testModifiedFileIsDetected() throws {
        let url = tempDirectory.appendingPathComponent("App.app")
        try Data("v1".utf8).write(to: url)

        var snapshot = ApplicationCatalogSnapshot()
        snapshot.record(url.path)

        try Data("version two".utf8).write(to: url)

        XCTAssertFalse(snapshot.matchesDisk())
    }

    func testCreatedFileIsDetected() throws {
        let path = tempDirectory.appendingPathComponent("NewApp.app").path

        // Missing paths are recorded as nil, so the snapshot matches the
        // currently absent state until the path appears.
        var snapshot = ApplicationCatalogSnapshot()
        snapshot.record(path)
        XCTAssertTrue(snapshot.matchesDisk())

        try Data("fresh".utf8).write(to: URL(fileURLWithPath: path))

        XCTAssertFalse(snapshot.matchesDisk())
        snapshot.record(path)
        XCTAssertTrue(snapshot.matchesDisk())
    }

    func testRemovedFileIsDetected() throws {
        let url = tempDirectory.appendingPathComponent("App.app")
        try Data("bundle".utf8).write(to: url)

        var snapshot = ApplicationCatalogSnapshot()
        snapshot.record(url.path)
        XCTAssertTrue(snapshot.matchesDisk())

        try FileManager.default.removeItem(at: url)

        XCTAssertFalse(snapshot.matchesDisk())
    }

    func testReplacedFileIdentityIsDetected() throws {
        let url = tempDirectory.appendingPathComponent("App.app")
        try Data("bundle".utf8).write(to: url)

        var snapshot = ApplicationCatalogSnapshot()
        snapshot.record(url.path)

        try FileManager.default.removeItem(at: url)
        try Data("bundle".utf8).write(to: url)

        XCTAssertFalse(snapshot.matchesDisk())
    }

    func testRecordAfterChangeMatchesAgain() throws {
        let url = tempDirectory.appendingPathComponent("App.app")
        try Data("v1".utf8).write(to: url)

        var snapshot = ApplicationCatalogSnapshot()
        snapshot.record(url.path)
        try Data("v2".utf8).write(to: url)
        XCTAssertFalse(snapshot.matchesDisk())

        snapshot.record(url.path)
        XCTAssertTrue(snapshot.matchesDisk())
    }
}
