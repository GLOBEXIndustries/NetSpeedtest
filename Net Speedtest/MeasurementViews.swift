import Charts
import CoreTransferable
import MapKit
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Center readable form rows on the inner display while keeping native scrolling
/// and full-width navigation. The map and exported share card keep their canvas.
private struct ReadableFormLayout: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        GeometryReader { geometry in
            content.safeAreaPadding(.horizontal, max(0, (geometry.size.width - 840) / 2))
        }
        #else
        content
        #endif
    }
}

extension View {
    func readableFormLayout() -> some View { modifier(ReadableFormLayout()) }
}

/// Stopping requires a continuous press; a tap or an interrupted hold has no effect.
struct HoldToStopButton: View {
    let action: () -> Void

    var body: some View {
        Button("Hold to stop test", action: action)
            .buttonStyle(HoldToStopButtonStyle())
    }
}

/// Replace the standard button interaction rather than adding a competing
/// recognizer to a button that still handles ordinary presses itself.
private struct HoldToStopButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoldToStopButtonBody(action: configuration.trigger)
    }
}

private struct HoldToStopButtonBody: View {
    let action: () -> Void
    @EnvironmentObject private var theme: AppTheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isEnabled) private var isEnabled
    @GestureState private var isHolding = false
    @State private var holdProgress: CGFloat = 0

    private let holdDuration: TimeInterval = 3

    var body: some View {
        VStack(spacing: 6) {
            Text(isHolding ? "KEEP HOLDING TO STOP" : "HOLD TO STOP (3s)")
                .font(.headline)
                .multilineTextAlignment(.center)

            GeometryReader { geometry in
                Capsule()
                    .fill(theme.buttonText.opacity(0.25))
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(theme.buttonText)
                            .frame(width: geometry.size.width * holdProgress)
                    }
            }
            .frame(height: 3)
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 50)
        .background(theme.stopAction)
        .foregroundColor(theme.buttonText)
        .cornerRadius(12)
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .gesture(
            LongPressGesture(minimumDuration: holdDuration, maximumDistance: 20)
                .updating($isHolding) { pressing, state, _ in
                    state = pressing
                }
                .onEnded { completed in
                    guard completed, isEnabled, scenePhase == .active else { return }
                    action()
                }
        )
        .onChange(of: isHolding) { _, pressing in
            // Gesture state resets on both release and cancellation. It is
            // presentation-only: completion never depends on reset ordering.
            withAnimation(pressing ? .linear(duration: holdDuration) : nil) {
                holdProgress = pressing ? 1 : 0
            }
        }
        // Replacing the gesture prevents a hold from surviving an app interruption.
        .id(scenePhase)
        .onDisappear { holdProgress = 0 }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Hold to stop test, three seconds")
        .accessibilityHint("Touch and hold for three seconds. Releasing early keeps the test running.")
    }
}

/// Keep labels and values together at every display width and text size.
struct AdaptiveMetricRow<Value: View>: View {
    let title: String
    private let value: Value
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(_ title: String, @ViewBuilder value: () -> Value) {
        self.title = title
        self.value = value()
    }

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 16) {
                        Text(title).fixedSize()
                        Spacer(minLength: 8)
                        value.fixedSize(horizontal: true, vertical: false)
                            .multilineTextAlignment(.trailing)
                    }
                    stacked
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
            value.multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct TestProfileLibraryView: View {
    let applyProfile: (TestProfile) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                ForEach(TestProfile.builtIn) { profile in
                    Button {
                        applyProfile(profile)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(profile.name)
                                .foregroundStyle(.primary)
                            Text(profileSummary(profile))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("Fixed Test Profiles")
            } footer: {
                Text("Profiles set only the values listed here. Your selected 5G traffic class is never changed by a profile.")
            }

            NavigationLink("Manual Concurrency Sweep") {
                ManualConcurrencySweepView()
            }
        }
        .readableFormLayout()
        .navigationTitle("Test Profiles")
    }

    private func profileSummary(_ profile: TestProfile) -> String {
        let background = profile.useBackgroundDownloader ? "Background" : "Foreground"
        let route = profile.recordRoute ? "Route recording" : "No route recording"
        return "\(profile.durationMinutes) min, \(profile.parallelDownloads) streams, \(background), \(route)"
    }
}

struct ManualConcurrencySweepView: View {
    @ObservedObject private var manager = FlamethrowerManager.shared
    @ObservedObject private var sessions = MeasurementSessionStore.shared
    @EnvironmentObject private var theme: AppTheme
    @State private var selectedStreamCount = 1
    @State private var urlText = ""
    @State private var durationMinutes = 1
    @State private var showInvalidURLAlert = false

    private let streamCounts = [1, 2, 4, 8, 12, 24]
    private let durations = [1, 2, 5, 10, 15, 30, 60]

    private var selectedURL: URL? {
        manager.normalizedTestURL(from: urlText)
    }

    var body: some View {
        let points = SweepPoint.results(for: selectedURL, sessions: sessions.sessions)
        List {
            Section {
                TextField("Source Data URL", text: $urlText)
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    #endif
                    .disabled(manager.isStarting)

                Picker("Duration Per Point", selection: $durationMinutes) {
                    ForEach(durations, id: \.self) { duration in
                        Text("\(duration) minute\(duration == 1 ? "" : "s")").tag(duration)
                    }
                }
                .disabled(manager.isStarting)

                Picker("Parallel Downloads", selection: $selectedStreamCount) {
                    ForEach(streamCounts, id: \.self) { count in
                        Text("\(count) streams").tag(count)
                    }
                }
                .disabled(manager.isStarting)

                if manager.isRunning {
                    HoldToStopButton {
                        manager.extinguish()
                    }
                } else if manager.isStarting {
                    Button("Cancel Start") { manager.extinguish() }
                } else if manager.isFinishing {
                    ProgressView("Saving Result…")
                } else {
                    Button("Start \(selectedStreamCount)-Stream Test") {
                        if let selectedURL {
                            manager.startManualConcurrencySweep(
                                url: selectedURL,
                                durationMinutes: durationMinutes,
                                streams: selectedStreamCount
                            )
                        } else {
                            showInvalidURLAlert = true
                        }
                    }
                }
            } header: {
                Text("Fixed Stream Test")
            } footer: {
                Text("Runs one fixed-concurrency test at a time and records it directly in the saturation curve. No adaptive parallelism is used.")
            }

            Section("Saturation Curve") {
                if selectedURL == nil {
                    Text("Enter a valid source URL to see its sweep results.")
                        .foregroundStyle(.secondary)
                } else if points.isEmpty {
                    Text("Run a fixed-stream test for this URL to build the curve.")
                        .foregroundStyle(.secondary)
                } else {
                    Chart {
                        ForEach(points) { point in
                            LineMark(
                                x: .value("Streams", point.streams),
                                y: .value("Peak", point.peakBps)
                            )
                            .foregroundStyle(theme.accent)
                            PointMark(
                                x: .value("Streams", point.streams),
                                y: .value("Peak", point.peakBps)
                            )
                            .foregroundStyle(theme.accent)
                            .annotation(position: .top) {
                                Text(ThroughputFormatting.compactBitsPerSecondText(point.peakBps))
                                    .font(.caption2)
                            }
                        }
                    }
                    .chartYScale(domain: 0...max(1, points.map(\.peakBps).max() ?? 1) * 1.15)
                    .chartYAxis {
                        AxisMarks { value in
                            AxisValueLabel {
                                if let bps = value.as(Double.self) {
                                    Text(ThroughputFormatting.compactBitsPerSecondText(bps))
                                }
                            }
                        }
                    }
                    .frame(height: 210)
                }
            }
        }
        .readableFormLayout()
        .navigationTitle("Concurrency Sweep")
        .onAppear {
            sessions.reload()
            if urlText.isEmpty {
                urlText = ShortcutCommandStore.loadPreferredStartConfiguration().urlString ?? ""
            }
        }
        .alert("Invalid URL", isPresented: $showInvalidURLAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Enter a valid http or https source URL before starting a sweep test.")
        }
    }
}

