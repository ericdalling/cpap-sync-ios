import Foundation

/// Reads a deliberately narrow subset of ResMed STR.edf: plain EDF, one
/// noon-to-noon record per day, paired digital minute offsets.
public enum STRUsageReader {
    public enum ReadError: Error, Equatable { case malformed, unsupported }
    public struct Night: Equatable, Sendable {
        public let therapyDate: String
        public let usageMinutes: Int?
        public let coverage: Coverage
    }
    public enum Coverage: String, Sendable { case complete, partial, unavailable }

    public static func read(_ data: Data) throws -> [Night] {
        guard (256...16_777_216).contains(data.count) else { throw ReadError.malformed }
        let bytes = [UInt8](data)
        func field(_ start: Int, _ width: Int) -> String {
            String(decoding: bytes[start..<start+width], as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
        }
        guard let signals = Int(field(252, 4)), (2...512).contains(signals),
              let header = Int(field(184, 8)), header == 256 * (signals + 1), header <= bytes.count,
              let records = Int(field(236, 8)), (0...10_000).contains(records) else {
            throw ReadError.malformed
        }
        guard field(0, 8) == "0", field(192, 44).isEmpty,
              Double(field(244, 8)) == 86_400, field(176, 8) == "12.00.00" else {
            throw ReadError.unsupported
        }
        let parts = field(168, 8).split(separator: ".").compactMap { Int($0) }
        guard parts.count == 3, (0...99).contains(parts[2]) else { throw ReadError.malformed }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let year = parts[2] + (parts[2] < 85 ? 2000 : 1900)
        guard let start = calendar.date(from: DateComponents(year: year, month: parts[1], day: parts[0])),
              calendar.component(.month, from: start) == parts[1],
              calendar.component(.day, from: start) == parts[0] else { throw ReadError.malformed }
        let labels = (0..<signals).map { field(256 + $0 * 16, 16).replacingOccurrences(of: " ", with: "") }
        let onChannels = labels.indices.filter { labels[$0] == "MaskOn" }
        let offChannels = labels.indices.filter { labels[$0] == "MaskOff" }
        guard onChannels.count == 1, offChannels.count == 1 else { throw ReadError.unsupported }
        let on = onChannels[0], off = offChannels[0]
        let counts = try (0..<signals).map { i in
            guard let n = Int(field(256 + 216 * signals + i * 8, 8)), (1...65_536).contains(n) else {
                throw ReadError.malformed
            }
            return n
        }
        guard counts[on] == counts[off], counts[on] <= 2880 else { throw ReadError.unsupported }
        var offsets: [Int] = []
        var recordBytes = 0
        for count in counts { offsets.append(recordBytes); recordBytes += count * 2 }
        guard bytes.count - header == records * recordBytes else { throw ReadError.malformed }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return (0..<records).map { index in
            let date = formatter.string(from: start.addingTimeInterval(Double(index) * 86_400))
            let base = header + index * recordBytes
            func minute(_ channel: Int, _ sample: Int) -> Int {
                let pos = base + offsets[channel] + sample * 2
                return Int(Int16(bitPattern: UInt16(bytes[pos]) | UInt16(bytes[pos+1]) << 8))
            }
            var intervals: [(Int, Int)] = []
            var incomplete = false
            for i in 0..<counts[on] {
                let a = minute(on, i), b = minute(off, i)
                if a == -1 && b == -1 { continue }
                if a >= 0 && b > a && b <= 1440 {
                    intervals.append((a, b))
                } else {
                    incomplete = true
                }
            }
            guard !intervals.isEmpty else {
                return Night(therapyDate: date, usageMinutes: nil, coverage: incomplete ? .partial : .unavailable)
            }
            var total = 0, end = 0
            for (a, b) in intervals.sorted(by: { $0.0 < $1.0 }) where b > end {
                total += b - max(a, end)
                end = b
            }
            return Night(therapyDate: date, usageMinutes: total, coverage: incomplete ? .partial : .complete)
        }
    }
}

public enum CSVUsageExport {
    public static func render(_ nights: [STRUsageReader.Night]) -> String {
        "therapy_date,usage_minutes,coverage_status\n" +
        nights.map { night in
            let minutes = night.usageMinutes.map { String($0) } ?? ""
            return "\(night.therapyDate),\(minutes),\(night.coverage.rawValue)\n"
        }.joined()
    }
}
