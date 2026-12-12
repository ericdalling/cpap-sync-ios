import XCTest
@testable import CPAPSync

final class SyncTransferProgressTests: XCTestCase {
    func testScanAndSourceIdentificationDoNotAdvanceQueue() {
        var progress = SyncTransferProgress()
        progress.observe(inventoryComplete: false, totalDownloads: 2, plannedDownloads: 7)
        XCTAssertNil(progress.queue)

        progress.observe(inventoryComplete: true, totalDownloads: 2, plannedDownloads: 7)
        XCTAssertEqual(progress.queue, .init(completed: 0, total: 7))

        progress.observe(inventoryComplete: true, totalDownloads: 3, plannedDownloads: 7)
        XCTAssertEqual(progress.queue, .init(completed: 1, total: 7))
    }

    func testRepeatedUpdatesWhileRetryingDoNotCountUnfinishedDownloads() {
        var progress = SyncTransferProgress()
        progress.observe(inventoryComplete: true, totalDownloads: 2, plannedDownloads: 3)
        progress.observe(inventoryComplete: true, totalDownloads: 3, plannedDownloads: 3)
        progress.observe(inventoryComplete: true, totalDownloads: 3, plannedDownloads: 3)
        XCTAssertEqual(progress.queue, .init(completed: 1, total: 3))

        progress.observe(inventoryComplete: true, totalDownloads: 5, plannedDownloads: 3)
        XCTAssertEqual(progress.queue, .init(completed: 3, total: 3))
    }

    func testEmptyQueueAndFreshSyncHaveDistinctStates() {
        var progress = SyncTransferProgress()
        progress.observe(inventoryComplete: true, totalDownloads: 4, plannedDownloads: 0)
        XCTAssertEqual(progress.queue, .init(completed: 0, total: 0))
        progress = SyncTransferProgress()
        XCTAssertNil(progress.queue)
    }
}
