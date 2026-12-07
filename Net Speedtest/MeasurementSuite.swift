import Combine
import CoreLocation
import CryptoKit
import Foundation
import Network
#if os(iOS)
import UIKit
#endif

extension URLRequest {
    mutating func preferHTTP3(_ preferred: Bool) {
        assumesHTTP3Capable = preferred && url?.scheme?.lowercased() == "https"
    }
}

struct MeasurementLocation: Codable, Hashable, Sendable {
    let latitude: Double
    let longitude: Double
    let speedMetersPerSecond: Double?
    let courseDegrees: Double?
    let horizontalAccuracyMeters: Double?
    // Optional so previously saved tests still decode.
    var capturedAt: Date? = nil
}

struct MeasurementSample: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    var throughputBps: Double
    let totalBytes: Int64
    let observedInterface: String
    var location: MeasurementLocation?
    // Keep gaps when compacting samples and retain compatibility with saved routes.
    var measurementSegment: Int? = nil
}

struct RouteLocationSummary: Codable, Sendable {
    var fixCount = 0
    var firstFixAt: Date?
    var lastFixAt: Date?
    var longestFixIntervalSeconds = 0.0
    var longestDeliveryIntervalSeconds = 0.0

    var averageFixIntervalSeconds: Double? {
        guard fixCount > 1, let firstFixAt, let lastFixAt else { return nil }
        return lastFixAt.timeIntervalSince(firstFixAt) / Double(fixCount - 1)
    }

    mutating func recordFix(at timestamp: Date) {
        if let lastFixAt {
            guard timestamp > lastFixAt else { return }
            longestFixIntervalSeconds = max(longestFixIntervalSeconds, timestamp.timeIntervalSince(lastFixAt))
        }
        if firstFixAt == nil { firstFixAt = timestamp }
        lastFixAt = timestamp
        fixCount += 1
    }
}

struct MeasurementSampleCadence {
    private var nextSampleAt: Date?

    mutating func shouldRecord(at now: Date, force: Bool = false) -> Bool {
        if !force, let nextSampleAt, now < nextSampleAt { return false }
        // Anchor to the schedule so timer jitter does not accumulate. Missed
        // intervals are skipped; no throughput samples are fabricated.
        let scheduledDate = nextSampleAt ?? now
        let elapsedIntervals = floor(max(0, now.timeIntervalSince(scheduledDate))) + 1
        nextSampleAt = scheduledDate.addingTimeInterval(elapsedIntervals)
        return true
    }
}

struct NetworkQualitySummary: Codable, Equatable, Sendable {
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

struct ConnectionTelemetry: Codable, Identifiable, Sendable {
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

struct EndpointInspection: Codable, Identifiable, Sendable {
    let id: UUID
    let inspectedAt: Date
    let originalURL: String
    let finalURL: String?
    let statusCode: Int?
    let redirectCount: Int
    let protocolName: String?
    let server: String?
    let isCloudflare: Bool
    let cfCacheStatus: String?
    let cfEdgeDatacenter: String?
    let cacheControl: String?
    let contentEncoding: String?
    let supportsByteRanges: Bool
    let contentLength: Int64?
    let setsCookies: Bool
    let errorDescription: String?
    var advertisesHTTP3: Bool? = nil

    var quicStatus: String {
        if statusCode != nil, protocolName == "h3" || protocolName?.hasPrefix("h3-") == true {
            return "Enabled (HTTP/3 negotiated)"
        }
        if advertisesHTTP3 == true { return "Advertised via Alt-Svc" }
        return advertisesHTTP3 == false ? "Not detected" : "Unavailable"
    }

    var assessment: String {
        if let errorDescription {
            return "Inspection failed: \(errorDescription)"
        }
        if let statusCode, !(200...399).contains(statusCode) {
            return "The endpoint returned HTTP \(statusCode), so it may reject or limit a long test."
        }
        if let contentEncoding, contentEncoding.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "identity" {
            return "The endpoint returned an encoded response despite the request for identity encoding. Download throughput tests require an unencoded response."
        }
        if !supportsByteRanges {
            return "Byte ranges are not advertised. Keep range-aware downloads off for this endpoint."
        }
        if let contentLength, contentLength < 512 * 1_024 * 1_024 {
            return "The advertised object is below 512 MB. Tests use parallel full-file requests for it instead of byte-range slices."
        }
        return "No obvious endpoint limitation was detected by this lightweight inspection."
    }
}

struct MeasurementStatisticsCheckpoint: Codable, Sendable {
    struct RateBucket: Codable, Sendable {
        var averageBps: Double
        var count: Int

        mutating func add(_ rate: Double) {
            count += 1
            averageBps += (rate - averageBps) / Double(count)
        }
    }

    var archivedRates: [Int: RateBucket]
    var archivedPeakBps: Double
    var retainedIntervals: [Double]?
    var gapPending: Bool
}

struct MeasurementSession: Codable, Identifiable, Sendable {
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
    var routeLocationSummary: RouteLocationSummary? = nil
    let completionReason: MeasurementCompletionReason?
    let totalTransferredBytes: Int64
    let peakThroughputBps: Double
    let medianThroughputBps: Double
    let p95ThroughputBps: Double
    let timeBelowThresholdSeconds: Double
    let observedInterface: String
    let quality: NetworkQualitySummary
    let endpointInspection: EndpointInspection?
    var samples: [MeasurementSample]
    var connectionTelemetry: [ConnectionTelemetry]
    let failures: [String]
    // History reads small summaries; full samples stay in each test's own file.
    var recordedSampleCount: Int? = nil
    var recordedRoutePointCount: Int? = nil
    var isHistorySummary: Bool? = nil
    var totalFailureCount: Int? = nil
    var totalTransactionCount: Int? = nil
    var throughputMeasurement: String? = nil
    // ISO8601 history dates in older files have whole-second precision.
    // Preserve the actual interval separately for accurate average goodput.
    var elapsedDurationSeconds: Double? = nil
    var statisticsCheckpoint: MeasurementStatisticsCheckpoint? = nil

    var routePointCount: Int {
        recordedRoutePointCount ?? samples.lazy.filter { $0.location != nil }.count
    }

    var historySummary: MeasurementSession {
        var summary = self
        summary.recordedSampleCount = recordedSampleCount ?? samples.count
        summary.recordedRoutePointCount = routePointCount
        summary.isHistorySummary = true
        summary.samples = []
        summary.connectionTelemetry = []
        summary.statisticsCheckpoint = nil
        return summary
    }
}

enum MeasurementCompletionReason: String, Codable, Sendable {
    case completed
    case stoppedEarly
    case batteryProtection
    case replacedByNewTest
    case interrupted
    case transferFailed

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
        case .interrupted:
            return "Interrupted"
        case .transferFailed:
            return "Transfer Failed"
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
    // Retain a full day at one-second cadence before applying the memory bound.
    private static let maximumSamples = 86_402
    private static let freshSampleCount = 4_096
    private static let bucketScale = log(1.01)
    private static let maximumTelemetryEntries = 500
    private static let maximumFailures = 50
    private static let continuousSampleInterval = 0.0...2.0
    private let throughputThresholdBps = 50_000_000.0

    let id: UUID
    let startedAt: Date
    let sourceURL: String
    let configuredDurationMinutes: Int
    let profileName: String?
    let networkSlice: String
    let multipathMode: String
    let parallelDownloads: Int
    let backgroundDownloaderEnabled: Bool
    let routeRecordingEnabled: Bool
    private(set) var samples: [MeasurementSample] = []
    var routeLocationSummary: RouteLocationSummary?
    var connectionTelemetry: [ConnectionTelemetry] = []
    var failures: [String] = []
    var totalFailureCount = 0
    var totalTransactionCount = 0
    var throughputMeasurement: String?
    var quality = NetworkQualitySummary.empty
    var endpointInspection: EndpointInspection?
    var peakThroughputBps = 0.0
    var timeBelowThresholdSeconds = 0.0
    var observedInterface = "Unknown"
    private var previousSampleDate: Date?
    private var throughputGapPending = false
    private var archivedRates: [Int: MeasurementStatisticsCheckpoint.RateBucket] = [:]
    private var archivedPeakBps = 0.0
    private var retainedIntervals: [Double]?

    init(
        sourceURL: String,
        configuredDurationMinutes: Int,
        profileName: String?,
        networkSlice: String,
        multipathMode: String,
        parallelDownloads: Int,
        backgroundDownloaderEnabled: Bool,
        routeRecordingEnabled: Bool,
        id: UUID = UUID(),
        startedAt: Date = Date()
    ) {
        self.id = id
        self.startedAt = startedAt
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
        let clampedThroughput = throughputBps.isFinite ? max(0, throughputBps) : 0
        peakThroughputBps = max(peakThroughputBps, clampedThroughput)
        self.observedInterface = observedInterface

        var measurementSegment = samples.last?.measurementSegment
        var measuredInterval = 0.0
        if let previousSampleDate {
            let elapsed = timestamp.timeIntervalSince(previousSampleDate)
            if throughputGapPending || !Self.continuousSampleInterval.contains(elapsed) {
                measurementSegment = (measurementSegment ?? 0) + 1
            } else {
                measuredInterval = elapsed
            }
        }
        if clampedThroughput < throughputThresholdBps { timeBelowThresholdSeconds += measuredInterval }
        retainedIntervals?.append(measuredInterval)
        previousSampleDate = timestamp
        throughputGapPending = false

        samples.append(
            MeasurementSample(
                id: UUID(),
                timestamp: timestamp,
                throughputBps: clampedThroughput,
                totalBytes: totalBytes,
                observedInterface: observedInterface,
                location: location,
                measurementSegment: measurementSegment
            )
        )
        compactSamplesIfNeeded()
    }

    func markThroughputGap() {
        throughputGapPending = true
    }

    func appendTelemetry(_ telemetry: ConnectionTelemetry) {
        totalTransactionCount += 1
        connectionTelemetry.append(telemetry)
        if connectionTelemetry.count > Self.maximumTelemetryEntries {
            connectionTelemetry.removeFirst(connectionTelemetry.count - Self.maximumTelemetryEntries)
        }
    }

