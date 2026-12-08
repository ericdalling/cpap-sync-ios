import Foundation
import NetworkExtension
import Security
import SwiftUI
import CPAPSyncCore

enum CardWiFi {
    private static var keychainQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.ericdalling.cpapsync.card-wifi",
         kSecAttrAccount as String: "ez-share"]
    }

    static func loadCredentials() throws -> CardWiFiCredentials? {
        var query = keychainQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data,
              let credentials = try? JSONDecoder().decode(CardWiFiCredentials.self, from: data) else {
            throw CardConnectionError.credentialStorage
        }
        return credentials
    }

    static func saveCredentials(_ credentials: CardWiFiCredentials) throws {
        guard credentials.isValid else { throw CardConnectionError.invalidCredentials }
        let data = try JSONEncoder().encode(credentials)
        let update = [kSecValueData as String: data]
        var status = SecItemUpdate(keychainQuery as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var item = keychainQuery
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CardConnectionError.credentialStorage }
    }

    static func forgetCredentials() throws {
        let status = SecItemDelete(keychainQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CardConnectionError.credentialStorage
        }
    }

    @MainActor
    static func flow() -> CardConnectionFlow {
        CardConnectionFlow(probe: reachable, credentials: loadCredentials, join: join,
                           leave: { NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: $0) },
                           wait: { try await Task.sleep(for: .milliseconds(500)) })
    }

    @MainActor
    private static func join(_ credentials: CardWiFiCredentials) async throws -> CardConnectionFlow.JoinResult {
        #if targetEnvironment(simulator)
        throw CardConnectionError.unavailable
        #else
        let configuration = credentials.password.isEmpty
            ? NEHotspotConfiguration(ssid: credentials.ssid)
            : NEHotspotConfiguration(ssid: credentials.ssid, passphrase: credentials.password, isWEP: false)
        configuration.joinOnce = true
        do {
            // iOS owns the consent prompt. Wait for its result even if our task was cancelled,
            // so a completed temporary join can be released without starting a transfer.
            try await NEHotspotConfigurationManager.shared.apply(configuration)
            return .temporary
        } catch {
            try Task.checkCancellation()
            return try classifyJoinFailure(error as NSError)
        }
        #endif
    }

    /// Diagnostic codes come from the known iOS domain only. Do not display
    /// localizedDescription, userInfo, or an arbitrary error domain.
    static func classifyJoinFailure(_ failure: NSError) throws -> CardConnectionFlow.JoinResult {
        guard failure.domain == NEHotspotConfigurationErrorDomain else {
            throw CardConnectionError.joinFailed
        }
        switch NEHotspotConfigurationError(rawValue: failure.code) {
        case .alreadyAssociated: return .alreadyAssociated
        case .userDenied: throw CardConnectionError.denied
        case .invalidSSID, .invalidWPAPassphrase: throw CardConnectionError.invalidCredentials
        case .applicationIsNotInForeground: throw CardConnectionError.foreground
        case .systemDenied, .userUnauthorized: throw CardConnectionError.permission
        case .pending: throw CardConnectionError.hotspotFailure(.pending, failure.code)
        case .systemConfiguration: throw CardConnectionError.hotspotFailure(.systemConfiguration, failure.code)
        case .internal: throw CardConnectionError.hotspotFailure(.internalError, failure.code)
        default: throw CardConnectionError.hotspotFailure(.other, failure.code)
        }
    }

    private static func reachable() async throws -> CardConnectionFlow.ProbeResult {
        let transport = LocalCardTransport(maxConnections: 1)
        do {
            return try await withThrowingTaskGroup(of: CardConnectionFlow.ProbeResult.self) { group in
                group.addTask {
                    let root = CardAddress.root
                    let data = try await transport.get(root)
                    guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                        return .invalidDirectory
                    }
                    do {
                        _ = try DirectoryParser.parse(html, relativeTo: root)
                        return .ready
                    } catch {
                        return .invalidDirectory
                    }
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(2))
                    return .timedOut
                }
                defer { group.cancelAll() }
                return try await group.next() ?? .unreachable
            }
        } catch let error as URLError where error.code == .timedOut {
            try Task.checkCancellation()
            return .timedOut
        } catch CardError.httpStatus(let status) {
            try Task.checkCancellation()
            return .http(status)
        } catch {
            try Task.checkCancellation()
            // iOS may surface disabled Local Network access as a generic unreachable
            // network error, so the fallback also calls out checking that permission.
            return .unreachable
        }
    }
}