private struct SweepPoint: Identifiable {
    let streams: Int
    let peakBps: Double
    var id: Int { streams }

    static func results(for sourceURL: URL?, sessions: [MeasurementSession]) -> [Self] {
        guard let sourceURL = sourceURL?.absoluteString else { return [] }
        var latestByStreams: [Int: MeasurementSession] = [:]
        for session in sessions {
            guard session.sourceURL == sourceURL,
                  session.profileName?.hasPrefix("Concurrency Sweep - ") == true,
                  (1...24).contains(session.parallelDownloads),
                  session.totalTransferredBytes > 0,
                  session.peakThroughputBps.isFinite, session.peakThroughputBps > 0,
                  (session.recordedSampleCount ?? session.samples.count) > 0 else { continue }
            // A legacy failed transfer could be recorded as stopped early.
            guard session.completionReason == .completed ||
                    ((session.completionReason == .stoppedEarly || session.completionReason == nil) &&
                     (session.totalFailureCount ?? session.failures.count) == 0) else { continue }
            let streams = session.parallelDownloads
            if let latest = latestByStreams[streams], latest.endedAt >= session.endedAt { continue }
            latestByStreams[streams] = session
        }
        return latestByStreams.map { Self(streams: $0.key, peakBps: $0.value.peakThroughputBps) }
            .sorted { $0.streams < $1.streams }
    }
}

struct EndpointInspectorView: View {
    @ObservedObject private var inspector = FlamethrowerManager.shared.endpointInspector
    @ObservedObject private var preflightInspector = FlamethrowerManager.shared.preflightInspector
    @State private var urlInput: String

    init(url: URL?) {
        _urlInput = State(initialValue: url?.absoluteString ?? "")
    }

    private var url: URL? {
        ShortcutCommandStore.normalizedURL(from: urlInput)
    }

    private var latestResult: EndpointInspection? {
        guard let url else { return nil }
        return [inspector.latestInspection, preflightInspector.latestInspection]
            .compactMap { $0 }
            .filter { $0.originalURL == url.absoluteString }
            .max { $0.inspectedAt < $1.inspectedAt }
    }

    var body: some View {
        List {
            Section {
                TextField("Endpoint URL", text: $urlInput)
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                    .disabled(inspector.isInspecting)

                Button(inspector.isInspecting ? "Inspecting..." : "Inspect Endpoint") {
                    if let url {
                        FlamethrowerManager.shared.inspectEndpoint(url)
                    }
                }
                .disabled(url == nil || inspector.isInspecting)
            } header: {
                Text("Endpoint")
            } footer: {
                Text("A lightweight HEAD request checks HTTP/3, redirects, headers, and byte-range support.")
            }

            if let result = latestResult {
                Section("Result") {
                    inspectorRow("HTTP Status", result.statusCode.map(String.init) ?? "Unavailable")
                    inspectorRow("Final URL", result.finalURL ?? "Unavailable")
                    inspectorRow("Protocol", result.protocolName ?? "Unavailable")
                    inspectorRow("QUIC", result.quicStatus)
                    inspectorRow("Redirects", "\(result.redirectCount)")
                    inspectorRow("Byte Ranges", result.supportsByteRanges ? "Supported" : "Not advertised")
                    inspectorRow("Content Length", result.contentLength.map { ThroughputFormatting.gigabytesText(bytes: $0) } ?? "Unknown")
                    inspectorRow("Content Encoding", result.contentEncoding ?? "Identity or unspecified")
                    inspectorRow("Cache Control", result.cacheControl ?? "Unspecified")
                    inspectorRow("Cookies", result.setsCookies ? "Set-Cookie present" : "None observed")
                    inspectorRow("Server", result.server ?? "Unspecified")
                    if result.isCloudflare {
                        inspectorRow("CF Cache Status", result.cfCacheStatus ?? "Unspecified")
                        inspectorRow("Cloudflare Edge Datacenter", result.cfEdgeDatacenter ?? "Unspecified")
                    }
                    inspectorRow("Assessment", result.assessment)
                    if let error = result.errorDescription {
                        inspectorRow("Error", error)
                    }
                }
            }
        }
        .readableFormLayout()
        .navigationTitle("Endpoint Inspector")
    }

    @ViewBuilder
    private func inspectorRow(_ title: String, _ value: String) -> some View {
        AdaptiveMetricRow(title) {
            Text(value)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }
}

private extension UTType {
    static let measurementHistoryBackup = UTType(exportedAs: "com.globexindustries.net-speedtest.history-backup", conformingTo: .data)
}

private struct MeasurementHistoryBackupFile: Transferable {
    let url: URL
    let sessionCount: Int

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .measurementHistoryBackup) { backup in
            SentTransferredFile(backup.url)
        }
        // SwiftUI creates its file wrapper before applying fileExporter's
        // defaultFilename. Give that wrapper a valid name too (iOS 27).
        .suggestedFileName { backup in backup.url.lastPathComponent }
    }

    func cleanUp() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

struct HistorySaveErrorView: View {
    @ObservedObject private var store = MeasurementSessionStore.shared

    var body: some View {
        if let error = store.saveError {
            Section("Test Not Saved") {
                Text(error)
                    .foregroundStyle(.red)
                Button("Retry Saving") { store.retryUnsavedSessionsInBackground() }
            }
        }
    }
}

struct MeasurementHistoryView: View {
    @ObservedObject private var store = MeasurementSessionStore.shared
    @State private var archiveDocument: MeasurementHistoryBackupFile?
    @State private var isWorkingWithArchive = false
    @State private var isExportingArchive = false
    @State private var isImportingArchive = false
    @State private var archiveMessage: String?
    @State private var gpsCleanupMessage: String?
    @State private var archiveError: String?
    @State private var historyDeletion: HistoryDeletion?

    private enum HistoryDeletion {
        case clearHistory, purgeRecoveryCopies

        var title: String {
            switch self {
            case .clearHistory: "Clear Test History?"
            case .purgeRecoveryCopies: "Delete Local Recovery Copies?"
            }
        }

        var actionTitle: String {
            switch self {
            case .clearHistory: "Clear History"
            case .purgeRecoveryCopies: "Delete Local Copies"
            }
        }

