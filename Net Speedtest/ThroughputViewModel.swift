import Foundation

struct ThroughputDisplaySnapshot {
    let isRunning: Bool
    let isWarmingUp: Bool
    let smoothedDownloadBps: Double
    let peakDownloadBps: Double
    let totalTransferredBytes: Int64
    let timeRemainingText: String
    let quality: NetworkQualitySummary
}

struct ThroughputGraphPoint: Identifiable {
    let id = UUID()
    let timestamp: Date
    let bitsPerSecond: Double
}

@MainActor
final class ThroughputViewModel: ObservableObject {
    @Published private(set) var downloadText = ThroughputFormatting.bitsPerSecondText(0)
    @Published private(set) var totalTransferredText = ThroughputFormatting.gigabytesText(bytes: 0)
    @Published private(set) var peakDownloadText = ThroughputFormatting.bitsPerSecondText(0)
    @Published private(set) var timeRemainingText = "00:00"
    @Published private(set) var isWarmingUp = false
    @Published private(set) var quality = NetworkQualitySummary.empty
    @Published private(set) var graphPoints: [ThroughputGraphPoint] = []

    private let manager: FlamethrowerManager
    private var uiTimer: Timer?
    private let graphWindow: TimeInterval = 30

    init(manager: FlamethrowerManager = .shared) {
        self.manager = manager
        refresh()
    }

    func setForegroundActive(_ isActive: Bool) {
        manager.setForegroundMetricsActive(isActive)

        if isActive {
            startUiTimerIfNeeded()
            refresh()
        } else {
            stopUiTimer()
        }
    }

    private func startUiTimerIfNeeded() {
        guard uiTimer == nil else { return }

        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
        uiTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopUiTimer() {
        uiTimer?.invalidate()
        uiTimer = nil
    }

    private func refresh() {
        let snapshot = manager.throughputDisplaySnapshot()
        isWarmingUp = snapshot.isRunning && snapshot.isWarmingUp
        totalTransferredText = ThroughputFormatting.gigabytesText(bytes: snapshot.totalTransferredBytes)
        peakDownloadText = ThroughputFormatting.bitsPerSecondText(snapshot.peakDownloadBps)
        timeRemainingText = snapshot.timeRemainingText
        quality = snapshot.quality
        updateGraph(with: snapshot)

        if isWarmingUp {
            downloadText = "Measuring..."
        } else {
            downloadText = ThroughputFormatting.bitsPerSecondText(snapshot.smoothedDownloadBps)
        }
    }

    private func updateGraph(with snapshot: ThroughputDisplaySnapshot) {
        guard snapshot.isRunning else {
            graphPoints = []
            return
        }

        let now = Date()
        graphPoints.append(
            ThroughputGraphPoint(
                timestamp: now,
                bitsPerSecond: max(0, snapshot.smoothedDownloadBps)
            )
        )

        let cutoff = now.addingTimeInterval(-graphWindow)
        graphPoints.removeAll { $0.timestamp < cutoff }
    }
}
