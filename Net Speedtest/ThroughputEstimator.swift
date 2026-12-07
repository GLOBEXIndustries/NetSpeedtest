import Foundation

// Distribute completed transfers across the time they actually occupied. A
// completion/progress callback is an observation, not an instantaneous burst.
struct TransferRateTimeline {
    private(set) var confirmedBytes: Int64 = 0
    private var seconds: [Int: Double] = [:]
    static let window = 3.0

    mutating func add(bytes: Int64, from start: Double, to end: Double) {
        guard bytes > 0, start.isFinite, end.isFinite, end > start, start >= 0 else { return }
        confirmedBytes += bytes
        let rate = Double(bytes) / (end - start)
        // Retain a day of bins, matching the recording's one-second retention.
        let first = max(Int(start.rounded(.down)), Int(end.rounded(.down)) - 86_405)
        let last = Int(end.rounded(.up))
        for second in first..<last {
            let overlap = max(0, min(end, Double(second + 1)) - max(start, Double(second)))
            seconds[second, default: 0] += rate * overlap
        }
        if seconds.count > 90_000 {
            seconds = seconds.filter { $0.key >= last - 86_405 }
        }
    }

    func bitsPerSecond(at elapsed: Double) -> Double {
        guard elapsed >= Self.window, elapsed.isFinite else { return 0 }
        // Query complete one-second bins. Fractionally weighting a partly
        // observed current bin would weight the same partial interval twice.
        let end = elapsed.rounded(.down)
        let start = end - Self.window
        var bytes = 0.0
        for second in Int(start)..<Int(end) {
            bytes += seconds[second, default: 0]
        }
        return bytes * 8 / Self.window
    }
}

final class UploadThroughputMeter {
    struct Pending {
        let startedAt: ContinuousClock.Instant
        let expectedBytes: Int64
        let stream: Int
        var sentBytes: Int64 = 0
    }

    private struct Confirmation {
        let start: Double
        let end: Double
        let bytes: Int64
    }

    private struct Stream {
        var task: Int?
        var confirmations: [Confirmation] = []

        var confirmedRate: Double {
            guard let first = confirmations.first, let last = confirmations.last else { return 0 }
            let start = max(first.start, last.end - TransferRateTimeline.window)
            let duration = last.end - start
            guard duration > 0 else { return 0 }
            let bytes = confirmations.reduce(0.0) { result, transfer in
                let overlap = max(0, transfer.end - max(start, transfer.start))
                return result + Double(transfer.bytes) * overlap / (transfer.end - transfer.start)
            }
            return bytes * 8 / duration
        }
    }

    private(set) var timeline = TransferRateTimeline()
    private var pending: [Int: Pending] = [:]
    private var streams: [Stream] = []
    private var startedAt: ContinuousClock.Instant?

    func reset(at instant: ContinuousClock.Instant) {
        startedAt = instant
        pending = [:]
        streams = []
        timeline = TransferRateTimeline()
    }

    func begin(task: Int, bytes: Int64, at instant: ContinuousClock.Instant) {
        let stream = streams.firstIndex { $0.task == nil } ?? streams.count
        if stream == streams.count { streams.append(Stream()) }
        streams[stream].task = task
        pending[task] = Pending(startedAt: instant, expectedBytes: bytes, stream: stream)
    }

    func progress(task: Int, cumulativeBytes: Int64) {
        guard var value = pending[task] else { return }
        value.sentBytes = max(value.sentBytes, min(value.expectedBytes, cumulativeBytes))
        pending[task] = value
    }

    func discard(task: Int) {
        guard let value = pending.removeValue(forKey: task) else { return }
        streams[value.stream] = Stream()
    }

    func invalidateLiveRates() {
        for index in streams.indices {
            streams[index].confirmations.removeAll()
        }
    }

    // Only call after a successful HTTP response. Send callbacks can describe
    // bytes buffered by the client; they never contribute to measured goodput.
    func confirm(task: Int, at instant: ContinuousClock.Instant, sentBytes: Int64) -> (start: Double, end: Double)? {
        guard let value = pending.removeValue(forKey: task), let startedAt else { return nil }
        streams[value.stream].task = nil
        guard max(value.sentBytes, sentBytes) >= value.expectedBytes else { return nil }
        let start = seconds(startedAt.duration(to: value.startedAt))
        let end = seconds(startedAt.duration(to: instant))
        guard end > start else { return nil }
        timeline.add(bytes: value.expectedBytes, from: start, to: end)
        streams[value.stream].confirmations.append(Confirmation(start: start, end: end, bytes: value.expectedBytes))
        streams[value.stream].confirmations.removeAll { $0.end <= end - TransferRateTimeline.window }
        return (start, end)
    }

