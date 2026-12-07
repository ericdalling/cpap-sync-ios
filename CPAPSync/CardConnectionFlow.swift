import Foundation

enum CardConnectionStage {
    case checking, requestingJoin, waitingForCard
}

enum CardConnectionError: LocalizedError, Equatable {
    case setupRequired, denied, invalidCredentials, unavailable, permission, foreground, credentialStorage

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
        case .permission:
            return "Allow Local Network access for CPAP Sync in Settings. You can also join the card manually in Settings → Wi-Fi."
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

    var probe: () async throws -> Bool
    var credentials: () throws -> CardWiFiCredentials?
    var join: (CardWiFiCredentials) async throws -> JoinResult
    var leave: (String) -> Void
    var wait: () async throws -> Void
    var attempts = 6

    func run(stage: (CardConnectionStage) -> Void, transfer: () async throws -> Void) async throws {
        try Task.checkCancellation()
        stage(.checking)
        let alreadyReachable = try await probe()
        try Task.checkCancellation()
        if alreadyReachable {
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
        for attempt in 0..<attempts {
            let reachable = try await probe()
            try Task.checkCancellation()
            if reachable {
                try await transfer()
                return
            }
            if attempt + 1 < attempts { try await wait() }
            try Task.checkCancellation()
        }
        throw CardConnectionError.unavailable
    }
}
