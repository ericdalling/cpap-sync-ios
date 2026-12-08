import XCTest
import NetworkExtension
@testable import CPAPSync

final class CardConnectionFlowTests: XCTestCase {
    private let testCredentials = CardWiFiCredentials(ssid: "Fixture Network", password: "fixture-only")
    private enum Unexpected: Error { case called }

    @MainActor
    func testReachableEndpointSkipsCredentialsAndJoin() async throws {
        var transfers = 0
        var stages: [CardConnectionStage] = []
        let flow = CardConnectionFlow(probe: { .ready }, credentials: { throw Unexpected.called },
                                      join: { _ in throw Unexpected.called },
                                      leave: { _ in XCTFail("Must not disconnect an existing network") },
                                      wait: { throw Unexpected.called })
        try await flow.run(stage: { stages.append($0) }, transfer: { transfers += 1 })
        XCTAssertEqual(transfers, 1)
        XCTAssertEqual(stages.count, 1)
        guard case .some(.checking) = stages.first else { return XCTFail("Expected initial reachability check") }
    }

    @MainActor
    func testTemporaryJoinWaitsForReachabilityThenTransfersAndLeaves() async throws {
        var events: [String] = []
        var probes = 0
        let flow = CardConnectionFlow(probe: {
            probes += 1
            events.append("probe")
            return probes == 3 ? .ready : .unreachable
        }, credentials: { self.testCredentials }, join: {
            XCTAssertEqual($0, self.testCredentials)
            events.append("join")
            return .temporary
        }, leave: {
            XCTAssertEqual($0, self.testCredentials.ssid)
            events.append("leave")
        }, wait: { events.append("wait") })
        try await flow.run(stage: { _ in }, transfer: { events.append("transfer") })
        XCTAssertEqual(events, ["probe", "join", "probe", "wait", "probe", "transfer", "leave"])
    }

    @MainActor
    func testAlreadyAssociatedIsNotRemoved() async throws {
        var probes = 0
        var transferred = false
        let flow = CardConnectionFlow(probe: { probes += 1; return probes == 2 ? .ready : .unreachable },
                                      credentials: { self.testCredentials },
                                      join: { _ in .alreadyAssociated },
                                      leave: { _ in XCTFail("Must not remove a manually configured network") },
                                      wait: { throw Unexpected.called })
        try await flow.run(stage: { _ in }, transfer: { transferred = true })
        XCTAssertTrue(transferred)
    }

    @MainActor
    func testDeniedJoinNeverTransfersOrLeaves() async {
        let flow = CardConnectionFlow(probe: { .unreachable }, credentials: { self.testCredentials },
                                      join: { _ in throw CardConnectionError.denied },
                                      leave: { _ in XCTFail("No network was configured") },
                                      wait: { throw Unexpected.called })
        do {
            try await flow.run(stage: { _ in }, transfer: { XCTFail("Must not transfer") })
            XCTFail("Expected denial")
        } catch {
            XCTAssertEqual(error as? CardConnectionError, .denied)
        }
    }

    @MainActor
    func testMissingCredentialsNeedsSetupOnlyAfterProbeFails() async {
        let flow = CardConnectionFlow(probe: { .unreachable }, credentials: { nil },
                                      join: { _ in throw Unexpected.called },
                                      leave: { _ in XCTFail("No network was configured") },
                                      wait: { throw Unexpected.called })
        do {
            try await flow.run(stage: { _ in }, transfer: { XCTFail("Must not transfer") })
            XCTFail("Expected setup")
        } catch {
            XCTAssertEqual(error as? CardConnectionError, .setupRequired)
        }
    }

    @MainActor
    func testReachabilityTimeoutStopsAndReleasesTemporaryJoin() async {
        var probes = 0
        var waits = 0
        var left: [String] = []
        let flow = CardConnectionFlow(probe: { probes += 1; return .unreachable },
                                      credentials: { self.testCredentials }, join: { _ in .temporary },
                                      leave: { left.append($0) }, wait: { waits += 1 }, attempts: 3)
        do {
            try await flow.run(stage: { _ in }, transfer: { XCTFail("Must not transfer") })
            XCTFail("Expected bounded failure")
        } catch {
            XCTAssertEqual(error as? CardConnectionError, .unavailable)
        }
        XCTAssertEqual(probes, 4)
        XCTAssertEqual(waits, 2)
        XCTAssertEqual(left, [testCredentials.ssid])
    }

