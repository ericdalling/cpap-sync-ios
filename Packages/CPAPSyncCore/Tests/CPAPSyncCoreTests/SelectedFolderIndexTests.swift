import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import CPAPSyncCore

private actor IndexedCardFixture: CardTransport {
    static let identity = "http://192.168.4.1/download?file=id"
    static let rootSummary = "http://192.168.4.1/download?file=str"
    static let dataLog = "http://192.168.4.1/dir?dir=datalog"
    static let historical = "http://192.168.4.1/dir?dir=historical"
    static let oldFile = "http://192.168.4.1/download?file=historical"
    static let otherFile = "http://192.168.4.1/download?file=other"
    static let unknownFile = "http://192.168.4.1/download?file=unknown"
    static let latestFile = "http://192.168.4.1/download?file=latest"
    static let recentDirectory = "http://192.168.4.1/dir?dir=recent"

    private var responses: [String: Data] = [:]
    private var calls: [String: Int] = [:]
    private var order: [String] = []
    private var stalls: [String: Int] = [:]

    init() {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd"
        let today = formatter.string(from: Date())
        responses = [
            CardAddress.root.absoluteString: Data(Self.rootListing(includeIdentity: true).utf8),
            Self.identity: Data("synthetic-device-a".utf8),
            Self.rootSummary: Data([1, 2]),
            Self.dataLog: Data("<pre><a href='/dir?dir=historical'>20210101</a><a href='/dir?dir=recent'>\(today)</a></pre>".utf8),
            Self.historical: Data(Self.historicalListing().utf8),
            Self.recentDirectory: Data("<pre>2021-1-1 12:00:00 2B <a href='/download?file=latest'>same.edf</a></pre>".utf8),
            Self.oldFile: Data([3, 4]),
            Self.otherFile: Data([5, 6]),
            Self.unknownFile: Data([7, 8]),
            Self.latestFile: Data([9, 10])
        ]
    }

    static func rootListing(includeIdentity: Bool) -> String {
        "<pre>" + (includeIdentity ? "<a href='/download?file=id'>Identification.tgt</a>" : "") +
        "<a href='/download?file=str'>STR.edf</a><a href='/dir?dir=datalog'>DATALOG</a></pre>"
    }

    static func historicalListing(oldStamp: String = "2021-1-1 12:00:00 2B") -> String {
        "<pre>\n\(oldStamp) <a href='/download?file=historical'>same.edf</a>\n" +
        "2021-1-1 12:00:00 1KB <a href='/download?file=other'>other.edf</a>\n" +
        "<a href='/download?file=unknown'>unknown.edf</a></pre>"
    }

    func set(_ url: String, _ data: Data?) { responses[url] = data }
    func stall(_ url: String, attempts: Int) { stalls[url] = attempts }
    func count(_ url: String) -> Int { calls[url, default: 0] }
    func requests() -> [String] { order }
    func get(_ url: URL) async throws -> Data {
        order.append(url.absoluteString)
        calls[url.absoluteString, default: 0] += 1
        if let remaining = stalls[url.absoluteString], remaining > 0 {
            stalls[url.absoluteString] = remaining - 1
            try await Task.sleep(for: .seconds(5))
        }
        guard let data = responses[url.absoluteString] else { throw CardError.invalidListing }
        return data
    }
}

private actor SlowCancellationCardFixture: MeasuringCardTransport {
    private var cancellationObserved = false
    private var bodyReleased = false
    private var releaseBody: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?
    private(set) var attempts = 0

    func get(_ url: URL) async throws -> Data {
        try await get(url, measurement: CardHTTPMeasurementSlot())
    }

    func get(_ url: URL, measurement: CardHTTPMeasurementSlot) async throws -> Data {
        attempts += 1
        measurement.set(.init(firstByte: 0.01, body: nil, reused: false,
                              requestStarted: true, responseStarted: true))
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if bodyReleased { continuation.resume() } else { releaseBody = continuation }
            }
        } onCancel: {
            Task { await self.observeCancellation() }
        }
        return Data([0xAA, 0xBB])
    }

    private func observeCancellation() {
        cancellationObserved = true
        observer?.resume()
        observer = nil
    }

    func observeCancellationForCleanup() { observeCancellation() }

    func waitForCancellation() async {
        if cancellationObserved { return }
        await withCheckedContinuation { observer = $0 }
    }

    func releaseLateBody() {
        bodyReleased = true
        releaseBody?.resume()
        releaseBody = nil
    }
}

