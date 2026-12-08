import XCTest
@testable import CPAPSyncCore

private struct SelectedFolderFixture: CardTransport {
    let files: [String: Data]
    func get(_ url: URL) async throws -> Data {
        guard let bytes = files[url.absoluteString] else { throw CardError.invalidListing }
        return bytes
    }
}

private actor CapturedSyncProgress {
    private var reports: [SyncReport] = []
    func add(_ report: SyncReport) { reports.append(report) }
    func snapshots() -> [SyncReport] { reports }
}

private struct CancelledDirectoryFixture: CardTransport {
    func get(_ url: URL) async throws -> Data {
        withUnsafeCurrentTask { $0?.cancel() }
        throw URLError(.cancelled)
    }
}

final class SelectedFolderTests: XCTestCase {
    func testSyncComparesExistingBytesAndPreservesStructureWithoutAnIndex() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let rootCopy = folder.appendingPathComponent("sample.edf")
        try Data([1, 2]).write(to: rootCopy)
        let localDate = Date(timeIntervalSince1970: 1_700_000_000)
        try fm.setAttributes([.modificationDate: localDate], ofItemAtPath: rootCopy.path)
        let other = folder.appendingPathComponent("keep.txt")
        try Data([3]).write(to: other)
        let nested = folder.appendingPathComponent("DATALOG/sample.edf")
        let dir = "http://192.168.4.1/dir?dir=A:%5CDATALOG"
        let nestedURL = "http://192.168.4.1/download?file=nested"
        var files = [
            CardAddress.root.absoluteString: Data("<pre><a href='/dir?dir=A:%5CDATALOG'>DATALOG</a><a href='/download?file=root'>sample.edf</a></pre>".utf8),
            dir: Data("<pre>2021-12-1 12:00:00 2B <a href='/download?file=nested'>sample.edf</a></pre>".utf8),
            "http://192.168.4.1/download?file=root": Data([1, 2]),
            nestedURL: Data([4, 5])
        ]

        func sync(_ files: [String: Data]) async throws -> SyncReport {
            try await CardSync(client: EZShareClient(transport: SelectedFolderFixture(files: files)))
                .sync(toSelectedFolder: folder)
        }
        let first = try await sync(files)
        XCTAssertEqual(first.changed, 1)
        XCTAssertEqual(first.unchanged, 1)
        XCTAssertEqual(try fm.attributesOfItem(atPath: rootCopy.path)[.modificationDate] as? Date, localDate)
        XCTAssertEqual(try Data(contentsOf: nested), Data([4, 5]))
        XCTAssertFalse(fm.fileExists(atPath: IncrementalIndex.location(for: folder).path))

        // Identical listing metadata does not prove identical bytes or card identity.
        files[nestedURL] = Data([6, 7])
        let second = try await sync(files)
        XCTAssertEqual(second.changed, 1)
        XCTAssertEqual(second.unchanged, 1)
        XCTAssertEqual(second.skipped, 0)
        XCTAssertEqual(try Data(contentsOf: nested), Data([6, 7]))
        XCTAssertEqual(try Data(contentsOf: other), Data([3]))

        files.removeValue(forKey: nestedURL)
        do {
            _ = try await sync(files)
            XCTFail("Expected download failure")
        } catch is SyncFailure {}
        XCTAssertEqual(try Data(contentsOf: nested), Data([6, 7]))
    }

    func testFailedTransferPublishesTerminalAggregateAndPreservesCompletedFile() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let first = folder.appendingPathComponent("first-fixture.edf")
        let second = folder.appendingPathComponent("second-fixture.edf")
        try Data([9]).write(to: second)
        let fixture = SelectedFolderFixture(files: [
            CardAddress.root.absoluteString: Data("<pre><a href='/download?file=first'>first-fixture.edf</a><a href='/download?file=second'>second-fixture.edf</a></pre>".utf8),
            "http://192.168.4.1/download?file=first": Data([1, 2])
        ])
        let progress = CapturedSyncProgress()
        do {
            _ = try await CardSync(client: EZShareClient(transport: fixture))
                .sync(toSelectedFolder: folder, options: SyncOptions(concurrentDownloads: 1)) {
                    await progress.add($0)
                }
            XCTFail("Expected incomplete sync")
        } catch is SyncFailure {}
        let snapshots = await progress.snapshots()
        let final = try XCTUnwrap(snapshots.last)
        let preceding = try XCTUnwrap(snapshots.dropLast().last)
        XCTAssertEqual(preceding.activeFile, "second-fixture.edf")
        XCTAssertNil(final.activeFile)
        XCTAssertGreaterThanOrEqual(final.elapsed, preceding.elapsed)
        XCTAssertGreaterThanOrEqual(final.downloadSeconds, preceding.downloadSeconds)
        XCTAssertEqual(final.files, 1)
        XCTAssertEqual(final.bytes, 2)
        XCTAssertFalse(final.diagnosticSummary.contains("fixture.edf"))
        XCTAssertEqual(try Data(contentsOf: first), Data([1, 2]))
        XCTAssertEqual(try Data(contentsOf: second), Data([9]))
    }

    func testCancelledDirectoryUsesCancellationAndPublishesTerminalReport() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let progress = CapturedSyncProgress()
        let task = Task {
            try await CardSync(client: EZShareClient(transport: CancelledDirectoryFixture()))
                .sync(toSelectedFolder: folder) { await progress.add($0) }
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        let snapshots = await progress.snapshots()
        let final = try XCTUnwrap(snapshots.last)
        XCTAssertEqual(snapshots.count, 1)
        XCTAssertNil(final.activeFile)
        XCTAssertEqual(final.files, 0)
        XCTAssertEqual(final.directories, 0)
        XCTAssertGreaterThanOrEqual(final.elapsed, final.discoverySeconds)
    }

    func testUnavailableFolderIsNotRecreated() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            _ = try await CardSync(client: EZShareClient(transport: SelectedFolderFixture(files: [:])))
                .sync(toSelectedFolder: folder)
            XCTFail("Expected unavailable folder")
        } catch CardError.unsafePath {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testDestinationDirectoryCannotBeReplacedByAFile() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertThrowsError(try SelectedFolderStorage.update(folder, with: Data([7])))
        var directory: ObjCBool = false
        XCTAssertTrue(fm.fileExists(atPath: folder.path, isDirectory: &directory))
        XCTAssertTrue(directory.boolValue)
    }
}