    func applyRouteLocations(_ locations: [MeasurementLocation]) {
        guard routeRecordingEnabled else { return }
        let fixes = locations.filter { $0.capturedAt != nil }.sorted { $0.capturedAt! < $1.capturedAt! }
        guard let firstTimestamp = fixes.first?.capturedAt,
              let lastTimestamp = fixes.last?.capturedAt else { return }

        // Backfill delayed batches using their capture times, never the delivery time.
        // A fix can only label a sample within 1.5 seconds; real GPS outages stay gaps.
        let tolerance = 1.5
        for index in samples.indices.reversed() {
            let timestamp = samples[index].timestamp
            if timestamp < firstTimestamp.addingTimeInterval(-tolerance) { break }
            if timestamp > lastTimestamp.addingTimeInterval(tolerance) { continue }
            guard let nearest = fixes.min(by: {
                abs($0.capturedAt!.timeIntervalSince(timestamp)) < abs($1.capturedAt!.timeIntervalSince(timestamp))
            }), let capturedAt = nearest.capturedAt else { continue }
            let distance = abs(capturedAt.timeIntervalSince(timestamp))
            let existingDistance = samples[index].location?.capturedAt.map {
                abs($0.timeIntervalSince(timestamp))
            } ?? .infinity
            if distance <= tolerance, distance < existingDistance {
                samples[index].location = nearest
            }
        }
    }

    func appendFailure(_ description: String) {
        guard !description.isEmpty else { return }
        totalFailureCount += 1
        if failures.count < Self.maximumFailures { failures.append(description) }
    }

    func completed(
        at endDate: Date,
        totalTransferredBytes: Int64,
        completionReason: MeasurementCompletionReason,
        checkpoint: Bool = false
    ) -> MeasurementSession {
        let percentiles = checkpoint ? (median: 0.0, p95: 0.0) : throughputPercentiles()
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
            routeLocationSummary: routeLocationSummary,
            completionReason: completionReason,
            totalTransferredBytes: totalTransferredBytes,
            peakThroughputBps: peakThroughputBps,
            medianThroughputBps: percentiles.median,
            p95ThroughputBps: percentiles.p95,
            timeBelowThresholdSeconds: timeBelowThresholdSeconds,
            observedInterface: observedInterface,
            quality: quality,
            endpointInspection: endpointInspection,
            samples: samples,
            connectionTelemetry: connectionTelemetry,
            failures: failures,
            totalFailureCount: totalFailureCount,
            totalTransactionCount: totalTransactionCount,
            throughputMeasurement: throughputMeasurement,
            elapsedDurationSeconds: max(0, endDate.timeIntervalSince(startedAt)),
            statisticsCheckpoint: checkpoint ? MeasurementStatisticsCheckpoint(
                archivedRates: archivedRates, archivedPeakBps: archivedPeakBps,
                retainedIntervals: retainedIntervals, gapPending: throughputGapPending
            ) : nil
        )
    }

    convenience init(restoring session: MeasurementSession) {
        self.init(sourceURL: session.sourceURL, configuredDurationMinutes: session.configuredDurationMinutes,
                  profileName: session.profileName, networkSlice: session.networkSlice, multipathMode: session.multipathMode,
                  parallelDownloads: session.parallelDownloads, backgroundDownloaderEnabled: session.backgroundDownloaderEnabled,
                  routeRecordingEnabled: session.routeRecordingEnabled, id: session.id, startedAt: session.startedAt)
        samples = session.samples
        previousSampleDate = samples.last?.timestamp
        routeLocationSummary = session.routeLocationSummary
        connectionTelemetry = session.connectionTelemetry
        failures = session.failures
        totalFailureCount = session.totalFailureCount ?? failures.count
        totalTransactionCount = session.totalTransactionCount ?? connectionTelemetry.count
        quality = session.quality
        endpointInspection = session.endpointInspection
        peakThroughputBps = session.peakThroughputBps
        if let checkpoint = session.statisticsCheckpoint {
            archivedRates = checkpoint.archivedRates
            archivedPeakBps = checkpoint.archivedPeakBps
            if let intervals = checkpoint.retainedIntervals, intervals.count == samples.count {
                retainedIntervals = intervals
            }
            throughputGapPending = checkpoint.gapPending
            timeBelowThresholdSeconds = session.timeBelowThresholdSeconds
        } else {
            let retainedTotal = samples.indices.reduce(0.0) { total, index in
                total + (samples[index].throughputBps < throughputThresholdBps ? interval(at: index) : 0)
            }
            // Legacy compaction did not retain weights. Use the best available
            // duration and peak while keeping the remaining rates available.
            let mayHaveCompacted = samples.count >= Self.maximumSamples / 2 && samples.indices.dropFirst().contains { index in
                samples[index].measurementSegment == samples[index - 1].measurementSegment &&
                    samples[index].timestamp.timeIntervalSince(samples[index - 1].timestamp) > 1.5
            }
            timeBelowThresholdSeconds = mayHaveCompacted ? max(retainedTotal, session.timeBelowThresholdSeconds) : retainedTotal
            archivedPeakBps = mayHaveCompacted ? session.peakThroughputBps : 0
        }
        observedInterface = session.observedInterface
        throughputMeasurement = session.throughputMeasurement
    }

    func backfillThroughput(from start: Date, origin: Date, rate: (Double) -> Double) {
        var peakNeedsReview = false
        for index in samples.indices.reversed() {
            if samples[index].timestamp < start { break }
            let elapsed = samples[index].timestamp.timeIntervalSince(origin)
            let previous = samples[index].throughputBps
            let observed = rate(elapsed)
            let corrected = observed.isFinite ? max(0, observed) : 0
            if (previous < throughputThresholdBps) != (corrected < throughputThresholdBps) {
                let measuredInterval = interval(at: index)
                timeBelowThresholdSeconds += corrected < throughputThresholdBps ? measuredInterval : -measuredInterval
            }
            if previous == peakThroughputBps && corrected < previous { peakNeedsReview = true }
            samples[index].throughputBps = corrected
            peakThroughputBps = max(peakThroughputBps, corrected)
        }
        timeBelowThresholdSeconds = max(0, timeBelowThresholdSeconds)
        if peakNeedsReview {
            peakThroughputBps = max(archivedPeakBps, samples.lazy.map(\.throughputBps).max() ?? 0)
        }
    }

    private func interval(at index: Int) -> Double {
        if let retainedIntervals { return retainedIntervals[index] }
        guard index > 0, samples[index].measurementSegment == samples[index - 1].measurementSegment else { return 0 }
        let elapsed = samples[index].timestamp.timeIntervalSince(samples[index - 1].timestamp)
        return Self.continuousSampleInterval.contains(elapsed) ? elapsed : 0
    }

    private func compactSamplesIfNeeded() {
        guard samples.count > Self.maximumSamples else { return }

        let freshSampleStart = samples.count - Self.freshSampleCount
        var compacted: [MeasurementSample] = []
        var intervals: [Double] = []
        for (index, sample) in samples.enumerated() {
            if index >= freshSampleStart || index.isMultiple(of: 2) {
                compacted.append(sample)
                intervals.append(interval(at: index))
            } else {
                let rate = sample.throughputBps
                let key = rate == 0 ? -1 : Int(log(max(1, rate)) / Self.bucketScale)
                archivedRates[key, default: .init(averageBps: 0, count: 0)].add(rate)
                archivedPeakBps = max(archivedPeakBps, rate)
            }
        }
        samples = compacted
        retainedIntervals = intervals
    }