    @MainActor
    func testCancellationDuringJoinReleasesOwnedConfigurationWithoutTransfer() async {
        var left: [String] = []
        let flow = CardConnectionFlow(probe: { .unreachable }, credentials: { self.testCredentials }, join: { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return .temporary
        }, leave: { left.append($0) }, wait: { throw Unexpected.called })
        let operation = Task { @MainActor in
            try await flow.run(stage: { _ in }, transfer: { XCTFail("Must not transfer after cancel") })
        }
        do {
            try await operation.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(left, [testCredentials.ssid])
    }

    @MainActor
    func testRedirectIsNotReadinessAndSurvivesLaterTimeout() async {
        var probes = 0
        var joined = false
        var left: [String] = []
        let flow = CardConnectionFlow(probe: {
            probes += 1
            return probes < 3 ? .http(303) : .timedOut
        }, credentials: { self.testCredentials }, join: { _ in
            joined = true
            return .temporary
        }, leave: { left.append($0) }, wait: {}, attempts: 2)
        do {
            try await flow.run(stage: { _ in }, transfer: { XCTFail("A redirect is not a card directory") })
            XCTFail("Expected redirect diagnosis")
        } catch {
            XCTAssertEqual(error as? CardConnectionError, .directoryRedirect(303))
        }
        XCTAssertTrue(joined)
        XCTAssertEqual(probes, 3)
        XCTAssertEqual(left, [testCredentials.ssid])
    }

    @MainActor
    func testSettingsCheckUsesDraftAndReleasesOnlyTemporaryJoin() async throws {
        var probes = 0
        var released: [String] = []
        let flow = CardConnectionFlow(probe: { probes += 1; return probes == 1 ? .unreachable : .ready },
                                      credentials: { throw Unexpected.called }, join: {
            XCTAssertEqual($0, self.testCredentials)
            return .temporary
        }, leave: { released.append($0) }, wait: { throw Unexpected.called })
        let result = try await flow.test(draft: testCredentials, stage: { _ in })
        XCTAssertEqual(result, .reachableAfterJoinRequest)
        XCTAssertEqual(probes, 2)
        XCTAssertEqual(released, [testCredentials.ssid])
    }

    @MainActor
    func testSettingsCheckLabelsAlreadyReachableWithoutTestingPassword() async throws {
        let flow = CardConnectionFlow(probe: { .ready }, credentials: { throw Unexpected.called },
                                      join: { _ in throw Unexpected.called },
                                      leave: { _ in XCTFail("Must preserve an existing connection") },
                                      wait: { throw Unexpected.called })
        let result = try await flow.test(draft: testCredentials, stage: { _ in })
        XCTAssertEqual(result, .alreadyReachable)
    }

    @MainActor
    func testSettingsCheckReportsDirectoryTimeoutAfterWiFiRequest() async {
        let flow = CardConnectionFlow(probe: { .timedOut }, credentials: { throw Unexpected.called },
                                      join: { _ in .alreadyAssociated },
                                      leave: { _ in XCTFail("Must preserve an existing connection") },
                                      wait: { throw Unexpected.called }, attempts: 1)
        do {
            _ = try await flow.test(draft: testCredentials, stage: { _ in })
            XCTFail("Expected directory timeout")
        } catch {
            XCTAssertEqual(error as? CardConnectionError, .directoryTimeout)
        }
    }

    @MainActor
    func testKnownIOSFailuresPreserveSafeCodeNotSystemErrorDetails() {
        let cases: [(NEHotspotConfigurationError, CardConnectionError.HotspotFailure)] =
            [(.internal, .internalError), (.pending, .pending), (.systemConfiguration, .systemConfiguration)]
        for (code, category) in cases {
            let error = NSError(domain: NEHotspotConfigurationErrorDomain, code: code.rawValue,
                                userInfo: [NSLocalizedDescriptionKey: "PRIVATE FIXTURE"])
            XCTAssertThrowsError(try CardWiFi.classifyJoinFailure(error)) { failure in
                XCTAssertEqual(failure as? CardConnectionError, .hotspotFailure(category, code.rawValue))
                XCTAssertTrue(failure.localizedDescription.contains("iOS Wi-Fi code \(code.rawValue)"))
                XCTAssertFalse(failure.localizedDescription.contains("PRIVATE FIXTURE"))
            }
        }
    }

    @MainActor
    func testUnknownIOSCodeIsShareableButForeignErrorDetailsAreNot() {
        for (domain, expected) in [
            (NEHotspotConfigurationErrorDomain, CardConnectionError.hotspotFailure(.other, 999)),
            ("synthetic.foreign", CardConnectionError.joinFailed)
        ] {
            let error = NSError(domain: domain, code: 999, userInfo: [NSLocalizedDescriptionKey: "PRIVATE FIXTURE"])
            XCTAssertThrowsError(try CardWiFi.classifyJoinFailure(error)) { failure in
                XCTAssertEqual(failure as? CardConnectionError, expected)
                XCTAssertFalse(failure.localizedDescription.contains("PRIVATE FIXTURE"))
                XCTAssertFalse(failure.localizedDescription.contains("synthetic.foreign"))
            }
        }
    }

    func testEmptyPasswordMeansOpenNetworkButShortPasswordIsInvalid() {
        XCTAssertTrue(CardWiFiCredentials(ssid: "Fixture AP", password: "").isValid)
        XCTAssertFalse(CardWiFiCredentials(ssid: "Fixture AP", password: "short").isValid)
        XCTAssertFalse(CardWiFiCredentials(ssid: String(repeating: "é", count: 17), password: "").isValid)
        XCTAssertFalse(CardWiFiCredentials(ssid: "   ", password: "").isValid)
    }
}
