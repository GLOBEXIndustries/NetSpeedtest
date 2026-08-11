import Foundation

final class ThroughputEstimator {
    struct Snapshot {
        let downloadBps: Double
        let isWarmingUp: Bool

        static let zero = Snapshot(downloadBps: 0, isWarmingUp: false)
    }

    private struct Sample {
        let instant: ContinuousClock.Instant
        let cumulativeReceivedBytes: Int64
    }

    private let sampleInterval: Duration = .milliseconds(100)
    private let bufferDuration: Duration = .seconds(3)
    private let throughputWindow: Duration = .milliseconds(500)
    private let warmUpDuration: Duration = .seconds(1)
    private let emaAlpha = 0.25

    private var samples: [Sample] = []
    private var sessionStartInstant: ContinuousClock.Instant?
    private var smoothedDownloadBps = 0.0
    private var hasSmoothedValues = false

    func reset(at instant: ContinuousClock.Instant, cumulativeReceivedBytes: Int64) {
        samples = [
            Sample(
                instant: instant,
                cumulativeReceivedBytes: cumulativeReceivedBytes
            )
        ]
        sessionStartInstant = instant
        smoothedDownloadBps = 0
        hasSmoothedValues = false
    }

    @discardableResult
    func appendSample(
        at instant: ContinuousClock.Instant,
        cumulativeReceivedBytes: Int64
    ) -> Snapshot {
        if let lastSample = samples.last,
           durationToSeconds(lastSample.instant.duration(to: instant)) < durationToSeconds(sampleInterval) {
            return currentSnapshot(at: instant)
        }

        let sample = Sample(
            instant: instant,
            cumulativeReceivedBytes: cumulativeReceivedBytes
        )
        samples.append(sample)
        trimBuffer(relativeTo: instant)

        guard let referenceSample = referenceSample(for: instant),
              let latestSample = samples.last else {
            return currentSnapshot(at: instant)
        }

        let elapsedSeconds = max(durationToSeconds(referenceSample.instant.duration(to: latestSample.instant)), 0.001)
        let rawDownloadBps = max(0, Double(latestSample.cumulativeReceivedBytes - referenceSample.cumulativeReceivedBytes) * 8 / elapsedSeconds)

        if hasSmoothedValues {
            smoothedDownloadBps = (emaAlpha * rawDownloadBps) + ((1 - emaAlpha) * smoothedDownloadBps)
        } else {
            smoothedDownloadBps = rawDownloadBps
            hasSmoothedValues = true
        }

        return currentSnapshot(at: instant)
    }

    func currentSnapshot(at instant: ContinuousClock.Instant) -> Snapshot {
        let isWarmingUp: Bool
        if let sessionStartInstant {
            isWarmingUp = sessionStartInstant.duration(to: instant) < warmUpDuration
        } else {
            isWarmingUp = false
        }

        return Snapshot(
            downloadBps: smoothedDownloadBps,
            isWarmingUp: isWarmingUp
        )
    }

    private func trimBuffer(relativeTo instant: ContinuousClock.Instant) {
        samples.removeAll { sample in
            sample.instant.duration(to: instant) > bufferDuration
        }
    }

    private func referenceSample(for instant: ContinuousClock.Instant) -> Sample? {
        guard !samples.isEmpty else { return nil }

        return samples.last(where: { $0.instant.duration(to: instant) >= throughputWindow }) ?? samples.first
    }

    private func durationToSeconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + (Double(components.attoseconds) / 1_000_000_000_000_000_000)
    }
}