    private func throughputPercentiles() -> (median: Double, p95: Double) {
        if archivedRates.isEmpty {
            let rates = samples.map(\.throughputBps).sorted()
            return (percentile(rates, fraction: 0.50), percentile(rates, fraction: 0.95))
        }
        // Every input reading contributes once. Archived buckets keep one
        // representative rate for readings within about one percent.
        var weighted = archivedRates.values.filter { (1...32_000_000_000).contains($0.count) && $0.averageBps.isFinite }
        weighted.append(contentsOf: samples.map { .init(averageBps: $0.throughputBps, count: 1) })
        weighted.sort { $0.averageBps < $1.averageBps }
        let count = weighted.reduce(0) { $0 + $1.count }
        guard count > 0 else { return (0, 0) }
        let medianIndex = Int((Double(count - 1) * 0.50).rounded())
        let p95Index = Int((Double(count - 1) * 0.95).rounded())
        var preceding = 0
        var median = 0.0
        for bucket in weighted {
            let end = preceding + bucket.count
            if preceding <= medianIndex && medianIndex < end { median = bucket.averageBps }
            if p95Index < end { return (median, bucket.averageBps) }
            preceding = end
        }
        return (median, weighted.last?.averageBps ?? 0)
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

struct GPSHistoryCleanupResult {
    let changedSessionCount: Int
    let removedPointCount: Int
    let reasonCounts: [GPSCleanupReason: Int]
    let skippedSessionCount: Int
}

private enum GPSHistoryCleanupError: LocalizedError {
    case busy
    case unsavedHistory
    case historyChanged
    case invalidUndo
    case notApplied(String)
    case interrupted(String)

    var errorDescription: String? {
        switch self {
        case .busy:
            return "A GPS history operation is already running."
        case .unsavedHistory:
            return "Retry saving the unsaved tests before cleaning GPS history."
        case .historyChanged:
            return "History changed while GPS data was being prepared. No prepared changes were applied. Please try again."
        case .invalidUndo:
            return "The saved GPS undo data could not be verified. Your current history was preserved."
        case .notApplied(let message):
            return "GPS cleanup was not applied: \(message) History and any previous Undo were preserved."
        case .interrupted(let message):
            return "The GPS history operation stopped: \(message) Original data is still saved. Use Undo GPS Cleanup to restore any tests already changed."
        }
    }
}

// The manifest is also a recovery journal: it is durable before the first live
// replacement. A force quit can leave a mix of original and cleaned files; Undo
// recognizes their hashes and restores only files still matching this cleanup.
private struct GPSHistoryCleanupManifest: Codable {
    struct Entry: Codable {
        let id: UUID
        let originalHash: String
        let cleanedHash: String
        let reasonCounts: [GPSCleanupReason: Int]
    }

    let version: Int
    let transactionID: UUID
    let entries: [Entry]
}

private struct GPSHistoryFileFingerprint: Equatable {
    let modifiedAt: Date
    let size: UInt64
    let fileNumber: UInt64

    init(_ url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let modifiedAt = attributes[.modificationDate] as? Date,
              let size = attributes[.size] as? NSNumber,
              let fileNumber = attributes[.systemFileNumber] as? NSNumber else {
            throw GPSHistoryCleanupError.historyChanged
        }
        self.modifiedAt = modifiedAt
        self.size = size.uint64Value
        self.fileNumber = fileNumber.uint64Value
    }
}

private struct GPSHistoryPreparedChange {
    let entry: GPSHistoryCleanupManifest.Entry
    let fingerprint: GPSHistoryFileFingerprint
    let summary: MeasurementSession
}

// JSONDecoder has already validated the complete session. Locate only the
// values being edited, preserving every other byte (including numeric tokens
// that Foundation's JSON serializer can otherwise round during re-encoding).
private struct GPSHistoryJSONPatch {
    private let bytes: [UInt8]
    private var offset = 0

    static func removingLocations(at indices: Set<Int>, retainedPointCount: Int,
                                  sampleCount: Int, from data: Data) throws -> Data {
        var scanner = Self(bytes: Array(data))
        let (fields, closingBrace) = try scanner.objectFields()
        guard let samplesRange = fields["samples"], retainedPointCount >= 0,
              indices.allSatisfy({ (0..<sampleCount).contains($0) }) else {
            throw MeasurementHistoryArchiveError.invalidFile
        }
        var edits: [(Range<Int>, Data)] = []
        scanner.offset = samplesRange.lowerBound
        try scanner.consume(91) // [
        var sampleIndex = 0
        scanner.skipWhitespace()
        while scanner.current != 93 {
            if indices.contains(sampleIndex) {
                let (sampleFields, _) = try scanner.objectFields()
                guard let location = sampleFields["location"] else {
                    throw MeasurementHistoryArchiveError.invalidFile
                }
                edits.append((location, Data("null".utf8)))
            } else {
                _ = try scanner.valueRange()
            }
            sampleIndex += 1
            scanner.skipWhitespace()
            if scanner.current == 93 { break }
            try scanner.consume(44) // ,
        }
        try scanner.consume(93)
        guard sampleIndex == sampleCount, edits.count == indices.count else {
            throw MeasurementHistoryArchiveError.invalidFile
        }
        if let countRange = fields["recordedRoutePointCount"] {
            edits.append((countRange, Data(String(retainedPointCount).utf8)))
        } else {
            edits.append((closingBrace..<closingBrace,
                          Data(",\"recordedRoutePointCount\":\(retainedPointCount)".utf8)))
        }
        var result = Data()
        result.reserveCapacity(data.count)
        var copiedThrough = 0
        for (range, replacement) in edits.sorted(by: { $0.0.lowerBound < $1.0.lowerBound }) {
            guard range.lowerBound >= copiedThrough else { throw MeasurementHistoryArchiveError.invalidFile }
            result.append(data[copiedThrough..<range.lowerBound])
            result.append(replacement)
            copiedThrough = range.upperBound
        }
        result.append(data[copiedThrough..<data.count])
        return result
    }

    private var current: UInt8? { offset < bytes.count ? bytes[offset] : nil }

    private mutating func skipWhitespace() {
        while let byte = current, byte == 32 || byte == 9 || byte == 10 || byte == 13 { offset += 1 }
    }

    private mutating func consume(_ byte: UInt8) throws {
        skipWhitespace()
        guard current == byte else { throw MeasurementHistoryArchiveError.invalidFile }
        offset += 1
    }

    private mutating func stringRange() throws -> Range<Int> {
        skipWhitespace()
        let start = offset
        guard current == 34 else { throw MeasurementHistoryArchiveError.invalidFile }
        offset += 1
        while let byte = current {
            offset += 1
            if byte == 34 { return start..<offset }
            if byte == 92 { // Escaped quote, slash, backslash or Unicode escape.
                guard current != nil else { throw MeasurementHistoryArchiveError.invalidFile }
                offset += 1
            }
        }
        throw MeasurementHistoryArchiveError.invalidFile
    }

    private mutating func valueRange() throws -> Range<Int> {
        skipWhitespace()
        let start = offset
        guard let first = current else { throw MeasurementHistoryArchiveError.invalidFile }
        if first == 34 { return try stringRange() }
        if first == 123 || first == 91 {
            var closings: [UInt8] = []
            repeat {
                guard let byte = current else { throw MeasurementHistoryArchiveError.invalidFile }
                if byte == 34 {
                    _ = try stringRange()
                    continue
                }
                if byte == 123 { closings.append(125) }
                if byte == 91 { closings.append(93) }
                if byte == 125 || byte == 93 {
                    guard closings.popLast() == byte else { throw MeasurementHistoryArchiveError.invalidFile }
                }
                offset += 1
            } while !closings.isEmpty
        } else {
            while let byte = current,
                  byte != 44 && byte != 125 && byte != 93 && byte != 32 && byte != 9 && byte != 10 && byte != 13 {
                offset += 1
            }
        }
        guard offset > start else { throw MeasurementHistoryArchiveError.invalidFile }
        return start..<offset
    }

    private mutating func objectFields() throws -> ([String: Range<Int>], Int) {
        try consume(123) // {
        var fields: [String: Range<Int>] = [:]
        skipWhitespace()
        while current != 125 {
            let keyRange = try stringRange()
            let keyBytes = bytes[(keyRange.lowerBound + 1)..<(keyRange.upperBound - 1)]
            let key: String
            if keyBytes.contains(92) {
                key = try JSONDecoder().decode(String.self, from: Data(bytes[keyRange]))
            } else {
                key = String(decoding: keyBytes, as: UTF8.self)
            }
            // Ambiguous duplicate members must never choose a different value
            // from the decoder that selected the samples being cleaned.
            guard fields[key] == nil else { throw MeasurementHistoryArchiveError.invalidFile }
            try consume(58) // :
            fields[key] = try valueRange()
            skipWhitespace()
            if current == 125 { break }
            try consume(44)
        }
        let closingBrace = offset
        try consume(125)
        return (fields, closingBrace)
    }
}

private struct GPSHistoryPreparedOperation {
    let directory: URL
    let transactionID: UUID
    let changes: [GPSHistoryPreparedChange]
    let undoManifestData: Data?
    let skippedSessionCount: Int

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func file(_ id: UUID, suffix: String, in directory: URL) -> URL {
        directory.appendingPathComponent("\(id.uuidString.lowercased()).\(suffix).json")
    }

    static func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gps-cleanup-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func readStableSession(_ url: URL) throws -> (Data, GPSHistoryFileFingerprint) {
        let before = try GPSHistoryFileFingerprint(url)
        let data = try MeasurementHistoryBackupSnapshot.readSessionData(from: url)
        guard before == (try GPSHistoryFileFingerprint(url)) else {
            throw GPSHistoryCleanupError.historyChanged
        }
        return (data, before)
    }

    static func writeSummary(_ session: MeasurementSession, in directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(session.historySummary).write(to: file(session.id, suffix: "summary", in: directory), options: .atomic)
    }

    static func prepareCleanup(ids: [UUID], sessionsDirectory: URL) throws -> Self {
        let directory = try makeDirectory()
        do {
            var changes: [GPSHistoryPreparedChange] = []
            for id in ids {
                try autoreleasepool {
                    let source = sessionsDirectory.appendingPathComponent("\(id.uuidString.lowercased()).json")
                    let (original, fingerprint) = try readStableSession(source)
                    let session = try MeasurementHistoryBackupSnapshot.decodeSession(original)
                    guard session.id == id else { throw MeasurementHistoryArchiveError.invalidFile }
                    let rejected = GPSQualityCleanup.analyze(samples: session.samples)
                    guard !rejected.isEmpty else { return }
                    var reasonCounts: [GPSCleanupReason: Int] = [:]
                    for (index, reason) in rejected {
                        guard session.samples.indices.contains(index), session.samples[index].location != nil else {
                            throw MeasurementHistoryArchiveError.invalidFile
                        }
                        reasonCounts[reason, default: 0] += 1
                    }
                    let cleaned = try GPSHistoryJSONPatch.removingLocations(at: Set(rejected.keys),
                        retainedPointCount: session.samples.filter { $0.location != nil }.count - rejected.count,
                        sampleCount: session.samples.count, from: original)
                    let cleanedSession = try MeasurementHistoryBackupSnapshot.decodeSession(cleaned)
                    try original.write(to: file(id, suffix: "original", in: directory), options: .atomic)
                    try cleaned.write(to: file(id, suffix: "replacement", in: directory), options: .atomic)
                    try writeSummary(cleanedSession, in: directory)
                    let entry = GPSHistoryCleanupManifest.Entry(id: id, originalHash: hash(original),
                        cleanedHash: hash(cleaned), reasonCounts: reasonCounts)
                    changes.append(GPSHistoryPreparedChange(entry: entry, fingerprint: fingerprint,
                        summary: cleanedSession.historySummary))
                }
            }
            return Self(directory: directory, transactionID: UUID(), changes: changes,
                        undoManifestData: nil, skippedSessionCount: 0)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    static func prepareUndo(undoDirectory: URL, sessionsDirectory: URL) throws -> Self {
        let manifestData = try Data(contentsOf: undoDirectory.appendingPathComponent("current.json"))
        let manifest = try JSONDecoder().decode(GPSHistoryCleanupManifest.self, from: manifestData)
        guard manifest.version == 1,
              Set(manifest.entries.map(\.id)).count == manifest.entries.count else {
            throw GPSHistoryCleanupError.invalidUndo
        }
        let originals = undoDirectory.appendingPathComponent(manifest.transactionID.uuidString.lowercased())
        let directory = try makeDirectory()
        do {
            var changes: [GPSHistoryPreparedChange] = []
            var skipped = 0
            for entry in manifest.entries {
                try autoreleasepool {
                    let source = sessionsDirectory.appendingPathComponent("\(entry.id.uuidString.lowercased()).json")
                    guard FileManager.default.fileExists(atPath: source.path) else {
                        skipped += 1 // Explicit deletion must not be undone here.
                        return
                    }
                    let (current, fingerprint) = try readStableSession(source)
                    let currentHash = hash(current)
                    if currentHash == entry.originalHash { return } // Already restored, or never replaced before a force quit.
                    guard currentHash == entry.cleanedHash else {
                        skipped += 1 // A newer edit must never be overwritten.
                        return
                    }
                    let original = try MeasurementHistoryBackupSnapshot.readSessionData(from: file(entry.id, suffix: "original", in: originals))
                    guard hash(original) == entry.originalHash else { throw GPSHistoryCleanupError.invalidUndo }
                    let session = try MeasurementHistoryBackupSnapshot.decodeSession(original)
                    guard session.id == entry.id else { throw GPSHistoryCleanupError.invalidUndo }
                    try original.write(to: file(entry.id, suffix: "replacement", in: directory), options: .atomic)
                    try writeSummary(session, in: directory)
                    changes.append(GPSHistoryPreparedChange(entry: entry, fingerprint: fingerprint,
                        summary: session.historySummary))
                }
            }
            return Self(directory: directory, transactionID: manifest.transactionID, changes: changes,
                        undoManifestData: manifestData, skippedSessionCount: skipped)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}

enum MeasurementHistoryArchiveError: LocalizedError {
    case unavailable
    case invalidFile
    case unsupportedSchema(Int)
    case oversized
    case insufficientStorage
    case incompleteHistory(String)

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
        case .incompleteHistory(let warning):
            return "A complete backup could not be created because some saved history could not be read. \(warning)"
        }
    }
}

// A file-backed backup keeps memory bounded by one test, regardless of history
// size. Records contain the original JSON bytes, including fields unknown to
// this version of the app. Each record is length-prefixed and checksummed.
struct MeasurementHistoryBackupSnapshot {
    struct Record {
        let id: UUID
        let url: URL
        let pendingData: Data?
    }

    static let magic = Data("NetSpeedtest History Backup\n".utf8)
    static let maximumSessionBytes = 48 * 1_024 * 1_024
    let records: [Record]

    func writeArchive() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("history-export-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("net-speedtest-history.netspeedtestbackup")
        do {
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.write(contentsOf: Self.magic)
            try Self.writeInteger(2, to: handle)
            try Self.writeInteger(UInt64(records.count), to: handle)
            for record in records {
                try autoreleasepool {
                    let data = try record.pendingData ?? Self.readSessionData(from: record.url)
                    let session = try Self.decodeSession(data)
                    guard session.id == record.id else { throw MeasurementHistoryArchiveError.invalidFile }
                    try Self.writeInteger(UInt64(data.count), to: handle)
                    try handle.write(contentsOf: data)
                    try handle.write(contentsOf: Data(SHA256.hash(data: data)))
                }
            }
            try handle.synchronize()
            return url
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    static func readSessionData(from url: URL) throws -> Data {
        guard try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 <= maximumSessionBytes else {
            throw MeasurementHistoryArchiveError.oversized
        }
        return try Data(contentsOf: url)
    }

    static func decodeSession(_ data: Data) throws -> MeasurementSession {
        guard data.count <= maximumSessionBytes else { throw MeasurementHistoryArchiveError.oversized }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let session = try decoder.decode(MeasurementSession.self, from: data)
        guard session.isHistorySummary != true else { throw MeasurementHistoryArchiveError.invalidFile }
        return session
    }

    static func writeInteger(_ value: UInt64, to handle: FileHandle) throws {
        var value = value.bigEndian
        try withUnsafeBytes(of: &value) { try handle.write(contentsOf: Data($0)) }
    }

    static func readExactly(_ count: Int, from handle: FileHandle) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let chunk = try handle.read(upToCount: count - data.count), !chunk.isEmpty else {
                throw MeasurementHistoryArchiveError.invalidFile
            }
            data.append(chunk)
        }
        return data
    }

    static func readInteger(from handle: FileHandle) throws -> UInt64 {
        try readExactly(8, from: handle).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
}

// A route viewer captures only these immutable sources on the main actor, then
// reads one full test at a time in the background. Pending saves are retained by
// value; normal history keeps its samples on disk until needed. A disk source
// reads the current atomic file revision, and can fail independently if deleted.
struct MeasurementRouteSource: Sendable {
    let id: UUID
    let url: URL
    let inMemorySession: MeasurementSession?

    func loadSession() throws -> MeasurementSession {
        let session = try inMemorySession ?? MeasurementHistoryBackupSnapshot.decodeSession(
            MeasurementHistoryBackupSnapshot.readSessionData(from: url)
        )
        guard session.id == id, session.isHistorySummary != true else {
            throw MeasurementHistoryArchiveError.invalidFile
        }
        return session
    }
}

// Only fully validated imports reach the live store. The app's temporary folder
// also allows the OS to reclaim staging files left behind by a force quit.
struct MeasurementHistoryStagedImport {
    let directory: URL
    var summaries: [UUID: MeasurementSession] = [:]
    var duplicateCount = 0

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("history-import-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }

    mutating func add(_ data: Data) throws {
        let session = try MeasurementHistoryBackupSnapshot.decodeSession(data)
        guard summaries[session.id] == nil else {
            duplicateCount += 1
            return
        }
        try data.write(to: directory.appendingPathComponent("\(session.id.uuidString.lowercased()).json"), options: .atomic)
        summaries[session.id] = session.historySummary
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
    @Published private(set) var saveError: String?
    @Published private(set) var gpsCleanupUndoAvailable = false
    var onResultSettled: ((UUID) -> Void)?
    private let maximumSessionBytes = 48 * 1_024 * 1_024
    private let maximumArchiveBytes = 256 * 1_024 * 1_024
    private let storageURL: URL
    private let sessionsDirectory: URL
    private let exportTemporaryDirectory: URL
    private let saveQueue = DispatchQueue(label: "com.globex.netspeedtest.history-save", qos: .utility)
    private var hasLoadedSessions = false
    private var unsavedSessions: [UUID: MeasurementSession] = [:]
    private var pendingSaveTokens: [UUID: UUID] = [:]
    private var historyMutationVersion: UInt64 = 0
    private var gpsHistoryOperationInProgress = false

    private var migrationWarningURL: URL {
        storageURL.deletingLastPathComponent().appendingPathComponent("history-migration-warning.txt")
    }

    private var gpsCleanupUndoDirectory: URL {
        storageURL.deletingLastPathComponent().appendingPathComponent("GPSCleanupUndo", isDirectory: true)
    }

    private var gpsCleanupUndoManifestURL: URL {
        gpsCleanupUndoDirectory.appendingPathComponent("current.json")
    }

    init(directory: URL? = nil, exportTemporaryDirectory: URL = FileManager.default.temporaryDirectory) {
        let supportDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = directory ?? supportDirectory.appendingPathComponent("NetSpeedtest", isDirectory: true)
        storageURL = directory.appendingPathComponent("measurement-sessions.json")
        sessionsDirectory = directory.appendingPathComponent("MeasurementSessions", isDirectory: true)
        self.exportTemporaryDirectory = exportTemporaryDirectory
        gpsCleanupUndoAvailable = FileManager.default.fileExists(atPath: gpsCleanupUndoManifestURL.path)
    }

    func reload() {
        load(force: true)
    }

    @discardableResult
    func save(_ session: MeasurementSession) -> Bool {
        pendingSaveTokens.removeValue(forKey: session.id)
        stageVisibleResult(session)
        do {
            try persistSession(session)
            resolveSave(of: session.id, error: nil)
            return true
        } catch {
            resolveSave(of: session.id, error: error)
            return false
        }
    }

    // Mutating store state and publishing results occurs on the main queue.
    // The worker encodes and writes a private file before the main queue installs it.
    func saveInBackground(_ session: MeasurementSession, completion: @escaping (Bool) -> Void) {
        let token = UUID()
        pendingSaveTokens[session.id] = token
        stageVisibleResult(session)
        let parent = sessionsDirectory
        let staged = parent.appendingPathComponent(".pending-\(token.uuidString).json")
        let maximumSessionBytes = self.maximumSessionBytes
        saveQueue.async {
            let prepared = Result {
                let encoder = Self.makeEncoder()
                let raw = try Self.encodeRaw(session, with: encoder, maximumBytes: maximumSessionBytes)
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                try raw.write(to: staged, options: .atomic)
                return try? encoder.encode(session.historySummary)
            }
            DispatchQueue.main.async { [self] in
                defer { try? FileManager.default.removeItem(at: staged) }
                guard self.pendingSaveTokens[session.id] == token else {
                    // A deleted result must stay deleted. Another save may
                    // already have accepted responsibility for a same-ID result.
                    completion(self.unsavedSessions[session.id] == nil)
                    return
                }
                self.pendingSaveTokens.removeValue(forKey: session.id)
                do {
                    let summary = try prepared.get()
                    let destination = self.sessionURL(session.id)
                    self.invalidateSummary(for: session.id)
                    if FileManager.default.fileExists(atPath: destination.path) {
                        _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
                    } else {
                        try FileManager.default.moveItem(at: staged, to: destination)
                    }
                    if let summary { try? summary.write(to: self.summaryURL(session.id), options: .atomic) }
                    self.resolveSave(of: session.id, error: nil)
                    completion(true)
                } catch {
                    self.resolveSave(of: session.id, error: error)
                    completion(false)
                }
            }
        }
    }

    private func stageVisibleResult(_ session: MeasurementSession) {
        ensureSessionsLoaded()
        historyMutationVersion &+= 1
        // Keep the completed result available even if encoding or disk I/O fails.
        unsavedSessions[session.id] = session
        sessions.removeAll { $0.id == session.id }
        sessions.append(session.historySummary)
        sessions.sort { $0.startedAt > $1.startedAt }
    }

    private func resolveSave(of id: UUID, error: Error?) {
        if let error {
            saveError = "Could not save a completed test: \(error.localizedDescription) The result is kept in memory. Retry saving before closing the app."
        } else {
            unsavedSessions.removeValue(forKey: id)
            updateSaveWarning()
            onResultSettled?(id)
        }
    }

    private func updateSaveWarning() {
        saveError = unsavedSessions.keys.contains { pendingSaveTokens[$0] == nil }
            ? "Some completed tests are still waiting to be saved. Tap Retry Saving." : nil
    }

    func retryUnsavedSessions() {
        for session in Array(unsavedSessions.values) where pendingSaveTokens[session.id] == nil {
            save(session)
        }
    }

    func retryUnsavedSessionsInBackground() {
        for session in Array(unsavedSessions.values) where pendingSaveTokens[session.id] == nil {
            saveInBackground(session) { _ in }
        }
    }

    func hasDurableResult(_ id: UUID) -> Bool {
        guard let data = try? readData(from: sessionURL(id), maximumBytes: maximumSessionBytes),
              let session = try? decoder().decode(MeasurementSession.self, from: data) else { return false }
        return session.id == id && session.isHistorySummary != true
    }

    func hasPendingResult(_ id: UUID) -> Bool {
        unsavedSessions[id] != nil
    }

    func loadSession(_ session: MeasurementSession) throws -> MeasurementSession {
        if let pending = unsavedSessions[session.id] { return pending }
        guard session.isHistorySummary == true else { return session }
        let data = try readData(from: sessionURL(session.id), maximumBytes: maximumSessionBytes)
        let result = try decoder().decode(MeasurementSession.self, from: data)
        guard result.id == session.id, result.isHistorySummary != true else {
            throw MeasurementHistoryArchiveError.invalidFile
        }
        return result
    }

    @MainActor
    func sessionReadSource(_ session: MeasurementSession) -> MeasurementRouteSource {
        MeasurementRouteSource(id: session.id, url: sessionURL(session.id),
            inMemorySession: unsavedSessions[session.id] ?? (session.isHistorySummary == true ? nil : session))
    }

    @MainActor
    func prepareRouteHistorySnapshot() -> [MeasurementRouteSource] {
        ensureSessionsLoaded()
        return sessions.compactMap { session in
            let pending = unsavedSessions[session.id]
            guard (pending ?? session).routePointCount > 0 else { return nil }
            return MeasurementRouteSource(
                id: session.id,
                url: sessionURL(session.id),
                inMemorySession: pending ?? (session.isHistorySummary == true ? nil : session)
            )
        }
    }

    func delete(_ session: MeasurementSession) {
        ensureSessionsLoaded()
        do {
            let url = sessionURL(session.id)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            // The summary is a disposable cache; the full file is authoritative.
            invalidateSummary(for: session.id)
            pendingSaveTokens.removeValue(forKey: session.id)
            unsavedSessions.removeValue(forKey: session.id)
            sessions.removeAll { $0.id == session.id }
            historyMutationVersion &+= 1
            updateSaveWarning()
            onResultSettled?(session.id)
        } catch {
            loadWarning = "Could not delete the test: \(error.localizedDescription)"
        }
    }

    func deleteAll() {
        ensureSessionsLoaded()
        for session in sessions { delete(session) }
    }

    @MainActor
    func purgeLocalRecoveryCopies() throws {
        guard !gpsHistoryOperationInProgress else { throw GPSHistoryCleanupError.busy }
        let files = FileManager.default
        let historyDirectory = storageURL.deletingLastPathComponent()
        let legacyCopies = try files.contentsOfDirectory(at: historyDirectory, includingPropertiesForKeys: nil).filter { url in
            guard url.pathExtension == "json" else { return false }
            return url == storageURL || url.lastPathComponent.hasPrefix("measurement-sessions.migrated-") ||
                url.lastPathComponent.hasPrefix("measurement-sessions.oversized-")
        }
        let preparedExports = try files.contentsOfDirectory(at: exportTemporaryDirectory, includingPropertiesForKeys: nil).filter { url in
            let name = url.lastPathComponent
            let archivePrefix = "history-export-"
            if name.hasPrefix(archivePrefix) {
                return UUID(uuidString: String(name.dropFirst(archivePrefix.count))) != nil
            }
            let testPrefix = "net-speedtest-"
            return name.hasPrefix(testPrefix) &&
                ExportFormat.allCases.contains { $0.fileExtension == url.pathExtension } &&
                UUID(uuidString: String(url.deletingPathExtension().lastPathComponent.dropFirst(testPrefix.count))) != nil
        }
        let activeTokens = Set(pendingSaveTokens.values)
        let stagedResults = files.fileExists(atPath: sessionsDirectory.path)
            ? try files.contentsOfDirectory(at: sessionsDirectory, includingPropertiesForKeys: nil)
            : []
        let orphanedSaves = stagedResults.filter { url in
            let prefix = ".pending-"
            let name = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "json", name.hasPrefix(prefix),
                  let token = UUID(uuidString: String(name.dropFirst(prefix.count))) else { return false }
            return !activeTokens.contains(token)
        }
        defer {
            gpsCleanupUndoAvailable = files.fileExists(atPath: gpsCleanupUndoManifestURL.path)
            historyMutationVersion &+= 1
        }
        var firstError: Error?
        for url in legacyCopies + preparedExports + orphanedSaves + [gpsCleanupUndoDirectory] where files.fileExists(atPath: url.path) {
            do { try files.removeItem(at: url) }
            catch { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
        if files.fileExists(atPath: migrationWarningURL.path) {
            try files.removeItem(at: migrationWarningURL)
            reload()
        }
    }

    func export(_ session: MeasurementSession, as format: ExportFormat) throws -> URL {
        let session = try loadSession(session)
        let filename = "net-speedtest-\(session.id.uuidString.lowercased()).\(format.fileExtension)"
        let destination = exportTemporaryDirectory.appendingPathComponent(filename)
        let data: Data

        switch format {
        case .csv:
            data = Data(csv(for: session).utf8)
        case .json:
            data = try encoder().encode(session)
        case .geoJSON:
            data = try encoder().encode(geoJSON(for: session))
        }

        try data.write(to: destination, options: .atomic)
        return destination
    }

    func historyArchiveData() throws -> Data {
        ensureSessionsLoaded()
        let fullSessions = try sessions.map { try loadSession($0) }
        return try encoder().encode(MeasurementHistoryArchive(sessions: fullSessions))
    }

    func prepareHistoryBackup() throws -> MeasurementHistoryBackupSnapshot {
        ensureSessionsLoaded()
        if let loadWarning { throw MeasurementHistoryArchiveError.incompleteHistory(loadWarning) }
        let records = try sessions.map { summary in
            MeasurementHistoryBackupSnapshot.Record(
                id: summary.id, url: sessionURL(summary.id),
                pendingData: try unsavedSessions[summary.id].map { try encoder().encode($0) }
            )
        }
        return MeasurementHistoryBackupSnapshot(records: records)
    }

    @MainActor
    func cleanGPSHistory() async throws -> GPSHistoryCleanupResult {
        try beginGPSHistoryOperation()
        defer { finishGPSHistoryOperation() }
        let version = historyMutationVersion
        let ids = sessions.map(\.id)
        let directory = sessionsDirectory
        let prepared = try await Task.detached(priority: .userInitiated) {
            try GPSHistoryPreparedOperation.prepareCleanup(ids: ids, sessionsDirectory: directory)
        }.value
        defer { prepared.cleanUp() }
        try verifyPreparedGPSOperation(prepared, version: version)
        guard !prepared.changes.isEmpty else {
            // Keep an earlier Undo when a repeated cleanup has nothing to do.
            return GPSHistoryCleanupResult(changedSessionCount: 0, removedPointCount: 0,
                                           reasonCounts: [:], skippedSessionCount: 0)
        }
        let previousManifest = try FileManager.default.fileExists(atPath: gpsCleanupUndoManifestURL.path)
            ? Data(contentsOf: gpsCleanupUndoManifestURL) : nil
        let persistentDirectory = gpsCleanupUndoDirectory.appendingPathComponent(prepared.transactionID.uuidString.lowercased())
        try FileManager.default.createDirectory(at: gpsCleanupUndoDirectory, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: prepared.directory, to: persistentDirectory)
        let manifest = GPSHistoryCleanupManifest(version: 1, transactionID: prepared.transactionID,
                                                 entries: prepared.changes.map(\.entry))
        do {
            // Originals and this journal precede every replacement. Undo is
            // therefore available even if storage fails or the app exits next.
            try JSONEncoder().encode(manifest).write(to: gpsCleanupUndoManifestURL, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: persistentDirectory)
            throw error
        }
        do {
            let result = try applyPreparedGPSOperation(prepared, replacementDirectory: persistentDirectory)
            removePreviousGPSUndo(previousManifest, except: prepared.transactionID)
            return result
        } catch {
            if historyMutationVersion == version,
               prepared.changes.allSatisfy({ (try? GPSHistoryFileFingerprint(sessionURL($0.entry.id))) == $0.fingerprint }) {
                // A failed first replacement must not take away the previous
                // successful cleanup's Undo. Check every raw file as well as
                // the version before treating the failure as having no effect.
                do {
                    if let previousManifest {
                        try previousManifest.write(to: gpsCleanupUndoManifestURL, options: .atomic)
                    } else {
                        try FileManager.default.removeItem(at: gpsCleanupUndoManifestURL)
                    }
                    try? FileManager.default.removeItem(at: persistentDirectory)
                } catch {
                    throw GPSHistoryCleanupError.interrupted(error.localizedDescription)
                }
                throw GPSHistoryCleanupError.notApplied(error.localizedDescription)
            }
            // The current journal intentionally remains after a partial commit.
            // Its hashes distinguish untouched records from changed records.
            throw GPSHistoryCleanupError.interrupted(error.localizedDescription)
        }
    }

    @MainActor
    func undoGPSHistoryCleanup() async throws -> GPSHistoryCleanupResult {
        try beginGPSHistoryOperation()
        defer { finishGPSHistoryOperation() }
        guard gpsCleanupUndoAvailable else { throw GPSHistoryCleanupError.invalidUndo }
        let version = historyMutationVersion
        let undoDirectory = gpsCleanupUndoDirectory
        let directory = sessionsDirectory
        let prepared = try await Task.detached(priority: .userInitiated) {
            try GPSHistoryPreparedOperation.prepareUndo(undoDirectory: undoDirectory, sessionsDirectory: directory)
        }.value
        defer { prepared.cleanUp() }
        try verifyPreparedGPSOperation(prepared, version: version)
        guard try Data(contentsOf: gpsCleanupUndoManifestURL) == prepared.undoManifestData else {
            throw GPSHistoryCleanupError.historyChanged
        }
        do {
            let result = try applyPreparedGPSOperation(prepared, replacementDirectory: prepared.directory)
            // Consume the journal only after all selected originals are restored.
            // Deleted or subsequently edited sessions were deliberately skipped.
            try FileManager.default.removeItem(at: gpsCleanupUndoManifestURL)
            try? FileManager.default.removeItem(at: gpsCleanupUndoDirectory.appendingPathComponent(prepared.transactionID.uuidString.lowercased()))
            return result
        } catch {
            throw GPSHistoryCleanupError.interrupted(error.localizedDescription)
        }
    }

    @MainActor
    private func beginGPSHistoryOperation() throws {
        guard !gpsHistoryOperationInProgress else { throw GPSHistoryCleanupError.busy }
        ensureSessionsLoaded()
        guard unsavedSessions.isEmpty else { throw GPSHistoryCleanupError.unsavedHistory }
        gpsHistoryOperationInProgress = true
    }

    @MainActor
    private func finishGPSHistoryOperation() {
        gpsHistoryOperationInProgress = false
        gpsCleanupUndoAvailable = FileManager.default.fileExists(atPath: gpsCleanupUndoManifestURL.path)
    }

    @MainActor
    private func verifyPreparedGPSOperation(_ prepared: GPSHistoryPreparedOperation, version: UInt64) throws {
        // No await occurs between these checks and replacement. Store mutations
        // run on the main actor in the app; the version also catches a test that
        // finished, was imported or was deleted while background work ran.
        guard historyMutationVersion == version, unsavedSessions.isEmpty else {
            throw GPSHistoryCleanupError.historyChanged
        }
        for change in prepared.changes {
            guard let current = try? GPSHistoryFileFingerprint(sessionURL(change.entry.id)),
                  current == change.fingerprint else {
                throw GPSHistoryCleanupError.historyChanged
            }
        }
    }

    @MainActor
    private func applyPreparedGPSOperation(_ prepared: GPSHistoryPreparedOperation, replacementDirectory: URL) throws -> GPSHistoryCleanupResult {
        var applied: [GPSHistoryPreparedChange] = []
        defer {
            if !applied.isEmpty {
                let updated = Dictionary(uniqueKeysWithValues: applied.map { ($0.entry.id, $0.summary) })
                sessions = sessions.map { updated[$0.id] ?? $0 }
                historyMutationVersion &+= 1
            }
        }
        for change in prepared.changes {
            let id = change.entry.id
            let summary = summaryURL(id)
            // Invalidate first so a crash cannot leave a stale GPS count cache.
            invalidateSummary(for: id)
            let replacement = GPSHistoryPreparedOperation.file(id, suffix: "replacement", in: replacementDirectory)
            _ = try FileManager.default.replaceItemAt(sessionURL(id), withItemAt: replacement)
            applied.append(change)
            let stagedSummary = GPSHistoryPreparedOperation.file(id, suffix: "summary", in: replacementDirectory)
            // The full record is authoritative; a missing cache is rebuilt on reload.
            try? FileManager.default.moveItem(at: stagedSummary, to: summary)
        }
        var counts: [GPSCleanupReason: Int] = [:]
        for change in applied {
            for (reason, count) in change.entry.reasonCounts { counts[reason, default: 0] += count }
        }
        return GPSHistoryCleanupResult(changedSessionCount: applied.count,
            removedPointCount: counts.values.reduce(0, +), reasonCounts: counts,
            skippedSessionCount: prepared.skippedSessionCount)
    }

    private func removePreviousGPSUndo(_ data: Data?, except currentID: UUID) {
        guard let data,
              let previous = try? JSONDecoder().decode(GPSHistoryCleanupManifest.self, from: data),
              previous.transactionID != currentID else { return }
        try? FileManager.default.removeItem(at: gpsCleanupUndoDirectory.appendingPathComponent(previous.transactionID.uuidString.lowercased()))
    }

    func importHistoryArchive(from sourceURL: URL) throws -> MeasurementHistoryImportResult {
        let staged = try Self.stageHistoryArchive(from: sourceURL, parent: storageURL.deletingLastPathComponent())
        return try commitHistoryImport(staged)
    }

    @MainActor
    func importHistoryArchiveInBackground(from sourceURL: URL) async throws -> MeasurementHistoryImportResult {
        let parent = storageURL.deletingLastPathComponent()
        let staged = try await Task.detached(priority: .userInitiated) {
            try Self.stageHistoryArchive(from: sourceURL, parent: parent)
        }.value
        return try commitHistoryImport(staged)
    }

    private static func stageHistoryArchive(from sourceURL: URL, parent: URL) throws -> MeasurementHistoryStagedImport {
        let hasAccess = sourceURL.startAccessingSecurityScopedResource()
        defer { if hasAccess { sourceURL.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<MeasurementHistoryStagedImport, Error>?
        NSFileCoordinator().coordinate(readingItemAt: sourceURL, options: [], error: &coordinationError) { url in
            result = Result { try readHistoryArchive(from: url, parent: parent) }
        }
        if let result { return try result.get() }
        throw coordinationError ?? CocoaError(.fileReadUnknown) as NSError
    }

    private static func readHistoryArchive(from url: URL, parent: URL) throws -> MeasurementHistoryStagedImport {
        var staged = try MeasurementHistoryStagedImport()
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let magic = try handle.read(upToCount: MeasurementHistoryBackupSnapshot.magic.count)
            if magic == MeasurementHistoryBackupSnapshot.magic {
                let version = try MeasurementHistoryBackupSnapshot.readInteger(from: handle)
                guard version == 2 else {
                    throw MeasurementHistoryArchiveError.unsupportedSchema(Int(clamping: version))
                }
                let count = try MeasurementHistoryBackupSnapshot.readInteger(from: handle)
                for _ in 0..<count {
                    try autoreleasepool {
                        let length = try MeasurementHistoryBackupSnapshot.readInteger(from: handle)
                        guard length <= MeasurementHistoryBackupSnapshot.maximumSessionBytes else {
                            throw MeasurementHistoryArchiveError.oversized
                        }
                        let data = try MeasurementHistoryBackupSnapshot.readExactly(Int(length), from: handle)
                        let checksum = try MeasurementHistoryBackupSnapshot.readExactly(32, from: handle)
                        guard checksum == Data(SHA256.hash(data: data)) else {
                            throw MeasurementHistoryArchiveError.invalidFile
                        }
                        try staged.add(data)
                    }
                }
                guard (try handle.read(upToCount: 1) ?? Data()).isEmpty else {
                    throw MeasurementHistoryArchiveError.invalidFile
                }
            } else {
                // Previous JSON archives and individual session exports remain readable.
                // New backups have no combined history size cap.
                let legacyStore = MeasurementSessionStore(directory: parent)
                let data = try legacyStore.readData(from: url, maximumBytes: legacyStore.maximumArchiveBytes)
                for session in try legacyStore.decodedSessions(from: data) {
                    try staged.add(legacyStore.encoder().encode(session))
                }
            }
            return staged
        } catch {
            staged.cleanUp()
            throw error
        }
    }

    func importHistoryArchive(data: Data) throws -> MeasurementHistoryImportResult {
        guard data.count <= maximumArchiveBytes else { throw MeasurementHistoryArchiveError.oversized }
        var staged = try MeasurementHistoryStagedImport()
        do {
            for session in try decodedSessions(from: data) {
                try staged.add(encoder().encode(session))
            }
            return try commitHistoryImport(staged)
        } catch {
            staged.cleanUp()
            throw error
        }
    }

    private func commitHistoryImport(_ staged: MeasurementHistoryStagedImport) throws -> MeasurementHistoryImportResult {
        defer { staged.cleanUp() }
        ensureSessionsLoaded()
        let existingIDs = Set(sessions.map(\.id))
        let additions = staged.summaries.values.filter { !existingIDs.contains($0.id) }
        var movedFiles: [URL] = []
        do {
            try FileManager.default.createDirectory(at: sessionsDirectory, withIntermediateDirectories: true)
            for summary in additions {
                let destination = sessionURL(summary.id)
                // Preserve even existing files that could not be loaded.
                try FileManager.default.moveItem(
                    at: staged.directory.appendingPathComponent(destination.lastPathComponent), to: destination
                )
                movedFiles.append(destination)
            }
        } catch {
            var rollbackFailed = false
            for url in movedFiles {
                do { try FileManager.default.removeItem(at: url) }
                catch { rollbackFailed = true }
            }
            if rollbackFailed {
                reload()
                loadWarning = "Import stopped after a storage error. Some tests were restored; retrying the backup will skip those tests."
            }
            throw error
        }
        for summary in additions {
            // Summary files are disposable caches; raw records are authoritative.
            try? encoder().encode(summary).write(to: summaryURL(summary.id), options: .atomic)
        }
        sessions.append(contentsOf: additions)
        sessions.sort { $0.startedAt > $1.startedAt }
        if !additions.isEmpty { historyMutationVersion &+= 1 }
        return MeasurementHistoryImportResult(
            importedSessionCount: additions.count,
            duplicateSessionCount: staged.duplicateCount + staged.summaries.count - additions.count,
            totalSessionCount: sessions.count
        )
    }

    private func ensureSessionsLoaded() {
        if !hasLoadedSessions { load() }
    }

    private func load(force: Bool = false) {
        guard force || !hasLoadedSessions else { return }
        historyMutationVersion &+= 1
        defer { gpsCleanupUndoAvailable = FileManager.default.fileExists(atPath: gpsCleanupUndoManifestURL.path) }
        hasLoadedSessions = true
        var loaded: [UUID: MeasurementSession] = [:]
        var warnings: [String] = []
        if let data = try? Data(contentsOf: migrationWarningURL), let warning = String(data: data, encoding: .utf8) {
            warnings.append(warning)
        }
        do {
            try FileManager.default.createDirectory(at: sessionsDirectory, withIntermediateDirectories: true)
            migrateLegacyHistory(warnings: &warnings)
            let files = try FileManager.default.contentsOfDirectory(
                at: sessionsDirectory, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]
            ).filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasSuffix(".summary.json") }
            for file in files {
                do {
                    guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
                    if let summary = readCurrentSummary(id, raw: file) {
                        loaded[id] = summary
                    } else {
                        // Recover a missing/corrupt summary from this test alone.
                        let data = try readData(from: file, maximumBytes: maximumSessionBytes)
                        let session = try decoder().decode(MeasurementSession.self, from: data)
                        guard session.id == id, session.isHistorySummary != true else {
                            throw MeasurementHistoryArchiveError.invalidFile
                        }
                        loaded[id] = session.historySummary
                        try? encoder().encode(session.historySummary).write(to: summaryURL(id), options: .atomic)
                    }
                } catch {
                    warnings.append("A saved test could not be loaded. Its file was preserved. \(error.localizedDescription)")
                }
            }
            // A reload must never discard a completed test whose save failed.
            for (id, session) in unsavedSessions { loaded[id] = session.historySummary }
            sessions = loaded.values.sorted { $0.startedAt > $1.startedAt }
        } catch {
            warnings.append("Could not read saved tests: \(error.localizedDescription)")
        }
        loadWarning = warnings.isEmpty ? nil : warnings.joined(separator: "\n")
    }

    private func migrateLegacyHistory(warnings: inout [String]) {
        let directory = storageURL.deletingLastPathComponent()
        let legacyFiles = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []).filter {
            $0.lastPathComponent == storageURL.lastPathComponent ||
                ($0.lastPathComponent.hasPrefix("measurement-sessions.oversized-") &&
                    !$0.lastPathComponent.contains(".migrated-") && $0.pathExtension == "json")
        }
        for file in legacyFiles {
            do {
                let data = try readData(from: file, maximumBytes: maximumArchiveBytes)
                let legacySessions: [MeasurementSession]
                var recoveredAll = true
                if let decoded = try? decodedSessions(from: data) {
                    legacySessions = decoded
                } else if let records = try JSONSerialization.jsonObject(with: data) as? [Any] {
                    legacySessions = records.compactMap { record in
                        guard JSONSerialization.isValidJSONObject(record),
                              let recordData = try? JSONSerialization.data(withJSONObject: record) else { return nil }
                        return try? decoder().decode(MeasurementSession.self, from: recordData)
                    }
                    guard !legacySessions.isEmpty else { throw MeasurementHistoryArchiveError.invalidFile }
                    recoveredAll = false
                    warnings.append("Some older test records were unreadable. Readable tests were recovered and the original file was preserved.")
                } else {
                    throw MeasurementHistoryArchiveError.invalidFile
                }
                for session in legacySessions {
                    guard session.isHistorySummary != true else { throw MeasurementHistoryArchiveError.invalidFile }
                    if !FileManager.default.fileExists(atPath: sessionURL(session.id).path) {
                        try persistSession(session)
                    }
                }
                if !recoveredAll {
                    let warning = "Some older test records were unreadable. Readable tests were recovered; original migration backups are preserved. A complete backup requires recovery of the unreadable records."
                    try Data(warning.utf8).write(to: migrationWarningURL, options: .atomic)
                }
                // Preserve the old file after every individual result is durable.
                let backup = file.deletingPathExtension().appendingPathExtension("migrated-\(UUID().uuidString.lowercased()).json")
                try FileManager.default.moveItem(at: file, to: backup)
            } catch {
                warnings.append("Some older history could not be migrated. The original file was preserved. \(error.localizedDescription)")
            }
        }
    }

    private func persistSession(_ session: MeasurementSession) throws {
        let encoder = encoder()
        let data = try Self.encodeRaw(session, with: encoder, maximumBytes: maximumSessionBytes)
        try FileManager.default.createDirectory(at: sessionsDirectory, withIntermediateDirectories: true)
        invalidateSummary(for: session.id)
        try data.write(to: sessionURL(session.id), options: .atomic)
        try? encoder.encode(session.historySummary).write(to: summaryURL(session.id), options: .atomic)
    }

    private static func encodeRaw(_ session: MeasurementSession, with encoder: JSONEncoder, maximumBytes: Int) throws -> Data {
        guard session.isHistorySummary != true else { throw MeasurementHistoryArchiveError.invalidFile }
        let data = try encoder.encode(session)
        guard data.count <= maximumBytes else { throw MeasurementHistoryArchiveError.oversized }
        return data
    }

    private func invalidateSummary(for id: UUID) {
        try? FileManager.default.removeItem(at: summaryURL(id))
    }

    private func readCurrentSummary(_ id: UUID, raw: URL) -> MeasurementSession? {
        let url = summaryURL(id)
        guard let rawModified = try? raw.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              let cacheModified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              cacheModified >= rawModified,
              let data = try? readData(from: url, maximumBytes: 256 * 1_024),
              let summary = try? decoder().decode(MeasurementSession.self, from: data),
              summary.id == id, summary.isHistorySummary == true else { return nil }
        return summary
    }

    private func sessionURL(_ id: UUID) -> URL {
        sessionsDirectory.appendingPathComponent("\(id.uuidString.lowercased()).json")
    }

    private func summaryURL(_ id: UUID) -> URL {
        sessionsDirectory.appendingPathComponent("\(id.uuidString.lowercased()).summary.json")
    }

    private func readData(from url: URL, maximumBytes: Int) throws -> Data {
        if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maximumBytes {
            throw MeasurementHistoryArchiveError.oversized
        }
        return try Data(contentsOf: url)
    }

    private func encoder() -> JSONEncoder {
        Self.makeEncoder()
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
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
            guard archive.schemaVersion == MeasurementHistoryArchive.currentSchemaVersion else {
                throw MeasurementHistoryArchiveError.unsupportedSchema(archive.schemaVersion)
            }
            return archive.sessions
        }
        if let sessions = try? decoder.decode([MeasurementSession].self, from: data) { return sessions }
        if let session = try? decoder.decode(MeasurementSession.self, from: data) { return [session] }
        throw MeasurementHistoryArchiveError.invalidFile
    }

    private func csv(for session: MeasurementSession) -> String {
        var rows = ["record_type,session_id,started_at,ended_at,source_url,configured_duration_minutes,profile,network_slice,multipath_mode,parallel_downloads,background_downloader,route_recording,completion_reason,total_transferred_bytes,peak_bps,p50_bps,p95_bps,time_below_50mbps_seconds,observed_interface,probe_count,probe_failures,median_rtt_ms,jitter_ms,timestamp,throughput_bps,sample_total_bytes,sample_interface,latitude,longitude,speed_mps,course_degrees,horizontal_accuracy_m,location_timestamp"]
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
        summaryFields.append(contentsOf: Array(repeating: "", count: 10))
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
            sampleFields.append(location?.capturedAt.map { formatter.string(from: $0) } ?? "")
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
                    horizontalAccuracyMeters: location.horizontalAccuracyMeters,
                    locationTimestamp: location.capturedAt.map { formatter.string(from: $0) }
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
    let locationTimestamp: String?
}

final class NetworkPathObserver: ObservableObject {
    static let shared = NetworkPathObserver()

    @Published private(set) var interfaceName = "Unknown"
    @Published private(set) var isExpensive = false
    @Published private(set) var isConstrained = false
    @Published private(set) var isAvailable: Bool?

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.globexindustries.netspeedtest.path")

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let interfaceName = Self.interfaceName(for: path)
            DispatchQueue.main.async {
                self?.interfaceName = interfaceName
                self?.isExpensive = path.isExpensive
                self?.isConstrained = path.isConstrained
                self?.isAvailable = path.status != .unsatisfied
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
        if !isEnabled { shared.stop() }
    }

    private static func setLocationAuthorized(_ isAuthorized: Bool) {
        UserDefaults.standard.set(isAuthorized, forKey: locationAuthorizedDefaultsKey)
    }

    var isEnabled: Bool {
        Self.isRouteRecordingEnabled
    }
    private(set) var latestLocation: MeasurementLocation?
    private(set) var locationSummary = RouteLocationSummary()
    var onLocationsReceived: (([MeasurementLocation]) -> Void)?

    private let locationManager = CLLocationManager()
    private var latestLocationTimestamp: Date?
    private var recordingStartedAt: Date?
    private var lastDeliveryAt: Date?
    private var isRecording = false
    #if os(iOS)
    private static let fullAccuracyPurposeKey = "DriveTestPreciseLocation"
    private var fullAccuracyRequestInFlight = false
    #endif

    private override init() {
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
        recordingStartedAt = Date()
        lastDeliveryAt = nil
        locationSummary = RouteLocationSummary()
        isRecording = true
        requestPreciseLocationIfNeeded()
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
        recordingStartedAt = nil
        lastDeliveryAt = nil
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Self.setLocationAuthorized(manager.authorizationStatus == .authorizedAlways)
        if manager.authorizationStatus != .authorizedAlways, isRecording {
            stop()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard isRecording, isUsingPreciseLocation, let recordingStartedAt else { return }
        let receivedAt = Date()
        let fixes = locations.filter {
            $0.horizontalAccuracy >= 0 && CLLocationCoordinate2DIsValid($0.coordinate) &&
                $0.timestamp >= recordingStartedAt && $0.timestamp <= receivedAt
        }.sorted { $0.timestamp < $1.timestamp }.map { location in
            MeasurementLocation(
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude,
                speedMetersPerSecond: location.speed >= 0 ? location.speed : nil,
                courseDegrees: location.course >= 0 ? location.course : nil,
                horizontalAccuracyMeters: location.horizontalAccuracy,
                capturedAt: location.timestamp
            )
        }
        guard !fixes.isEmpty else { return }
        if let lastDeliveryAt {
            locationSummary.longestDeliveryIntervalSeconds = max(
                locationSummary.longestDeliveryIntervalSeconds,
                receivedAt.timeIntervalSince(lastDeliveryAt)
            )
        }
        lastDeliveryAt = receivedAt
        for fix in fixes {
            guard let timestamp = fix.capturedAt else { continue }
            locationSummary.recordFix(at: timestamp)
            if latestLocationTimestamp == nil || timestamp > latestLocationTimestamp! {
                latestLocation = fix
                latestLocationTimestamp = timestamp
            }
        }
        onLocationsReceived?(fixes)
    }

    func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        if isRecording { beginUpdates() }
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
              (0...1.5).contains(date.timeIntervalSince(latestLocationTimestamp)) else {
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
    private let clock = ContinuousClock()
    private var recoveryStartedAt: ContinuousClock.Instant?
    private var activeProbeTask: URLSessionDataTask?
    private var probeGeneration = UUID()
    private var session: URLSession?
    private var prefersHTTP3 = false

    func start(url: URL, configuration: URLSessionConfiguration = .ephemeral, preferHTTP3: Bool = false) {
        stop()
        let configuration = configuration.copy() as! URLSessionConfiguration
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 8
        session = URLSession(configuration: configuration)
        probeGeneration = UUID()
        targetURL = url
        prefersHTTP3 = preferHTTP3
        summary = .empty
        rtts = []
        recoveryStartedAt = nil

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
        session?.invalidateAndCancel()
        session = nil
    }

    private func probe() {
        guard !probeInFlight, let targetURL, let session else { return }
        probeInFlight = true
        let generation = probeGeneration

        var request = URLRequest(url: targetURL)
        request.preferHTTP3(prefersHTTP3)
        request.networkServiceType = session.configuration.networkServiceType
        request.httpMethod = "HEAD"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 8
        let startedAt = clock.now

        let task = session.dataTask(with: request) { [clock, weak self] _, response, error in
            let receivedAt = clock.now
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.probeGeneration == generation else { return }
                self.probeInFlight = false
                self.activeProbeTask = nil
                self.summary.probeCount += 1

                // Any HTTP response proves the path reached the endpoint, even if it rejects HEAD.
                if error != nil || response == nil {
                    self.summary.failedProbeCount += 1
                    if self.recoveryStartedAt == nil {
                        self.recoveryStartedAt = receivedAt
                    }
                } else {
                    let rtt = self.milliseconds(startedAt.duration(to: receivedAt))
                    self.rtts.append(rtt)
                    if self.rtts.count > 120 {
                        self.rtts.removeFirst(self.rtts.count - 120)
                    }
                    self.summary.latestRTTMilliseconds = rtt
                    self.summary.medianRTTMilliseconds = percentile(self.rtts.sorted(), fraction: 0.50)
                    self.summary.jitterMilliseconds = averageAdjacentDifference(self.rtts)
                    if let recoveryStartedAt = self.recoveryStartedAt {
                        self.summary.lastRecoveryMilliseconds = self.milliseconds(recoveryStartedAt.duration(to: receivedAt))
                        self.recoveryStartedAt = nil
                    }
                }
            }
        }
        activeProbeTask = task
        task.resume()
    }

    private func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1e15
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
    private var prefersHTTP3 = true
    private var completion: ((EndpointInspection) -> Void)?

    func inspect(
        _ url: URL,
        configuration: URLSessionConfiguration = .ephemeral,
        preferHTTP3: Bool = true,
        completion: ((EndpointInspection) -> Void)? = nil
    ) {
        inspectionSession?.invalidateAndCancel()
        response = nil
        metrics = nil
        originalURL = url
        redirectCount = 0
        prefersHTTP3 = preferHTTP3
        self.completion = completion
        isInspecting = true

        let configuration = configuration.copy() as! URLSessionConfiguration
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 15
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
        inspectionSession = session

        var request = URLRequest(url: url)
        request.preferHTTP3(prefersHTTP3)
        request.networkServiceType = configuration.networkServiceType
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
        var redirectedRequest = request
        redirectedRequest.preferHTTP3(prefersHTTP3)
        redirectedRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        completionHandler(redirectedRequest)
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
        let contentLength = expectedLength >= 0
            ? expectedLength
            : Int64(headerValue("Content-Length", in: headers) ?? "") ?? -1
        let server = headerValue("Server", in: headers)
        let isCloudflare = server?.localizedCaseInsensitiveContains("cloudflare") == true
        let advertisesHTTP3 = response.map { response in
            let altSvc = response.value(forHTTPHeaderField: "Alt-Svc") ?? ""
            return altSvc.range(of: #"(?:^|,)\s*h3(?:-[0-9]+)?\s*=\s*"[^"]+""#, options: .regularExpression) != nil
        }

        let inspection = EndpointInspection(
            id: UUID(),
            inspectedAt: Date(),
            originalURL: originalURL?.absoluteString ?? task.originalRequest?.url?.absoluteString ?? "",
            finalURL: task.currentRequest?.url?.absoluteString ?? response?.url?.absoluteString,
            statusCode: response?.statusCode,
            redirectCount: redirectCount,
            protocolName: transaction?.networkProtocolName,
            server: server,
            isCloudflare: isCloudflare,
            cfCacheStatus: isCloudflare ? headerValue("CF-Cache-Status", in: headers) : nil,
            cfEdgeDatacenter: isCloudflare
                ? cloudflareEdgeLocation(from: headerValue("CF-Ray", in: headers))
                : nil,
            cacheControl: headerValue("Cache-Control", in: headers),
            contentEncoding: headerValue("Content-Encoding", in: headers),
            supportsByteRanges: acceptRanges.contains("bytes") || response?.statusCode == 206,
            contentLength: contentLength >= 0 ? contentLength : nil,
            setsCookies: headerValue("Set-Cookie", in: headers) != nil,
            errorDescription: error?.localizedDescription,
            advertisesHTTP3: advertisesHTTP3
        )
        latestInspection = inspection
        isInspecting = false
        inspectionSession?.finishTasksAndInvalidate()
        inspectionSession = nil
        let completion = self.completion
        self.completion = nil
        completion?(inspection)
    }

    private func headerValue(_ name: String, in headers: [AnyHashable: Any]?) -> String? {
        guard let headers else { return nil }
        return headers.first { key, _ in
            String(describing: key).caseInsensitiveCompare(name) == .orderedSame
        }.map { String(describing: $0.value) }
    }

    // Cloudflare colocation identifiers are airport-style codes. Keep this local so
    // endpoint inspection never needs an additional request or third-party service.
    private static let cloudflareCityByDatacenter = [
        "ACC": "Accra, Ghana", "ADD": "Addis Ababa, Ethiopia", "AKL": "Auckland, New Zealand",
        "ALG": "Algiers, Algeria", "AMS": "Amsterdam, Netherlands", "AMM": "Amman, Jordan",
        "ARN": "Stockholm, Sweden", "ATH": "Athens, Greece", "ATL": "Atlanta, GA",
        "AUH": "Abu Dhabi, United Arab Emirates", "BAH": "Manama, Bahrain", "BCN": "Barcelona, Spain",
        "BEG": "Belgrade, Serbia", "BER": "Berlin, Germany", "BGW": "Baghdad, Iraq",
        "BKK": "Bangkok, Thailand", "BLR": "Bengaluru, India", "BOD": "Bordeaux, France",
        "BOG": "Bogotá, Colombia", "BOM": "Mumbai, India", "BOS": "Boston, MA",
        "BRE": "Bremen, Germany", "BRU": "Brussels, Belgium", "BSB": "Brasília, Brazil",
        "BTS": "Bratislava, Slovakia", "BUD": "Budapest, Hungary", "BUF": "Buffalo, NY",
        "BWI": "Baltimore, MD", "CAI": "Cairo, Egypt", "CAN": "Guangzhou, China",
        "CBR": "Canberra, Australia", "CCU": "Kolkata, India", "CDG": "Paris, France",
        "CEB": "Cebu City, Philippines", "CGK": "Jakarta, Indonesia", "CGN": "Cologne, Germany",
        "CHC": "Christchurch, New Zealand", "CHI": "Chicago, IL", "CJU": "Jeju City, South Korea",
        "CLO": "Cali, Colombia", "CLT": "Charlotte, NC", "CMB": "Colombo, Sri Lanka",
        "CMH": "Columbus, OH", "CNS": "Cairns, Australia", "CPT": "Cape Town, South Africa",
        "CPH": "Copenhagen, Denmark", "CWB": "Curitiba, Brazil", "DAC": "Dhaka, Bangladesh",
        "DAR": "Dar es Salaam, Tanzania", "DCA": "Washington, DC", "DEL": "New Delhi, India",
        "DEN": "Denver, CO", "DFW": "Dallas, TX", "DKR": "Dakar, Senegal",
        "DMM": "Dammam, Saudi Arabia", "DOH": "Doha, Qatar", "DPS": "Denpasar, Indonesia",
        "DTW": "Detroit, MI", "DUB": "Dublin, Ireland", "DUR": "Durban, South Africa",
        "DUS": "Düsseldorf, Germany", "DXB": "Dubai, United Arab Emirates", "EBB": "Entebbe, Uganda",
        "ECP": "Panama City, FL", "EDI": "Edinburgh, United Kingdom", "EWR": "Newark, NJ",
        "FCO": "Rome, Italy", "FIH": "Kinshasa, Democratic Republic of the Congo", "FLL": "Fort Lauderdale, FL",
        "FRA": "Frankfurt, Germany", "FUK": "Fukuoka, Japan", "GDL": "Guadalajara, Mexico",
        "GIG": "Rio de Janeiro, Brazil", "GOT": "Gothenburg, Sweden", "GRU": "São Paulo, Brazil",
        "GUA": "Guatemala City, Guatemala", "GVA": "Geneva, Switzerland", "HAM": "Hamburg, Germany",
        "HEL": "Helsinki, Finland", "HKG": "Hong Kong", "HNL": "Honolulu, HI",
        "HYD": "Hyderabad, India", "IAD": "Ashburn, VA", "IAH": "Houston, TX",
        "ICN": "Seoul, South Korea", "IND": "Indianapolis, IN", "ISB": "Islamabad, Pakistan",
        "IST": "Istanbul, Türkiye", "JAX": "Jacksonville, FL", "JED": "Jeddah, Saudi Arabia",
        "JFK": "New York, NY", "JNB": "Johannesburg, South Africa", "KBP": "Kyiv, Ukraine",
        "KHI": "Karachi, Pakistan", "KIX": "Osaka, Japan", "KIV": "Chișinău, Moldova",
        "KTM": "Kathmandu, Nepal", "KUL": "Kuala Lumpur, Malaysia", "KWI": "Kuwait City, Kuwait",
        "LAD": "Luanda, Angola", "LAS": "Las Vegas, NV", "LAX": "Los Angeles, CA",
        "LCA": "Larnaca, Cyprus", "LHR": "London, United Kingdom", "LIM": "Lima, Peru",
        "LIS": "Lisbon, Portugal", "LOS": "Lagos, Nigeria", "LUX": "Luxembourg City, Luxembourg",
        "LYS": "Lyon, France", "MAA": "Chennai, India", "MAD": "Madrid, Spain",
        "MAN": "Manchester, United Kingdom", "MCI": "Kansas City, MO", "MCT": "Muscat, Oman",
        "MDE": "Medellín, Colombia", "MDW": "Chicago, IL", "MEL": "Melbourne, Australia",
        "MEM": "Memphis, TN", "MEX": "Mexico City, Mexico", "MIA": "Miami, FL",
        "MNL": "Manila, Philippines", "MRS": "Marseille, France", "MSP": "Minneapolis, MN",
        "MUC": "Munich, Germany", "MVD": "Montevideo, Uruguay", "MXP": "Milan, Italy",
        "NBO": "Nairobi, Kenya", "NGO": "Nagoya, Japan", "NRT": "Tokyo, Japan",
        "OAK": "Oakland, CA", "OKC": "Oklahoma City, OK", "OMA": "Omaha, NE",
        "ORD": "Chicago, IL", "OSL": "Oslo, Norway", "OTP": "Bucharest, Romania",
        "PDX": "Portland, OR", "PEK": "Beijing, China", "PER": "Perth, Australia",
        "PHL": "Philadelphia, PA", "PHX": "Phoenix, AZ", "PIT": "Pittsburgh, PA",
        "PNH": "Phnom Penh, Cambodia", "PTY": "Panama City, Panama", "PUS": "Busan, South Korea",
        "PVG": "Shanghai, China", "QRO": "Querétaro, Mexico", "RDU": "Raleigh, NC",
        "RIX": "Riga, Latvia", "RUH": "Riyadh, Saudi Arabia", "SAN": "San Diego, CA",
        "SAT": "San Antonio, TX", "SCL": "Santiago, Chile", "SEA": "Seattle, WA",
        "SFO": "San Francisco, CA", "SGN": "Ho Chi Minh City, Vietnam", "SJC": "San Jose, CA",
        "SJO": "San José, Costa Rica", "SJU": "San Juan, Puerto Rico", "SLC": "Salt Lake City, UT",
        "SMF": "Sacramento, CA", "SOF": "Sofia, Bulgaria", "SPU": "Split, Croatia",
        "SSA": "Salvador, Brazil", "STL": "St. Louis, MO", "STR": "Stuttgart, Germany",
        "SUB": "Surabaya, Indonesia", "SVO": "Moscow, Russia", "SXM": "Philipsburg, Sint Maarten",
        "SZX": "Shenzhen, China", "TBS": "Tbilisi, Georgia", "TLL": "Tallinn, Estonia",
        "TNR": "Antananarivo, Madagascar", "TPE": "Taipei, Taiwan", "TPA": "Tampa, FL",
        "TUN": "Tunis, Tunisia", "TLS": "Toulouse, France", "TYO": "Tokyo, Japan",
        "VCP": "Campinas, Brazil", "VIE": "Vienna, Austria", "VNO": "Vilnius, Lithuania",
        "WAW": "Warsaw, Poland", "WUH": "Wuhan, China", "WRO": "Wrocław, Poland",
        "XNA": "Northwest Arkansas", "XIY": "Xi'an, China", "YEG": "Edmonton, Canada",
        "YHZ": "Halifax, Canada", "YOW": "Ottawa, Canada", "YQR": "Regina, Canada",
        "YUL": "Montréal, Canada", "YVR": "Vancouver, Canada", "YWG": "Winnipeg, Canada",
        "YYC": "Calgary, Canada", "YYZ": "Toronto, Canada", "ZAG": "Zagreb, Croatia",
        "ZRH": "Zurich, Switzerland"
    ]

    private func cloudflareEdgeLocation(from cfRay: String?) -> String? {
        guard let cfRay,
              let separator = cfRay.lastIndex(of: "-") else {
            return nil
        }

        let datacenter = cfRay[cfRay.index(after: separator)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        guard !datacenter.isEmpty else { return nil }

        let city = Self.cloudflareCityByDatacenter[datacenter]
        return city.map { "\($0) (\(datacenter))" } ?? datacenter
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
