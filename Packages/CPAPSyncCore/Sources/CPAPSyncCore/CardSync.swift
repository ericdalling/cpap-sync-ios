import Foundation

public struct SyncReport: Sendable, Equatable {
    public var files = 0
    public var changed = 0
    public var unchanged = 0
    public var skipped = 0
    public var bytes = 0
    public var activeFile: String?
    public var elapsed: TimeInterval = 0
    public var discoverySeconds: TimeInterval = 0
    public var downloadSeconds: TimeInterval = 0
    public var localSeconds: TimeInterval = 0
    public var indexSeconds: TimeInterval = 0
    public var directories = 0
    public var metadataPresent = 0
    public var metadataMissing = 0
    public var slowestDownload: TimeInterval = 0
    public var historicalIndexStatus = "Not in use"
    public var historicalCandidates = 0
    public var deferredHistorical = 0
    public var plannedDownloads = 0
    public var unresolvedDownloads = 0
    public var inventoryComplete = false
    var indexLoadStatus = "not used"
    var sourceBindingStatus = "not used"
    var noHistoricalRecord = 0
    var remoteMetadataChanged = 0
    var localFileUnavailable = 0
    var localAttributesChanged = 0
    var archiveRechecksDeferred = 0
    public var metadataConflicts = 0
    public var indexFailures = 0
    public var downloaded: Int { files - skipped }
    public var effectiveKBps: Double { elapsed > 0 ? Double(bytes) / elapsed / 1000 : 0 }
    public var diagnosticSummary: String {
        "Files: \(files), downloaded: \(downloaded), skipped: \(skipped)\nBytes: \(bytes)\nElapsed: \(elapsed)s, effective KB/s: \(effectiveKBps)\nDirectories: \(directories), discovery: \(discoverySeconds)s\nDownload request time (including retries): \(downloadSeconds)s, slowest: \(slowestDownload)s\nLocal processing: \(localSeconds)s, index writes: \(indexSeconds)s\nMetadata present: \(metadataPresent), absent: \(metadataMissing)\nHistorical index: \(historicalIndexStatus)\nHistorical candidates: \(historicalCandidates), metadata conflicts: \(metadataConflicts), index failures: \(indexFailures)\nInventory complete: \(inventoryComplete), queued file downloads: \(plannedDownloads), older copies awaiting verification: \(deferredHistorical)\nUnresolved downloads: \(unresolvedDownloads)\nIndex cache: \(indexLoadStatus); source binding: \(sourceBindingStatus)\nHistorical misses: no record \(noHistoricalRecord), remote metadata changed \(remoteMetadataChanged), local unavailable \(localFileUnavailable), local attributes changed \(localAttributesChanged); archive rechecks deferred \(archiveRechecksDeferred)"
    }
    public init() {}
}

public struct SyncFailure: Error, LocalizedError, Sendable {
    public let path: String
    public let details: String
    public var errorDescription: String? { "Failed at \(path): \(details)" }
}
public struct SyncOptions: Sendable {
    public let concurrentDownloads: Int
    public let forceFullRefresh: Bool
    public let trustHistoricalMetadata: Bool
    public init(concurrentDownloads: Int = 4, forceFullRefresh: Bool = false,
                trustHistoricalMetadata: Bool = false) {
        self.concurrentDownloads = min(4, max(1, concurrentDownloads))
        self.forceFullRefresh = forceFullRefresh
        self.trustHistoricalMetadata = trustHistoricalMetadata
    }
}
struct SelectedDownloadDeadlines: Sendable {
    var firstAttempt: Duration = .seconds(18)
    var retryAttempt: Duration = .seconds(30)
    var retryPass: Duration = .seconds(45)
}

public struct CardSync: Sendable {
    public let client: EZShareClient
    private let selectedDeadlines: SelectedDownloadDeadlines
    public init(client: EZShareClient = EZShareClient()) {
        self.init(client: client, selectedDeadlines: SelectedDownloadDeadlines())
    }
    init(client: EZShareClient, selectedDeadlines: SelectedDownloadDeadlines) {
        self.client = client
        self.selectedDeadlines = selectedDeadlines
    }
    public static func clearIndex(for root: URL) throws {
        let location = IncrementalIndex.location(for: root)
        if FileManager.default.fileExists(atPath: location.path) {
            try FileManager.default.removeItem(at: location)
        }
    }

