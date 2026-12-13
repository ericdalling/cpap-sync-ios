import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum CardError: Error, LocalizedError {
    case invalidLink, invalidListing, badResponse, limitExceeded, unsafePath, unsupportedContent, httpStatus(Int)
    public var errorDescription: String? {
        switch self {
        case .invalidLink: return "Card returned an unsupported or unsafe link."
        case .invalidListing: return "Card did not return a recognizable directory listing."
        case .badResponse: return "Card HTTP request failed. Check Wi-Fi and local network permission."
        case .httpStatus(let status): return "Card returned HTTP \(status)."
        case .limitExceeded: return "Safety limit reached; sync stopped."
        case .unsafePath: return "Unsafe local path; sync stopped."
        case .unsupportedContent: return "Card returned HTML instead of a file."
        }
    }
}

public struct CardStamp: Equatable, Sendable {
    public let signature: String
    public let modifiedAt: Date
    public init(signature: String, modifiedAt: Date) {
        self.signature = signature
        self.modifiedAt = modifiedAt
    }
}

public struct CardEntry: Equatable, Sendable {
    public let name: String
    public let url: URL
    public let isDirectory: Bool
    public let stamp: CardStamp?
    public init(name: String, url: URL, isDirectory: Bool, stamp: CardStamp? = nil) {
        self.name = name
        self.url = url
        self.isDirectory = isDirectory
        self.stamp = stamp
    }
}

public protocol CardTransport: Sendable {
    func get(_ url: URL) async throws -> Data
}

public struct CardAddress: Sendable {
    public static let host = "192.168.4.1"
    public static let root = URL(string: "http://192.168.4.1/dir?dir=A:")!
    public static func valid(_ url: URL, directory: Bool? = nil) -> Bool {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: true),
              c.scheme == "http", c.host == host, c.port == nil || c.port == 80,
              c.user == nil, c.password == nil, c.fragment == nil,
              let query = c.query, !query.isEmpty else { return false }
        if let directory { return c.path == (directory ? "/dir" : "/download") }
        return c.path == "/dir" || c.path == "/download"
    }
    public static func safeName(_ s: String) -> Bool {
        !s.isEmpty && s != "." && s != ".." && !s.contains("/") &&
        !s.contains("\\") && !s.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }
}

// Per-attempt observations contain scalars only; never retain URLs or raw task metrics.
struct CardHTTPMeasurement: Sendable {
    let firstByte: Double?
    let body: Double?
    let reused: Bool
    let requestStarted: Bool
    let responseStarted: Bool
}

// Capability observation only: no value is kept and no header authorizes a skip.
struct CardValidatorPresence: Sendable {
    enum Tag: Sendable, Equatable { case strong, weak, none }
    let tag: Tag
    let hasLastModified: Bool

