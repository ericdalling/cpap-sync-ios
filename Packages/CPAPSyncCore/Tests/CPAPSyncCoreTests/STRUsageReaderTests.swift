import Foundation
import XCTest
@testable import CPAPSyncCore

final class STRUsageReaderTests: XCTestCase {
    private func fixture(_ nights: [([Int16], [Int16])], date: String = "31.12.26", counters: [(Int16, Int16)]? = nil, units: [String] = ["min", "min", "min", ""]) -> Data {
        func pad(_ text: String, _ size: Int) -> String {
            text.padding(toLength: size, withPad: " ", startingAt: 0)
        }
        let withCounters = counters != nil
        let channelCount = withCounters ? 4 : 2
        let global = [("0", 8), ("", 80), ("", 80), (date, 8), ("12.00.00", 8),
                      (String(256 * (1 + channelCount)), 8), ("", 44), (String(nights.count), 8),
                      ("86400", 8), (String(channelCount), 4)]
        let signals: [([String], Int)] = [
            (["Mask On", "MaskOff", "Duration", "Mask Events"], 16), (["", "", "", ""], 80),
            (units, 8), (Array(repeating: "-1", count: 4), 8),
            (Array(repeating: "1440", count: 4), 8), (Array(repeating: "-1", count: 4), 8),
            (Array(repeating: "1440", count: 4), 8), (["", "", "", ""], 80),
            (["3", "3", "1", "1"], 8), (["", "", "", ""], 32)
        ]
        var data = Data((global.map { pad($0.0, $0.1) }.joined() + signals.map { field in
            field.0.prefix(channelCount).map { pad($0, field.1) }.joined()
        }.joined()).utf8)
        for (index, night) in nights.enumerated() {
            let extra = counters.map { [$0[index].0, $0[index].1] } ?? []
            for value in night.0 + night.1 + extra {
                let bits = UInt16(bitPattern: value)
                data.append(UInt8(truncatingIfNeeded: bits))
                data.append(UInt8(bits >> 8))
            }
        }
        return data
    }

    func testSplitAndOverlappingSessionsUnderOneTherapyDate() throws {
        let nights = try STRUsageReader.read(fixture([
            ([600, 780, 900], [720, 1020, 1000]),
            ([-1, -1, -1], [-1, -1, -1])
        ], counters: [(360, 6), (-1, -1)]))
        XCTAssertEqual(nights.map { $0.therapyDate }, ["2026-12-31", "2027-01-01"])
        XCTAssertEqual(nights[0].usageMinutes, 360)
        XCTAssertEqual(nights[0].coverage, .complete)
        XCTAssertNil(nights[1].usageMinutes)
        XCTAssertEqual(nights[1].coverage, .unavailable)
        XCTAssertEqual(CSVUsageExport.render(nights),
                       "therapy_date,usage_minutes,coverage_status\n2026-12-31,360,complete\n2027-01-01,,unavailable\n")
    }

    func testUnpairedSessionIsPartialNotEstimated() throws {
        let nights = try STRUsageReader.read(fixture([([0, 1390, -1], [60, -1, -1])], counters: [(60, 3)]))
        XCTAssertEqual(nights[0].usageMinutes, 60)
        XCTAssertEqual(nights[0].coverage, .partial)
    }

    func testIdleCounterConflictDoesNotExportPhantomUsage() throws {
        let samePair: ([Int16], [Int16]) = ([0, -1, -1], [1436, -1, -1])
        let idle: ([Int16], [Int16]) = ([-1, -1, -1], [-1, -1, -1])
        let rows = try STRUsageReader.read(fixture([samePair, samePair, idle, idle],
                                                  counters: [(0, 0), (1436, 2), (0, 0), (-1, -1)]))
        XCTAssertEqual(rows.map(\.usageMinutes), [nil, 1436, 0, nil])
        XCTAssertEqual(rows.map(\.coverage), [.partial, .complete, .complete, .unavailable])
        let inconsistentEventCount = try STRUsageReader.read(fixture([samePair], counters: [(1436, 4)]))
        XCTAssertNil(inconsistentEventCount.first?.usageMinutes)
        XCTAssertEqual(inconsistentEventCount.first?.coverage, .partial)
        let missingEventCount = try STRUsageReader.read(fixture([samePair], counters: [(1436, -1)]))
        XCTAssertNil(missingEventCount.first?.usageMinutes)
        XCTAssertEqual(missingEventCount.first?.coverage, .partial)
        let missingCounters = try STRUsageReader.read(fixture([samePair]))
        XCTAssertNil(missingCounters.first?.usageMinutes)
        XCTAssertEqual(missingCounters.first?.coverage, .partial)
    }

    func testAirSense11MinuteSpellingAndZeroPadding() throws {
        // HMS CPAPDash parser’s synthetic cardStr test models the machine-recorded
        // header and stores two sessions (600–700, 800–1000) with zero padding.
        let sample = fixture([([600, 800, 0], [700, 1000, 0])],
                             counters: [(300, 4)], units: ["MINUTES", "MINUTES", "min.", ""])
        let rows = try STRUsageReader.read(sample)
        XCTAssertEqual(rows.first?.usageMinutes, 300)
        XCTAssertEqual(rows.first?.coverage, .complete)
        let badUnit = fixture([([600, 800, 0], [700, 1000, 0])],
                              counters: [(300, 4)], units: ["seconds", "MINUTES", "min.", ""])
        XCTAssertThrowsError(try STRUsageReader.read(badUnit))
    }

    func testRejectsTruncatedDataAndInvalidDate() {
        var data = fixture([([600, -1, -1], [720, -1, -1])])
        data.removeLast()
        XCTAssertThrowsError(try STRUsageReader.read(data))
        XCTAssertThrowsError(try STRUsageReader.read(fixture([], date: "31.02.26")))
    }
}
