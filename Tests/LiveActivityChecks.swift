@main
private struct LiveActivityChecks {
    private struct Payload: Codable, Equatable {
        let attributes: SpeedTestActivityAttributes
        let state: SpeedTestActivityAttributes.ContentState
    }

    static func main() throws {
        try payloadChecks()
        phaseAndRateChecks()
        formattingChecks()
        timerChecks()
        try terminalChecks()
    }

    private static func attributes(start: Date, end: Date) -> SpeedTestActivityAttributes {
        SpeedTestActivityAttributes(
            runID: UUID(), direction: "Upload",
            serverName: String(repeating: "s", count: 63) + "." + String(repeating: "t", count: 63)
                + "." + String(repeating: "u", count: 63) + "." + String(repeating: "v", count: 61),
            startedAt: start, expectedEndAt: end
        )
    }

    private static func payloadChecks() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let payload = Payload(
            attributes: attributes(start: start, end: start.addingTimeInterval(86_400)),
            state: .init(throughputBps: Double.greatestFiniteMagnitude,
                         peakBps: Double.greatestFiniteMagnitude,
                         transferredBytes: Int64.max, phase: .measuring,
                         updatedAt: start.addingTimeInterval(1))
        )
        let encoded = try JSONEncoder().encode(payload)
        precondition(encoded.count < 4_096,
                     "ActivityKit's shared attributes and state must fit its 4 KB payload limit")
        let decoded = try JSONDecoder().decode(Payload.self, from: encoded)
        precondition(decoded == payload)
        precondition(decoded.attributes.serverName.count == 253)
        precondition(decoded.state.transferredBytes == Int64.max,
                     "Long-running tests must not round byte totals through Double")
        precondition(decoded.attributes.isUpload && decoded.attributes.directionSymbol == "arrow.up")
        print("PASS: full payload Codable round trip, maximum DNS host, exact Int64 totals and 4 KB budget (\(encoded.count) bytes)")
    }

    private static func phaseAndRateChecks() {
        let livePhases: [SpeedTestActivityAttributes.Phase] = [.preparing, .measuring, .paused]
        let terminalPhases: [SpeedTestActivityAttributes.Phase] = [.completed, .stopped, .failed]
        for phase in livePhases + terminalPhases {
            let state = SpeedTestActivityAttributes.ContentState(
                throughputBps: 500_000_000, peakBps: 900_000_000,
                transferredBytes: 1, phase: phase
            )
            precondition(phase.isTerminal == terminalPhases.contains(phase))
            precondition(state.hasLiveThroughput == (phase == .measuring),
                         "Connecting, paused and terminal states must not claim a live rate")
            precondition(state.hasRecordedThroughput == (phase != .preparing),
                         "Pausing or aging a reading must preserve usable recorded throughput")
            let empty = SpeedTestActivityAttributes.ContentState(
                throughputBps: 0, peakBps: 0, transferredBytes: 0,
                phase: phase, updatedAt: Date(timeIntervalSince1970: 0)
            )
            precondition(empty.hasRecordedThroughput == (phase == .measuring),
                         "Show a real zero during measuring; do not invent an average before data arrives")
            precondition(!phase.label.isEmpty)
        }
        for invalid in [-Double.infinity, Double.infinity, Double.nan, -100] {
            let state = SpeedTestActivityAttributes.ContentState(
                throughputBps: invalid, peakBps: invalid,
                transferredBytes: -1, phase: .measuring
            )
            precondition(state.throughputBps == 0 && state.peakBps == 0 && state.transferredBytes == 0)
            precondition((try? JSONEncoder().encode(state)) != nil,
                         "An invalid rate must never make an ActivityKit JSON update unencodable")
        }
        print("PASS: live/connecting/paused/terminal semantics and invalid-rate sanitization remain safe for encoding")
    }

    private static func formattingChecks() {
        func localized(_ value: String) -> String {
            value.replacingOccurrences(of: ".", with: Locale.current.decimalSeparator ?? ".")
        }
        let cases: [(Double, String, String, String)] = [
            (0, "0.0", "Mbps", "0.0M"),
            (1_000, "1.0", "Kbps", "1.0K"),
            (999_000, "999", "Kbps", "999K"),
            (1_000_000, "1.0", "Mbps", "1.0M"),
            (999_000_000, "999", "Mbps", "999M"),
            (1_000_000_000, "1.00", "Gbps", "1.00G"),
            (2_500_000_000, "2.50", "Gbps", "2.50G"),
            (100_000_000_000, "100.00", "Gbps", "100.00G"),
        ]
        for (input, value, unit, compact) in cases {
            let rate = SpeedTestActivityFormatting.rate(input)
            precondition(rate.value == localized(value) && rate.unit == unit && rate.compact == localized(compact))
            precondition(rate.accessibilityText.contains("bits per second"),
                         "VoiceOver needs a spoken throughput unit, not a compact suffix")
        }
        for invalid in [-Double.infinity, Double.infinity, Double.nan, -1] {
            precondition(SpeedTestActivityFormatting.rate(invalid) == SpeedTestActivityFormatting.rate(0))
        }
        let bytes: [(Int64, String)] = [
            (-1, "0 B"), (0, "0 B"), (999, "999 B"),
            (1_000, "1.00 KB"), (1_000_000, "1.00 MB"),
            (1_000_000_000, "1.00 GB"), (1_000_000_000_000, "1.00 TB"),
        ]
        for (input, expected) in bytes {
            precondition(SpeedTestActivityFormatting.bytes(input) == localized(expected))
        }
        precondition(!SpeedTestActivityFormatting.bytes(Int64.max).isEmpty)
        print("PASS: decimal network-rate boundaries, compact Dynamic Island labels, VoiceOver units and byte-unit transitions")
    }

    private static func timerChecks() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for end in [start.addingTimeInterval(-60), start, start.addingTimeInterval(0.01)] {
            let timer = attributes(start: start, end: end).timerInterval
            precondition(timer.lowerBound == start && timer.upperBound > timer.lowerBound,
                         "Expired or clock-shifted intervals must not trap SwiftUI timer/progress views")
        }
        let end = start.addingTimeInterval(480 * 60)
        precondition(attributes(start: start, end: end).timerInterval == start...end)
        for duration: TimeInterval in [60, 86_400] {
            precondition(!attributes(start: start, end: start.addingTimeInterval(duration)).isContinuous,
                         "Normal tests, including the 24-hour boundary, must retain their countdown")
        }
        let continuous = attributes(start: start, end: start.addingTimeInterval(1_000 * 365.25 * 86_400))
        precondition(continuous.isContinuous,
                     "The distant deadline of a continuous test must not become an enormous countdown")
        precondition(continuous.timerInterval.lowerBound.timeIntervalSince1970.isFinite
                     && continuous.timerInterval.upperBound.timeIntervalSince1970.isFinite,
                     "Continuous test dates must remain finite for payload encoding")
        print("PASS: countdown intervals survive expired/equal dates and retain a real long-test deadline")
        print("PASS: one-minute and 24-hour tests retain countdowns; finite thousand-year deadlines use continuous presentation")
    }

    private static func terminalChecks() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let end = start.addingTimeInterval(4)
        let state = SpeedTestActivityAttributes.ContentState(
            throughputBps: 250_000_000, peakBps: 600_000_000,
            transferredBytes: 125_000_000, phase: .completed,
            updatedAt: end, endedAt: end
        )
        let roundTrip = try JSONDecoder().decode(
            SpeedTestActivityAttributes.ContentState.self, from: JSONEncoder().encode(state)
        )
        precondition(roundTrip.phase.isTerminal && !roundTrip.hasLiveThroughput)
        precondition(roundTrip.endedAt == end && roundTrip.updatedAt == end)
        precondition(roundTrip.throughputBps == Double(roundTrip.transferredBytes) * 8 / end.timeIntervalSince(start),
                     "The terminal payload's primary rate is the measured whole-test average")
        precondition(roundTrip.peakBps > roundTrip.throughputBps,
                     "The final average and peak are separate measurements")
        print("PASS: terminal payload preserves final average, independent peak, byte total and completion timestamp")
    }
}