    init(_ response: HTTPURLResponse) {
        let raw = response.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let weak = raw.hasPrefix("W/")
        let opaque = weak ? raw.dropFirst(2) : raw[...]
        let quoted = opaque.count >= 2 && opaque.first == "\"" && opaque.last == "\""
            && !opaque.dropFirst().dropLast().contains("\"")
        tag = quoted ? (weak ? .weak : .strong) : .none
        let modified = response.value(forHTTPHeaderField: "Last-Modified") ?? ""
        hasLastModified = !modified.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

final class CardHTTPMeasurementSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var value: CardHTTPMeasurement?
    private var validatorPresence: CardValidatorPresence?

    func set(_ measurement: CardHTTPMeasurement) {
        lock.lock()
        defer { lock.unlock() }
        value = measurement
    }

    func setValidatorPresence(_ presence: CardValidatorPresence) {
        lock.lock()
        defer { lock.unlock() }
        validatorPresence = presence
    }

    func readValidatorPresence() -> CardValidatorPresence? {
        lock.lock()
        defer { lock.unlock() }
        return validatorPresence
    }

    func read() -> CardHTTPMeasurement? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

protocol MeasuringCardTransport: CardTransport {
    func get(_ url: URL, measurement: CardHTTPMeasurementSlot) async throws -> Data
}

private final class CardTaskDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let measurement: CardHTTPMeasurementSlot?
    init(measurement: CardHTTPMeasurementSlot? = nil) { self.measurement = measurement }

    #if canImport(Darwin)
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let measurement, metrics.transactionMetrics.count == 1,
              let transaction = metrics.transactionMetrics.first,
              transaction.resourceFetchType == .networkLoad else { return }
        func interval(_ start: Date?, _ end: Date?) -> Double? {
            guard let start, let end else { return nil }
            let seconds = end.timeIntervalSince(start)
            return seconds.isFinite && seconds >= 0 ? seconds : nil
        }
        measurement.set(CardHTTPMeasurement(
            firstByte: interval(transaction.requestStartDate, transaction.responseStartDate),
            body: interval(transaction.responseStartDate, transaction.responseEndDate),
            reused: transaction.isReusedConnection,
            requestStarted: transaction.requestStartDate != nil,
            responseStarted: transaction.responseStartDate != nil
        ))
    }
    #endif

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class LocalCardTransport: CardTransport, @unchecked Sendable {
    private let session: URLSession
    public init(maxConnections: Int = 4) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.httpMaximumConnectionsPerHost = min(8, max(1, maxConnections))
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.allowsCellularAccess = false
        session = URLSession(configuration: configuration, delegate: CardTaskDelegate(), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }
    public func get(_ url: URL) async throws -> Data {
        try await get(url, measurement: CardHTTPMeasurementSlot())
    }

    func get(_ url: URL, measurement: CardHTTPMeasurementSlot) async throws -> Data {
        guard CardAddress.valid(url) else { throw CardError.invalidLink }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let (data, response) = try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            let request = request
            group.addTask {
                #if canImport(Darwin)
                return try await self.session.data(for: request, delegate: CardTaskDelegate(measurement: measurement))
                #else
                return try await self.session.data(for: request)
                #endif
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 30_000_000_000)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CardError.badResponse }
            return result
        }
        guard let http = response as? HTTPURLResponse,
              http.url == url else { throw CardError.badResponse }
        guard http.statusCode == 200 else { throw CardError.httpStatus(http.statusCode) }
        if url.path == "/download",
           http.mimeType?.lowercased() == "text/html" { throw CardError.unsupportedContent }
        if url.path == "/download" {
            measurement.setValidatorPresence(CardValidatorPresence(http))
        }
        return data
    }
}

extension LocalCardTransport: MeasuringCardTransport {}


/// Diagnostic only. Samples one small recording, without writing or changing sync policy.
public enum CardConditionalProbe {
    public enum Result: String, Sendable {
        case honored = "Conditional check: matching tag returned 304 with no file body; a different tag returned the original bytes. Observed on one recording. Sync behavior is unchanged."
        case ignored = "Conditional check: the card sent the file even with a matching tag."
        case changedSample = "Conditional check: the sample changed during the check. No conclusion."
        case inconsistent = "Conditional check: the card returned inconsistent statuses or tags. Do not use them to skip files."
        case noStrongTag = "Conditional check: the sample had no usable strong tag."
        case noSample = "Conditional check: no small, older EDF recording found in the sampled folders."
    }

    struct Reply: Sendable {
        let status: Int
        let tag: String?
        let body: Data
    }

    static let recordingLimit = 128 * 1024
    private static let listingLimit = 96 * 1024
    typealias Read = @Sendable (URL, String?, Int) async throws -> Reply

    public static func run() async throws -> Result {
        #if canImport(Darwin)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 6
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.allowsCellularAccess = false
        let session = URLSession(configuration: configuration, delegate: CardTaskDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        return try await run { url, tag, limit in
            try Task.checkCancellation()
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw URLError(.timedOut) }
            guard CardAddress.valid(url), tag == nil || CardAddress.valid(url, directory: false)
            else { throw CardError.invalidLink }
            let components = remaining.components
            var request = URLRequest(url: url,
                                     timeoutInterval: min(5, Double(components.seconds) + Double(components.attoseconds) / 1e18))
            request.httpMethod = "GET"
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            request.setValue(tag, forHTTPHeaderField: "If-None-Match")
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.url == url else { throw CardError.badResponse }
            guard http.statusCode == 200 || (tag != nil && http.statusCode == 304)
            else { throw CardError.httpStatus(http.statusCode) }
            if http.statusCode == 200 {
                if url.path == "/download", http.mimeType?.lowercased() == "text/html" {
                    throw CardError.unsupportedContent
                }
                guard http.expectedContentLength <= Int64(limit) else { throw CardError.limitExceeded }
            }
            var body = Data()
            for try await byte in bytes {
                guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                guard body.count < (http.statusCode == 304 ? 1 : limit) else { throw CardError.limitExceeded }
                body.append(byte)
            }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            let strongTag = CardValidatorPresence(http).tag == .strong
                ? http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            return Reply(status: http.statusCode, tag: strongTag, body: body)
        }
        #else
        return .inconsistent
        #endif
    }