    func elapsed(at instant: ContinuousClock.Instant) -> Double {
        startedAt.map { max(0, seconds($0.duration(to: instant))) } ?? 0
    }

    func snapshot(at instant: ContinuousClock.Instant) -> ThroughputEstimator.Snapshot {
        let elapsed = elapsed(at: instant)
        let warming = elapsed < TransferRateTimeline.window || timeline.confirmedBytes == 0
        // A wall-clock window contains an unconfirmed tail on every active PUT.
        // Advancing that window between replies produces a false sawtooth. Each
        // stream instead reports its latest confirmed three seconds of work.
        let rate = streams.reduce(0.0) { result, stream in
            guard let last = stream.confirmations.last else { return result }
            let confirmedRate = stream.confirmedRate
            let age = max(0, elapsed - last.end)
            if let task = stream.task, let request = pending[task] {
                // Keep the last measurement while the next payload is on time.
                // If it takes longer, lower the estimate smoothly. Buffered send
                // callbacks cannot keep a stalled stream at its old rate.
                let ceiling = age > 0 ? Double(request.expectedBytes) * 8 / age : confirmedRate
                return result + min(confirmedRate, ceiling)
            }
            // An idle stream has no replacement payload to sustain its rate.
            return result + confirmedRate * max(0, 1 - age / TransferRateTimeline.window)
        }
        return .init(downloadBps: warming ? 0 : rate, isWarmingUp: warming)
    }

    private func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

final class ThroughputEstimator {
    struct Snapshot {
        let downloadBps: Double
        let isWarmingUp: Bool

        static let zero = Snapshot(downloadBps: 0, isWarmingUp: false)
        static let warmingUp = Snapshot(downloadBps: 0, isWarmingUp: true)
    }

    private struct Sample {
        let instant: ContinuousClock.Instant
        let cumulativeReceivedBytes: Int64
    }

    private let sampleInterval: Duration = .milliseconds(100)
    private let throughputWindow: Duration = .seconds(1)
    private let maximumSampleGap: Duration = .milliseconds(750)
    private let callbackDrainTime: Duration = .milliseconds(500)

    private var samples: [Sample] = []
    private var resumeMeasuringAt: ContinuousClock.Instant?
    private(set) var snapshot = Snapshot.zero

    func reset(at instant: ContinuousClock.Instant, cumulativeReceivedBytes: Int64, afterInterruption: Bool = false) {
        samples = [
            Sample(
                instant: instant,
                cumulativeReceivedBytes: cumulativeReceivedBytes
            )
        ]
        resumeMeasuringAt = afterInterruption ? instant.advanced(by: callbackDrainTime) : nil
        snapshot = .warmingUp
    }

    @discardableResult
    func appendSample(
        at instant: ContinuousClock.Instant,
        cumulativeReceivedBytes: Int64
    ) -> Snapshot {
        guard let lastSample = samples.last else {
            reset(at: instant, cumulativeReceivedBytes: cumulativeReceivedBytes)
            return snapshot
        }

        let gap = lastSample.instant.duration(to: instant)
        if gap > maximumSampleGap || cumulativeReceivedBytes < lastSample.cumulativeReceivedBytes {
            reset(at: instant, cumulativeReceivedBytes: cumulativeReceivedBytes, afterInterruption: true)
            return snapshot
        }
        if let resumeMeasuringAt {
            // A resumed delegate can deliver old bytes after the sampler has
            // restarted. Take a fresh baseline once those callbacks have drained.
            if instant >= resumeMeasuringAt {
                reset(at: instant, cumulativeReceivedBytes: cumulativeReceivedBytes)
            }
            return snapshot
        }
        guard gap >= sampleInterval else { return snapshot }

        samples.append(Sample(instant: instant, cumulativeReceivedBytes: cumulativeReceivedBytes))
        guard let referenceIndex = samples.lastIndex(where: { $0.instant.duration(to: instant) >= throughputWindow }) else {
            return snapshot
        }

        let reference = samples[referenceIndex]
        samples.removeFirst(referenceIndex)
        let elapsedSeconds = durationToSeconds(reference.instant.duration(to: instant))
        let bytes = cumulativeReceivedBytes - reference.cumulativeReceivedBytes
        snapshot = Snapshot(downloadBps: Double(bytes) * 8 / elapsedSeconds, isWarmingUp: false)
        return snapshot
    }

    private func durationToSeconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + (Double(components.attoseconds) / 1_000_000_000_000_000_000)
    }
}