    // Skip only older DATALOG files with stable listing metadata and a verified
    // local index record. Re-download anything ambiguous. Writes stay atomic.
    public func sync(to root: URL, options: SyncOptions = SyncOptions(), progress: @Sendable (SyncReport) async -> Void = { _ in }) async throws -> SyncReport {
        try await sync(to: root, selectedFolder: false, indexDirectory: nil, options: options, progress: progress)
    }

    /// The caller must hold access to the folder for the entire operation.
    /// Pass an app-private index directory outside the selected folder to record
    /// completed files. Fast historical skips require explicit opt-in.
    public func sync(toSelectedFolder root: URL, indexDirectory: URL? = nil,
                     options: SyncOptions = SyncOptions(),
                     progress: @Sendable (SyncReport) async -> Void = { _ in }) async throws -> SyncReport {
        try await sync(to: root, selectedFolder: true, indexDirectory: indexDirectory, options: options, progress: progress)
    }

    private func sync(to root: URL, selectedFolder: Bool, indexDirectory: URL?, options: SyncOptions,
                      progress: @Sendable (SyncReport) async -> Void) async throws -> SyncReport {
        let fm = FileManager.default
        var root = root
        if selectedFolder {
            try SelectedFolderStorage.validate(root)
        } else {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            try Self.rejectSymlink(root)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try root.setResourceValues(values)
        }
        var report = SyncReport()
        let started = ProcessInfo.processInfo.systemUptime
        func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
        var incrementalIndex = selectedFolder ? IncrementalIndex() : IncrementalIndex.load(for: root)
        var selectedIndex = SelectedFolderIndex()
        var selectedIndexURL: URL?
        var dirtyRecords = 0
        if selectedFolder, let indexDirectory {
            let indexStart = now()
            do {
                let url = try SelectedFolderIndex.location(for: root, in: indexDirectory)
                let (loadedIndex, loadStatus) = SelectedFolderIndex.load(at: url)
                selectedIndex = loadedIndex
                report.indexLoadStatus = loadStatus.rawValue
                selectedIndexURL = url
                report.historicalIndexStatus = "Awaiting source identification"
            } catch {
                report.indexFailures += 1
                report.historicalIndexStatus = "Unavailable; verifying bytes"
            }
            report.indexSeconds += now() - indexStart
        }
        // Compact/checkpoint in batches, not an O(n) JSON rewrite per file.
        // Completed work is also saved on success, cancellation and failure.
        func checkpointSelectedIndex(force: Bool = false) {
            guard let url = selectedIndexURL, dirtyRecords > 0, force || dirtyRecords >= 512 else { return }
            let indexStart = now()
            do {
                try selectedIndex.save(at: url)
                dirtyRecords = 0
            } catch {
                // The index is optional; a provider/index write failure must not
                // invalidate completed backup bytes or abort a sync.
                report.indexFailures += 1
                report.historicalIndexStatus = "Index write failed; verifying remaining bytes"
                // An older persisted record may be stale (especially after an
                // audit conflict). Discard only this optional app-private cache.
                try? fm.removeItem(at: url)
                selectedIndexURL = nil
            }
            report.indexSeconds += now() - indexStart
        }
        var identityParts: [String: String] = [:]
        var pending: [(URL, URL, Int, String)] = [(CardAddress.root, root, 0, "")]
        var visited = Set<URL>()
        var entriesSeen = 0
        var width = options.concurrentDownloads
        typealias DownloadItem = (CardEntry, URL, String, Bool)
        let inventoryFirst = selectedFolder
        let fastHistorical = selectedFolder && options.trustHistoricalMetadata && !options.forceFullRefresh
        var planned: [DownloadItem] = []
        var ambiguousHistory: [DownloadItem] = []
        // Allow quick repair of small changes, but leave a large File Provider
        // recheck to an explicit audit instead of silently fetching the archive.
        let maxForegroundHistoryRechecks = 32
        var mayDeferHistory = false

        enum DownloadPass {
            case legacy, first, retry(until: ContinuousClock.Instant)
        }
        var unresolved: [DownloadItem] = []

        func transferFiles(_ downloadItems: [DownloadItem], pass: DownloadPass = .legacy) async throws {
            // The planned first pass uses independent, single-attempt workers.
            // A transient failure gets out of the way of the rest of the queue.
            try await withThrowingTaskGroup(of: (Int, Result<Data, Error>, TimeInterval).self) { group in
                var index = 0
                var inFlight = 0
                func queue() async {
                    let retryPass: Bool
                    let limit: Int
                    if case .retry = pass { retryPass = true; limit = 1 }
                    else { retryPass = false; limit = width }
                    while !Task.isCancelled && inFlight < limit && index < downloadItems.count {
                        let deadline: Duration?
                        switch pass {
                        case .legacy: deadline = nil
                        case .first: deadline = selectedDeadlines.firstAttempt
                        case .retry(let expires):
                            let remaining = ContinuousClock.now.duration(to: expires)
                            guard remaining > .zero else { return }
                            deadline = min(remaining, selectedDeadlines.retryAttempt)
                        }
                        let n = index
                        index += 1
                        inFlight += 1
                        let item = downloadItems[n]
                        report.activeFile = item.2
                        report.elapsed = now() - started
                        await progress(report)
                        group.addTask {
                            let began = ProcessInfo.processInfo.systemUptime
                            do {
                                let data: Data
                                if let deadline {
                                    data = try await client.downloadAttempt(item.0, deadline: deadline, retry: retryPass)
                                } else {
                                    data = try await client.download(item.0)
                                }
                                return (n, .success(data), ProcessInfo.processInfo.systemUptime - began)
                            } catch { return (n, .failure(error), ProcessInfo.processInfo.systemUptime - began) }
                        }
                    }
                }
                await queue()
                while inFlight > 0 {
                    guard let result = try await group.next() else { break }
                    inFlight -= 1
                    let item = downloadItems[result.0]
                    if case .legacy = pass, result.2 > 15 { width = max(1, width / 2) }
                    report.downloadSeconds += result.2
                    report.slowestDownload = max(report.slowestDownload, result.2)
                    let data: Data
                    switch result.1 {
                    case .success(let bytes):
                        data = bytes
                    case .failure(let error):
                        if error is CancellationError { throw CancellationError() }
                        try Task.checkCancellation()
                        if EZShareClient.isRetryable(error) {
                            switch pass {
                            case .first:
                                unresolved.append(item)
                                report.unresolvedDownloads += 1
                            case .retry:
                                break // retain the existing unresolved count
                            case .legacy:
                                throw SyncFailure(path: item.2, details: error.localizedDescription)
                            }
                            report.elapsed = now() - started
                            await progress(report)
                            await queue()
                            continue
                        }
                        throw SyncFailure(path: item.2, details: error.localizedDescription)
                    }
                    try Task.checkCancellation()
                    let localStart = now()
                    do {
                        if selectedFolder {
                            let result = try SelectedFolderStorage.updateVerified(
                                    item.1, with: data, sourceModified: item.0.stamp?.modifiedAt)
                            if result.changed { report.changed += 1 }
                            else { report.unchanged += 1 }
                            if selectedIndexURL != nil {
                                if !item.2.contains("/") &&
                                    SelectedFolderIndex.isIdentityFile(item.0.name) && !data.isEmpty {
                                    identityParts[item.0.name.lowercased()] = SelectedFolderIndex.digest(data)
                                }
                                if item.3 && result.changed {
                                    // A verification run detected bytes changing despite
                                    // matching metadata. Quarantine this source heuristic.
                                    report.metadataConflicts += 1
                                    if !selectedIndex.metadataConflict {
                                        selectedIndex.metadataConflict = true
                                        dirtyRecords += 1
                                    }
                                    report.historicalIndexStatus = "Metadata conflict; verifying bytes"
                                }
                                if item.2.contains("/") &&
                                    selectedIndex.record(item.2, stamp: item.0.stamp, local: result.fingerprint) {
                                    dirtyRecords += 1
                                }
                            }
                        } else if let old = try? Data(contentsOf: item.1), old == data {
                            report.unchanged += 1
                        } else {
                            #if os(iOS)
                            try data.write(to: item.1, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                            #else
                            try data.write(to: item.1, options: .atomic)
                            #endif
                            report.changed += 1
                        }
                    } catch is CancellationError {
                        group.cancelAll()
                        throw CancellationError()
                    } catch {
                        group.cancelAll()
                        throw SyncFailure(path: item.2, details: error.localizedDescription)
                    }
                    report.localSeconds += now() - localStart
                    // Commit index only after the bytes are safely present. The
                    // manifest survives cancellation and allows resuming.
                    if !selectedFolder, let stamp = item.0.stamp {
                        let indexStart = now()
                        do {
                            try incrementalIndex.record(item.2, stamp: stamp, file: item.1)
                            try incrementalIndex.save(for: root)
                            report.indexSeconds += now() - indexStart
                        } catch {
                            throw SyncFailure(path: item.2, details: "Incremental index error: " + error.localizedDescription)
                        }
                    }
                    checkpointSelectedIndex()
                    report.files += 1
                    report.bytes += data.count
                    if case .retry = pass { report.unresolvedDownloads -= 1 }
                    report.activeFile = item.2
                    report.elapsed = now() - started
                    await progress(report)
                    await queue()
                }
            }
        }

        do {
            while let (remote, local, depth, relative) = pending.popLast() {
                try Task.checkCancellation()
                guard depth <= 32, visited.insert(remote).inserted, visited.count <= 10_000 else { throw CardError.limitExceeded }
                let entries: [CardEntry]
                let listingStart = now()
                do { entries = try await client.list(remote) }
                catch {
                    report.discoverySeconds += now() - listingStart
                    if error is CancellationError { throw CancellationError() }
                    try Task.checkCancellation()
                    throw SyncFailure(path: relative.isEmpty ? "root" : relative, details: error.localizedDescription)
                }
                report.discoverySeconds += now() - listingStart
                report.directories += 1
                report.elapsed = now() - started
                await progress(report)
                var downloadItems: [DownloadItem] = []
                var skippedInDirectory = 0
                for entry in entries {
                    try Task.checkCancellation()
                    entriesSeen += 1
                    guard entriesSeen <= 100_000 else { throw CardError.limitExceeded }
                    guard CardAddress.safeName(entry.name) else { throw CardError.unsafePath }
                    // The card's Wi-Fi configuration may contain credentials; do not copy it.
                    if !entry.isDirectory && entry.name.lowercased() == "ezshare.cfg" { continue }
                    let destination = local.appendingPathComponent(entry.name, isDirectory: entry.isDirectory)
                    let displayPath = relative.isEmpty ? entry.name : relative + "/" + entry.name
                    try Self.rejectSymlink(destination)
                    if entry.isDirectory {
                        if selectedFolder {
                            try SelectedFolderStorage.ensureDirectory(destination)
                            pending.append((entry.url, destination, depth + 1, displayPath))
                            continue
                        }
                        var isDirectory: ObjCBool = false
                        if fm.fileExists(atPath: destination.path, isDirectory: &isDirectory) {
                            guard isDirectory.boolValue else { throw CardError.unsafePath }
                        } else {
                            try fm.createDirectory(at: destination, withIntermediateDirectories: false)
                        }
                        pending.append((entry.url, destination, depth + 1, displayPath))
                    } else {
                        // Root, settings and recent records may be rewritten at the same
                        // size: they must always be fetched and compared.
                        if entry.stamp == nil { report.metadataMissing += 1 } else { report.metadataPresent += 1 }
                        let stableDatalog = displayPath.uppercased().hasPrefix("DATALOG/")
                        let match: SelectedFolderIndex.Match = selectedFolder && selectedIndexURL != nil
                            ? selectedIndex.match(displayPath, stamp: entry.stamp, file: destination) : .ineligible
                        let historicalCandidate = match == .matched
                        switch match {
                        case .matched: report.historicalCandidates += 1
                        case .noRecord: report.noHistoricalRecord += 1
                        case .remoteChanged: report.remoteMetadataChanged += 1
                        case .localUnavailable: report.localFileUnavailable += 1
                        case .localChanged, .ambiguousLocal: report.localAttributesChanged += 1
                        case .ineligible: break
                        }
                        let skipHistorical = historicalCandidate && options.trustHistoricalMetadata && !options.forceFullRefresh
                        let skipPrivate = !selectedFolder && stableDatalog &&
                            incrementalIndex.shouldSkip(displayPath, stamp: entry.stamp, file: destination,
                                                        force: options.forceFullRefresh)
                        if skipHistorical || skipPrivate {
                            report.files += 1
                            report.unchanged += 1
                            report.skipped += 1
                            skippedInDirectory += 1
                            // Avoid thousands of MainActor updates on an unchanged card.
                            if skippedInDirectory % 128 == 0 {
                                report.elapsed = now() - started
                                await progress(report)
                            }
                        } else if mayDeferHistory && selectedIndexURL != nil &&
                                    selectedIndex.canDeferUnverified(displayPath, stamp: entry.stamp, file: destination) {
                            // An audit can check this copy; do not mark it verified.
                            report.deferredHistorical += 1
                        } else if mayDeferHistory, case .ambiguousLocal = match {
                            ambiguousHistory.append((entry, destination, displayPath, false))
                        } else {
                            downloadItems.append((entry, destination, displayPath, historicalCandidate))
                        }
                    }
                }
                if skippedInDirectory > 0 {
                    report.elapsed = now() - started
                    await progress(report)
                }
                if inventoryFirst {
                    // Only source identification is fetched before inventory completes.
                    let identity = downloadItems.filter {
                        relative.isEmpty && SelectedFolderIndex.isIdentityFile($0.0.name)
                    }
                    try await transferFiles(identity)
                    planned.append(contentsOf: downloadItems.filter {
                        !relative.isEmpty || !SelectedFolderIndex.isIdentityFile($0.0.name)
                    })
                } else {
                    try await transferFiles(downloadItems)
                }
                if selectedFolder && relative.isEmpty && selectedIndexURL != nil {
                    // Identification finishes before nested files are classified.
                    let fingerprint = SelectedFolderIndex.sourceFingerprint(identityParts)
                    let previous = selectedIndex.sourceFingerprint
                    if fingerprint == nil { report.sourceBindingStatus = "unavailable" }
                    else if previous == nil { report.sourceBindingStatus = "first observation" }
                    else { report.sourceBindingStatus = previous == fingerprint ? "matched" : "changed" }
                    if selectedIndex.bind(to: fingerprint) { dirtyRecords += 1 }
                    mayDeferHistory = fastHistorical && fingerprint != nil && !selectedIndex.metadataConflict &&
                        (previous == nil || previous == fingerprint)
                    if fingerprint == nil {
                        report.historicalIndexStatus = "Identification unavailable; verifying bytes"
                    } else if selectedIndex.metadataConflict {
                        report.historicalIndexStatus = "Metadata conflict; verifying bytes"
                    } else {
                        report.historicalIndexStatus = options.trustHistoricalMetadata && !options.forceFullRefresh
                            ? "Fast historical sync" : "Full-byte verification"
                    }
                    checkpointSelectedIndex(force: true)
                }
            }
            if inventoryFirst {
                if ambiguousHistory.count > maxForegroundHistoryRechecks {
                    report.archiveRechecksDeferred = ambiguousHistory.count
                    report.deferredHistorical += ambiguousHistory.count
                } else {
                    planned.append(contentsOf: ambiguousHistory)
                }
                report.inventoryComplete = true
                report.plannedDownloads = planned.count
                report.activeFile = nil
                report.elapsed = now() - started
                await progress(report)
                var dated: [Date: [DownloadItem]] = [:]
                var undated: [DownloadItem] = []
                for item in planned {
                    try Task.checkCancellation()
                    if let day = SelectedFolderIndex.recordingDay(item.2) {
                        dated[day, default: []].append(item)
                    } else {
                        undated.append(item)
                    }
                }
                // First attempts still run newest-day first. A stalled file
                // does not retry ahead of first attempts for the rest.
                for day in dated.keys.sorted(by: >) {
                    try await transferFiles(dated[day] ?? [], pass: .first)
                }
                try await transferFiles(undated, pass: .first)
                try Task.checkCancellation()
                if !unresolved.isEmpty {
                    let expires = ContinuousClock.now.advanced(by: selectedDeadlines.retryPass)
                    try await transferFiles(unresolved, pass: .retry(until: expires))
                }
                try Task.checkCancellation()
                if report.unresolvedDownloads > 0 {
                    throw SyncFailure(path: "selected folder",
                                      details: "Some files could not be downloaded. Completed files were kept.")
                }
            }
        } catch {
            checkpointSelectedIndex(force: true)
            // Publish terminal counters even when the caller keeps the last progress
            // instead of receiving a successful return value.
            report.activeFile = nil
            report.elapsed = now() - started
            await progress(report)
            try Task.checkCancellation()
            throw error
        }
        checkpointSelectedIndex(force: true)
        report.activeFile = nil
        report.elapsed = now() - started
        await progress(report)
        return report
    }

    private static func rejectSymlink(_ url: URL) throws {
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw CardError.unsafePath
        }
    }
}