    static func run(read: Read) async throws -> Result {
        func list(_ url: URL) async throws -> [CardEntry] {
            try Task.checkCancellation()
            let reply = try await read(url, nil, listingLimit)
            guard reply.status == 200, reply.body.count <= listingLimit,
                  let html = String(data: reply.body, encoding: .utf8) ?? String(data: reply.body, encoding: .isoLatin1)
            else { throw CardError.invalidListing }
            return try DirectoryParser.parse(html, relativeTo: url)
        }

        guard let log = try await list(CardAddress.root).first(where: { $0.isDirectory && $0.name.uppercased() == "DATALOG" })
        else { return .noSample }
        let nights = try await list(log.url).filter { entry in
            entry.isDirectory && (SelectedFolderIndex.recordingDay("DATALOG/" + entry.name + "/sample.edf")
                .map { $0.addingTimeInterval(24 * 60 * 60) <= Date().addingTimeInterval(-48 * 60 * 60) } ?? false)
        }.sorted { $0.name > $1.name }
        for night in nights.prefix(2) {
            guard let sample = try await list(night.url).filter({ entry in
                !entry.isDirectory && entry.name.lowercased().hasSuffix(".edf")
                    && entry.stamp.map { SelectedFolderIndex.historical("DATALOG/" + night.name + "/" + entry.name, stamp: $0) } == true
            }).compactMap({ entry -> (CardEntry, Int)? in
                guard let token = entry.stamp?.signature.split(separator: "|").last else { return nil }
                if token.hasSuffix("KB"), let size = Double(token.dropLast(2)), size > 0, size < 100 {
                    return (entry, Int(size * 1024))
                }
                guard token.hasSuffix("B"), let size = Int(token.dropLast()), size > 0, size <= recordingLimit else { return nil }
                return (entry, size)
            }).min(by: { $0.1 < $1.1 })?.0 else { continue }
            return try await compare(sample.url, read: read)
        }
        return .noSample
    }

    static func compare(_ url: URL, read: Read) async throws -> Result {
        guard CardAddress.valid(url, directory: false) else { throw CardError.invalidLink }
        try Task.checkCancellation()
        let baseline = try await read(url, nil, recordingLimit)
        guard baseline.status == 200, !baseline.body.isEmpty, baseline.body.count <= recordingLimit
        else { return .inconsistent }
        guard let tag = baseline.tag else { return .noStrongTag }
        try Task.checkCancellation()
        let matched = try await read(url, tag, recordingLimit)
        if matched.status == 200 {
            guard matched.body == baseline.body else { return matched.tag == tag ? .inconsistent : .changedSample }
            return .ignored
        }
        guard matched.status == 304, matched.body.isEmpty, matched.tag == nil || matched.tag == tag
        else { return .inconsistent }

        try Task.checkCancellation()
        let different = try await read(url, "\"cpap-probe-\(UUID().uuidString)\"", recordingLimit)
        guard different.status == 200 else { return .inconsistent }
        guard different.body == baseline.body else { return different.tag == tag ? .inconsistent : .changedSample }
        return different.tag == tag ? .honored : .inconsistent
    }
}

