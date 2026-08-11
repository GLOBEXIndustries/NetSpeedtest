import Combine
import CoreLocation
import Foundation
import Network
#if os(iOS)
import UIKit
#endif

struct MeasurementLocation: Codable, Hashable {
    let latitude: Double
    let longitude: Double
    let speedMetersPerSecond: Double?
    let courseDegrees: Double?
    let horizontalAccuracyMeters: Double?
}

struct MeasurementSample: Codable, Identifiable {
    let id: UUID
    let timestamp: Date
    let throughputBps: Double
    let totalBytes: Int64
    let observedInterface: String
    let location: MeasurementLocation?
}

struct NetworkQualitySummary: Codable {
    var probeCount = 0
    var failedProbeCount = 0
    var latestRTTMilliseconds: Double?
    var medianRTTMilliseconds: Double?
    var jitterMilliseconds: Double?
    var lastRecoveryMilliseconds: Double?

    var probeFailureRate: Double {
        guard probeCount > 0 else { return 0 }
        return Double(failedProbeCount) / Double(probeCount)
    }

    static let empty = NetworkQualitySummary()
}

struct ConnectionTelemetry: Codable, Identifiable {
    let id: UUID
    let taskIdentifier: Int
    let timestamp: Date
    let protocolName: String?
    let remoteAddress: String?
    let wasReusedConnection: Bool
    let usedMultipath: Bool
    let resourceFetchType: String
    let dnsMilliseconds: Double?
    let connectMilliseconds: Double?
    let tlsMilliseconds: Double?
    let requestBodyBytes: Int64
    let responseBodyBytes: Int64
}

struct EndpointInspection: Codable, Identifiable {
    let id: UUID
    let inspectedAt: Date
    let originalURL: String
    let finalURL: String?
    let statusCode: Int?
    let redirectCount: Int
    let protocolName: String?
    let server: String?
    let cacheControl: String?
    let contentEncoding: String?
    let supportsByteRanges: Bool
    let contentLength: Int64?
    let setsCookies: Bool
    let errorDescription: String?

    var assessment: String {
        if let errorDescription {
            return "Inspection failed: \(errorDescription)"
        }
        if let statusCode, !(200...399).contains(statusCode) {
            return "The endpoint returned HTTP \(statusCode), so it may reject or limit a long test."
        }
        if !supportsByteRanges {
            return "Byte ranges are not advertised. Keep range-aware downloads off for this endpoint."
        }
        if let contentLength, contentLength < 512 * 1_024 * 1_024 {
            return "The advertised object is below 512 MB, so it may complete too quickly for a long saturation test."
        }
        if let contentEncoding, contentEncoding.lowercased() != "identity" {
            return "The endpoint applies content encoding. The transfer may not represent raw file throughput."
        }
        return "No obvious endpoint limitation was detected by this lightweight inspection."
    }
}

struct MeasurementSession: Codable, Identifiable {
    let id: UUID
    let startedAt: Date
    let endedAt: Date
    let sourceURL: String
    let configuredDurationMinutes: Int
    let profileName: String?
    let networkSlice: String
    let multipathMode: String
    let parallelDownloads: Int
    let backgroundDownloaderEnabled: Bool
    let routeRecordingEnabled: Bool
    let completionReason: MeasurementCompletionReason?
    let totalTransferredBytes: Int64
    let peakThroughputBps: Double
    let medianThroughputBps: Double
    let p95ThroughputBps: Double
    let timeBelowThresholdSeconds: Double
    let observedInterface: String
    let quality: NetworkQualitySummary
    let endpointInspection: EndpointInspection?
    let samples: [MeasurementSample]
    let connectionTelemetry: [ConnectionTelemetry]
    let failures: [String]
}

enum MeasurementCompletionReason: String, Codable {
    case completed
    case stoppedEarly
    case batteryProtection
    case replacedByNewTest

    var displayName: String {
        switch self {
        case .completed:
            return "Completed"
        case .stoppedEarly:
            return "Stopped Early"
        case .batteryProtection:
            return "Stopped for Battery Protection"
        case .replacedByNewTest:
            return "Stopped for New Test"
        }
    }
}

struct TestProfile: Identifiable, Hashable {
    let id: String
    let name: String
    let durationMinutes: Int
    let parallelDownloads: Int
    let useBackgroundDownloader: Bool
    let batteryProtectionEnabled: Bool
    let multipathMode: FlamethrowerManager.MultipathOption
    let allowsConstrained: Bool
    let allowsExpensive: Bool
    let recordRoute: Bool