private actor TerminalReport {
    private var value = SyncReport()
    func save(_ report: SyncReport) { value = report }
    func read() -> SyncReport { value }
}

private struct ValidatorObservationFixture: MeasuringCardTransport {
    func get(_ url: URL) async throws -> Data { try await get(url, measurement: CardHTTPMeasurementSlot()) }

    func get(_ url: URL, measurement: CardHTTPMeasurementSlot) async throws -> Data {
        let headers: [String: String]
        switch url.query {
        case "file=strong": headers = ["ETag": "\"synthetic-token\"", "Last-Modified": "Mon, 01 Jan 2024 00:00:00 GMT"]
        case "file=weak": headers = ["ETag": "W/\"synthetic-weak\""]
        case "file=invalid": headers = ["ETag": "not-an-entity-tag"]
        default: headers = ["ETag": "\"synthetic-directory\""]
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers) else {
            throw CardError.badResponse
        }
        measurement.setValidatorPresence(CardValidatorPresence(response))
        return url.path == "/dir" ? Data("<pre></pre>".utf8) : Data([1, 2])
    }
}


private actor ConditionalRecordingFixture {
    private let replies: [CardConditionalProbe.Reply]
    private(set) var conditions: [String?] = []

    init(_ replies: [CardConditionalProbe.Reply]) { self.replies = replies }

    func read(_ url: URL, tag: String?, limit: Int) throws -> CardConditionalProbe.Reply {
        // Visit DATALOG only; the fixture’s directory also offers a bigger EDF.
        let markup: String?
        switch url.absoluteString {
        case CardAddress.root.absoluteString:
            markup = "<pre><a href='/download?file=id'>Identification.tgt</a><a href='/dir?dir=log'>DATALOG</a></pre>"
        case "http://192.168.4.1/dir?dir=log":
            markup = "<pre><a href='/dir?dir=night'>20210101</a></pre>"
        case "http://192.168.4.1/dir?dir=night":
            markup = "<pre>2021-1-1 12:00:00 4MB <a href='/download?file=big'>big.edf</a>\n2021-1-1 12:00:00 2B <a href='/download?file=sample'>sample.edf</a></pre>"
        default:
            markup = nil
        }
        if let markup {
            guard tag == nil else { throw CardError.invalidLink }
            return .init(status: 200, tag: nil, body: Data(markup.utf8))
        }
        guard url.query == "file=sample", limit == CardConditionalProbe.recordingLimit,
              conditions.count < replies.count else { throw CardError.badResponse }
        let result = replies[conditions.count]
        conditions.append(tag)
        return result
    }
}

final class SelectedFolderIndexTests: XCTestCase {