public enum DirectoryParser {
    private static func matches(_ pattern: String, in text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
            (0..<match.numberOfRanges).map { i in
                let range = match.range(at: i)
                return range.location == NSNotFound ? "" : ns.substring(with: range)
            }
        }
    }
    private static func decode(_ text: String) -> String {
        var result = text.replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
        for match in matches("&#(x[0-9A-Fa-f]+|[0-9]+);", in: result) {
            let token = match[1]
            let number = token.hasPrefix("x") ? UInt32(token.dropFirst(), radix: 16) : UInt32(token)
            if let number, let scalar = UnicodeScalar(number) {
                result = result.replacingOccurrences(of: match[0], with: String(scalar))
            }
        }
        return result.replacingOccurrences(of: "&amp;", with: "&")
    }
    // Read optional firmware timestamp and rounded size before a file link.
    // Unparseable or absent metadata always results in a download, never a skip.
    private static func stamp(in prefix: String) -> CardStamp? {
        let pattern = #"(?m)(\d{4})-\s*(\d{1,2})-\s*(\d{1,2})\s+(\d{1,2}):\s*(\d{1,2}):\s*(\d{1,2})\s+(\d+(?:\.\d+)?(?:KB|MB|GB|B)?)\s*$"#
        guard let groups = matches(pattern, in: prefix).last, groups.count == 8 else { return nil }
        let parts = groups[1...6].compactMap { Int($0) }
        guard parts.count == 6 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let fields = DateComponents(timeZone: calendar.timeZone, year: parts[0],
                                    month: parts[1], day: parts[2], hour: parts[3],
                                    minute: parts[4], second: parts[5])
        guard let date = calendar.date(from: fields) else { return nil }
        let result = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard result.year == parts[0], result.month == parts[1], result.day == parts[2],
              result.hour == parts[3], result.minute == parts[4], result.second == parts[5] else { return nil }
        return CardStamp(signature: parts.map(String.init).joined(separator: "-") + "|" + groups[7].uppercased(),
                         modifiedAt: date)
    }
    public static func parse(_ html: String, relativeTo directory: URL) throws -> [CardEntry] {
        guard CardAddress.valid(directory, directory: true), html.utf8.count <= 8_000_000 else {
            throw CardError.invalidListing
        }
        let blocks = matches("(?is)<pre\\b[^>]*>(.*?)</pre\\s*>", in: html)
        guard blocks.count == 1 else { throw CardError.invalidListing }
        let anchors = matches("(?is)<a\\b[^>]*\\bhref\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))[^>]*>(.*?)</a\\s*>", in: blocks[0][1])
        var entries: [CardEntry] = []
        var names = Set<String>()
        let listing = blocks[0][1] as NSString
        var cursor = 0
        for a in anchors {
            let range = listing.range(of: a[0], range: NSRange(location: cursor, length: listing.length - cursor))
            guard range.location != NSNotFound else { throw CardError.invalidListing }
            let prefix = listing.substring(with: NSRange(location: cursor, length: range.location - cursor))
            cursor = NSMaxRange(range)
            let name = decode(a[4].replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)).trimmingCharacters(in: .whitespacesAndNewlines)
            if name == "." || name == ".." || name == "[..]" || name.lowercased() == "parent directory" { continue }
            let href = decode([a[1], a[2], a[3]].first(where: { !$0.isEmpty }) ?? "")
            guard let url = URL(string: href, relativeTo: directory)?.absoluteURL,
                  CardAddress.valid(url), CardAddress.safeName(name) else { throw CardError.invalidLink }
            guard names.insert(name.precomposedStringWithCanonicalMapping.lowercased()).inserted else { throw CardError.invalidListing }
            entries.append(CardEntry(name: name, url: url, isDirectory: url.path == "/dir",
                                     stamp: url.path == "/dir" ? nil : stamp(in: prefix)))
        }
        // Do not interpret a malformed link-bearing response as an empty directory.
        let openingCount = matches("(?is)<a\\b", in: blocks[0][1]).count
        guard openingCount == anchors.count else { throw CardError.invalidListing }
        return entries
    }
}