    static let builtIn: [TestProfile] = [
        TestProfile(
            id: "lte-drive-test",
            name: "LTE Drive Test",
            durationMinutes: 60,
            parallelDownloads: 4,
            useBackgroundDownloader: true,
            batteryProtectionEnabled: true,
            multipathMode: .handover,
            allowsConstrained: false,
            allowsExpensive: true,
            recordRoute: true
        ),
        TestProfile(
            id: "5g-capacity",
            name: "5G Capacity",
            durationMinutes: 15,
            parallelDownloads: 12,
            useBackgroundDownloader: false,
            batteryProtectionEnabled: false,
            multipathMode: .handover,
            allowsConstrained: false,
            allowsExpensive: true,
            recordRoute: false
        ),
        TestProfile(
            id: "wifi-roaming",
            name: "Wi-Fi Roaming",
            durationMinutes: 30,
            parallelDownloads: 4,
            useBackgroundDownloader: false,
            batteryProtectionEnabled: true,
            multipathMode: .handover,
            allowsConstrained: false,
            allowsExpensive: true,
            recordRoute: true
        ),
        TestProfile(
            id: "overnight-burn-in",
            name: "Overnight Burn-In",
            durationMinutes: 480,
            parallelDownloads: 8,
            useBackgroundDownloader: true,
            batteryProtectionEnabled: true,
            multipathMode: .handover,
            allowsConstrained: false,
            allowsExpensive: true,
            recordRoute: false
        ),
        TestProfile(
            id: "low-data-mode-validation",
            name: "Low Data Mode Validation",
            durationMinutes: 15,
            parallelDownloads: 4,
            useBackgroundDownloader: false,
            batteryProtectionEnabled: true,
            multipathMode: .none,
            allowsConstrained: true,
            allowsExpensive: false,
            recordRoute: false
        ),
    ]
}

final class ActiveMeasurement {
    // One sample per second for an hour; longer sessions compact progressively.
    private static let maximumSamples = 3_600
    private static let maximumTelemetryEntries = 500
    private static let maximumFailures = 50
    private let throughputThresholdBps = 50_000_000.0

    let id = UUID()
    let startedAt = Date()
    let sourceURL: String
    let configuredDurationMinutes: Int
    let profileName: String?
    let networkSlice: String
    let multipathMode: String
    let parallelDownloads: Int
    let backgroundDownloaderEnabled: Bool
    let routeRecordingEnabled: Bool
    var samples: [MeasurementSample] = []
    var connectionTelemetry: [ConnectionTelemetry] = []
    var failures: [String] = []
    var quality = NetworkQualitySummary.empty
    var endpointInspection: EndpointInspection?
    var peakThroughputBps = 0.0
    var timeBelowThresholdSeconds = 0.0
    var observedInterface = "Unknown"
    private var previousSampleDate: Date?

    init(
        sourceURL: String,
        configuredDurationMinutes: Int,
        profileName: String?,
        networkSlice: String,
        multipathMode: String,
        parallelDownloads: Int,
        backgroundDownloaderEnabled: Bool,
        routeRecordingEnabled: Bool
    ) {
        self.sourceURL = sourceURL
        self.configuredDurationMinutes = configuredDurationMinutes
        self.profileName = profileName
        self.networkSlice = networkSlice
        self.multipathMode = multipathMode
        self.parallelDownloads = parallelDownloads
        self.backgroundDownloaderEnabled = backgroundDownloaderEnabled
        self.routeRecordingEnabled = routeRecordingEnabled
    }

    func appendSample(
        timestamp: Date,
        throughputBps: Double,
        totalBytes: Int64,
        observedInterface: String,
        location: MeasurementLocation?
    ) {
        let clampedThroughput = max(0, throughputBps)
        peakThroughputBps = max(peakThroughputBps, clampedThroughput)
        self.observedInterface = observedInterface

        if let previousSampleDate {
            let elapsed = max(0, timestamp.timeIntervalSince(previousSampleDate))
            if elapsed <= 2, clampedThroughput < throughputThresholdBps {
                timeBelowThresholdSeconds += elapsed
            }
        }
        previousSampleDate = timestamp

        samples.append(
            MeasurementSample(
                id: UUID(),
                timestamp: timestamp,
                throughputBps: clampedThroughput,
                totalBytes: totalBytes,
                observedInterface: observedInterface,
                location: location
            )
        )
        compactSamplesIfNeeded()
    }

    func appendTelemetry(_ telemetry: ConnectionTelemetry) {
        connectionTelemetry.append(telemetry)
        if connectionTelemetry.count > Self.maximumTelemetryEntries {
            connectionTelemetry.removeFirst(connectionTelemetry.count - Self.maximumTelemetryEntries)
        }
    }