    func testDeadlineCancelsAfterResponseStartAndRejectsLateBody() async throws {
        let fixture = SlowCancellationCardFixture()
        let client = EZShareClient(transport: fixture)
        let url = try XCTUnwrap(URL(string: IndexedCardFixture.latestFile))
        let entry = CardEntry(name: "synthetic.edf", url: url, isDirectory: false)
        let cancellation = expectation(description: "Deadline requests transport cancellation")
        let observer = Task {
            await fixture.waitForCancellation()
            guard !Task.isCancelled else { return }
            await fixture.releaseLateBody()
            cancellation.fulfill()
        }
        let attempt = Task {
            try await client.downloadAttempt(entry, deadline: .milliseconds(30), retry: false)
        }
        await fulfillment(of: [cancellation], timeout: 3)
        // Also release on failure to avoid trapping the fixture's checked continuation.
        await fixture.releaseLateBody()
        do {
            _ = try await attempt.value
            XCTFail("A payload returned after the deadline must not reach the caller")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        observer.cancel()
        await fixture.observeCancellationForCleanup()
        _ = await observer.result
        let attempts = await fixture.attempts
        XCTAssertEqual(attempts, 1)
        let summary = await client.diagnostics.summary()
        XCTAssertTrue(summary.contains("0 awaiting response, 1 after response began, 0 unknown"))
    }


    func testCardProbeChecksMatchingAndUnmatchedTagsOnSmallRecordingOnly() async throws {
        let tag = "\"old\""
        let file = Data([1, 2])
        let fixture = ConditionalRecordingFixture([
            .init(status: 200, tag: tag, body: file),
            .init(status: 304, tag: tag, body: Data()),
            .init(status: 200, tag: tag, body: file)
        ])
        let result = try await CardConditionalProbe.run { url, condition, limit in
            try await fixture.read(url, tag: condition, limit: limit)
        }
        XCTAssertEqual(result, .honored)
        let calls = await fixture.conditions
        XCTAssertEqual(calls.count, 3)
        XCTAssertNil(calls[0])
        XCTAssertEqual(calls[1], tag)
        XCTAssertNotNil(calls[2])
        XCTAssertNotEqual(calls[2], tag)
    }

    func testCardProbeNeverPassesWhenConditionIsIgnoredOrSameSizeBytesChange() async throws {
        let tag = "\"old\""
        let original = CardConditionalProbe.Reply(status: 200, tag: tag, body: Data([1, 2]))
        let match = CardConditionalProbe.Reply(status: 304, tag: tag, body: Data())
        let cases: [([CardConditionalProbe.Reply], CardConditionalProbe.Result)] = [
            ([original, original], .ignored),
            ([original, match, .init(status: 200, tag: "\"new\"", body: Data([3, 4]))], .changedSample),
            ([original, match, .init(status: 200, tag: tag, body: Data([3, 4]))], .inconsistent),
            ([original, .init(status: 304, tag: "\"different\"", body: Data())], .inconsistent),
            ([original, .init(status: 304, tag: tag, body: Data([9]))], .inconsistent),
            ([.init(status: 200, tag: nil, body: original.body)], .noStrongTag)
        ]
        for (replies, expected) in cases {
            let fixture = ConditionalRecordingFixture(replies)
            let result = try await CardConditionalProbe.run { url, condition, limit in
                try await fixture.read(url, tag: condition, limit: limit)
            }
            XCTAssertEqual(result, expected)
            let observed = await fixture.conditions.count
            XCTAssertEqual(observed, replies.count)
        }
    }


    func testOrdinaryDownloadsReportValidatorCapabilitiesWithoutValues() async throws {
        let client = EZShareClient(transport: ValidatorObservationFixture())
        _ = try await client.list()
        for kind in ["strong", "weak", "invalid"] {
            let url = try XCTUnwrap(URL(string: "http://192.168.4.1/download?file=\(kind)"))
            _ = try await client.download(.init(name: kind, url: url, isDirectory: false))
        }
        let report = await client.diagnostics.summary()
        XCTAssertTrue(report.contains("Download validators: 3 responses, strong ETag 1, weak ETag 1, Last-Modified present 1, neither 1"))
        XCTAssertFalse(report.contains("synthetic-token"))
        XCTAssertFalse(report.contains("Mon, 01 Jan"))
        await client.diagnostics.reset()
        let reset = await client.diagnostics.summary()
        XCTAssertTrue(reset.contains("Download validators: unavailable"))
    }

    private func withFixture(_ body: (URL, URL, IndexedCardFixture, CardSync) async throws -> Void) async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let destination = base.appendingPathComponent("backup", isDirectory: true)
        let cache = base.appendingPathComponent("private-index", isDirectory: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let fixture = IndexedCardFixture()
        let sync = CardSync(client: EZShareClient(transport: fixture))
        try await body(destination, cache, fixture, sync)
    }

    private let fast = SyncOptions(concurrentDownloads: 1, trustHistoricalMetadata: true)
    private let verify = SyncOptions(concurrentDownloads: 1, forceFullRefresh: true, trustHistoricalMetadata: true)

    func testStallYieldsToUsefulTransfersAndRetriesOnlyUnresolvedFile() async throws {
        try await withFixture { destination, cache, fixture, original in
            _ = try await original.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            let baseline = await fixture.requests().count
            await fixture.stall(IndexedCardFixture.latestFile, attempts: 1)
            await fixture.set(IndexedCardFixture.rootSummary, Data([20, 21]))
            let sync = CardSync(client: EZShareClient(transport: fixture),
                                selectedDeadlines: .init(firstAttempt: .milliseconds(180),
                                                         retryAttempt: .milliseconds(300), retryPass: .seconds(1)))
            let result = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            let subsequent = Array((await fixture.requests()).dropFirst(baseline))
            XCTAssertEqual(result.skipped, 2)
            XCTAssertEqual(result.unresolvedDownloads, 0)
            XCTAssertEqual(result.changed, 1)
            XCTAssertFalse(subsequent.contains(IndexedCardFixture.oldFile))
            XCTAssertFalse(subsequent.contains(IndexedCardFixture.otherFile))
            XCTAssertEqual(subsequent.filter { $0 == IndexedCardFixture.rootSummary }.count, 1)
            let attempts = subsequent.indices.filter { subsequent[$0] == IndexedCardFixture.latestFile }
            XCTAssertEqual(attempts.count, 2)
            let first = try XCTUnwrap(attempts.first)
            let healed = try XCTUnwrap(attempts.last)
            let useful = try XCTUnwrap(subsequent.firstIndex(of: IndexedCardFixture.rootSummary))
            XCTAssertLessThan(first, useful)
            XCTAssertLessThan(useful, healed)
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("STR.edf")), Data([20, 21]))
        }
    }

    func testPersistentStallReportsIncompleteAndKeepsPreviousCopy() async throws {
        try await withFixture { destination, cache, fixture, original in
            _ = try await original.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            let baseline = await fixture.count(IndexedCardFixture.latestFile)
            await fixture.stall(IndexedCardFixture.latestFile, attempts: 5)
            await fixture.set(IndexedCardFixture.latestFile, Data([11, 12]))
            await fixture.set(IndexedCardFixture.rootSummary, Data([20, 21]))
            let sync = CardSync(client: EZShareClient(transport: fixture),
                                selectedDeadlines: .init(firstAttempt: .milliseconds(180),
                                                         retryAttempt: .milliseconds(300), retryPass: .seconds(1)))
            let captured = TerminalReport()
            do {
                _ = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast) {
                    await captured.save($0)
                }
                XCTFail("A pending file must not report a successful sync")
            } catch is SyncFailure {}
            let final = await captured.read()
            let calls = await fixture.count(IndexedCardFixture.latestFile)
            XCTAssertEqual(calls - baseline, 2)
            XCTAssertEqual(final.unresolvedDownloads, 1)
            XCTAssertNil(final.activeFile)
            XCTAssertEqual(final.skipped, 2)
            XCTAssertFalse(final.diagnosticSummary.contains("same.edf"))
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("STR.edf")), Data([20, 21]))
            let oldLiveCopy = try XCTUnwrap(FileManager.default.subpaths(atPath: destination.path)?
                .first { $0.hasSuffix("/same.edf") && !$0.contains("20210101") })
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(oldLiveCopy)), Data([9, 10]))
        }
    }

    func testCancelAfterUsefulTransferDoesNotStartDeferredRetry() async throws {
        try await withFixture { destination, cache, fixture, original in
            _ = try await original.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            let baseline = await fixture.count(IndexedCardFixture.latestFile)
            await fixture.stall(IndexedCardFixture.latestFile, attempts: 1)
            await fixture.set(IndexedCardFixture.rootSummary, Data([20, 21]))
            let sync = CardSync(client: EZShareClient(transport: fixture),
                                selectedDeadlines: .init(firstAttempt: .milliseconds(180),
                                                         retryAttempt: .milliseconds(300), retryPass: .seconds(1)))
            let task = Task {
                try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast) {
                    if $0.inventoryComplete, $0.changed > 0 { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            do {
                _ = try await task.value
                XCTFail("Expected cancellation")
            } catch is CancellationError {}
            let calls = await fixture.count(IndexedCardFixture.latestFile)
            XCTAssertEqual(calls - baseline, 1)
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("STR.edf")), Data([20, 21]))
        }
    }

    func testPrefilledBackupPlansBeforeTransfersAndSeparatesUnverifiedCopies() async throws {
        try await withFixture { destination, cache, fixture, sync in
            let history = destination.appendingPathComponent("DATALOG/20210101", isDirectory: true)
            try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
            let old = history.appendingPathComponent("same.edf")
            let wrongSize = history.appendingPathComponent("other.edf")
            try Data([3, 4]).write(to: old)
            try Data([42]).write(to: wrongSize)
            await fixture.set(IndexedCardFixture.historical, Data("""
                <pre>2021-1-1 12:00:00 2B <a href='/download?file=historical'>same.edf</a>
                2021-1-1 12:00:00 2B <a href='/download?file=other'>other.edf</a>
                <a href='/download?file=unknown'>unknown.edf</a></pre>
                """.utf8))

            let diff = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            XCTAssertTrue(diff.inventoryComplete)
            XCTAssertEqual(diff.deferredHistorical, 1)
            XCTAssertEqual(diff.plannedDownloads, 4)
            XCTAssertEqual(diff.skipped, 0)
            XCTAssertEqual(diff.downloaded, 5)
            XCTAssertEqual(try Data(contentsOf: old), Data([3, 4]))
            XCTAssertEqual(try Data(contentsOf: wrongSize), Data([5, 6]))
            let requests = await fixture.requests()
            XCTAssertFalse(requests.contains(IndexedCardFixture.oldFile))
            let firstBody = try XCTUnwrap(requests.firstIndex(of: IndexedCardFixture.latestFile))
            XCTAssertLessThan(try XCTUnwrap(requests.firstIndex(of: IndexedCardFixture.historical)), firstBody)
            XCTAssertLessThan(try XCTUnwrap(requests.firstIndex(of: IndexedCardFixture.recentDirectory)), firstBody)

            let verification = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: verify)
            XCTAssertEqual(verification.deferredHistorical, 0)
            let verifiedRequests = await fixture.count(IndexedCardFixture.oldFile)
            XCTAssertEqual(verifiedRequests, 1)
            let repeatDiff = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            XCTAssertEqual(repeatDiff.deferredHistorical, 0)
            XCTAssertEqual(repeatDiff.skipped, 2)
        }
    }

    func testNewerNightFinishesBeforeOlderNightStartsInBothModes() async throws {
        for options in [fast, verify] {
            try await withFixture { destination, cache, fixture, sync in
                // Reverse discovery order. File stamps also do not tell us
                // which recording date takes priority.
                let today = DateFormatter()
                today.calendar = Calendar(identifier: .gregorian)
                today.locale = Locale(identifier: "en_US_POSIX")
                today.timeZone = TimeZone(secondsFromGMT: 0)
                today.dateFormat = "yyyyMMdd"
                let newest = today.string(from: Date())
                await fixture.set(IndexedCardFixture.dataLog, Data("""
                    <pre><a href='/dir?dir=recent'>\(newest)</a><a href='/dir?dir=historical'>20210101</a></pre>
                    """.utf8))
                _ = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: options)
                let requests = await fixture.requests()
                let recent = try XCTUnwrap(requests.firstIndex(of: IndexedCardFixture.latestFile))
                let historical = try XCTUnwrap(requests.firstIndex(of: IndexedCardFixture.oldFile))
                XCTAssertLessThan(try XCTUnwrap(requests.firstIndex(of: IndexedCardFixture.historical)), recent)
                XCTAssertLessThan(recent, historical)
                XCTAssertLessThan(historical, try XCTUnwrap(requests.firstIndex(of: IndexedCardFixture.rootSummary)))
            }
        }
    }

    func testRepeatSyncMakesNoHistoricalDownloadRequestsAndVerifiesMutableFiles() async throws {
        try await withFixture { destination, cache, fixture, sync in
            let initial = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            XCTAssertEqual(initial.changed, 6)
            XCTAssertEqual(initial.skipped, 0)
            let repeatReport = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            XCTAssertEqual(repeatReport.skipped, 2)
            XCTAssertEqual(repeatReport.historicalCandidates, 2)
            XCTAssertEqual(repeatReport.downloaded, 4)
            XCTAssertEqual(repeatReport.unchanged, 6)
            let oldCalls = await fixture.count(IndexedCardFixture.oldFile)
            let otherCalls = await fixture.count(IndexedCardFixture.otherFile)
            let rootCalls = await fixture.count(IndexedCardFixture.rootSummary)
            let unknownCalls = await fixture.count(IndexedCardFixture.unknownFile)
            let recentCalls = await fixture.count(IndexedCardFixture.latestFile)
            XCTAssertEqual(oldCalls, 1)
            XCTAssertEqual(otherCalls, 1)
            XCTAssertEqual(rootCalls, 2)
            XCTAssertEqual(unknownCalls, 2)
            XCTAssertEqual(recentCalls, 2)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path).count, 1)
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: destination.path)),
                           Set(["Identification.tgt", "STR.edf", "DATALOG"]))
            XCTAssertFalse(repeatReport.diagnosticSummary.contains("same.edf"))
            XCTAssertFalse(repeatReport.diagnosticSummary.contains("synthetic-device-a"))
        }
    }

    func testLargeProviderIdentityDriftDoesNotRedownloadArchiveAfterRelaunch() async throws {
        try await withFixture { destination, cache, fixture, sync in
            let count = 36
            let names = (0..<count).map { "old-\($0).edf" }
            func entry(_ n: Int, day: Int = 1) -> String {
                "2021-1-\(day) 12:00:00 2B <a href='/download?file=archive-\(n)'>\(names[n])</a>"
            }
            func listing(changed: Bool) -> Data {
                Data(("<pre>" + (0..<count).map { entry($0, day: changed && $0 == 0 ? 2 : 1) }
                    .joined(separator: "\n") + "</pre>").utf8)
            }
            for n in 0..<count {
                await fixture.set("http://192.168.4.1/download?file=archive-\(n)", Data([3, 4]))
            }
            await fixture.set(IndexedCardFixture.historical, listing(changed: false))
            let initial = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            XCTAssertEqual(initial.changed, count + 3)
            let history = destination.appendingPathComponent("DATALOG/20210101", isDirectory: true)
            for name in names {
                let file = history.appendingPathComponent(name)
                let stamp = try XCTUnwrap(LocalFileFingerprint.read(file)?.modified)
                // Same bytes and mtime, different inode. Do not pretend the replacement is verified.
                try Data([3, 4]).write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
            }

            await fixture.set(IndexedCardFixture.historical, listing(changed: true))
            await fixture.set("http://192.168.4.1/download?file=archive-0", Data([5, 6]))
            try FileManager.default.removeItem(at: history.appendingPathComponent(names[1]))
            let baseline = await fixture.requests().count
            let relaunched = CardSync(client: EZShareClient(transport: fixture))
            let report = try await relaunched.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            let requests = Array((await fixture.requests()).dropFirst(baseline))
            XCTAssertEqual(report.indexLoadStatus, "loaded")
            XCTAssertEqual(report.sourceBindingStatus, "matched")
            XCTAssertEqual(report.remoteMetadataChanged, 1)
            XCTAssertEqual(report.localFileUnavailable, 1)
            XCTAssertEqual(report.archiveRechecksDeferred, count - 2)
            XCTAssertEqual(report.deferredHistorical, count - 2)
            XCTAssertEqual(report.skipped, 0)
            XCTAssertEqual(requests.filter { $0.contains("file=archive-") }.count, 2)
            XCTAssertLessThan(try XCTUnwrap(requests.firstIndex(of: IndexedCardFixture.latestFile)),
                              try XCTUnwrap(requests.firstIndex { $0.contains("file=archive-") }))
            XCTAssertEqual(try Data(contentsOf: history.appendingPathComponent(names[0])), Data([5, 6]))
            XCTAssertEqual(try Data(contentsOf: history.appendingPathComponent(names[1])), Data([3, 4]))
            XCTAssertFalse(report.diagnosticSummary.contains("archive-"))
        }
    }

    func testChangesAndLocalMutationTriggerDownloadsWithoutTouchingOtherFiles() async throws {
        try await withFixture { destination, cache, fixture, sync in
            _ = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            await fixture.set(IndexedCardFixture.historical,
                              Data(IndexedCardFixture.historicalListing(oldStamp: "2021-1-2 12:00:00 2B").utf8))
            await fixture.set(IndexedCardFixture.oldFile, Data([20, 21]))
            let localOther = destination.appendingPathComponent("DATALOG/20210101/other.edf")
            try Data([42]).write(to: localOther, options: .atomic)
            let report = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            XCTAssertEqual(report.skipped, 0)
            XCTAssertEqual(report.changed, 2)
            XCTAssertEqual(try Data(contentsOf: localOther), Data([5, 6]))
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("DATALOG/20210101/same.edf")), Data([20, 21]))
            try FileManager.default.removeItem(at: localOther)
            let repair = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            XCTAssertEqual(repair.changed, 1)
            XCTAssertEqual(repair.skipped, 1)
            XCTAssertEqual(try Data(contentsOf: localOther), Data([5, 6]))
        }
    }

    func testDifferentOrMissingSourceIdentityInvalidatesSkip() async throws {
        try await withFixture { destination, cache, fixture, sync in
            _ = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            await fixture.set(IndexedCardFixture.identity, Data("synthetic-device-b".utf8))
            await fixture.set(IndexedCardFixture.oldFile, Data([33, 44]))
            let switched = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            XCTAssertEqual(switched.skipped, 0)
            XCTAssertEqual(switched.sourceBindingStatus, "changed")
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("DATALOG/20210101/same.edf")), Data([33, 44]))
            await fixture.set(CardAddress.root.absoluteString, Data(IndexedCardFixture.rootListing(includeIdentity: false).utf8))
            let missing = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            XCTAssertEqual(missing.skipped, 0)
            XCTAssertTrue(missing.historicalIndexStatus.contains("Identification unavailable"))
        }
    }

    func testVerificationDetectsSameMetadataChangeAndDisablesFastPolicyForSource() async throws {
        try await withFixture { destination, cache, fixture, sync in
            _ = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache)
            // Simulate rounded size/timestamp staying identical while bytes change.
            await fixture.set(IndexedCardFixture.oldFile, Data([55, 66]))
            let audited = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: verify)
            XCTAssertEqual(audited.skipped, 0)
            XCTAssertEqual(audited.metadataConflicts, 1)
            XCTAssertEqual(audited.changed, 1)
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("DATALOG/20210101/same.edf")), Data([55, 66]))
            let quarantined = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            XCTAssertEqual(quarantined.skipped, 0)
            XCTAssertTrue(quarantined.historicalIndexStatus.contains("Metadata conflict"))
        }
    }

    func testCorruptCacheAndDifferentDestinationAreSafeMisses() async throws {
        try await withFixture { destination, cache, _, sync in
            _ = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            let indexURL = try SelectedFolderIndex.location(for: destination, in: cache)
            try Data("not-json".utf8).write(to: indexURL)
            let rebuilt = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            XCTAssertEqual(rebuilt.skipped, 0)
            XCTAssertEqual(rebuilt.indexLoadStatus, "invalid")
            let second = destination.deletingLastPathComponent().appendingPathComponent("second-backup")
            try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
            let newDestination = try await sync.sync(toSelectedFolder: second, indexDirectory: cache, options: fast)
            XCTAssertEqual(newDestination.skipped, 0)
            XCTAssertEqual(newDestination.changed, 6)
        }
    }

    func testMissingMetadataAndExactSizeMismatchCannotAuthorizeSkip() async throws {
        try await withFixture { destination, cache, fixture, sync in
            await fixture.set(IndexedCardFixture.historical,
                              Data(IndexedCardFixture.historicalListing(oldStamp: "2021-1-1 12:00:00 9B").utf8))
            _ = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            let repeatReport = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            XCTAssertEqual(repeatReport.skipped, 1)
            let calls = await fixture.count(IndexedCardFixture.oldFile)
            XCTAssertEqual(calls, 2)
        }
    }

    func testInterruptedSyncCheckpointsCompletedEntries() async throws {
        try await withFixture { destination, cache, fixture, sync in
            await fixture.set(IndexedCardFixture.unknownFile, nil)
            do {
                _ = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
                XCTFail("Expected failed transfer")
            } catch is SyncFailure {}
            await fixture.set(IndexedCardFixture.unknownFile, Data([7, 8]))
            let resumed = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            XCTAssertEqual(resumed.skipped, 2)
            let calls = await fixture.count(IndexedCardFixture.oldFile)
            XCTAssertEqual(calls, 1)
        }
    }

    func testIndexWriteFailureFallsBackToByteComparison() async throws {
        try await withFixture { destination, cache, _, sync in
            try Data([1]).write(to: cache)
            let report = try await sync.sync(toSelectedFolder: destination, indexDirectory: cache, options: fast)
            XCTAssertEqual(report.indexFailures, 1)
            XCTAssertEqual(report.skipped, 0)
            XCTAssertEqual(report.changed, 6)
        }
    }

    func testHistoricalEligibilityRequiresOldDatedEDFOrCRC() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let stamp = CardStamp(signature: "synthetic|2B", modifiedAt: now.addingTimeInterval(-10 * 86400))
        XCTAssertTrue(SelectedFolderIndex.historical("DATALOG/20210101/test.edf", stamp: stamp, now: now))
        XCTAssertTrue(SelectedFolderIndex.historical("DATALOG/20210101/test.crc", stamp: stamp, now: now))
        XCTAssertFalse(SelectedFolderIndex.historical("SETTINGS/20210101/test.edf", stamp: stamp, now: now))
        XCTAssertFalse(SelectedFolderIndex.historical("DATALOG/20210230/test.edf", stamp: stamp, now: now))
        XCTAssertFalse(SelectedFolderIndex.historical("DATALOG/20231114/test.edf", stamp: stamp, now: now))
        XCTAssertFalse(SelectedFolderIndex.historical("DATALOG/20210101/test.txt", stamp: stamp, now: now))
        let current = CardStamp(signature: "synthetic|2B", modifiedAt: now)
        XCTAssertFalse(SelectedFolderIndex.historical("DATALOG/20210101/test.edf", stamp: current, now: now))
    }
}