public actor NetworkDiagnostics {
    private var durations: [Double] = []
    private var transfers: [(Double, Int)] = []
    private var retries = 0
    private var timeouts = 0
    private var failures = 0
    private var backoff = 0.0
    private var firstBytes: [Double] = []
    private var bodies: [Double] = []
    private var connections = 0
    private var reused = 0
    private var beforeResponseTimeouts = 0
    private var afterResponseTimeouts = 0
    private var validatorSamples = 0
    private var strongTags = 0
    private var weakTags = 0
    private var lastModifiedHeaders = 0
    private var noValidator = 0
    public init() {}
    public func reset() {
        durations = []; transfers = []; retries = 0; timeouts = 0; failures = 0; backoff = 0
        firstBytes = []; bodies = []; connections = 0; reused = 0
        beforeResponseTimeouts = 0; afterResponseTimeouts = 0
        validatorSamples = 0; strongTags = 0; weakTags = 0; lastModifiedHeaders = 0; noValidator = 0
    }
    public func record(seconds: Double, bytes: Int, failed: Bool, timeout: Bool = false, download: Bool = true) {
        recordAttempt(seconds: seconds, bytes: bytes, failed: failed, timeout: timeout,
                      download: download, measurement: nil)
    }
    func recordAttempt(seconds: Double, bytes: Int, failed: Bool, timeout: Bool, download: Bool,
                       measurement: CardHTTPMeasurement?) {
        durations.append(seconds)
        if failed { failures += 1 }
        if timeout { timeouts += 1 }
        let now = ProcessInfo.processInfo.systemUptime
        transfers.removeAll { now - $0.0 > 300 }
        if download && !failed { transfers.append((now, bytes)) }
        recordMeasurement(measurement, completed: !failed, timeout: timeout)
    }
    private func recordMeasurement(_ measurement: CardHTTPMeasurement?, completed: Bool, timeout: Bool) {
        guard let measurement else { return }
        if let firstByte = measurement.firstByte { firstBytes.append(firstByte) }
        if completed, let body = measurement.body { bodies.append(body) }
        if measurement.requestStarted {
            connections += 1
            if measurement.reused { reused += 1 }
        }
        if timeout && measurement.responseStarted { afterResponseTimeouts += 1 }
        else if timeout && measurement.requestStarted { beforeResponseTimeouts += 1 }
    }
    func recordValidatorPresence(_ presence: CardValidatorPresence) {
        validatorSamples += 1
        if presence.tag == .strong { strongTags += 1 }
        if presence.tag == .weak { weakTags += 1 }
        if presence.hasLastModified { lastModifiedHeaders += 1 }
        if presence.tag == .none && !presence.hasLastModified { noValidator += 1 }
    }

    public func retry(seconds: Double) { retries += 1; backoff += seconds }
    public func summary() -> String {
        let sorted = durations.sorted()
        let mean = sorted.isEmpty ? 0 : sorted.reduce(0,+) / Double(sorted.count)
        let p95 = sorted.isEmpty ? 0 : sorted[max(0, Int(ceil(Double(sorted.count)*0.95))-1)]
        let now = ProcessInfo.processInfo.systemUptime
        func rate(_ window: Double) -> Double {
            Double(transfers.filter { now - $0.0 <= window }.reduce(0) { $0 + $1.1 }) / window / 1000
        }
        func timing(_ label: String, _ samples: [Double]) -> String {
            guard !samples.isEmpty else { return label + ": unavailable" }
            let sorted = samples.sorted()
            let index = max(0, Int(ceil(Double(sorted.count) * 0.95)) - 1)
            return String(format: "%@: P95 %.3fs (%d samples)", label, sorted[index], sorted.count)
        }
        let reuse = connections == 0 ? "Connection reuse: unavailable" : "Connection reuse: \(reused)/\(connections) observed requests"
        let timeoutPhases = "Timeout phases: \(beforeResponseTimeouts) awaiting response, \(afterResponseTimeouts) after response began, \(timeouts - beforeResponseTimeouts - afterResponseTimeouts) unknown"
        let validators = validatorSamples == 0 ? "Download validators: unavailable"
            : "Download validators: \(validatorSamples) responses, strong ETag \(strongTags), weak ETag \(weakTags), Last-Modified present \(lastModifiedHeaders), neither \(noValidator)"
        return String(format: "HTTP attempts: %d, failed: %d, timeouts: %d, retries: %d\nMean: %.3fs, P95: %.3fs, max: %.3fs\nScheduled backoff: %.3fs\nCompleted download bytes/window: %.2f KB/s (60s), %.2f KB/s (300s)", sorted.count, failures, timeouts, retries, mean, p95, sorted.last ?? 0, backoff, rate(60), rate(300))
            + "\n" + [validators, timing("TTFB (request start to first byte)", firstBytes),
                        timing("Response transfer (completed)", bodies), reuse, timeoutPhases].joined(separator: "\n")
    }
}