    func appendFailure(_ description: String) {
        guard !description.isEmpty, failures.count < Self.maximumFailures else { return }
        failures.append(description)
    }

    func completed(
        at endDate: Date,
        totalTransferredBytes: Int64,
        completionReason: MeasurementCompletionReason
    ) -> MeasurementSession {
        let throughputValues = samples.map(\.throughputBps).sorted()
        return MeasurementSession(
            id: id,
            startedAt: startedAt,
            endedAt: endDate,
            sourceURL: sourceURL,
            configuredDurationMinutes: configuredDurationMinutes,
            profileName: profileName,
            networkSlice: networkSlice,
            multipathMode: multipathMode,
            parallelDownloads: parallelDownloads,
            backgroundDownloaderEnabled: backgroundDownloaderEnabled,
            routeRecordingEnabled: routeRecordingEnabled,
            completionReason: completionReason,
            totalTransferredBytes: totalTransferredBytes,
            peakThroughputBps: peakThroughputBps,
            medianThroughputBps: percentile(throughputValues, fraction: 0.50),
            p95ThroughputBps: percentile(throughputValues, fraction: 0.95),
            timeBelowThresholdSeconds: timeBelowThresholdSeconds,
            observedInterface: observedInterface,
            quality: quality,
            endpointInspection: endpointInspection,
            samples: samples,
            connectionTelemetry: connectionTelemetry,
            failures: failures
        )
    }

    private func compactSamplesIfNeeded() {
        guard samples.count > Self.maximumSamples else { return }

        let newest = samples.removeLast()
        samples = samples.enumerated().compactMap { index, sample in
            index.isMultiple(of: 2) ? sample : nil
        }
        samples.append(newest)
    }
}

private struct MeasurementHistoryArchive: Codable {
    static let formatIdentifier = "net-speedtest-history"
    static let currentSchemaVersion = 1

    let format: String
    let schemaVersion: Int
    let exportedAt: Date
    let sessions: [MeasurementSession]

    init(sessions: [MeasurementSession]) {
        format = Self.formatIdentifier
        schemaVersion = Self.currentSchemaVersion
        exportedAt = Date()
        self.sessions = sessions
    }
}

struct MeasurementHistoryImportResult {
    let importedSessionCount: Int
    let duplicateSessionCount: Int
    let totalSessionCount: Int
}

enum MeasurementHistoryArchiveError: LocalizedError {
    case unavailable
    case invalidFile
    case unsupportedSchema(Int)
    case oversized
    case insufficientStorage

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Saved history must be recoverable before it can be changed."
        case .invalidFile:
            return "This file is not a Net Speedtest history archive."
        case .unsupportedSchema(let version):
            return "This history archive uses unsupported schema version \(version)."
        case .oversized:
            return "This archive is too large to import safely on this device."
        case .insufficientStorage:
            return "This archive would exceed the safe on-device history limit."
        }
    }
}

final class MeasurementSessionStore: ObservableObject {
    static let shared = MeasurementSessionStore()

    enum ExportFormat: String, CaseIterable, Identifiable {
        case csv
        case json
        case geoJSON

        var id: Self { self }

        var displayName: String {
            switch self {
            case .csv:
                return "CSV"
            case .json:
                return "JSON"
            case .geoJSON:
                return "GeoJSON"
            }
        }

        var fileExtension: String {
            switch self {
            case .csv:
                return "csv"
            case .json:
                return "json"
            case .geoJSON:
                return "geojson"
            }
        }
    }

    @Published private(set) var sessions: [MeasurementSession] = []
    @Published private(set) var loadWarning: String?
    private let maximumSafelyDecodedStoreBytes = 48 * 1_024 * 1_024
    private let storageURL: URL
    private var hasLoadedSessions = false
    private var requiresArchiveBeforeWrite = false

    private init() {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let suiteDirectory = directory.appendingPathComponent("NetSpeedtest", isDirectory: true)
        try? FileManager.default.createDirectory(at: suiteDirectory, withIntermediateDirectories: true)
        storageURL = suiteDirectory.appendingPathComponent("measurement-sessions.json")
    }

    func reload() {
        load(force: true)
    }

    func save(_ session: MeasurementSession) {
        ensureSessionsLoaded()
        guard archiveOversizedStoreBeforeWritingIfNeeded() else { return }
        var updatedSessions = sessions
        updatedSessions.removeAll { $0.id == session.id }
        updatedSessions.insert(session, at: 0)
        guard (encodedData(for: updatedSessions)?.count ?? Int.max) <= maximumSafelyDecodedStoreBytes else {
            loadWarning = "Saved history has reached its safe on-device limit. Export an archive before removing older results."
            return
        }
        sessions = updatedSessions
        persist()
    }

