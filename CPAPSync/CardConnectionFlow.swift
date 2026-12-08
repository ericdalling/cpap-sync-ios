import Foundation

enum CardConnectionStage {
    case checking, requestingJoin, waitingForCard
}

enum CardConnectionError: LocalizedError, Equatable {
    case setupRequired, denied, invalidCredentials, unavailable, permission, foreground, credentialStorage
    case joinFailed, hotspotFailure(HotspotFailure, Int), directoryRedirect(Int), directoryHTTP(Int), invalidDirectory, directoryTimeout

    enum HotspotFailure: Equatable {
        case pending, systemConfiguration, internalError, other
    }

    var errorDescription: String? {
        switch self {
        case .setupRequired:
            return "Enter the ez Share network name and password, or join it manually in Settings → Wi-Fi."
        case .denied:
            return "Wi-Fi join wasn’t approved. Try Start Sync again or join your card in Settings → Wi-Fi."
        case .invalidCredentials:
            return "Couldn’t join the card. Check the Wi-Fi name and password in Card Wi-Fi Settings, or try joining it manually."
        case .unavailable:
            return "The card didn’t respond. Check that it’s powered on and nearby, and allow Local Network access in Settings. If iOS shows a sign-in page, try joining manually in Settings → Wi-Fi and choose Without Internet if offered."
        case .joinFailed:
            return "iOS couldn’t configure the card’s Wi-Fi. Make sure the network is visible in Settings → Wi-Fi, or join it there manually."
        case .hotspotFailure(let kind, let code):
            let explanation: String
            switch kind {
            case .pending: explanation = "iOS already has a Wi-Fi request in progress. Wait for any Join prompt to finish before trying again."
            case .systemConfiguration: explanation = "iOS reported a problem with its Wi-Fi configuration. You can still try joining the card manually."
            case .internalError: explanation = "iOS reported an internal error while configuring Wi-Fi. This does not identify a bad password."
            case .other: explanation = "iOS couldn’t configure the card’s Wi-Fi. Try joining it manually in Settings → Wi-Fi."
            }
            return "\(explanation) (iOS Wi-Fi code \(code))"
        case .directoryRedirect(let code):
            return "The local address returned an HTTP \(code) redirect, not a card directory. The redirect was not followed. Check that iOS is on the ez Share Wi-Fi and choose Without Internet if offered."
        case .directoryTimeout:
            return "The card directory request timed out. Check that the card is powered and nearby, that you’re on its Wi-Fi, and that Local Network access is allowed."
        case .directoryHTTP(let code):
            return "The local directory returned HTTP \(code). Check that iOS is on the ez Share Wi-Fi and try Test connection."
        case .invalidDirectory:
            return "The local address didn’t return a valid card file list. Check that iOS is on the ez Share Wi-Fi and try Test connection."
        case .permission:
            return "iOS didn’t authorize this app to configure Wi-Fi. Try joining the card manually in Settings → Wi-Fi, then check Local Network access for CPAP Sync."
        case .foreground:
            return "Keep CPAP Sync open while connecting, or join the card manually in Settings → Wi-Fi."
        case .credentialStorage:
            return "Couldn’t access the saved Wi-Fi settings. Unlock this device and retry, or join the card manually in Settings → Wi-Fi."
        }
    }
}

struct CardWiFiCredentials: Codable, Equatable {
    let ssid: String
    let password: String

    var isValid: Bool {
        let alphaNumeric = password.utf8.allSatisfy { (32...126).contains($0) }
        return !ssid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && ssid.utf8.count <= 32
            && !ssid.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && (password.isEmpty || ((8...63).contains(password.utf8.count) && alphaNumeric))
    }
}

@MainActor
struct CardConnectionFlow {
    enum JoinResult { case temporary, alreadyAssociated }
    enum TestResult: Equatable { case alreadyReachable, reachableAfterJoinRequest }

    enum ProbeResult: Equatable, Sendable {
        case ready, unreachable, timedOut, http(Int), invalidDirectory

        var diagnostic: CardConnectionError? {
            switch self {
            case .ready, .unreachable: return nil
            case .http(let status) where [301, 302, 303, 307, 308].contains(status):
                return .directoryRedirect(status)
            case .http(let status): return .directoryHTTP(status)
            case .invalidDirectory: return .invalidDirectory
            case .timedOut: return .directoryTimeout
            }
        }
    }

    var probe: () async throws -> ProbeResult
    var credentials: () throws -> CardWiFiCredentials?
    var join: (CardWiFiCredentials) async throws -> JoinResult
    var leave: (String) -> Void
    var wait: () async throws -> Void
    var attempts = 6

    /// Uses the entered draft, not Keychain. Never starts a transfer.
    func test(draft: CardWiFiCredentials, stage: (CardConnectionStage) -> Void) async throws -> TestResult {
        guard draft.isValid else { throw CardConnectionError.invalidCredentials }
        var flow = self
        flow.credentials = { draft }
        var result: TestResult = .alreadyReachable
        try await flow.run(stage: { current in
            if case .requestingJoin = current { result = .reachableAfterJoinRequest }
            stage(current)
        }, transfer: {})
        return result
    }

    func run(stage: (CardConnectionStage) -> Void, transfer: () async throws -> Void) async throws {
        try Task.checkCancellation()
        stage(.checking)
        let alreadyReachable = try await probe()
        try Task.checkCancellation()
        if alreadyReachable == .ready {
            try await transfer()
            return
        }
        guard let saved = try credentials() else { throw CardConnectionError.setupRequired }
        guard saved.isValid else { throw CardConnectionError.invalidCredentials }

        stage(.requestingJoin)
        let result = try await join(saved)
        defer { if case .temporary = result { leave(saved.ssid) } }
        try Task.checkCancellation()

        stage(.waitingForCard)
        var lastDirectoryError: CardConnectionError?
        for attempt in 0..<attempts {
            let reachable = try await probe()
            try Task.checkCancellation()
            if reachable == .ready {
                try await transfer()
                return
            }
            if let diagnostic = reachable.diagnostic {
                if diagnostic != .directoryTimeout || lastDirectoryError == nil {
                    lastDirectoryError = diagnostic
                }
            }
            if attempt + 1 < attempts { try await wait() }
            try Task.checkCancellation()
        }
        throw lastDirectoryError ?? CardConnectionError.unavailable
    }
}