public struct EZShareClient: Sendable {
    public let diagnostics = NetworkDiagnostics()
    private let transport: any CardTransport
    public init(transport: any CardTransport = LocalCardTransport()) { self.transport = transport }
    static func isRetryable(_ error: Error) -> Bool {
        if let network = error as? URLError {
            return [.timedOut, .networkConnectionLost, .cannotConnectToHost,
                    .notConnectedToInternet].contains(network.code)
        }
        if case CardError.httpStatus(let status) = error {
            return status == 429 || (500...599).contains(status)
        }
        return false
    }

    private func fetch(_ url: URL, measurement: CardHTTPMeasurementSlot) async throws -> Data {
        if let measurable = transport as? any MeasuringCardTransport {
            return try await measurable.get(url, measurement: measurement)
        }
        return try await transport.get(url)
    }

    private func request(_ url: URL, attempts: Int = 3, deadline: Duration? = nil,
                         deferredRetry: Bool = false) async throws -> Data {
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            let began = ProcessInfo.processInfo.systemUptime
            let measurement = CardHTTPMeasurementSlot()
            do {
                if deferredRetry { await diagnostics.retry(seconds: 0) }
                let data: Data
                if let deadline {
                    // Absolute per-attempt cap, even when slowly arriving bytes keep
                    // URLSession's inactivity timeout from firing. The losing task
                    // is canceled before this attempt releases its worker.
                    let expires = ContinuousClock.now.advanced(by: deadline)
                    data = try await withThrowingTaskGroup(of: Data.self) { group in
                        group.addTask { try await fetch(url, measurement: measurement) }
                        group.addTask {
                            try await ContinuousClock().sleep(until: expires)
                            throw URLError(.timedOut)
                        }
                        defer { group.cancelAll() }
                        guard let first = try await group.next() else { throw CardError.badResponse }
                        guard ContinuousClock.now < expires else { throw URLError(.timedOut) }
                        return first
                    }
                } else {
                    data = try await fetch(url, measurement: measurement)
                }
                await diagnostics.recordAttempt(seconds: ProcessInfo.processInfo.systemUptime - began,
                                                bytes: data.count, failed: false, timeout: false,
                                                download: url.path == "/download", measurement: measurement.read())
                if url.path == "/download", let presence = measurement.readValidatorPresence() {
                    await diagnostics.recordValidatorPresence(presence)
                }
                return data
            } catch {
                let timeout = (error as? URLError)?.code == .timedOut
                await diagnostics.recordAttempt(seconds: ProcessInfo.processInfo.systemUptime - began,
                                                bytes: 0, failed: true, timeout: timeout,
                                                download: url.path == "/download", measurement: measurement.read())
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                guard Self.isRetryable(error) && attempt + 1 < attempts else { throw error }
                await diagnostics.retry(seconds: Double(250 * (1 << attempt)) / 1000)
                try await Task.sleep(nanoseconds: UInt64(250 * (1 << attempt)) * 1_000_000)
            }
        }
        throw CardError.badResponse
    }
    public func list(_ directory: URL = CardAddress.root) async throws -> [CardEntry] {
        guard CardAddress.valid(directory, directory: true) else { throw CardError.invalidLink }
        let data = try await request(directory)
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw CardError.invalidListing
        }
        return try DirectoryParser.parse(text, relativeTo: directory)
    }
    func downloadAttempt(_ entry: CardEntry, deadline: Duration, retry: Bool) async throws -> Data {
        guard !entry.isDirectory, CardAddress.valid(entry.url, directory: false) else { throw CardError.invalidLink }
        return try await request(entry.url, attempts: 1, deadline: deadline, deferredRetry: retry)
    }

    public func download(_ entry: CardEntry) async throws -> Data {
        guard !entry.isDirectory, CardAddress.valid(entry.url, directory: false) else { throw CardError.invalidLink }
        return try await request(entry.url)
    }
}