    func delete(_ session: MeasurementSession) {
        ensureSessionsLoaded()
        guard !requiresArchiveBeforeWrite else { return }
        sessions.removeAll { $0.id == session.id }
        persist()
    }

    func deleteAll() {
        ensureSessionsLoaded()
        if requiresArchiveBeforeWrite {
            try? FileManager.default.removeItem(at: storageURL)
            requiresArchiveBeforeWrite = false
        }
        sessions = []
        persist()
    }

    func export(_ session: MeasurementSession, as format: ExportFormat) throws -> URL {
        let filename = "net-speedtest-\(session.id.uuidString.lowercased()).\(format.fileExtension)"
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        let data: Data

        switch format {
        case .csv:
            data = Data(csv(for: session).utf8)
        case .json:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            data = try encoder.encode(session)
        case .geoJSON:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            data = try encoder.encode(geoJSON(for: session))
        }

        try data.write(to: destination, options: .atomic)
        return destination
    }

    func historyArchiveData() throws -> Data {
        ensureSessionsLoaded()
        guard !requiresArchiveBeforeWrite else {
            throw MeasurementHistoryArchiveError.unavailable
        }
        return try encoder().encode(MeasurementHistoryArchive(sessions: sessions))
    }

    func importHistoryArchive(from sourceURL: URL) throws -> MeasurementHistoryImportResult {
        let hasAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if hasAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let data = try Data(contentsOf: sourceURL)
        return try importHistoryArchive(data: data)
    }

    func importHistoryArchive(data: Data) throws -> MeasurementHistoryImportResult {
        ensureSessionsLoaded()
        guard archiveOversizedStoreBeforeWritingIfNeeded() else {
            throw MeasurementHistoryArchiveError.unavailable
        }
        guard data.count <= maximumSafelyDecodedStoreBytes else {
            throw MeasurementHistoryArchiveError.oversized
        }

        let importedSessions = try decodedSessions(from: data)
        var sessionsByID: [UUID: MeasurementSession] = [:]
        for session in sessions where sessionsByID[session.id] == nil {
            sessionsByID[session.id] = session
        }
        var importedSessionCount = 0
        var duplicateSessionCount = 0

        for session in importedSessions {
            if sessionsByID[session.id] == nil {
                sessionsByID[session.id] = session
                importedSessionCount += 1
            } else {
                duplicateSessionCount += 1
            }
        }

        let mergedSessions = sessionsByID.values.sorted { $0.startedAt > $1.startedAt }
        guard (encodedData(for: mergedSessions)?.count ?? Int.max) <= maximumSafelyDecodedStoreBytes else {
            throw MeasurementHistoryArchiveError.insufficientStorage
        }

        sessions = mergedSessions
        loadWarning = nil
        persist()
        return MeasurementHistoryImportResult(
            importedSessionCount: importedSessionCount,
            duplicateSessionCount: duplicateSessionCount,
            totalSessionCount: sessions.count
        )
    }

    private func ensureSessionsLoaded() {
        guard !hasLoadedSessions else { return }
        load()
    }

    private func load(force: Bool = false) {
        guard force || !hasLoadedSessions else { return }
        hasLoadedSessions = true
        requiresArchiveBeforeWrite = false

        if let fileSize = try? storageURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           fileSize > maximumSafelyDecodedStoreBytes {
            sessions = []
            requiresArchiveBeforeWrite = true
            loadWarning = "Saved test history is too large to load safely. It will be archived before the next result is saved."
            return
        }

        guard let data = try? Data(contentsOf: storageURL) else { return }

        let decoder = decoder()

        if let decoded = try? decoder.decode([MeasurementSession].self, from: data) {
            sessions = decoded.sorted { $0.startedAt > $1.startedAt }
            loadWarning = nil
            return
        }

        guard let rawSessions = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            preserveUnreadableStore(data)
            sessions = []
            loadWarning = "Saved test history could not be read. The original file was preserved."
            return
        }

        let recoveredSessions = rawSessions.compactMap { rawSession -> MeasurementSession? in
            guard JSONSerialization.isValidJSONObject(rawSession),
                  let sessionData = try? JSONSerialization.data(withJSONObject: rawSession) else {
                return nil
            }
            return try? decoder.decode(MeasurementSession.self, from: sessionData)
        }
        sessions = recoveredSessions.sorted { $0.startedAt > $1.startedAt }
        let omittedRecords = recoveredSessions.count != rawSessions.count
        loadWarning = omittedRecords ? "Some unreadable test records were omitted." : nil

