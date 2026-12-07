import Foundation

#if canImport(ActivityKit) && os(iOS)
import ActivityKit
#endif

/// The small, shared payload used by the app and its Live Activity extension.
/// Rates are bits per second. Terminal rates are the final measured average.
struct SpeedTestActivityAttributes: Codable, Hashable {
    enum Phase: String, Codable, Hashable {
        case preparing
        case measuring
        case completed
        case stopped
        case failed
        case paused

        var isTerminal: Bool {
            self == .completed || self == .stopped || self == .failed
        }

        var label: String {
            switch self {
            case .preparing: return "Connecting"
            case .measuring: return "Live"
            case .completed: return "Complete"
            case .stopped: return "Stopped"
            case .failed: return "Failed"
            case .paused: return "Paused"
            }
        }
    }

    struct ContentState: Codable, Hashable {
        let throughputBps: Double
        let peakBps: Double
        let transferredBytes: Int64
        let phase: Phase
        let updatedAt: Date
        let endedAt: Date?

        init(
            throughputBps: Double,
            peakBps: Double,
            transferredBytes: Int64,
            phase: Phase,
            updatedAt: Date = Date(),
            endedAt: Date? = nil
        ) {
            self.throughputBps = SpeedTestActivityFormatting.finiteNonnegative(throughputBps)
            self.peakBps = SpeedTestActivityFormatting.finiteNonnegative(peakBps)
            self.transferredBytes = max(0, transferredBytes)
            self.phase = phase
            self.updatedAt = updatedAt
            self.endedAt = endedAt
        }

        var hasLiveThroughput: Bool { phase == .measuring }

        /// A deferred system render must keep the last measurement readable.
        /// Freshness is labeled separately; it does not erase recorded data.
        var hasRecordedThroughput: Bool {
            hasLiveThroughput || ((phase.isTerminal || phase == .paused) && transferredBytes > 0)
        }
    }

    let runID: UUID
    let direction: String
    let serverName: String
    let startedAt: Date
    let expectedEndAt: Date

    var isUpload: Bool { direction.caseInsensitiveCompare("Upload") == .orderedSame }
    var directionSymbol: String { isUpload ? "arrow.up" : "arrow.down" }

    /// Continuous runs use a distant deadline; their UI should avoid a countdown.
    var isContinuous: Bool { expectedEndAt.timeIntervalSince(startedAt) > 86_400 }

    /// A nonempty interval is required by SwiftUI's native countdown/progress views.
    var timerInterval: ClosedRange<Date> {
        startedAt...max(startedAt.addingTimeInterval(0.1), expectedEndAt)
    }
}

#if canImport(ActivityKit) && os(iOS)
extension SpeedTestActivityAttributes: ActivityAttributes {}
#endif

/// Deliberately Foundation-only so formatting can be verified without a widget host.
enum SpeedTestActivityFormatting {
    struct Rate: Equatable {
        let value: String
        let unit: String
        let compact: String
        let accessibilityText: String
    }

    static func finiteNonnegative(_ value: Double) -> Double {
        value.isFinite ? max(0, value) : 0
    }

    static func rate(_ bitsPerSecond: Double) -> Rate {
        let speed = finiteNonnegative(bitsPerSecond)
        let divisor: Double
        let unit: String
        let shortUnit: String
        let spokenUnit: String
        if speed >= 1_000_000_000 {
            divisor = 1_000_000_000
            unit = "Gbps"
            shortUnit = "G"
            spokenUnit = "gigabits per second"
        } else if speed >= 1_000_000 || speed == 0 {
            divisor = 1_000_000
            unit = "Mbps"
            shortUnit = "M"
            spokenUnit = "megabits per second"
        } else {
            divisor = 1_000
            unit = "Kbps"
            shortUnit = "K"
            spokenUnit = "kilobits per second"
        }
        let scaled = speed / divisor
        let decimals = unit == "Gbps" ? 2 : (scaled >= 100 ? 0 : 1)
        let value = decimal(scaled, places: decimals)
        let compactValue = decimal(scaled, places: unit == "Gbps" ? 2 : (scaled < 10 ? 1 : 0))
        return Rate(
            value: value,
            unit: unit,
            compact: compactValue + shortUnit,
            accessibilityText: "\(value) \(spokenUnit)"
        )
    }

    static func bytes(_ byteCount: Int64) -> String {
        let bytes = Double(max(0, byteCount))
        let units = [(1_000_000_000_000.0, "TB"), (1_000_000_000.0, "GB"), (1_000_000.0, "MB"), (1_000.0, "KB")]
        for (divisor, unit) in units where bytes >= divisor {
            let value = bytes / divisor
            return "\(decimal(value, places: value < 10 ? 2 : 1)) \(unit)"
        }
        return "\(max(0, byteCount)) B"
    }

    private static func decimal(_ value: Double, places: Int) -> String {
        String(format: "%.*f", locale: Locale.current, places, value)
    }
}
