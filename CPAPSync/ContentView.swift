import SwiftUI
import UIKit
import UniformTypeIdentifiers
import CPAPSyncCore

struct ContentView: View {
    @State private var status = "Tap Start Sync to check the card and join its Wi-Fi if needed."
    @State private var showWiFiSettings = false
    @State private var setupForSync = false
    @State private var restartAfterSetup = false
    @State private var entries: [CardEntry] = []
    @State private var report = SyncReport()
    @State private var operation: Task<Void, Never>?
    @State private var pickingExport = false
    @State private var resetConfirmation = false
    @AppStorage("syncDestinationBookmark") private var destinationBookmark: Data?
    @State private var selectDestination = false
    @State private var pickerStartsSync = false
    @State private var networkSummary = "No measurements yet"
    @State private var benchmarkSummary = "Not run"
    @State private var syncStarted: Double?
    @State private var syncClock: Double = 0

    private let client = EZShareClient()

    private var backup: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CPAPData", isDirectory: true)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Connect to ez Share") {
                    Label("Card address: \(CardAddress.host)", systemImage: "wifi")
                        .font(.subheadline)
                    Text("Keep this app open during sync. If automatic join doesn’t work, join the card in Settings → Wi-Fi and allow Local Network access.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Card Wi-Fi Settings") {
                        setupForSync = false
                        showWiFiSettings = true
                    }
                    .disabled(operation != nil)
                    Text(status)
                        .accessibilityIdentifier("syncStatus")
                    Button("Test connection / list root") {
                        start {
                            entries = try await client.list()
                            status = "Connected. Found \(entries.count) root entries."
                        }
                    }
                    .accessibilityIdentifier("testConnectionButton")
                    .disabled(operation != nil)
                    ForEach(entries, id: \.name) { entry in
                        Label(entry.name, systemImage: entry.isDirectory ? "folder" : "doc")
                    }
                }

                Section("Sync CPAP files") {
                    Text("Read-only download. Nothing is deleted or changed on the card.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text("Files: \(report.files) · Updated: \(report.changed) · Unchanged: \(report.unchanged) · Skipped downloads: \(report.skipped)")
                        .accessibilityIdentifier("syncCounts")
                    Text("Read: \(ByteCountFormatter.string(fromByteCount: Int64(report.bytes), countStyle: .file))")
                    Text("Destinations in iCloud Drive or other services may upload your files. Choose On My iPhone or On My iPad to keep them local.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button(destinationBookmark == nil ? "Choose Files folder" : "Change Files folder") {
                        pickingExport = false
                        pickerStartsSync = false
                        selectDestination = true
                    }
                    .disabled(operation != nil)
                    Button("Start Sync", action: beginSync)
                    .accessibilityIdentifier("syncButton")
                    .disabled(operation != nil)
                    Button("Cancel sync") { operation?.cancel() }
                        .disabled(operation == nil)
                    Button("Export existing app backup") {
                        pickingExport = true
                        selectDestination = true
                    }
                        .accessibilityIdentifier("exportButton")
                        .disabled(operation != nil || !FileManager.default.fileExists(atPath: backup.path))
                    Button("Delete local backup", role: .destructive) {
                        resetConfirmation = true
                    }
                    .disabled(operation != nil)
                }

                Section("Sync performance") {
                    Text(report.diagnosticSummary + "\n" + networkSummary)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                    if syncStarted != nil { Text("Live elapsed: \(Int(syncClock)) seconds") }
                    Button("Copy diagnostic report") {
                        UIPasteboard.general.string = report.diagnosticSummary + "\n" + networkSummary + "\nBenchmark: " + benchmarkSummary
                    }
                }

                Section("Read-only network benchmark") {
                    Text("Samples up to 32 data files in randomized concurrency order; discards downloaded bytes and does not change the backup.")
                        .font(.footnote)
                    Text(benchmarkSummary).font(.footnote)
                    Button("Run network benchmark") {
                        start {
                            let probe = EZShareClient()
                            let began = ProcessInfo.processInfo.systemUptime
                            var pending = [CardAddress.root]
                            var seen = Set<URL>()
                            var samples: [CardEntry] = []
                            while let directory = pending.popLast(), seen.count < 40, samples.count < 32 {
                                try Task.checkCancellation()
                                guard seen.insert(directory).inserted else { continue }
                                for entry in try await probe.list(directory) {
                                    if entry.isDirectory { pending.append(entry.url) }
                                    else if directory != CardAddress.root && entry.name.lowercased().hasSuffix(".edf") && samples.count < 32 { samples.append(entry) }
                                }
                            }
                            let discovery = ProcessInfo.processInfo.systemUptime - began
                            guard !samples.isEmpty else { benchmarkSummary = "No eligible sample files found"; return }
                            var lines = [String(format: "Discovery: %.2fs", discovery)]
                            for width in [1, 2, 4, 8].shuffled() {
                                try Task.checkCancellation()
                                let probe = EZShareClient(transport: LocalCardTransport(maxConnections: width))
                                await probe.diagnostics.reset()
                                let start = ProcessInfo.processInfo.systemUptime
                                var bytes = 0
                                for offset in stride(from: 0, to: samples.count, by: width) {
                                    let batch = Array(samples[offset..<min(offset + width, samples.count)])
                                    bytes += try await withThrowingTaskGroup(of: Int.self) { group in
                                        for entry in batch { group.addTask { try await probe.download(entry).count } }
                                        var total = 0
                                        for try await count in group { total += count }
                                        return total
                                    }
                                }
                                let seconds = ProcessInfo.processInfo.systemUptime - start
                                lines.append(String(format: "%d concurrent: %d bytes, %.2fs, %.2f KB/s", width, bytes, seconds, Double(bytes)/max(seconds, 0.001)/1000))
                                lines.append(await probe.diagnostics.summary())
                                benchmarkSummary = lines.joined(separator: "\n")
                            }
                            benchmarkSummary += "\nDiscovery HTTP: " + (await probe.diagnostics.summary())
                            status = "Benchmark complete."
                        }
                    }.disabled(operation != nil)
                }

                Section("Export to SleepHQ") {
                    Text("Export a folder to On My iPhone, reconnect to your regular Wi-Fi, then choose the exported data in SleepHQ's manual upload. Upload compatibility must still be validated.")
                        .font(.footnote)
                    Text("Files may contain sensitive health data. No automatic uploads occur. Avoid iCloud destinations unless you intend to sync the exported files to iCloud. Delete temporary exported copies when finished.")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section {
                    Text(AppVersion.current.display)
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("appVersion")
                }
            }
            .task {
                while !Task.isCancelled {
                    networkSummary = await client.diagnostics.summary()
                    if let started = syncStarted { syncClock = ProcessInfo.processInfo.systemUptime - started }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            .navigationTitle("CPAP Sync")
            .sheet(isPresented: $showWiFiSettings, onDismiss: {
                let resume = restartAfterSetup
                restartAfterSetup = false
                setupForSync = false
                if resume { beginSync() }
            }) {
                CardWiFiSettings {
                    restartAfterSetup = setupForSync
                }
            }
            .confirmationDialog("Delete downloaded data from this iPhone? The SD card will not be modified.", isPresented: $resetConfirmation) {
                Button("Delete local backup", role: .destructive) {
                    do {
                        if FileManager.default.fileExists(atPath: backup.path) {
                            try FileManager.default.removeItem(at: backup)
                        }
                        try CardSync.clearIndex(for: backup)
                        report = SyncReport()
                        status = "Local backup deleted."
                    } catch {
                        status = "Could not delete local backup."
                    }
                }
            }
            .fileImporter(isPresented: $selectDestination, allowedContentTypes: [.folder]) { result in
                if pickingExport {
                    exportBackup(to: result)
                    return
                }
                do {
                    let directory = try result.get()
                    guard directory.startAccessingSecurityScopedResource() else {
                        throw FilesSyncDestination.AccessError.unavailable
                    }
                    do {
                        destinationBookmark = try FilesSyncDestination.bookmark(for: directory)
                    } catch {
                        directory.stopAccessingSecurityScopedResource()
                        throw error
                    }
                    if pickerStartsSync { syncToFiles(directory) }
                    else {
                        directory.stopAccessingSecurityScopedResource()
                        status = "Files folder selected."
                    }
                } catch {
                    status = "No Files folder selected. Choose a writable folder to sync."
                }
            }
        }
    }

    private func exportBackup(to result: Result<URL, Error>) {
        do {
            guard FileManager.default.fileExists(atPath: backup.path) else {
                status = "No app backup to export."
                return
            }
            let directory = try result.get()
            let scoped = directory.startAccessingSecurityScopedResource()
            defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
            let target = directory.appendingPathComponent("CPAPData-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.copyItem(at: backup, to: target)
            status = "Exported to Files. Reconnect to normal Wi-Fi for SleepHQ."
        } catch {
            status = "Export failed. Select a writable location under On My iPhone."
        }
    }

    @MainActor
    private func beginSync() {
        guard operation == nil else { return }
        if let destinationBookmark {
            let directory = try? FilesSyncDestination.resolve(destinationBookmark)
            if let directory, directory.startAccessingSecurityScopedResource() {
                syncToFiles(directory)
                return
            }
            status = "The saved Files folder is unavailable. Choose a folder again."
        }
        pickingExport = false
        pickerStartsSync = true
        selectDestination = true
    }

    @MainActor
    private func syncToFiles(_ directory: URL) {
        start {
            defer { directory.stopAccessingSecurityScopedResource() }
            do {
                try await CardWiFi.flow().run(stage: { stage in
                    switch stage {
                    case .checking: status = "Checking the local card…"
                    case .requestingJoin: status = "Waiting for iOS to join the card’s Wi-Fi…"
                    case .waitingForCard: status = "Wi-Fi checked. Waiting for the card to respond…"
                    }
                }, transfer: {
                    report = SyncReport()
                    status = "Downloading CPAP files into the selected folder…"
                    await client.diagnostics.reset()
                    try Task.checkCancellation()
                    syncStarted = ProcessInfo.processInfo.systemUptime
                    defer { syncStarted = nil }
                    report = try await CardSync(client: client).sync(toSelectedFolder: directory) { update in
                        await MainActor.run { report = update }
                    }
                    try Task.checkCancellation()
                })
                status = "Sync complete. Your files are in the selected folder."
            } catch CardConnectionError.setupRequired {
                status = CardConnectionError.setupRequired.localizedDescription
                setupForSync = true
                showWiFiSettings = true
            } catch let error as CocoaError {
                if [.fileNoSuchFile, .fileReadNoSuchFile, .fileReadNoPermission,
                    .fileWriteNoPermission, .fileWriteVolumeReadOnly].contains(error.code) {
                    status = "Cannot use this Files folder. Check access or choose another folder."
                    return
                }
                throw error
            }
        }
    }

    @MainActor
    private func start(_ work: @escaping @MainActor () async throws -> Void) {
        status = "Working…"
        operation = Task {
            defer { operation = nil }
            do {
                try await work()
            } catch is CancellationError {
                status = "Cancelled. Previously downloaded complete files were retained."
            } catch let error as CardConnectionError {
                status = error.localizedDescription
            } catch let error as CardError {
                status = error.localizedDescription
            } catch {
                status = "Could not complete the operation. Check Wi-Fi, local network access, and available storage."
            }
        }
    }
}