        if !recoveredSessions.isEmpty {
            if omittedRecords {
                preserveUnreadableStore(data)
            }
            persist()
        } else {
            preserveUnreadableStore(data)
        }
    }

    private func archiveOversizedStoreBeforeWritingIfNeeded() -> Bool {
        guard requiresArchiveBeforeWrite else { return true }

        let archiveURL = storageURL
            .deletingPathExtension()
            .appendingPathExtension("oversized-\(UUID().uuidString.lowercased()).json")

        do {
            if FileManager.default.fileExists(atPath: storageURL.path) {
                try FileManager.default.moveItem(at: storageURL, to: archiveURL)
            }
            sessions = []
            requiresArchiveBeforeWrite = false
            loadWarning = "An oversized saved history was archived so new test results can be saved safely."
            return true
        } catch {
            loadWarning = "Saved test history is too large to update safely. New results were not written."
            return false
        }
    }

    private func persist() {
        guard let data = encodedData(for: sessions) else { return }
        try? data.write(to: storageURL, options: .atomic)
    }

    private func encodedData(for sessions: [MeasurementSession]) -> Data? {
        try? encoder().encode(sessions)
    }

    private func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func decodedSessions(from data: Data) throws -> [MeasurementSession] {
        let decoder = decoder()

        if let archive = try? decoder.decode(MeasurementHistoryArchive.self, from: data) {
            guard archive.format == MeasurementHistoryArchive.formatIdentifier else {
                throw MeasurementHistoryArchiveError.invalidFile
            }
            guard archive.schemaVersion <= MeasurementHistoryArchive.currentSchemaVersion else {
                throw MeasurementHistoryArchiveError.unsupportedSchema(archive.schemaVersion)
            }
            return archive.sessions
        }

        if let sessions = try? decoder.decode([MeasurementSession].self, from: data) {
            return sessions
        }
        if let session = try? decoder.decode(MeasurementSession.self, from: data) {
            return [session]
        }
        throw MeasurementHistoryArchiveError.invalidFile
    }

    private func preserveUnreadableStore(_ data: Data) {
        let backupURL = storageURL.deletingPathExtension().appendingPathExtension("unreadable.json")
        guard !FileManager.default.fileExists(atPath: backupURL.path) else { return }
        try? data.write(to: backupURL, options: .atomic)
    }

    private func csv(for session: MeasurementSession) -> String {
        var rows = ["record_type,session_id,started_at,ended_at,source_url,configured_duration_minutes,profile,network_slice,multipath_mode,parallel_downloads,background_downloader,route_recording,completion_reason,total_transferred_bytes,peak_bps,p50_bps,p95_bps,time_below_50mbps_seconds,observed_interface,probe_count,probe_failures,median_rtt_ms,jitter_ms,timestamp,throughput_bps,sample_total_bytes,sample_interface,latitude,longitude,speed_mps,course_degrees,horizontal_accuracy_m"]
        let formatter = ISO8601DateFormatter()

        var summaryFields = [
            "summary",
            session.id.uuidString,
            formatter.string(from: session.startedAt),
            formatter.string(from: session.endedAt),
            csvField(session.sourceURL),
            String(session.configuredDurationMinutes),
            csvField(session.profileName ?? ""),
            csvField(session.networkSlice),
            csvField(session.multipathMode),
            String(session.parallelDownloads),
            String(session.backgroundDownloaderEnabled),
            String(session.routeRecordingEnabled),
            csvField(session.completionReason?.rawValue ?? ""),
            String(session.totalTransferredBytes),
            String(format: "%.3f", session.peakThroughputBps),
            String(format: "%.3f", session.medianThroughputBps),
            String(format: "%.3f", session.p95ThroughputBps),
            String(format: "%.3f", session.timeBelowThresholdSeconds),
            csvField(session.observedInterface),
            String(session.quality.probeCount),
            String(session.quality.failedProbeCount),
            session.quality.medianRTTMilliseconds.map { String(format: "%.3f", $0) } ?? "",
            session.quality.jitterMilliseconds.map { String(format: "%.3f", $0) } ?? "",
        ]
        summaryFields.append(contentsOf: Array(repeating: "", count: 9))
        rows.append(summaryFields.joined(separator: ","))

        for sample in session.samples {
            let location = sample.location
            var sampleFields = ["sample", session.id.uuidString]
            sampleFields.append(contentsOf: Array(repeating: "", count: 21))
            sampleFields.append(contentsOf: [
                formatter.string(from: sample.timestamp),
                String(format: "%.3f", sample.throughputBps),
                String(sample.totalBytes),
                csvField(sample.observedInterface),
                location.map { String(format: "%.7f", $0.latitude) } ?? "",
                location.map { String(format: "%.7f", $0.longitude) } ?? "",
                location?.speedMetersPerSecond.map { String(format: "%.3f", $0) } ?? "",
                location?.courseDegrees.map { String(format: "%.3f", $0) } ?? "",
                location?.horizontalAccuracyMeters.map { String(format: "%.3f", $0) } ?? "",
            ])
            rows.append(sampleFields.joined(separator: ","))
        }

        return rows.joined(separator: "\n")
    }

    private func csvField(_ value: String) -> String {
        "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    private func geoJSON(for session: MeasurementSession) -> GeoJSONFeatureCollection {
        let formatter = ISO8601DateFormatter()
        let features = session.samples.compactMap { sample -> GeoJSONFeature? in
            guard let location = sample.location else { return nil }
            return GeoJSONFeature(
                geometry: GeoJSONGeometry(coordinates: [location.longitude, location.latitude]),
                properties: GeoJSONProperties(
                    timestamp: formatter.string(from: sample.timestamp),
                    throughputBps: sample.throughputBps,
                    totalBytes: sample.totalBytes,
                    interface: sample.observedInterface,
                    speedMetersPerSecond: location.speedMetersPerSecond,
                    courseDegrees: location.courseDegrees,
                    horizontalAccuracyMeters: location.horizontalAccuracyMeters
                )
            )
        }
        return GeoJSONFeatureCollection(features: features)
    }
}

