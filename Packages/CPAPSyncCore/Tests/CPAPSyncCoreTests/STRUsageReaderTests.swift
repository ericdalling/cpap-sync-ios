import Foundation
import XCTest
@testable import CPAPSyncCore

final class STRUsageReaderTests: XCTestCase {
    private func fixture(_ nights: [([Int16], [Int16])], date: String = "31.12.26") -> Data {
        func pad(_ text: String, _ size: Int) -> String {
            text.padding(toLength: size, withPad: " ", startingAt: 0)
        }
        let global = [("0", 8), ("", 80), ("", 80), (date, 8), ("12.00.00", 8),
                      ("768", 8), ("", 44), (String(nights.count), 8), ("86400", 8), ("2", 4)]
        let signals = [("Mask On", "MaskOff", 16), ("", "", 80), ("min", "min", 8),
                       ("-1", "-1", 8), ("1440", "1440", 8), ("-1", "-1", 8),
                       ("1440", "1440", 8), ("", "", 80), ("3", "3", 8), ("", "", 32)]
        var data = Data((global.map { pad($0.0, $0.1) }.joined() +
                         signals.map { pad($0.0, $0.2) + pad($0.1, $0.2) }.joined()).utf8)
        for (on, off) in nights {
            for value in on + off {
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
        ]))
        XCTAssertEqual(nights.map { $0.therapyDate }, ["2026-12-31", "2027-01-01"])
        XCTAssertEqual(nights[0].usageMinutes, 360)
        XCTAssertEqual(nights[0].coverage, .complete)
        XCTAssertNil(nights[1].usageMinutes)
        XCTAssertEqual(nights[1].coverage, .unavailable)
        XCTAssertEqual(CSVUsageExport.render(nights),
                       "therapy_date,usage_minutes,coverage_status\n2026-12-31,360,complete\n2027-01-01,,unavailable\n")
    }

    func testUnpairedSessionIsPartialNotEstimated() throws {
        let nights = try STRUsageReader.read(fixture([([0, 1390, -1], [60, -1, -1])]))
        XCTAssertEqual(nights[0].usageMinutes, 60)
        XCTAssertEqual(nights[0].coverage, .partial)
    }

    func testRejectsTruncatedDataAndInvalidDate() {
        var data = fixture([([600, -1, -1], [720, -1, -1])])
        data.removeLast()
        XCTAssertThrowsError(try STRUsageReader.read(data))
        XCTAssertThrowsError(try STRUsageReader.read(fixture([], date: "31.02.26")))
    }
}