struct CardWiFiSettings: View {
    @Environment(\.dismiss) private var dismiss
    @State private var ssid = ""
    @State private var password = ""
    @State private var hasSaved = false
    @State private var error: String?
    @State private var testTask: Task<Void, Never>?
    @State private var testStage: CardConnectionStage = .checking
    @State private var testReport: String?

    private var draft: CardWiFiCredentials { .init(ssid: ssid, password: password) }

    private var stageLabel: String {
        switch testStage {
        case .checking: return "Checking the card’s directory"
        case .requestingJoin: return "Requesting a temporary Wi-Fi join"
        case .waitingForCard: return "Checking the directory after the Wi-Fi request"
        }
    }

    private func testConnection() {
        guard testTask == nil, draft.isValid else { return }
        let entered = draft
        testStage = .checking
        testReport = nil
        testTask = Task { @MainActor in
            defer { testTask = nil }
            do {
                let result = try await CardWiFi.flow().test(draft: entered) { testStage = $0 }
                try Task.checkCancellation()
                switch result {
                case .alreadyReachable:
                    testReport = "Connected: the card directory is readable on the current connection. The entered password was not tested."
                case .reachableAfterJoinRequest:
                    testReport = "Connected: the card directory is readable after the Wi-Fi request."
                }
            } catch is CancellationError {
                testReport = "Connection test canceled."
            } catch {
                // Only use fixed diagnostic strings and HTTP status, never arbitrary
                // error details, network names, credentials, or directory entries.
                let detail = (error as? CardConnectionError)?.errorDescription
                    ?? "The connection test couldn’t finish. Try again or join the card manually in Settings → Wi-Fi."
                testReport = "\(stageLabel): \(detail)"
            }
        }
    }

    let saved: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("ez Share Wi-Fi") {
                    TextField("Network name (SSID)", text: $ssid)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Wi-Fi password", text: $password)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Text("Leave the password blank for an open network. Otherwise enter the card’s 8–63 character Wi-Fi password.")
                        .font(.footnote)
                    if let error { Text(error).foregroundStyle(.red) }
                }
                .disabled(testTask != nil)
                Section("Connection check") {
                    Button("Test connection", action: testConnection)
                        .accessibilityIdentifier("wifiSettingsTestConnection")
                        .disabled(testTask != nil || !draft.isValid)
                    Text("Uses the settings above without saving them or starting a sync.")
                        .font(.footnote)
                    if testTask != nil {
                        ProgressView(stageLabel)
                        Button("Cancel test") { testTask?.cancel() }
                    }
                    if let testReport {
                        Text(testReport).textSelection(.enabled)
                            .accessibilityIdentifier("wifiSettingsConnectionResult")
                    }
                }
                if hasSaved {
                    Button("Forget saved credentials", role: .destructive) {
                        do {
                            try CardWiFi.forgetCredentials()
                            hasSaved = false
                            ssid = ""
                            password = ""
                            error = nil
                        } catch { self.error = error.localizedDescription }
                    }
                    .disabled(testTask != nil)
                }
                Section {
                    Text("Credentials stay in this device’s Keychain. To join manually, use Settings → Wi-Fi and allow Local Network access.")
                        .font(.footnote)
                }
            }
            .navigationTitle("Card Wi-Fi Settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(testTask != nil)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do {
                            try CardWiFi.saveCredentials(.init(ssid: ssid, password: password))
                            dismiss()
                            saved()
                        } catch { self.error = error.localizedDescription }
                    }
                    .disabled(testTask != nil || !draft.isValid)
                }
            }
            .interactiveDismissDisabled(testTask != nil)
            .onDisappear { testTask?.cancel() }
            .onChange(of: ssid) { _, _ in testReport = nil }
            .onChange(of: password) { _, _ in testReport = nil }
            .onAppear {
                do {
                    if let credentials = try CardWiFi.loadCredentials() {
                        ssid = credentials.ssid
                        password = credentials.password
                        hasSaved = true
                    }
                } catch { self.error = error.localizedDescription }
            }
        }
    }
}