private struct GeoJSONFeatureCollection: Codable {
    var type = "FeatureCollection"
    let features: [GeoJSONFeature]
}

private struct GeoJSONFeature: Codable {
    var type = "Feature"
    let geometry: GeoJSONGeometry
    let properties: GeoJSONProperties
}

private struct GeoJSONGeometry: Codable {
    var type = "Point"
    let coordinates: [Double]
}

private struct GeoJSONProperties: Codable {
    let timestamp: String
    let throughputBps: Double
    let totalBytes: Int64
    let interface: String
    let speedMetersPerSecond: Double?
    let courseDegrees: Double?
    let horizontalAccuracyMeters: Double?
}

final class NetworkPathObserver: ObservableObject {
    static let shared = NetworkPathObserver()

    @Published private(set) var interfaceName = "Unknown"
    @Published private(set) var isExpensive = false
    @Published private(set) var isConstrained = false

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.globexindustries.netspeedtest.path")

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let interfaceName = Self.interfaceName(for: path)
            DispatchQueue.main.async {
                self?.interfaceName = interfaceName
                self?.isExpensive = path.isExpensive
                self?.isConstrained = path.isConstrained
            }
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }

    private static func interfaceName(for path: NWPath) -> String {
        if path.usesInterfaceType(.wifi) {
            return "Wi-Fi"
        }
        if path.usesInterfaceType(.cellular) {
            return "Cellular"
        }
        if path.usesInterfaceType(.wiredEthernet) {
            return "Ethernet"
        }
        if path.usesInterfaceType(.loopback) {
            return "Loopback"
        }
        return path.status == .satisfied ? "Other" : "Unavailable"
    }
}

final class DriveTestRecorder: NSObject, CLLocationManagerDelegate {
    static let shared = DriveTestRecorder()

    static let recordingEnabledDefaultsKey = "driveTestRouteRecordingEnabled"
    private static let locationAuthorizedDefaultsKey = "driveTestRouteLocationAuthorized"

    static var isRouteRecordingEnabled: Bool {
        UserDefaults.standard.bool(forKey: recordingEnabledDefaultsKey)
    }

    static var isReadyForRouteRecording: Bool {
        let recorder = DriveTestRecorder.shared
        return recorder.isEnabled &&
            CLLocationManager.locationServicesEnabled() &&
            recorder.locationManager.authorizationStatus == .authorizedAlways
    }

    static func setRouteRecordingEnabled(_ isEnabled: Bool) {
        UserDefaults.standard.set(isEnabled, forKey: recordingEnabledDefaultsKey)
    }

    private static func setLocationAuthorized(_ isAuthorized: Bool) {
        UserDefaults.standard.set(isAuthorized, forKey: locationAuthorizedDefaultsKey)
    }

    var isEnabled: Bool {
        didSet {
            Self.setRouteRecordingEnabled(isEnabled)
            if !isEnabled {
                stop()
            }
        }
    }
    private(set) var latestLocation: MeasurementLocation?

