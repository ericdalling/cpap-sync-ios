import SwiftUI
import UIKit
import UniformTypeIdentifiers
import CPAPSyncCore

struct ContentView: View {
    private enum CardAction: Equatable { case sync, list, benchmark, conditionalCheck }

    @State private var status = "Tap Start Sync to check the card and join its Wi-Fi if needed."
    @State private var showWiFiSettings = false
    @State private var actionNeedingSetup: CardAction?
    @State private var restartAfterSetup = false
    @State private var entries: [CardEntry] = []
    @State private var report = SyncReport()
    @State private var transferProgress = SyncTransferProgress()
    @State private var operation: Task<Void, Never>?
    @State private var activeCardAction: CardAction?
    @State private var pickingExport = false
    @State private var resetConfirmation = false
    @AppStorage("syncDestinationBookmark") private var destinationBookmark: Data?
    @AppStorage("fastHistoricalSync") private var fastHistoricalSync = false
    @State private var selectDestination = false
    @State private var pickerStartsSync = false
    @State private var networkSummary = "No measurements yet"
    @State private var benchmarkSummary = ""
    @State private var benchmarkCopied = false
    @State private var benchmarkStatus: String?
    @State private var conditionalStatus: String?
    @State private var conditionalReport: String?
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
                        actionNeedingSetup = nil
                        showWiFiSettings = true
                    }
                    .disabled(operation != nil)
                    Text(status)
                        .accessibilityIdentifier("syncStatus")
                    Button("Test connection / list root") {
                        beginList()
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
                    Toggle("Fast historical sync", isOn: $fastHistoricalSync)
                        .disabled(operation != nil)
                    if report.inventoryComplete {
                        Text("Queued after scan: \(report.plannedDownloads) · Older copies awaiting verification: \(report.deferredHistorical)")
                            .accessibilityIdentifier("syncInventoryCounts")
                    }
                    Text("Fast mode skips matching indexed history and leaves older unverified copies for a separate check. Turn it off to verify every file or after changing cards.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Start Sync", action: beginSync)
                    .accessibilityIdentifier("syncButton")
                    .disabled(operation != nil)
                    syncProgressRow
                    Button("Cancel sync") { operation?.cancel() }
                        .disabled(activeCardAction != .sync)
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

                Section("CPAP insights") {
                    if let destinationBookmark {
                        NavigationLink("Nightly usage") {
                            NightlyUsageView(bookmark: destinationBookmark)
                        }
                        .disabled(operation != nil)
                    } else {
                        Text("Choose a Files folder to preview a synced summary.")
                    }
                }

                Section("Sync performance") {
                    Text(report.diagnosticSummary + "\n" + networkSummary)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                    if syncStarted != nil { Text("Live elapsed: \(Int(syncClock)) seconds") }
                    Button("Copy sync report") {
                        UIPasteboard.general.string = report.diagnosticSummary + "\n" + networkSummary
                    }
                }

                Section("Read-only network benchmark") {
                    Text("Samples up to 32 data files in randomized concurrency order; discards downloaded bytes and does not change the backup.")
                        .font(.footnote)
                    if let benchmarkStatus {
                        Text(benchmarkStatus).accessibilityIdentifier("benchmarkStatus")
                    }
                    Button("Run network benchmark", action: beginBenchmark)
                        .disabled(operation != nil)
                    if activeCardAction == .benchmark {
                        Button("Cancel benchmark") { operation?.cancel() }
                    }
                    if !benchmarkSummary.isEmpty {
                        Button("Copy benchmark report") {
                            UIPasteboard.general.string = benchmarkSummary
                            benchmarkCopied = true
                        }
                        if benchmarkCopied {
                            Text("Benchmark report copied.").font(.footnote)
                        }
                    }
                    Text(benchmarkSummary.isEmpty ? "Not run" : benchmarkSummary)
                        .font(.footnote)
                        .textSelection(.enabled)
                }

                Section("Read-only card change check") {
                    Text("Tests one small recording to see if the card can say it is unchanged without sending it again. It doesn’t sync or save any files.")
                        .font(.footnote)
                    Button("Check whether the card supports faster repeats", action: beginConditionalCheck)
                        .disabled(operation != nil)
                    if activeCardAction == .conditionalCheck {
                        Button("Cancel card check") { operation?.cancel() }
                    }
                    if let conditionalStatus { Text(conditionalStatus).font(.footnote) }
                    if let conditionalReport {
                        Button("Copy card check result") { UIPasteboard.general.string = conditionalReport }
                    }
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
            #if DEBUG && targetEnvironment(simulator)
            .task {
                // Only the simulator test supplies this synthetic fixture.
                if let encoded = ProcessInfo.processInfo.environment["CPAP_UI_TEST_STR"],
                   let fixture = Data(base64Encoded: encoded) {
                    let folder = URL.documentsDirectory.appendingPathComponent("Synthetic CPAP Backup", isDirectory: true)
                    do {
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        try fixture.write(to: folder.appendingPathComponent("STR.edf"), options: .atomic)
                        guard Bundle.main.object(forInfoDictionaryKey: "UIFileSharingEnabled") as? Bool == true,
                              Bundle.main.object(forInfoDictionaryKey: "LSSupportsOpeningDocumentsInPlace") as? Bool == true else {
                            status = "Simulator fixture exists but Files sharing is not enabled."
                            return
                        }
                        status = "Simulator fixture ready."
                    } catch {
                        status = "Could not seed simulator fixture."
                    }
                }
            }
            #endif
            .navigationTitle("CPAP Sync")
            .sheet(isPresented: $showWiFiSettings, onDismiss: {
                let resume = restartAfterSetup ? actionNeedingSetup : nil
                restartAfterSetup = false
                actionNeedingSetup = nil
                switch resume {
                case .some(.sync): beginSync()
                case .some(.list): beginList()
                case .some(.benchmark): beginBenchmark()
                case .some(.conditionalCheck): beginConditionalCheck()
                case nil: break
                }
            }) {
                CardWiFiSettings {
                    restartAfterSetup = actionNeedingSetup != nil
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
                        transferProgress = SyncTransferProgress()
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

    @ViewBuilder
    private var syncProgressRow: some View {
        if let queue = transferProgress.queue {
            if queue.total == 0 {
                Text("No downloads queued after the scan.")
                    .font(.subheadline)
                    .accessibilityIdentifier("syncProgressEmpty")
            } else if activeCardAction == .sync {
                ProgressView(value: Double(queue.completed), total: Double(queue.total)) {
                    Text("Downloading queued files")
                } currentValueLabel: {
                    Text("\(queue.completed) of \(queue.total) files complete")
                        .monospacedDigit()
                }
                .accessibilityLabel("Sync download progress")
                .accessibilityValue("\(queue.completed) of \(queue.total) files complete")
                .accessibilityIdentifier("syncDownloadProgress")
            } else {
                Text("\(queue.completed) of \(queue.total) queued downloads complete")
                    .font(.subheadline)
                    .monospacedDigit()
                    .accessibilityIdentifier("syncDownloadResult")
            }
        } else if activeCardAction == .sync {
            if syncStarted == nil {
                ProgressView("Connecting to the card…")
                    .accessibilityIdentifier("syncConnectingProgress")
            } else {
                ProgressView {
                    VStack(alignment: .leading) {
                        Text("Scanning card and folder…")
                        Text("\(report.directories) folders scanned · \(report.skipped) transfers skipped")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                .accessibilityIdentifier("syncScanProgress")
            }
        }
    }

    @MainActor
    private func syncToFiles(_ directory: URL) {
        guard operation == nil else {
            directory.stopAccessingSecurityScopedResource()
            return
        }
        start(for: .sync) {
            defer { directory.stopAccessingSecurityScopedResource() }
            do {
                try await withCardConnection(for: .sync) {
                    let useFastMode = fastHistoricalSync
                    status = "Scanning the card and selected folder…"
                    await client.diagnostics.reset()
                    try Task.checkCancellation()
                    syncStarted = ProcessInfo.processInfo.systemUptime
                    defer { syncStarted = nil }
                    let indexDirectory = backup.deletingLastPathComponent()
                        .appendingPathComponent("SelectedFolderIndexes", isDirectory: true)
                    report = try await CardSync(client: client).sync(
                        toSelectedFolder: directory, indexDirectory: indexDirectory,
                        options: SyncOptions(trustHistoricalMetadata: useFastMode)) { update in
                        await MainActor.run {
                            report = update
                            transferProgress.observe(inventoryComplete: update.inventoryComplete,
                                                     totalDownloads: update.downloaded,
                                                     plannedDownloads: update.plannedDownloads)
                            if update.inventoryComplete {
                                status = update.plannedDownloads == 0
                                    ? "No downloads queued after the scan." : "Syncing newest nights first…"
                            }
                        }
                    }
                    try Task.checkCancellation()
                }
                status = report.deferredHistorical == 0
                    ? "Sync complete. Your files are in the selected folder."
                    : "Sync finished. \(report.deferredHistorical) older copies still need verification."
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
    private func beginList() {
        start(for: .list) {
            try await withCardConnection(for: .list) {
                entries = try await client.list()
                status = "Connected. Found \(entries.count) root entries."
            }
        }
    }

    @MainActor
    private func beginBenchmark() {
        start(for: .benchmark) {
            benchmarkSummary = ""
            benchmarkCopied = false
            try await withCardConnection(for: .benchmark) {
                let probe = EZShareClient()
                setStatus("Finding sample files…", for: .benchmark)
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
                guard !samples.isEmpty else { setStatus("No eligible sample files found.", for: .benchmark); return }
                var lines = [String(format: "Discovery: %.2fs", discovery)]
                for (index, width) in [1, 2, 4, 8].shuffled().enumerated() {
                    setStatus("Round \(index + 1) of 4: \(width) concurrent downloads…", for: .benchmark)
                    try Task.checkCancellation()
                    let probe = EZShareClient(transport: LocalCardTransport(maxConnections: width))
                    await probe.diagnostics.reset()
                    let start = ProcessInfo.processInfo.systemUptime
                    let pass = try await CardBenchmark.run(samples: samples, concurrentDownloads: width, client: probe)
                    let seconds = ProcessInfo.processInfo.systemUptime - start
                    lines.append(String(format: "%d concurrent: %d/%d files, %d failed, %d bytes, %.2fs, %.2f KB/s",
                                        width, pass.completed, samples.count, pass.failed, pass.bytes, seconds,
                                        Double(pass.bytes) / max(seconds, 0.001) / 1000))
                    lines.append(await probe.diagnostics.summary())
                    benchmarkSummary = lines.joined(separator: "\n")
                    benchmarkCopied = false
                }
                benchmarkSummary += "\nDiscovery HTTP: " + (await probe.diagnostics.summary())
                benchmarkCopied = false
                setStatus("Benchmark complete.", for: .benchmark)
            }
        }
    }

    @MainActor
    private func beginConditionalCheck() {
        start(for: .conditionalCheck) {
            conditionalReport = nil
            try await withCardConnection(for: .conditionalCheck) {
                setStatus("Checking one small recording…", for: .conditionalCheck)
                do {
                    conditionalReport = try await CardConditionalProbe.run().rawValue
                } catch {
                    try Task.checkCancellation()
                    conditionalReport = "Conditional check: the sample could not be read within the check limits. No conclusion."
                }
                if let conditionalReport { setStatus(conditionalReport, for: .conditionalCheck) }
            }
        }
    }

    @MainActor
    private func withCardConnection(for action: CardAction, transfer: () async throws -> Void) async throws {
        try await CardWiFi.flow().run(stage: { stage in
            switch stage {
            case .checking: setStatus("Checking the local card…", for: action)
            case .requestingJoin: setStatus("Waiting for iOS to join the card’s Wi-Fi…", for: action)
            case .waitingForCard: setStatus("Wi-Fi checked. Waiting for the card to respond…", for: action)
            }
        }, transfer: transfer)
    }

    @MainActor
    private func setStatus(_ message: String, for action: CardAction) {
        status = message
        if action == .benchmark { benchmarkStatus = message }
        if action == .conditionalCheck { conditionalStatus = message }
    }

    @MainActor
    private func start(for action: CardAction, _ work: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        if action == .sync {
            report = SyncReport()
            transferProgress = SyncTransferProgress()
        }
        activeCardAction = action
        setStatus("Working…", for: action)
        operation = Task {
            defer {
                activeCardAction = nil
                operation = nil
            }
            do {
                try await work()
            } catch is CancellationError {
                setStatus(action == .sync ? "Cancelled. Previously downloaded complete files were retained." : "Cancelled.", for: action)
            } catch CardConnectionError.setupRequired {
                setStatus(CardConnectionError.setupRequired.localizedDescription, for: action)
                actionNeedingSetup = action
                showWiFiSettings = true
            } catch let error as CardConnectionError {
                setStatus(error.localizedDescription, for: action)
            } catch let error as CardError {
                setStatus(error.localizedDescription, for: action)
            } catch is SyncFailure where action == .sync {
                setStatus("Sync incomplete. Completed files were kept. Tap Start Sync to try again.", for: action)
            } catch {
                setStatus("Could not complete the operation. Check Wi-Fi, local network access, and available storage.", for: action)
            }
        }
    }
}

private struct NightlyUsageView: View {
    let bookmark: Data
    @State private var nights: [STRUsageReader.Night] = []
    @State private var range = 7
    @State private var status = "Reading your backup…"
    @State private var exporting = false
    @State private var document = UsageCSV(text: "")
    #if DEBUG && targetEnvironment(simulator)
    @State private var simulatorReadback = ""
    #endif
    private var selected: [STRUsageReader.Night] { Array(nights.suffix(range)) }

    var body: some View {
        List {
            Section {
                #if DEBUG && targetEnvironment(simulator)
                if ProcessInfo.processInfo.environment["CPAP_UI_TEST_STR"] != nil {
                    Text("Simulator CSV readback")
                        .accessibilityIdentifier("simulatorCSVReadback")
                        .accessibilityValue(Text(simulatorReadback))
                }
                #endif
                Text("Experimental ResMed preview. This shows recorded mask-on time, not time asleep. Dates are the start of the device’s noon-to-noon period.")
                    .font(.footnote)
                if !status.isEmpty { Text(status) }
                if !nights.isEmpty {
                    Picker("Latest nights in backup", selection: $range) {
                        Text("7 nights").tag(7)
                        Text("30 nights").tag(30)
                    }
                    .pickerStyle(.segmented)
                }
            }
            if !selected.isEmpty {
                Section("Preview") {
                    ForEach(Array(selected.reversed()), id: \.therapyDate) { night in
                        HStack {
                            Text(night.therapyDate)
                            Spacer()
                            Text(night.usageMinutes.map { "\($0) min" } ?? "Unavailable")
                            if night.coverage == .partial { Text("Partial") }
                        }
                    }
                }
                Section("Export for ChatGPT") {
                    Text("The dates, usage and coverage shown above are the full export. Saving does not send anything to ChatGPT. Attaching the file later shares a copy of sensitive health information.")
                        .font(.footnote)
                    Text("Example: What usage patterns do you see, and what should I ask my clinician?")
                        .font(.footnote)
                    Button("Save summary CSV") {
                        document = UsageCSV(text: CSVUsageExport.render(Array(selected.reversed())))
                        #if DEBUG && targetEnvironment(simulator)
                        simulatorReadback = ""
                        #endif
                        exporting = true
                    }
                }
            }
        }
        .navigationTitle("Nightly usage")
        .task {
            let savedBookmark = bookmark
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    let folder = try FilesSyncDestination.resolve(savedBookmark)
                    guard folder.startAccessingSecurityScopedResource() else {
                        throw FilesSyncDestination.AccessError.unavailable
                    }
                    defer { folder.stopAccessingSecurityScopedResource() }
                    let file = folder.appendingPathComponent("STR.edf")
                    let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true,
                          let size = values.fileSize, (256...16_777_216).contains(size) else {
                        throw STRUsageReader.ReadError.unsupported
                    }
                    let handle = try FileHandle(forReadingFrom: file)
                    defer { try? handle.close() }
                    return try STRUsageReader.read(handle.read(upToCount: 16_777_217) ?? Data())
                }.value
                guard !Task.isCancelled else { return }
                nights = result
                status = result.isEmpty ? "No nights found." : ""
            } catch {
                guard !Task.isCancelled else { return }
                status = "No readable, supported STR.edf summary was found. Your backup has not changed."
            }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .commaSeparatedText,
                      defaultFilename: "cpap-nightly-usage-\(range)-nights") { result in
            if case .failure = result { status = "Couldn’t save the CSV. Try another Files folder." }
            #if DEBUG && targetEnvironment(simulator)
            // Test-only: reopen the persisted file under the originally picked Files bookmark.
            // Do not read the in-memory document, a temporary file, or the synthetic fixture.
            if ProcessInfo.processInfo.environment["CPAP_UI_TEST_STR"] != nil, case let .success(savedURL) = result {
                do {
                    let expectedName = "cpap-nightly-usage-\(range)-nights.csv"
                    guard savedURL.lastPathComponent == expectedName else {
                        throw CocoaError(.fileReadUnknown)
                    }
                    let folder = try FilesSyncDestination.resolve(bookmark)
                    guard folder.startAccessingSecurityScopedResource() else {
                        throw FilesSyncDestination.AccessError.unavailable
                    }
                    defer { folder.stopAccessingSecurityScopedResource() }
                    let saved = folder.appendingPathComponent(expectedName, isDirectory: false)
                    let bytes = try Data(contentsOf: saved, options: .uncached)
                    simulatorReadback = bytes.base64EncodedString()
                } catch {
                    simulatorReadback = "Readback failed: \(error.localizedDescription)"
                }
            }
            #endif
        }
    }
}

private struct UsageCSV: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }
    let text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.text = text
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
