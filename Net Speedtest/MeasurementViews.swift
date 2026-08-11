import Charts
import MapKit
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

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
        .gamedayStripeBackground()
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
    @EnvironmentObject private var theme: MetsGameTheme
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
        List {
            Section {
                TextField("Source Data URL", text: $urlText)
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    #endif

                Picker("Duration Per Point", selection: $durationMinutes) {
                    ForEach(durations, id: \.self) { duration in
                        Text("\(duration) minute\(duration == 1 ? "" : "s")").tag(duration)
                    }
                }

                Picker("Parallel Downloads", selection: $selectedStreamCount) {
                    ForEach(streamCounts, id: \.self) { count in
                        Text("\(count) streams").tag(count)
                    }
                }

                Button(manager.isRunning ? "Stop Current Test" : "Start \(selectedStreamCount)-Stream Test") {
                    if manager.isRunning {
                        manager.extinguish()
                    } else if let selectedURL {
                        manager.startManualConcurrencySweep(
                            url: selectedURL,
                            durationMinutes: durationMinutes,
                            streams: selectedStreamCount
                        )
                    } else {
                        showInvalidURLAlert = true
                    }
                }
            } header: {
                Text("Fixed Stream Test")
            } footer: {
                Text("Runs one fixed-concurrency test at a time and records it directly in the saturation curve. No adaptive parallelism is used.")
            }

            Section("Saturation Curve") {
                if sweepPoints.isEmpty {
                    Text("Complete at least one tagged sweep test to build the curve.")
                        .foregroundStyle(.secondary)
                } else {
                    Chart {
                        ForEach(sweepPoints) { point in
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
                    .chartYScale(domain: 0...max(1, sweepPoints.map(\.peakBps).max() ?? 1) * 1.15)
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
        .gamedayStripeBackground()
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

    private var sweepPoints: [SweepPoint] {
        var latestByStreams: [Int: MeasurementSession] = [:]
        for session in sessions.sessions {
            if let selectedURL, session.sourceURL != selectedURL.absoluteString {
                continue
            }
            guard let streamCount = streamCount(from: session.profileName) else { continue }
            if latestByStreams[streamCount] == nil {
                latestByStreams[streamCount] = session
            }
        }
        return latestByStreams.map { SweepPoint(streams: $0.key, peakBps: $0.value.peakThroughputBps) }
            .sorted { $0.streams < $1.streams }
    }

    private func streamCount(from profileName: String?) -> Int? {
        guard let profileName,
              profileName.hasPrefix("Concurrency Sweep - ") else { return nil }
        return Int(profileName.dropFirst("Concurrency Sweep - ".count).split(separator: " ").first ?? "")
    }
}

private struct SweepPoint: Identifiable {
    let streams: Int
    let peakBps: Double
    var id: Int { streams }
}

struct EndpointInspectorView: View {
    let url: URL?
    @ObservedObject private var inspector = FlamethrowerManager.shared.endpointInspector

    var body: some View {
        List {
            Section {
                Text(url?.absoluteString ?? "Enter a valid source URL first.")
                    .font(.footnote)
                    .textSelection(.enabled)

                Button(inspector.isInspecting ? "Inspecting..." : "Inspect Endpoint") {
                    if let url {
                        FlamethrowerManager.shared.inspectEndpoint(url)
                    }
                }
                .disabled(url == nil || inspector.isInspecting)
            } header: {
                Text("Endpoint")
            } footer: {
                Text("The inspection performs a lightweight HEAD request. It checks redirect behavior, cookies, cache headers, HTTP protocol, content encoding, and byte-range support before a long run.")
            }

            if let result = inspector.latestInspection {
                Section("Result") {
                    inspectorRow("HTTP Status", result.statusCode.map(String.init) ?? "Unavailable")
                    inspectorRow("Final URL", result.finalURL ?? "Unavailable")
                    inspectorRow("Protocol", result.protocolName ?? "Unavailable")
                    inspectorRow("Redirects", "\(result.redirectCount)")
                    inspectorRow("Byte Ranges", result.supportsByteRanges ? "Supported" : "Not advertised")
                    inspectorRow("Content Length", result.contentLength.map { ThroughputFormatting.gigabytesText(bytes: $0) } ?? "Unknown")
                    inspectorRow("Content Encoding", result.contentEncoding ?? "Identity or unspecified")
                    inspectorRow("Cache Control", result.cacheControl ?? "Unspecified")
                    inspectorRow("Cookies", result.setsCookies ? "Set-Cookie present" : "None observed")
                    inspectorRow("Server", result.server ?? "Unspecified")
                    inspectorRow("Assessment", result.assessment)
                    if let error = result.errorDescription {
                        inspectorRow("Error", error)
                    }
                }
            }
        }
        .gamedayStripeBackground()
        .navigationTitle("Endpoint Inspector")
    }

    @ViewBuilder
    private func inspectorRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title)
            Spacer()
            Text(value)
                .multilineTextAlignment(.trailing)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }
}

private struct MeasurementHistoryArchiveDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct MeasurementHistoryView: View {
    @ObservedObject private var store = MeasurementSessionStore.shared
    @State private var archiveDocument: MeasurementHistoryArchiveDocument?
    @State private var isExportingArchive = false
    @State private var isImportingArchive = false
    @State private var archiveMessage: String?
    @State private var archiveError: String?

    var body: some View {
        List {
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
                    prepareHistoryArchive()
                } label: {
                    Label("Export All History to Files", systemImage: "square.and.arrow.up")
                }
                .disabled(store.sessions.isEmpty)

                Button {
                    isImportingArchive = true
                } label: {
                    Label("Import History Archive", systemImage: "square.and.arrow.down")
                }

                if let archiveMessage {
                    Text(archiveMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("History Archive")
            } footer: {
                Text("Archives include all saved session details, throughput samples, route points, and connection telemetry. Import merges without duplicating sessions already on this device.")
            }

            if store.sessions.isEmpty {
                ContentUnavailableView("No Test Sessions", systemImage: "clock.arrow.circlepath", description: Text("Completed tests are saved here automatically."))
            } else {
                ForEach(store.sessions) { session in
                    NavigationLink {
                        MeasurementSessionDetailView(session: session)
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
        .gamedayStripeBackground()
        .navigationTitle("Test History")
        .onAppear {
            store.reload()
        }
        .fileExporter(
            isPresented: $isExportingArchive,
            document: archiveDocument,
            contentType: .json,
            defaultFilename: historyArchiveFilename
        ) { result in
            if case .failure(let error) = result {
                archiveError = error.localizedDescription
            }
        }
        .fileImporter(
            isPresented: $isImportingArchive,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            importHistoryArchive(result)
        }
        .alert("History Archive", isPresented: Binding(
            get: { archiveError != nil },
            set: { if !$0 { archiveError = nil } }
        )) {
            Button("OK", role: .cancel) { archiveError = nil }
        } message: {
            Text(archiveError ?? "")
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                if !store.sessions.isEmpty {
                    Button("Clear", role: .destructive) {
                        store.deleteAll()
                    }
                }
            }
        }
    }

    private var historyArchiveFilename: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return "net-speedtest-history-\(formatter.string(from: Date()))"
    }

    private func prepareHistoryArchive() {
        do {
            archiveDocument = MeasurementHistoryArchiveDocument(data: try store.historyArchiveData())
            isExportingArchive = true
        } catch {
            archiveError = error.localizedDescription
        }
    }

    private func importHistoryArchive(_ result: Result<[URL], Error>) {
        do {
            guard let sourceURL = try result.get().first else { return }
            let imported = try store.importHistoryArchive(from: sourceURL)
            archiveMessage = imported.duplicateSessionCount == 0
                ? "Imported \(imported.importedSessionCount) test session\(imported.importedSessionCount == 1 ? "" : "s"). \(imported.totalSessionCount) total saved."
                : "Imported \(imported.importedSessionCount) session\(imported.importedSessionCount == 1 ? "" : "s"); skipped \(imported.duplicateSessionCount) duplicate\(imported.duplicateSessionCount == 1 ? "" : "s"). \(imported.totalSessionCount) total saved."
        } catch {
            archiveError = error.localizedDescription
        }
    }
}

private struct MeasurementSessionRow: View {
    let session: MeasurementSession

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(session.profileName ?? session.sourceURL)
                .lineLimit(1)
            HStack {
                Text(session.startedAt, style: .date)
                Text(ThroughputFormatting.bitsPerSecondText(session.peakThroughputBps))
                    .monospacedDigit()
                Spacer()
                Text(ThroughputFormatting.gigabytesText(bytes: session.totalTransferredBytes))
                    .foregroundStyle(.secondary)
            }
            .font(.footnote)
        }
    }
}

struct MeasurementSessionDetailView: View {
    let session: MeasurementSession
    @State private var exportURL: URL?

    var body: some View {
        List {
            Section("Test Summary") {
                detailRow("Result", session.completionReason?.displayName ?? "Completed")
                detailRow("Elapsed", durationText(session.endedAt.timeIntervalSince(session.startedAt)))
                detailRow("Peak Throughput", ThroughputFormatting.bitsPerSecondText(session.peakThroughputBps))
                detailRow("Median Throughput", ThroughputFormatting.bitsPerSecondText(session.medianThroughputBps))
                detailRow("P95 Throughput", ThroughputFormatting.bitsPerSecondText(session.p95ThroughputBps))
                detailRow("Total Data", ThroughputFormatting.gigabytesText(bytes: session.totalTransferredBytes))
                detailRow("Time Below 50 Mbps", durationText(session.timeBelowThresholdSeconds))
                detailRow("Interface", session.observedInterface)
                detailRow("Slice", session.networkSlice)
                detailRow("Multipath Mode", session.multipathMode)
                detailRow("Configured Streams", "\(session.parallelDownloads)")
                detailRow("Background Downloader", session.backgroundDownloaderEnabled ? "On" : "Off")
                if session.routeRecordingEnabled {
                    detailRow("Precise Route Points", "\(routeSamples.count)")
                    if let medianLocationAccuracyMeters {
                        detailRow("Median Location Accuracy", String(format: "%.1f m", medianLocationAccuracyMeters))
                    }
                }
            }

            Section("Network Quality") {
                detailRow("Median RTT", millisecondsText(session.quality.medianRTTMilliseconds))
                detailRow("Jitter", millisecondsText(session.quality.jitterMilliseconds))
                detailRow("Probe Failures", "\(session.quality.failedProbeCount) / \(session.quality.probeCount) (\(percentText(session.quality.probeFailureRate)))")
                detailRow("Last Recovery", millisecondsText(session.quality.lastRecoveryMilliseconds))
                detailRow("Transfer Failures", "\(session.failures.count)")
            }

            Section("Connection Telemetry") {
                detailRow("Transactions", "\(session.connectionTelemetry.count)")
                detailRow("Multipath Negotiated", multipathTelemetryText)
                detailRow("Connection Reused", "\(session.connectionTelemetry.filter(\.wasReusedConnection).count)")
                detailRow("Remote IPs", remoteAddresses)
            }

            if let endpoint = session.endpointInspection {
                Section("Endpoint Inspection") {
                    detailRow("HTTP Status", endpoint.statusCode.map(String.init) ?? "Unavailable")
                    detailRow("Protocol", endpoint.protocolName ?? "Unavailable")
                    detailRow("Byte Ranges", endpoint.supportsByteRanges ? "Supported" : "Not advertised")
                    detailRow("Redirects", "\(endpoint.redirectCount)")
                    detailRow("Cookies", endpoint.setsCookies ? "Set-Cookie present" : "None observed")
                }
            }

            if session.routeRecordingEnabled {
                Section("Throughput Route") {
                    if routeSamples.isEmpty {
                        Text("No precise location fix was received before this test ended. Enable Precise Location in Settings before starting the next route-recorded test.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        DriveHeatmapView(samples: session.samples)
                            .frame(height: 300)
                        Text(routeSamples.count == 1
                            ? "One precise location was captured before this test ended."
                            : "Route color represents the one-second sampled download throughput: red is lowest, then yellow, green, and teal for the highest throughput.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Export") {
                ForEach(MeasurementSessionStore.ExportFormat.allCases) { format in
                    Button("Prepare \(format.displayName)") {
                        exportURL = try? MeasurementSessionStore.shared.export(session, as: format)
                    }
                }
                if let exportURL {
                    ShareLink(item: exportURL) {
                        Label("Share Prepared Export", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .gamedayStripeBackground()
        .navigationTitle("Test Result")
    }

    private var multipathTelemetryText: String {
        let used = session.connectionTelemetry.filter(\.usedMultipath).count
        return "\(used) / \(session.connectionTelemetry.count)"
    }

    private var routeSamples: [MeasurementSample] {
        session.samples.filter { $0.location != nil }
    }

    private var medianLocationAccuracyMeters: Double? {
        let accuracies = routeSamples.compactMap { $0.location?.horizontalAccuracyMeters }.sorted()
        guard !accuracies.isEmpty else { return nil }
        return accuracies[accuracies.count / 2]
    }

    private var remoteAddresses: String {
        let addresses = Set(session.connectionTelemetry.compactMap(\.remoteAddress)).sorted()
        guard !addresses.isEmpty else { return "Unavailable" }
        let displayedAddresses = addresses.prefix(6)
        let suffix = addresses.count > displayedAddresses.count ? " and \(addresses.count - displayedAddresses.count) more" : ""
        return displayedAddresses.joined(separator: ", ") + suffix
    }

    @ViewBuilder
    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title)
            Spacer()
            Text(value)
                .multilineTextAlignment(.trailing)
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

struct AllDriveTestsMapView: View {
    @ObservedObject private var store = MeasurementSessionStore.shared

    private var routeSessions: [MeasurementSession] {
        store.sessions.filter { session in
            session.samples.contains { $0.location != nil }
        }
    }

    private var routes: [[RouteHeatmapPoint]] {
        RouteHeatmapData.routes(for: routeSessions)
    }

    private var capturedPointCount: Int {
        routeSessions.reduce(into: 0) { count, session in
            count += session.samples.filter { $0.location != nil }.count
        }
    }

    var body: some View {
        List {
            if routes.isEmpty {
                ContentUnavailableView(
                    "No Recorded Routes",
                    systemImage: "map",
                    description: Text("Location-enabled tests with precise route points will appear here automatically.")
                )
            } else {
                Section("All Recorded Routes") {
                    RouteHeatmapMap(routes: routes, region: RouteHeatmapData.region(for: routes))
                        .frame(height: 420)
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                    Text("\(routeSessions.count) test session\(routeSessions.count == 1 ? "" : "s") with \(capturedPointCount) captured route point\(capturedPointCount == 1 ? "" : "s"). Routes are kept separate, so unrelated tests are never joined by a line.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    Text("Color represents sampled download throughput: red is lowest, then yellow, green, and teal is 500 Mbps or higher.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Included Tests") {
                    ForEach(routeSessions) { session in
                        MeasurementSessionRow(session: session)
                    }
                }
            }
        }
        .gamedayStripeBackground()
        .navigationTitle("All Drive Tests")
        .onAppear {
            store.reload()
        }
    }
}

struct DriveHeatmapView: View {
    let samples: [MeasurementSample]

    private var route: [RouteHeatmapPoint] {
        RouteHeatmapData.route(for: samples, maximumPoints: RouteHeatmapData.maximumSingleRoutePoints)
    }

    var body: some View {
        RouteHeatmapMap(routes: [route], region: RouteHeatmapData.region(for: [route]))
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

private enum RouteHeatmapData {
    static let maximumSingleRoutePoints = 300
    private static let maximumCombinedRoutePoints = 1_500

    static func route(for samples: [MeasurementSample], maximumPoints: Int) -> [RouteHeatmapPoint] {
        let points = samples.compactMap { sample -> RouteHeatmapPoint? in
            guard let location = sample.location else { return nil }
            return RouteHeatmapPoint(
                id: sample.id,
                coordinate: CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude),
                throughputBps: sample.throughputBps,
                horizontalAccuracyMeters: location.horizontalAccuracyMeters
            )
        }
        return downsample(points, maximumPoints: maximumPoints)
    }

    static func routes(for sessions: [MeasurementSession]) -> [[RouteHeatmapPoint]] {
        let unboundedRoutes = sessions.map { route(for: $0.samples, maximumPoints: Int.max) }
            .filter { !$0.isEmpty }
        guard !unboundedRoutes.isEmpty else { return [] }

        let pointsPerRoute = max(
            1,
            min(maximumSingleRoutePoints, maximumCombinedRoutePoints / unboundedRoutes.count)
        )
        return unboundedRoutes.map { downsample($0, maximumPoints: pointsPerRoute) }
    }

    static func region(for routes: [[RouteHeatmapPoint]]) -> MKCoordinateRegion {
        let coordinates = routes.flatMap { $0.map(\.coordinate) }
        guard !coordinates.isEmpty else {
            return MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 37.3349, longitude: -122.0090),
                span: MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
            )
        }

        let latitudes = coordinates.map(\.latitude)
        let longitudes = coordinates.map(\.longitude)
        let latitudeDelta = max(0.001, (latitudes.max()! - latitudes.min()!) * 1.35)
        let longitudeDelta = max(0.001, (longitudes.max()! - longitudes.min()!) * 1.35)
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(
                latitude: (latitudes.max()! + latitudes.min()!) / 2,
                longitude: (longitudes.max()! + longitudes.min()!) / 2
            ),
            span: MKCoordinateSpan(latitudeDelta: latitudeDelta, longitudeDelta: longitudeDelta)
        )
    }

    private static func downsample(_ points: [RouteHeatmapPoint], maximumPoints: Int) -> [RouteHeatmapPoint] {
        guard maximumPoints > 0, points.count > maximumPoints else { return points }
        guard maximumPoints > 1 else { return [points.last! ] }

        let lastIndex = points.count - 1
        let sampledIndices = (0..<maximumPoints).map { index in
            Int((Double(index) * Double(lastIndex) / Double(maximumPoints - 1)).rounded())
        }
        return sampledIndices.map { points[$0] }
    }
}

private struct RouteHeatmapPoint: Identifiable {
    let id: UUID
    let coordinate: CLLocationCoordinate2D
    let throughputBps: Double
    let horizontalAccuracyMeters: Double?

    var color: Color {
        Self.color(for: throughputBps)
    }

    static func color(for bps: Double) -> Color {
        switch bps {
        case ..<50_000_000:
            return .red
        case ..<150_000_000:
            return .yellow
        case ..<500_000_000:
            return .green
        default:
            return .teal
        }
    }
}

private extension RouteHeatmapPoint {
    var radiusMeters: CLLocationDistance {
        let accuracy = horizontalAccuracyMeters ?? 20
        return min(60, max(20, accuracy))
    }
}

private enum RouteOverlayStyle {
    case point(Color)
    case segment(Color)
}

private final class RouteHeatmapCoordinator: NSObject, MKMapViewDelegate {
    private var overlayStyles: [ObjectIdentifier: RouteOverlayStyle] = [:]
    private var installed = false

    func install(on mapView: MKMapView, routes: [[RouteHeatmapPoint]], region: MKCoordinateRegion) {
        guard !installed else { return }
        installed = true
        mapView.setRegion(region, animated: false)

        var overlays: [MKOverlay] = []
        for route in routes {
            if route.count == 1, let point = route.first {
                let annotation = MKPointAnnotation()
                annotation.coordinate = point.coordinate
                annotation.title = "Captured location"
                mapView.addAnnotation(annotation)
            }

            for point in route {
                let circle = MKCircle(center: point.coordinate, radius: point.radiusMeters)
                overlayStyles[ObjectIdentifier(circle)] = .point(point.color)
                overlays.append(circle)
            }

            for (first, second) in zip(route, route.dropFirst()) {
                var coordinates = [first.coordinate, second.coordinate]
                let line = MKPolyline(coordinates: &coordinates, count: coordinates.count)
                let averageThroughput = (first.throughputBps + second.throughputBps) / 2
                overlayStyles[ObjectIdentifier(line)] = .segment(RouteHeatmapPoint.color(for: averageThroughput))
                overlays.append(line)
            }
        }

        mapView.addOverlays(overlays)
    }

    func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        guard let style = overlayStyles[ObjectIdentifier(overlay as AnyObject)] else {
            return MKOverlayRenderer(overlay: overlay)
        }

        switch style {
        case .point(let color):
            let renderer = MKCircleRenderer(overlay: overlay)
            let mapColor = platformColor(color)
            renderer.fillColor = mapColor.withAlphaComponent(0.55)
            renderer.strokeColor = mapColor.withAlphaComponent(0.9)
            renderer.lineWidth = 1.5
            return renderer
        case .segment(let color):
            let renderer = MKPolylineRenderer(overlay: overlay)
            renderer.strokeColor = platformColor(color)
            renderer.lineWidth = 7
            renderer.lineJoin = .round
            renderer.lineCap = .round
            return renderer
        }
    }

    #if os(iOS)
    private func platformColor(_ color: Color) -> UIColor {
        UIColor(color)
    }
    #else
    private func platformColor(_ color: Color) -> NSColor {
        NSColor(color)
    }
    #endif
}

#if os(iOS)
private struct RouteHeatmapMap: UIViewRepresentable {
    let routes: [[RouteHeatmapPoint]]
    let region: MKCoordinateRegion

    func makeCoordinator() -> RouteHeatmapCoordinator {
        RouteHeatmapCoordinator()
    }

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView(frame: .zero)
        mapView.delegate = context.coordinator
        mapView.pointOfInterestFilter = .excludingAll
        mapView.showsCompass = true
        context.coordinator.install(on: mapView, routes: routes, region: region)
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        context.coordinator.install(on: mapView, routes: routes, region: region)
    }
}
#else
private struct RouteHeatmapMap: NSViewRepresentable {
    let routes: [[RouteHeatmapPoint]]
    let region: MKCoordinateRegion

    func makeCoordinator() -> RouteHeatmapCoordinator {
        RouteHeatmapCoordinator()
    }

    func makeNSView(context: Context) -> MKMapView {
        let mapView = MKMapView(frame: .zero)
        mapView.delegate = context.coordinator
        mapView.showsCompass = true
        context.coordinator.install(on: mapView, routes: routes, region: region)
        return mapView
    }

    func updateNSView(_ mapView: MKMapView, context: Context) {
        context.coordinator.install(on: mapView, routes: routes, region: region)
    }
}
#endif