    private let locationManager = CLLocationManager()
    private var latestLocationTimestamp: Date?
    private var isRecording = false
    #if os(iOS)
    private static let fullAccuracyPurposeKey = "DriveTestPreciseLocation"
    private var fullAccuracyRequestInFlight = false
    #endif

    private override init() {
        isEnabled = Self.isRouteRecordingEnabled
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = kCLDistanceFilterNone
        locationManager.activityType = .automotiveNavigation
        locationManager.pausesLocationUpdatesAutomatically = false
    }

    func startIfEnabled() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.startIfEnabled()
            }
            return
        }

        guard isEnabled, CLLocationManager.locationServicesEnabled() else { return }
        guard locationManager.authorizationStatus == .authorizedAlways else {
            Self.setLocationAuthorized(false)
            return
        }
        guard !isRecording else { return }

        latestLocation = nil
        latestLocationTimestamp = nil
        isRecording = true
        beginUpdates()
    }

    func requestLocationAccess() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.requestLocationAccess()
            }
            return
        }

        guard isEnabled, CLLocationManager.locationServicesEnabled() else { return }

        switch locationManager.authorizationStatus {
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            #if os(iOS)
            locationManager.requestAlwaysAuthorization()
            #else
            beginUpdates()
            #endif
        case .authorizedAlways:
            Self.setLocationAuthorized(true)
            requestPreciseLocationIfNeeded()
        case .denied, .restricted:
            Self.setLocationAuthorized(false)
        @unknown default:
            Self.setLocationAuthorized(false)
        }
    }

    func stop() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.stop()
            }
            return
        }

        guard isRecording else { return }
        isRecording = false
        locationManager.stopUpdatingLocation()
        latestLocation = nil
        latestLocationTimestamp = nil
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Self.setLocationAuthorized(manager.authorizationStatus == .authorizedAlways)
        if manager.authorizationStatus != .authorizedAlways, isRecording {
            stop()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last,
              location.horizontalAccuracy >= 0,
              isUsingPreciseLocation else { return }
        latestLocation = MeasurementLocation(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            speedMetersPerSecond: location.speed >= 0 ? location.speed : nil,
            courseDegrees: location.course >= 0 ? location.course : nil,
            horizontalAccuracyMeters: location.horizontalAccuracy
        )
        latestLocationTimestamp = location.timestamp
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // A transient Core Location failure must not terminate an active network test.
        if let locationError = error as? CLError,
           locationError.code == .denied {
            Self.setLocationAuthorized(false)
            stop()
        }
    }

    func locationForMeasurement(at date: Date = Date()) -> MeasurementLocation? {
        guard isUsingPreciseLocation,
              let latestLocation,
              let latestLocationTimestamp,
              date.timeIntervalSince(latestLocationTimestamp) <= 15 else {
            return nil
        }
        return latestLocation
    }

    func requestPreciseLocationIfNeeded() {
        #if os(iOS)
        guard locationManager.authorizationStatus == .authorizedAlways ||
                locationManager.authorizationStatus == .authorizedWhenInUse,
              locationManager.accuracyAuthorization == .reducedAccuracy,
              !fullAccuracyRequestInFlight,
              UIApplication.shared.applicationState == .active else {
            return
        }

        fullAccuracyRequestInFlight = true
        locationManager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: Self.fullAccuracyPurposeKey) { [weak self] _ in
            DispatchQueue.main.async {
                self?.fullAccuracyRequestInFlight = false
            }
        }
        #endif
    }

    private func beginUpdates() {
        #if os(iOS)
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.showsBackgroundLocationIndicator = true
        #endif
        locationManager.startUpdatingLocation()
    }

    private var isUsingPreciseLocation: Bool {
        #if os(iOS)
        return locationManager.accuracyAuthorization == .fullAccuracy
        #else
        return true
        #endif
    }
}

final class NetworkQualityMonitor: ObservableObject {
    @Published private(set) var summary = NetworkQualitySummary.empty

