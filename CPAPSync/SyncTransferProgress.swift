// UI-only accounting: the report includes downloads performed during inventory
// to identify the source card. Those do not belong to the announced transfer queue.
struct SyncTransferProgress {
    struct Queue: Equatable {
        let completed: Int
        let total: Int
    }

    private var downloadsBeforeQueue: Int?
    private(set) var queue: Queue?

    mutating func observe(inventoryComplete: Bool, totalDownloads: Int, plannedDownloads: Int) {
        guard inventoryComplete else { return }
        if let baseline = downloadsBeforeQueue, let previous = queue {
            let completed = min(previous.total, max(previous.completed, totalDownloads - baseline))
            queue = Queue(completed: completed, total: previous.total)
        } else {
            downloadsBeforeQueue = totalDownloads
            queue = Queue(completed: 0, total: max(0, plannedDownloads))
        }
    }
}