        var message: String {
            switch self {
            case .clearHistory:
                "This deletes the tests listed in History. GPS Undo, legacy migration backups, and temporary exports may still contain test data on this device."
            case .purgeRecoveryCopies:
                "This deletes GPS Undo, legacy migration backups, and temporary exports stored by Net Speedtest on this device."
            }
        }
    }

    var body: some View {
        List {
            HistorySaveErrorView()
            Section {
                NavigationLink {
                    AllDriveTestsMapView()
                } label: {
                    Label("All Drive Tests Map", systemImage: "map")
                }
            } footer: {
                Text("Overlay every saved test with captured location points on one color-coded throughput map.")
            }

            Section {
                Button {
                    cleanGPSHistory(undo: false)
                } label: {
                    Label("Clean GPS History", systemImage: "location.slash")
                }
                .disabled(!store.sessions.contains { $0.routePointCount > 0 })
                if store.gpsCleanupUndoAvailable {
                    Button {
                        cleanGPSHistory(undo: true)
                    } label: {
                        Label("Undo Last GPS Cleanup", systemImage: "arrow.uturn.backward")
                    }
                }
                if let gpsCleanupMessage {
                    Text(gpsCleanupMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("GPS Quality")
            } footer: {
                Text("Automatically removes invalid locations, accuracy worse than 500 m, stale fixes, and short impossible jumps. Keeps every test and speed measurement. Long recording gaps remain as breaks on maps. Undo is kept on this device for the most recent cleanup, including after restarting the app.")
            }

            Section {
                Button {
                    prepareHistoryArchive()
                } label: {
                    Label("Export All History to Files", systemImage: "square.and.arrow.up")
                }
                .disabled(store.sessions.isEmpty)

                Button {
                    isImportingArchive = true
                } label: {
                    Label("Import History Backup", systemImage: "square.and.arrow.down")
                }

                Button(role: .destructive) {
                    historyDeletion = .purgeRecoveryCopies
                } label: {
                    Label("Delete Local Recovery Copies…", systemImage: "trash")
                }

                if isWorkingWithArchive {
                    ProgressView("Processing history…")
                }
                if let archiveMessage {
                    Text(archiveMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("History Backup")
            } footer: {
                Text("Back up every test already in History, including all saved GPS locations, throughput samples, and connection details. Choose a folder in Files to save your backup. Import restores missing tests without duplicating or replacing existing tests. Older JSON archives are also supported.")
            }

            if store.sessions.isEmpty {
                ContentUnavailableView("No Test Sessions", systemImage: "clock.arrow.circlepath", description: Text("Completed tests are saved here automatically."))
            } else {
                ForEach(store.sessions) { session in
                    NavigationLink {
                        StoredMeasurementSessionDetailView(session: session)
                    } label: {
                        MeasurementSessionRow(session: session)
                    }
                }
                .onDelete { offsets in
                    let sessionsToDelete = offsets.compactMap { index in
                        store.sessions.indices.contains(index) ? store.sessions[index] : nil
                    }
                    sessionsToDelete.forEach(store.delete)
                }
            }

            if let loadWarning = store.loadWarning {
                Section {
                    Text(loadWarning)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .disabled(isWorkingWithArchive)
        .readableFormLayout()
        .navigationTitle("Test History")
        .onAppear {
            store.reload()
        }
        .fileExporter(
            isPresented: $isExportingArchive,
            item: archiveDocument,
            contentTypes: [.measurementHistoryBackup],
            defaultFilename: historyArchiveFilename
        ) { result in
            switch result {
            case .success:
                let count = archiveDocument?.sessionCount ?? 0
                archiveMessage = "Saved a backup of \(count) test\(count == 1 ? "" : "s"), including all recorded locations."
            case .failure(let error):
                if !isArchiveCancellation(error) { archiveError = error.localizedDescription }
            }
            archiveDocument?.cleanUp()
            archiveDocument = nil
        } onCancellation: {
            archiveDocument?.cleanUp()
            archiveDocument = nil
        }
        .fileImporter(
            isPresented: $isImportingArchive,
            allowedContentTypes: [.measurementHistoryBackup, .json],
            allowsMultipleSelection: false
        ) { result in
            importHistoryArchive(result)
        }
        .alert("Test History", isPresented: Binding(
            get: { archiveError != nil },
            set: { if !$0 { archiveError = nil } }
        )) {
            Button("OK", role: .cancel) { archiveError = nil }
        } message: {
            Text(archiveError ?? "")
        }
        .confirmationDialog(
            historyDeletion?.title ?? "", isPresented: Binding(
                get: { historyDeletion != nil }, set: { if !$0 { historyDeletion = nil } }
            ),
            titleVisibility: .visible, presenting: historyDeletion
        ) { deletion in
            Button(deletion.actionTitle, role: .destructive) { deleteHistory(deletion) }
            Button("Cancel", role: .cancel) { }
        } message: { deletion in
            Text(deletion.message)
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                if !store.sessions.isEmpty {
                    Button("Clear History…", role: .destructive) {
                        historyDeletion = .clearHistory
                    }
                    .disabled(isWorkingWithArchive)
                }
            }
        }
    }

    private func deleteHistory(_ deletion: HistoryDeletion) {
        switch deletion {
        case .clearHistory:
            store.deleteAll()
        case .purgeRecoveryCopies:
            do {
                try store.purgeLocalRecoveryCopies()
                gpsCleanupMessage = nil
                archiveMessage = "Removed local test recovery copies."
            } catch {
                archiveError = error.localizedDescription
            }
        }
    }

    private var historyArchiveFilename: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return "net-speedtest-history-\(formatter.string(from: Date()))"
    }

    private func cleanGPSHistory(undo: Bool) {
        isWorkingWithArchive = true
        gpsCleanupMessage = nil
        Task { @MainActor in
            defer { isWorkingWithArchive = false }
            do {
                let result = try await (undo ? store.undoGPSHistoryCleanup() : store.cleanGPSHistory())
                let testCount = "\(result.changedSessionCount) \(result.changedSessionCount == 1 ? "test" : "tests")"
                if undo {
                    gpsCleanupMessage = "Restored GPS locations in \(testCount)."
                    if result.skippedSessionCount > 0 {
                        gpsCleanupMessage! += " Left \(result.skippedSessionCount) deleted or subsequently changed tests untouched."
                    }
                } else if result.removedPointCount == 0 {
                    gpsCleanupMessage = "No low-quality GPS locations found. Your history is unchanged."
                } else {
                    let reasons = GPSCleanupReason.allCases.compactMap { reason -> String? in
                        guard let count = result.reasonCounts[reason], count > 0 else { return nil }
                        return "\(reason.displayName): \(count)"
                    }.joined(separator: "; ")
                    let locationCount = "\(result.removedPointCount) \(result.removedPointCount == 1 ? "location" : "locations")"
                    gpsCleanupMessage = "Removed \(locationCount) from \(testCount). All tests and speed measurements were kept. \(reasons)."
                }
            } catch {
                archiveError = error.localizedDescription
            }
        }
    }

    private func prepareHistoryArchive() {
        archiveMessage = nil
        do {
            let snapshot = try store.prepareHistoryBackup()
            isWorkingWithArchive = true
            Task { @MainActor in
                defer { isWorkingWithArchive = false }
                do {
                    let url = try await Task.detached(priority: .userInitiated) {
                        try snapshot.writeArchive()
                    }.value
                    archiveDocument = MeasurementHistoryBackupFile(url: url, sessionCount: snapshot.records.count)
                    isExportingArchive = true
                } catch {
                    archiveError = error.localizedDescription
                }
            }
        } catch {
            archiveError = error.localizedDescription
        }
    }

    private func importHistoryArchive(_ result: Result<[URL], Error>) {
        archiveMessage = nil
        do {
            guard let sourceURL = try result.get().first else { return }
            isWorkingWithArchive = true
            Task { @MainActor in
                defer { isWorkingWithArchive = false }
                do {
                    let imported = try await store.importHistoryArchiveInBackground(from: sourceURL)
                    archiveMessage = "Imported \(imported.importedSessionCount) test\(imported.importedSessionCount == 1 ? "" : "s"); skipped \(imported.duplicateSessionCount) duplicate\(imported.duplicateSessionCount == 1 ? "" : "s"). \(imported.totalSessionCount) total saved."
                } catch {
                    if !isArchiveCancellation(error) { archiveError = error.localizedDescription }
                }
            }
        } catch {
            if !isArchiveCancellation(error) { archiveError = error.localizedDescription }
        }
    }

    private func isArchiveCancellation(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError
    }

}

private struct MeasurementSessionRow: View {
    let session: MeasurementSession
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(session.profileName ?? session.sourceURL)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            ViewThatFits(in: .horizontal) {
                if !dynamicTypeSize.isAccessibilitySize {
                    HStack(spacing: 12) {
                        Text(session.startedAt, style: .date).fixedSize()
                        Text(ThroughputFormatting.bitsPerSecondText(session.peakThroughputBps))
                            .monospacedDigit().fixedSize()
                        Spacer(minLength: 0)
                        Text(ThroughputFormatting.gigabytesText(bytes: session.totalTransferredBytes))
                            .foregroundStyle(.secondary).fixedSize()
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(session.startedAt, style: .date)
                    Text(ThroughputFormatting.bitsPerSecondText(session.peakThroughputBps))
                        .monospacedDigit()
                    Text(ThroughputFormatting.gigabytesText(bytes: session.totalTransferredBytes))
                        .foregroundStyle(.secondary)
                }
            }
            .font(.footnote)
        }
    }
}

/// Prepared once with the immutable saved result, rather than on every view update.
struct MeasurementSessionDetailSummary: Sendable {
    let routePointCount: Int
    let hasValidRouteCoordinates: Bool
    let medianLocationAccuracyMeters: Double?
    let multipathTelemetryText: String
    let reusedConnectionCount: Int
    let remoteAddresses: String
    let negotiatedProtocols: String

    init(session: MeasurementSession) {
        var routePointCount = 0
        var hasValidRouteCoordinates = false
        var accuracies: [Double] = []
        for sample in session.samples {
            guard let location = sample.location else { continue }
            routePointCount += 1
            hasValidRouteCoordinates = hasValidRouteCoordinates || GPSQualityCleanup.isValidCoordinate(location)
            if let accuracy = location.horizontalAccuracyMeters { accuracies.append(accuracy) }
        }
        accuracies.sort()
        self.routePointCount = routePointCount
        self.hasValidRouteCoordinates = hasValidRouteCoordinates
        medianLocationAccuracyMeters = accuracies.isEmpty ? nil : accuracies[accuracies.count / 2]

        var multipathCount = 0
        var reusedConnectionCount = 0
        var addresses = Set<String>()
        var protocols = Set<String>()
        for transaction in session.connectionTelemetry {
            if transaction.usedMultipath { multipathCount += 1 }
            if transaction.wasReusedConnection { reusedConnectionCount += 1 }
            if let address = transaction.remoteAddress { addresses.insert(address) }
            switch transaction.protocolName {
            case "h3": protocols.insert("HTTP/3 (QUIC)")
            case "h2": protocols.insert("HTTP/2")
            case "http/1.1": protocols.insert("HTTP/1.1")
            case let name?: protocols.insert(name)
            case nil: break
            }
        }
        multipathTelemetryText = "\(multipathCount) / \(session.connectionTelemetry.count)"
        self.reusedConnectionCount = reusedConnectionCount
        negotiatedProtocols = protocols.isEmpty ? "Unavailable" : protocols.sorted().joined(separator: ", ")
        let sortedAddresses = addresses.sorted()
        let displayedAddresses = sortedAddresses.prefix(6)
        let suffix = sortedAddresses.count > displayedAddresses.count ? " and \(sortedAddresses.count - displayedAddresses.count) more" : ""
        remoteAddresses = sortedAddresses.isEmpty ? "Unavailable" : displayedAddresses.joined(separator: ", ") + suffix
    }
}

struct StoredMeasurementSessionDetailView: View {
    let session: MeasurementSession
    @State private var loadedDetail: (session: MeasurementSession, summary: MeasurementSessionDetailSummary)?
    @State private var loadError: String?

    var body: some View {
        Group {
            if let loadedDetail {
                MeasurementSessionDetailView(session: loadedDetail.session, summary: loadedDetail.summary)
            } else if let loadError {
                ContentUnavailableView("Could Not Load Test", systemImage: "exclamationmark.triangle", description: Text(loadError))
            } else {
                ProgressView("Loading Test")
            }
        }
        .task(id: session.id) {
            let source = MeasurementSessionStore.shared.sessionReadSource(session)
            do {
                let loaded = try await Task.detached(priority: .userInitiated) {
                    let session = try source.loadSession()
                    return (session: session, summary: MeasurementSessionDetailSummary(session: session))
                }.value
                try Task.checkCancellation()
                loadedDetail = loaded
            } catch is CancellationError {
            } catch {
                loadError = error.localizedDescription
            }
        }
    }
}

struct MeasurementSessionDetailView: View {
    let session: MeasurementSession
    let summary: MeasurementSessionDetailSummary
    @State private var exportURL: URL?
    @State private var exportError: String?
    @State private var isPreparingExport = false
    #if os(iOS)
    @State private var imageToShare: ResultShareImage?
    @State private var imageShareError: String?
    @State private var includeRouteInShare = false
    @State private var isPreparingImage = false
    #endif

    var body: some View {
        List {
            Section("Share Result") {
                ShareLink(item: ResultShareContent(session: session).text) {
                    Label("Share Text", systemImage: "text.bubble")
                }
                #if os(iOS)
                if summary.hasValidRouteCoordinates {
                    Toggle("Include Drive Test Map", isOn: $includeRouteInShare)
                        .disabled(isPreparingImage)
                    Text("Includes recorded locations in the shared image.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Button {
                    isPreparingImage = true
                } label: {
                    Label("Share Image for Social Media", systemImage: "photo")
                }
                .disabled(isPreparingImage)
                if isPreparingImage {
                    ProgressView(includeRouteInShare ? "Preparing Map and Image…" : "Preparing Image…")
                }
                #endif
            }

            Section("Test Summary") {
                detailRow("Direction", session.profileName == "HTTP PUT Upload" ? "HTTP PUT Upload" : "Download")
                detailRow("Result", session.completionReason?.displayName ?? "Completed")
                detailRow("Elapsed", durationText(session.elapsedDurationSeconds ?? session.endedAt.timeIntervalSince(session.startedAt)))
                detailRow("Peak Throughput", ThroughputFormatting.bitsPerSecondText(session.peakThroughputBps))
                detailRow("Median Throughput", ThroughputFormatting.bitsPerSecondText(session.medianThroughputBps))
                detailRow("95th Percentile Throughput", ThroughputFormatting.bitsPerSecondText(session.p95ThroughputBps))
                detailRow("Total Data", ThroughputFormatting.gigabytesText(bytes: session.totalTransferredBytes))
                detailRow("Time Below 50 Mbps", durationText(session.timeBelowThresholdSeconds))
                detailRow("Interface", session.observedInterface)
                detailRow("Slice", session.networkSlice)
                detailRow("Multipath Mode", session.multipathMode)
                detailRow("Configured Streams", "\(session.parallelDownloads)")
                if let measurement = session.throughputMeasurement {
                    detailRow("Throughput Measurement", measurement)
                }
                detailRow("Background Downloader", session.backgroundDownloaderEnabled ? "On" : "Off")
                if session.routeRecordingEnabled {
                    detailRow("Precise Route Points", "\(summary.routePointCount)")
                    detailRow("Samples Without Location", "\(session.samples.count - summary.routePointCount) / \(session.samples.count)")
                    if let gps = session.routeLocationSummary {
                        detailRow("GPS Fixes Received", "\(gps.fixCount)")
                        if let interval = gps.averageFixIntervalSeconds {
                            detailRow("Average GPS Fix Interval", String(format: "%.2f s", interval))
                            detailRow("Longest GPS Fix Interval", String(format: "%.2f s", gps.longestFixIntervalSeconds))
                            detailRow("Longest GPS Delivery Interval", String(format: "%.2f s", gps.longestDeliveryIntervalSeconds))
                        }
                    }
                    if let medianLocationAccuracyMeters = summary.medianLocationAccuracyMeters {
                        detailRow("Median Location Accuracy", String(format: "%.1f m", medianLocationAccuracyMeters))
                    }
                }
            }

            Section("Network Quality") {
                detailRow("Median RTT", millisecondsText(session.quality.medianRTTMilliseconds))
                detailRow("Jitter", millisecondsText(session.quality.jitterMilliseconds))
                detailRow("Probe Failures", "\(session.quality.failedProbeCount) / \(session.quality.probeCount) (\(percentText(session.quality.probeFailureRate)))")
                detailRow("Last Recovery", millisecondsText(session.quality.lastRecoveryMilliseconds))
                detailRow("Transfer Failures", session.totalFailureCount == nil && session.failures.count == 50
                    ? "50 or more (older result)" : "\(session.totalFailureCount ?? session.failures.count)")
                if (session.totalFailureCount ?? 0) > session.failures.count {
                    detailRow("Retained Failure Details", "First \(session.failures.count)")
                }
            }

            Section("Connection Telemetry") {
                detailRow("Transactions", session.totalTransactionCount == nil && session.connectionTelemetry.count == 500
                    ? "500 or more (older result)" : "\(session.totalTransactionCount ?? session.connectionTelemetry.count)")
                if (session.totalTransactionCount ?? 0) > session.connectionTelemetry.count {
                    detailRow("Retained Transactions", "Latest \(session.connectionTelemetry.count)")
                }
                detailRow("Protocols in Retained Transactions", summary.negotiatedProtocols)
                detailRow("Multipath in Retained Transactions", summary.multipathTelemetryText)
                detailRow("Connection Reused", "\(summary.reusedConnectionCount)")
                detailRow("Remote IPs", summary.remoteAddresses)
            }

            if let endpoint = session.endpointInspection {
                Section("Endpoint Inspection") {
                    detailRow("HTTP Status", endpoint.statusCode.map(String.init) ?? "Unavailable")
                    detailRow("Protocol", endpoint.protocolName ?? "Unavailable")
                    detailRow("QUIC", endpoint.quicStatus)
                    detailRow("Byte Ranges", endpoint.supportsByteRanges ? "Supported" : "Not advertised")
                    detailRow("Redirects", "\(endpoint.redirectCount)")
                    detailRow("Cookies", endpoint.setsCookies ? "Set-Cookie present" : "None observed")
                }
            }

            if session.routeRecordingEnabled {
                Section("Throughput Route") {
                    if summary.routePointCount == 0 {
                        Text("No usable recorded locations are available for this test. GPS cleanup can remove locations while keeping the test and its speed measurements.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        DriveHeatmapView(samples: session.samples)
                            .frame(height: 300)
                        RouteThroughputLegend()
                        Text(summary.routePointCount == 1
                            ? "One precise location was captured before this test ended."
                            : "Route colors show sampled throughput, blending between adjacent recorded points. Missing measurements and locations appear as gaps.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Export") {
                ForEach(MeasurementSessionStore.ExportFormat.allCases) { format in
                    Button("Prepare \(format.displayName)") {
                        isPreparingExport = true
                        exportURL = nil
                        Task { @MainActor in
                            defer { isPreparingExport = false }
                            do {
                                exportURL = try await Task.detached(priority: .userInitiated) {
                                    try MeasurementSessionStore().export(session, as: format)
                                }.value
                            } catch {
                                exportError = error.localizedDescription
                            }
                        }
                    }
                    .disabled(isPreparingExport)
                }
                if isPreparingExport { ProgressView("Preparing Export…") }
                if let exportURL {
                    ShareLink(item: exportURL) {
                        Label("Share Prepared Export", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .readableFormLayout()
        .navigationTitle("Test Result")
        .alert("Could Not Export Test", isPresented: Binding(
            get: { exportError != nil }, set: { if !$0 { exportError = nil } }
        )) {
            Button("OK", role: .cancel) { exportError = nil }
        } message: {
            Text(exportError ?? "")
        }
        #if os(iOS)
        .sheet(item: $imageToShare) { item in
            ResultImageActivityView(image: item.image)
        }
        .task(id: isPreparingImage) {
            guard isPreparingImage else { return }
            defer { isPreparingImage = false }
            do {
                let mapImage = includeRouteInShare
                    ? try await ResultRouteSnapshot.image(samples: session.samples) : nil
                try Task.checkCancellation()
                let renderer = ImageRenderer(
                    content: ResultShareCard(session: session, mapImage: mapImage)
                        .environment(\.colorScheme, .dark)
                )
                renderer.scale = ResultShareCard.renderScale
                guard let image = renderer.uiImage else { throw ResultImageError.renderFailed }
                imageToShare = ResultShareImage(image: image)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                imageShareError = includeRouteInShare
                    ? "The map image could not be prepared. Check your connection and try again, or turn off Include Drive Test Map."
                    : "The image could not be prepared. Please try again or share this result as text."
            }
        }
        .alert("Could Not Create Image", isPresented: Binding(
            get: { imageShareError != nil }, set: { if !$0 { imageShareError = nil } }
        )) {
            Button("OK", role: .cancel) { imageShareError = nil }
        } message: {
            Text(imageShareError ?? "")
        }
        #endif
    }

    @ViewBuilder
    private func detailRow(_ title: String, _ value: String) -> some View {
        AdaptiveMetricRow(title) {
            Text(value)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private func millisecondsText(_ milliseconds: Double?) -> String {
        guard let milliseconds else { return "Unavailable" }
        return String(format: "%.1f ms", milliseconds)
    }

    private func percentText(_ value: Double) -> String {
        String(format: "%.1f%%", value * 100)
    }

    private func durationText(_ seconds: Double) -> String {
        let rounded = Int(seconds.rounded())
        return "\(rounded / 60)m \(rounded % 60)s"
    }
}

private struct ResultShareContent {
    let session: MeasurementSession

    var direction: String { session.profileName == "HTTP PUT Upload" ? "Upload" : "Download" }

    var elapsed: String {
        let seconds = max(0, Int((session.elapsedDurationSeconds ?? session.endedAt.timeIntervalSince(session.startedAt)).rounded()))
        return "\(seconds / 60)m \(seconds % 60)s"
    }

    var date: String { session.endedAt.formatted(date: .abbreviated, time: .shortened) }

    var averageThroughputBps: Double {
        let elapsedSeconds = session.elapsedDurationSeconds ?? session.endedAt.timeIntervalSince(session.startedAt)
        guard elapsedSeconds > 0 else { return 0 }
        return Double(max(0, session.totalTransferredBytes)) * 8 / elapsedSeconds
    }

    var text: String {
        var lines = [
            "Net Speedtest • \(direction)",
            "Peak: \(ThroughputFormatting.bitsPerSecondText(session.peakThroughputBps))",
            "Median: \(ThroughputFormatting.bitsPerSecondText(session.medianThroughputBps))",
            "95th Percentile Throughput: \(ThroughputFormatting.bitsPerSecondText(session.p95ThroughputBps))",
            "Average Throughput: \(ThroughputFormatting.bitsPerSecondText(averageThroughputBps))",
            "Duration: \(elapsed)",
            "Interface: \(session.observedInterface)"
        ]
        if let rtt = session.quality.medianRTTMilliseconds {
            lines.append("Median RTT: \(String(format: "%.1f ms", rtt))")
        }
        lines.append(date)
        return lines.joined(separator: "\n")
    }
}

#if os(iOS)
private struct ResultShareImage: Identifiable {
    let id = UUID()
    let image: UIImage
}

private struct ResultImageActivityView: UIViewControllerRepresentable {
    let image: UIImage

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [image], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) { }
}

private enum ResultImageError: Error {
    case renderFailed
    case noRoute
}

/// A real bitmap is embedded in the card because ImageRenderer does not capture
/// the backing UIView of a live MKMapView.
private enum ResultRouteSnapshot {
    static let size = CGSize(width: 352, height: 360)
    private struct StrokeKey: Hashable {
        var x1: Int
        var y1: Int
        var x2: Int
        var y2: Int
        let color: Int
    }

    static func image(samples: [MeasurementSample]) async throws -> UIImage {
        let preparation = Task.detached(priority: .userInitiated) {
            try RouteMapGeometry.prepare(routes: [RouteHeatmapData.route(for: samples)])
        }
        let geometry = try await withTaskCancellationHandler {
            try await preparation.value
        } onCancel: {
            preparation.cancel()
        }
        try Task.checkCancellation()
        return try await image(geometry: geometry, size: size)
    }

    static func image(geometry: RouteMapGeometry, size: CGSize) async throws -> UIImage {
        try Task.checkCancellation()
        guard geometry.pointCount > 0 else { throw ResultImageError.noRoute }

        let options = MKMapSnapshotter.Options()
        options.region = geometry.region
        options.size = size
        options.traitCollection = UITraitCollection {
            $0.userInterfaceStyle = .light
            // MapKit accepts device display scales, while the final card and
            // route overlay can render at a higher export resolution.
            $0.displayScale = 3
        }
        options.pointOfInterestFilter = .excludingAll
        let snapshotter = MKMapSnapshotter(options: options)
        // Keep a failed tile request from leaving the share button busy forever.
        let timeout = Task {
            try await Task.sleep(for: .seconds(30))
            snapshotter.cancel()
        }
        defer { timeout.cancel() }
        let snapshot = try await withTaskCancellationHandler {
            try await snapshotter.start()
        } onCancel: {
            snapshotter.cancel()
        }
        try Task.checkCancellation()
        let image = draw(geometry: geometry, on: snapshot, size: size)
        try Task.checkCancellation()
        return image
    }

    private static func draw(geometry: RouteMapGeometry, on snapshot: MKMapSnapshotter.Snapshot, size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = ResultShareCard.renderScale
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { output in
            snapshot.image.draw(at: .zero)
            let context = output.cgContext
            let dots = (0..<RouteThroughputScale.paletteSize).map { _ in CGMutablePath() }
            let lines = (0..<RouteThroughputScale.paletteSize).map { _ in CGMutablePath() }
            var seenDots = Set<Int>()
            var seenLines = Set<StrokeKey>()
            // The route is fitted into this small image. Coalesce coincident
            // screen marks without dropping different throughput colors.
            let columns = Int(ceil(size.width / 2)) + 1
            for chunk in geometry.chunks {
                if Task.isCancelled { return }
                for dot in chunk.dots {
                    let point = snapshot.point(for: dot.center.coordinate)
                    guard point.x.isFinite, point.y.isFinite,
                          CGRect(origin: .zero, size: size).insetBy(dx: -3, dy: -3).contains(point) else { continue }
                    let key = ((Int((point.y / 2).rounded()) * columns
                        + Int((point.x / 2).rounded())) * RouteThroughputScale.paletteSize) + dot.band
                    guard seenDots.insert(key).inserted else { continue }
                    dots[dot.band].addEllipse(in: CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4))
                }
                for segment in chunk.segments {
                    let start = snapshot.point(for: segment.start.coordinate)
                    let end = snapshot.point(for: segment.end.coordinate)
                    guard start.x.isFinite, start.y.isFinite, end.x.isFinite, end.y.isFinite else { continue }
                    let count = segment.pieceCount(screenLength: hypot(end.x - start.x, end.y - start.y))
                    for piece in 0..<count {
                        let lower = Double(piece) / Double(count)
                        let upper = Double(piece + 1) / Double(count)
                        let from = CGPoint(x: start.x + (end.x - start.x) * lower,
                                           y: start.y + (end.y - start.y) * lower)
                        let to = CGPoint(x: start.x + (end.x - start.x) * upper,
                                         y: start.y + (end.y - start.y) * upper)
                        let color = segment.paletteIndex(at: (lower + upper) / 2)
                        var key = StrokeKey(x1: Int((from.x / 2).rounded()), y1: Int((from.y / 2).rounded()),
                                            x2: Int((to.x / 2).rounded()), y2: Int((to.y / 2).rounded()), color: color)
                        guard key.x1 != key.x2 || key.y1 != key.y2 else { continue }
                        if key.x1 > key.x2 || (key.x1 == key.x2 && key.y1 > key.y2) {
                            swap(&key.x1, &key.x2)
                            swap(&key.y1, &key.y2)
                        }
                        guard seenLines.insert(key).inserted else { continue }
                        lines[color].move(to: from)
                        lines[color].addLine(to: to)
                    }
                }
            }
            // Save the map's original labels and attribution in the bitmap.
            context.clip(to: CGRect(origin: .zero, size: size))
            for index in dots.indices {
                context.addPath(dots[index])
                context.setFillColor(RouteThroughputScale.colors[index])
                context.fillPath()
            }
            context.setLineWidth(4)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            for index in lines.indices {
                context.addPath(lines[index])
                context.setStrokeColor(RouteThroughputScale.colors[index])
                context.strokePath()
            }
        }
    }
}

private struct ResultShareCard: View {
    let session: MeasurementSession
    let mapImage: UIImage?
    nonisolated static let renderScale: CGFloat = 4

    private var content: ResultShareContent { ResultShareContent(session: session) }
    private let brandGreen = Color("AccentColor")
    private let highlightGreen = Color(red: 0.56, green: 0.92, blue: 0.69)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image("globex")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 140, height: 44)
                Spacer()
                Text("NET\nSPEEDTEST")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .tracking(1)
                    .multilineTextAlignment(.trailing)
            }
            .foregroundStyle(highlightGreen)

            Color.clear.frame(height: 10)

            Text("\(content.direction.uppercased()) RESULT")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .tracking(2)
                .foregroundStyle(Color.white.opacity(0.72))

            Text(ThroughputFormatting.bitsPerSecondText(session.peakThroughputBps))
                .font(.system(size: 44, weight: .bold, design: .rounded))
                .minimumScaleFactor(0.65)
                .lineLimit(1)
                .foregroundStyle(.white)
                .padding(.top, 3)

            Text("PEAK THROUGHPUT")
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .tracking(2)
                .foregroundStyle(highlightGreen)

            Rectangle()
                .fill(Color.white.opacity(0.2))
                .frame(height: 1)
                .padding(.vertical, 8)

            HStack(alignment: .top, spacing: 14) {
                metric("MEDIAN THROUGHPUT", ThroughputFormatting.bitsPerSecondText(session.medianThroughputBps))
                metric("AVERAGE THROUGHPUT", ThroughputFormatting.bitsPerSecondText(content.averageThroughputBps))
            }

            HStack(alignment: .firstTextBaseline) {
                Text("95TH PERCENTILE THROUGHPUT")
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .tracking(0.7)
                    .foregroundStyle(highlightGreen)
                Spacer(minLength: 8)
                Text(ThroughputFormatting.bitsPerSecondText(session.p95ThroughputBps))
                    .font(.system(size: 19, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .padding(.top, 10)

            if let mapImage {
                Text("DRIVE TEST MAP")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .tracking(1.5)
                    .foregroundStyle(highlightGreen)
                    .padding(.top, 10)
                Image(uiImage: mapImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: ResultRouteSnapshot.size.width, height: ResultRouteSnapshot.size.height)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .padding(.top, 6)
                RouteThroughputLegend(compact: true)
                    .foregroundStyle(Color.white.opacity(0.8))
                    .padding(.top, 6)
            } else {
                HStack(alignment: .top, spacing: 14) {
                    metric("MEDIAN RTT", content.session.quality.medianRTTMilliseconds.map { String(format: "%.1f ms", $0) } ?? "—")
                    metric("JITTER", content.session.quality.jitterMilliseconds.map { String(format: "%.1f ms", $0) } ?? "—")
                }
                .padding(.top, 24)
            }

            Spacer(minLength: 10)

            Text("\(content.elapsed)  •  \(session.observedInterface)")
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundStyle(Color.white.opacity(0.82))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(content.date)
                .font(.system(size: 12, design: .rounded))
                .foregroundStyle(Color.white.opacity(0.6))
                .padding(.top, 4)
        }
        .padding(24)
        .frame(width: 400, height: 760)
        .background(
            LinearGradient(colors: [Color(red: 0.02, green: 0.15, blue: 0.11),
                                    Color(red: 0.01, green: 0.05, blue: 0.04)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .overlay(alignment: .top) {
            brandGreen.frame(height: 6)
        }
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .tracking(1)
                .foregroundStyle(highlightGreen)
            Text(value)
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .foregroundStyle(.white)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct AllDriveTestsShareCard: View {
    let mapImage: UIImage
    let sessionCount: Int
    let pointCount: Int
    let dateRange: String
    let hasMissingRoutes: Bool
    static let mapSize = CGSize(width: 352, height: 420)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image("globex")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 140, height: 44)
                Spacer()
                Text("NET\nSPEEDTEST")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .tracking(1)
                    .multilineTextAlignment(.trailing)
            }
            .foregroundStyle(Color("AccentColor"))

            VStack(alignment: .leading, spacing: 4) {
                Text("ALL DRIVE TESTS")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                Text("\(sessionCount.formatted()) test\(sessionCount == 1 ? "" : "s") · \(pointCount.formatted()) route point\(pointCount == 1 ? "" : "s")")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                Text(dateRange)
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(.white.opacity(0.7))
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)

            Image(uiImage: mapImage)
                .resizable()
                .scaledToFit()
                .frame(width: Self.mapSize.width, height: Self.mapSize.height)
                .clipShape(RoundedRectangle(cornerRadius: 10))

            RouteThroughputLegend(compact: true)
                .foregroundStyle(.white.opacity(0.85))

            if hasMissingRoutes {
                Text("Some saved routes could not be loaded. Only the displayed routes are included.")
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(.white.opacity(0.7))
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(width: 400, height: 720)
        .foregroundStyle(.white)
        .background(
            LinearGradient(colors: [Color(red: 0.02, green: 0.15, blue: 0.11),
                                    Color(red: 0.01, green: 0.05, blue: 0.04)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .overlay(alignment: .top) { Color("AccentColor").frame(height: 6) }
    }
}
#endif


/// Uses the exact palette that paints both interactive maps and shared images.
private struct RouteThroughputLegend: View {
    var compact = false
    private let labels = ["0", "50", "150", "500", "1,000", "2,000+"]

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 6) {
            Text("Throughput (Mbps)")
                .font(compact ? .system(size: 9, weight: .medium) : .caption)
            LinearGradient(
                colors: RouteThroughputScale.colors.map { Color(cgColor: $0) },
                startPoint: .leading, endPoint: .trailing
            )
            .frame(height: compact ? 8 : 12)
            .clipShape(Capsule())
            GeometryReader { geometry in
                ForEach(labels.indices, id: \.self) { index in
                    Text(labels[index])
                        .font(.system(size: compact ? 8 : 10, design: .monospaced))
                        .frame(width: 60, alignment: index == 0 ? .leading : (index == labels.count - 1 ? .trailing : .center))
                        .position(x: max(30, min(geometry.size.width - 30,
                            geometry.size.width * Double(index) / Double(labels.count - 1))), y: 6)
                }
            }
            .frame(height: 13)
            if !compact {
                Text("Fixed scale with more detail at lower speeds. 2,000 Mbps and above use the top color.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Throughput color scale in megabits per second. Red 0, orange 50, yellow 150, green 500, teal 1,000, blue 2,000 or higher. The scale gives more detail at lower speeds.")
    }
}

struct AllDriveTestsMapView: View {
    @ObservedObject private var store = MeasurementSessionStore.shared
    @State private var geometry: RouteMapGeometry?
    @State private var includedSessions: [MeasurementSession] = []
    @State private var mapLoadError: String?
    @State private var isLoading = true
    #if os(iOS)
    @State private var imageToShare: ResultShareImage?
    @State private var imageShareError: String?
    @State private var isPreparingImage = false
    #endif

    var body: some View {
        List {
            if isLoading {
                ProgressView("Loading Routes")
            } else if geometry?.pointCount ?? 0 == 0 {
                ContentUnavailableView(
                    "No Recorded Routes",
                    systemImage: "map",
                    description: Text("Location-enabled tests with precise route points will appear here automatically.")
                )
            } else {
                Section("All Recorded Routes") {
                    RouteHeatmapMap(geometry: geometry!)
                        .frame(height: 420)
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                    Text("\(includedSessions.count) test session\(includedSessions.count == 1 ? "" : "s") with \(geometry?.pointCount ?? 0) captured route point\(geometry?.pointCount == 1 ? "" : "s"). Tests and recording gaps are kept separate, so missing locations are never joined by a line.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    RouteThroughputLegend()
                    #if os(iOS)
                    if isPreparingImage {
                        ProgressView("Preparing Map Image…")
                    }
                    #endif
                }

                Section("Included Tests") {
                    ForEach(includedSessions) { session in
                        MeasurementSessionRow(session: session)
                    }
                }
            }
            if let mapLoadError {
                Text(mapLoadError)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("All Drive Tests")
        #if os(iOS)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    isPreparingImage = true
                } label: {
                    Label("Share Map", systemImage: "square.and.arrow.up")
                }
                .disabled(isLoading || (geometry?.pointCount ?? 0) == 0 || isPreparingImage)
            }
        }
        .sheet(item: $imageToShare) { item in
            ResultImageActivityView(image: item.image)
        }
        .task(id: isPreparingImage) {
            guard isPreparingImage, let geometry else { return }
            defer { isPreparingImage = false }
            do {
                let sessions = includedSessions
                let mapImage = try await ResultRouteSnapshot.image(
                    geometry: geometry, size: AllDriveTestsShareCard.mapSize
                )
                try Task.checkCancellation()
                let firstDate = sessions.map(\.startedAt).min()
                let lastDate = sessions.map(\.endedAt).max()
                let dateRange = [firstDate, lastDate].compactMap { $0?.formatted(date: .abbreviated, time: .omitted) }
                    .joined(separator: " – ")
                let renderer = ImageRenderer(content: AllDriveTestsShareCard(
                    mapImage: mapImage, sessionCount: sessions.count,
                    pointCount: geometry.pointCount, dateRange: dateRange,
                    hasMissingRoutes: mapLoadError != nil
                ).environment(\.colorScheme, .dark))
                renderer.scale = ResultShareCard.renderScale
                guard let image = renderer.uiImage else { throw ResultImageError.renderFailed }
                try Task.checkCancellation()
                imageToShare = ResultShareImage(image: image)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                imageShareError = "The map image could not be prepared. Check your connection and try again."
            }
        }
        .alert("Could Not Share Map", isPresented: Binding(
            get: { imageShareError != nil }, set: { if !$0 { imageShareError = nil } }
        )) {
            Button("OK", role: .cancel) { imageShareError = nil }
        } message: {
            Text(imageShareError ?? "")
        }
        #endif
        .task {
            isLoading = true
            mapLoadError = nil
            let sources = store.prepareRouteHistorySnapshot()
            let summaries = store.sessions
            let preparation = Task.detached(priority: .userInitiated) {
                var builder = RouteMapGeometry.Builder()
                var loadedIDs = Set<UUID>()
                var hadError = false
                for source in sources {
                    try Task.checkCancellation()
                    do {
                        try autoreleasepool {
                            let session = try source.loadSession()
                            let route = RouteHeatmapData.route(for: session.samples)
                            try builder.append(route)
                            if !route.isEmpty { loadedIDs.insert(source.id) }
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        hadError = true
                    }
                }
                return (builder.finish(), loadedIDs, hadError)
            }
            do {
                let (loaded, ids, hadError) = try await withTaskCancellationHandler {
                    try await preparation.value
                } onCancel: {
                    preparation.cancel()
                }
                try Task.checkCancellation()
                geometry = loaded
                includedSessions = summaries.filter { ids.contains($0.id) }
                if hadError { mapLoadError = "Some routes could not be loaded. Their saved files were preserved." }
                isLoading = false
            } catch {
                // Leaving the viewer cancels preparation; a later visit starts fresh.
            }
        }
    }
}

struct DriveHeatmapView: View {
    let samples: [MeasurementSample]
    @State private var geometry: RouteMapGeometry?

    var body: some View {
        Group {
            if let geometry {
                RouteHeatmapMap(geometry: geometry)
            } else {
                ProgressView("Loading Route")
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: samples) {
            let snapshot = samples
            let preparation = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                return try RouteMapGeometry.prepare(routes: [RouteHeatmapData.route(for: snapshot)])
            }
            do {
                let loaded = try await withTaskCancellationHandler {
                    try await preparation.value
                } onCancel: {
                    preparation.cancel()
                }
                try Task.checkCancellation()
                geometry = loaded
            } catch {}
        }
    }
}

#if os(iOS)
private struct RouteHeatmapMap: UIViewRepresentable {
    let geometry: RouteMapGeometry

    func makeCoordinator() -> RouteHeatmapCoordinator {
        RouteHeatmapCoordinator()
    }

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView(frame: .zero)
        mapView.delegate = context.coordinator
        mapView.pointOfInterestFilter = .excludingAll
        mapView.showsCompass = true
        context.coordinator.install(on: mapView, geometry: geometry)
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        context.coordinator.install(on: mapView, geometry: geometry)
    }
}
#else
private struct RouteHeatmapMap: NSViewRepresentable {
    let geometry: RouteMapGeometry

    func makeCoordinator() -> RouteHeatmapCoordinator {
        RouteHeatmapCoordinator()
    }

    func makeNSView(context: Context) -> MKMapView {
        let mapView = MKMapView(frame: .zero)
        mapView.delegate = context.coordinator
        mapView.showsCompass = true
        context.coordinator.install(on: mapView, geometry: geometry)
        return mapView
    }

    func updateNSView(_ mapView: MKMapView, context: Context) {
        context.coordinator.install(on: mapView, geometry: geometry)
    }
}
#endif