    private var timer: Timer?
    private var targetURL: URL?
    private var rtts: [Double] = []
    private var probeInFlight = false
    private var recoveryStartDate: Date?
    private var activeProbeTask: URLSessionDataTask?
    private var probeGeneration = UUID()
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 8
        session = URLSession(configuration: configuration)
    }

    func start(url: URL) {
        stop()
        probeGeneration = UUID()
        targetURL = url
        summary = .empty
        rtts = []
        recoveryStartDate = nil

        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            self?.probe()
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        probe()
    }

    func stop() {
        probeGeneration = UUID()
        timer?.invalidate()
        timer = nil
        activeProbeTask?.cancel()
        activeProbeTask = nil
        targetURL = nil
        probeInFlight = false
    }

    private func probe() {
        guard !probeInFlight, let targetURL else { return }
        probeInFlight = true
        let generation = probeGeneration

        var request = URLRequest(url: targetURL)
        request.httpMethod = "HEAD"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 8
        let start = Date()

        let task = session.dataTask(with: request) { [weak self] _, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.probeGeneration == generation else { return }
                self.probeInFlight = false
                self.activeProbeTask = nil
                self.summary.probeCount += 1

                // Any HTTP response proves the path reached the endpoint, even if it rejects HEAD.
                if error != nil || response == nil {
                    self.summary.failedProbeCount += 1
                    if self.recoveryStartDate == nil {
                        self.recoveryStartDate = Date()
                    }
                } else {
                    let rtt = max(0, Date().timeIntervalSince(start) * 1_000)
                    self.rtts.append(rtt)
                    if self.rtts.count > 120 {
                        self.rtts.removeFirst(self.rtts.count - 120)
                    }
                    self.summary.latestRTTMilliseconds = rtt
                    self.summary.medianRTTMilliseconds = percentile(self.rtts.sorted(), fraction: 0.50)
                    self.summary.jitterMilliseconds = averageAdjacentDifference(self.rtts)
                    if let recoveryStartDate = self.recoveryStartDate {
                        self.summary.lastRecoveryMilliseconds = max(0, Date().timeIntervalSince(recoveryStartDate) * 1_000)
                        self.recoveryStartDate = nil
                    }
                }
            }
        }
        activeProbeTask = task
        task.resume()
    }
}

final class EndpointInspector: NSObject, ObservableObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    @Published private(set) var isInspecting = false
    @Published private(set) var latestInspection: EndpointInspection?

    private var inspectionSession: URLSession?
    private var response: HTTPURLResponse?
    private var metrics: URLSessionTaskMetrics?
    private var originalURL: URL?
    private var redirectCount = 0

    func inspect(_ url: URL) {
        inspectionSession?.invalidateAndCancel()
        response = nil
        metrics = nil
        originalURL = url
        redirectCount = 0
        isInspecting = true

        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
        inspectionSession = session

        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        session.dataTask(with: request).resume()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard session == inspectionSession else {
            completionHandler(.cancel)
            return
        }
        self.response = response as? HTTPURLResponse
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard session == inspectionSession else { return }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard session == inspectionSession else {
            completionHandler(nil)
            return
        }
        redirectCount += 1
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard session == inspectionSession else { return }
        self.metrics = metrics
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard session == inspectionSession else { return }
        let transaction = metrics?.transactionMetrics.last
        let headers = response?.allHeaderFields
        let acceptRanges = headerValue("Accept-Ranges", in: headers)?.lowercased() ?? ""
        let expectedLength = response?.expectedContentLength ?? -1

        latestInspection = EndpointInspection(
            id: UUID(),
            inspectedAt: Date(),
            originalURL: originalURL?.absoluteString ?? task.originalRequest?.url?.absoluteString ?? "",
            finalURL: task.currentRequest?.url?.absoluteString ?? response?.url?.absoluteString,
            statusCode: response?.statusCode,
            redirectCount: redirectCount,
            protocolName: transaction?.networkProtocolName,
            server: headerValue("Server", in: headers),
            cacheControl: headerValue("Cache-Control", in: headers),
            contentEncoding: headerValue("Content-Encoding", in: headers),
            supportsByteRanges: acceptRanges.contains("bytes") || response?.statusCode == 206,
            contentLength: expectedLength >= 0 ? expectedLength : nil,
            setsCookies: headerValue("Set-Cookie", in: headers) != nil,
            errorDescription: error?.localizedDescription
        )
        isInspecting = false
        inspectionSession = nil
    }

    private func headerValue(_ name: String, in headers: [AnyHashable: Any]?) -> String? {
        guard let headers else { return nil }
        return headers.first { key, _ in
            String(describing: key).caseInsensitiveCompare(name) == .orderedSame
        }.map { String(describing: $0.value) }
    }
}

func percentile(_ values: [Double], fraction: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let clampedFraction = min(max(fraction, 0), 1)
    let index = Int((Double(values.count - 1) * clampedFraction).rounded())
    return values[index]
}

func averageAdjacentDifference(_ values: [Double]) -> Double {
    guard values.count > 1 else { return 0 }
    let differences = zip(values, values.dropFirst()).map { abs($1 - $0) }
    return differences.reduce(0, +) / Double(differences.count)
}
