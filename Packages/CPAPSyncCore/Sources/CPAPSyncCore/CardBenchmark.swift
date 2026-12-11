import Foundation

/// One read-only comparison pass. Failed files contribute to the failure count
/// instead of aborting the batch or suppressing later concurrency modes.
public enum CardBenchmark {
    public struct Pass: Sendable, Equatable {
        public var completed = 0
        public var failed = 0
        public var bytes = 0
    }

    public static func run(samples: [CardEntry], concurrentDownloads: Int,
                           client: EZShareClient) async throws -> Pass {
        let width = min(8, max(1, concurrentDownloads))
        var result = Pass()
        for offset in stride(from: 0, to: samples.count, by: width) {
            try Task.checkCancellation()
            let batch = samples[offset..<min(offset + width, samples.count)]
            try await withThrowingTaskGroup(of: Int?.self) { group in
                for entry in batch {
                    group.addTask {
                        do { return try await client.download(entry).count }
                        catch is CancellationError { throw CancellationError() }
                        catch {
                            try Task.checkCancellation()
                            return nil
                        }
                    }
                }
                for try await count in group {
                    if let count {
                        result.completed += 1
                        result.bytes += count
                    } else {
                        result.failed += 1
                    }
                }
            }
        }
        try Task.checkCancellation()
        return result
    }
}
