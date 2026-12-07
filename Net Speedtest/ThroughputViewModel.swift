import Combine
import Foundation

struct ThroughputDisplaySnapshot {
    let isRunning: Bool
    let isWarmingUp: Bool
    let smoothedDownloadBps: Double
    let peakDownloadBps: Double
    let totalTransferredBytes: Int64
    let timestamp: Date
    let timeRemainingText: String
    let quality: NetworkQualitySummary
}

struct ThroughputGraphPoint: Identifiable {
    let id = UUID()
    let timestamp: Date
    let bitsPerSecond: Double
    let segment: Int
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
    private var runStateSubscription: AnyCancellable?
    private var isForegroundActive = false
    private let graphWindow: TimeInterval = 30
    private var graphSegment = 0

    init(manager: FlamethrowerManager = .shared) {
        self.manager = manager
        refresh()
        // Published values arrive before the manager finishes changing state.
        // Read its completed snapshot on the next main-queue turn.
        runStateSubscription = manager.$isRunning
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateUiTimer()
                if self.isForegroundActive { self.refresh() }
            }
    }

    deinit {
        uiTimer?.invalidate()
    }

    func setForegroundActive(_ isActive: Bool) {
        if isForegroundActive && !isActive { endGraphSegment() }
        isForegroundActive = isActive
        manager.setForegroundMetricsActive(isActive)
        updateUiTimer()

        if isActive {
            refresh()
        }
    }

    private func updateUiTimer() {
        if isForegroundActive && manager.isRunning {
            startUiTimerIfNeeded()
        } else {
            stopUiTimer()
        }
    }

    private func startUiTimerIfNeeded() {
        guard uiTimer == nil else { return }

        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isForegroundActive else { return }
                self.refresh()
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
        let warmingUp = snapshot.isRunning && snapshot.isWarmingUp
        let totalText = ThroughputFormatting.gigabytesText(bytes: snapshot.totalTransferredBytes)
        let peakText = ThroughputFormatting.bitsPerSecondText(snapshot.peakDownloadBps)
        let rateText = warmingUp
            ? (manager.testDirection == .upload ? "Waiting for confirmation…" : "Measuring...")
            : ThroughputFormatting.bitsPerSecondText(snapshot.smoothedDownloadBps)

        if isWarmingUp != warmingUp { isWarmingUp = warmingUp }
        if totalTransferredText != totalText { totalTransferredText = totalText }
        if peakDownloadText != peakText { peakDownloadText = peakText }
        if timeRemainingText != snapshot.timeRemainingText { timeRemainingText = snapshot.timeRemainingText }
        if quality != snapshot.quality { quality = snapshot.quality }
        if downloadText != rateText { downloadText = rateText }
        updateGraph(with: snapshot)
    }

    private func updateGraph(with snapshot: ThroughputDisplaySnapshot) {
        guard snapshot.isRunning else {
            if !graphPoints.isEmpty { graphPoints = [] }
            graphSegment = 0
            return
        }

        guard isForegroundActive else { return }
        let now = snapshot.timestamp
        let cutoff = now.addingTimeInterval(-graphWindow)
        if graphPoints.first.map({ $0.timestamp < cutoff }) == true {
            graphPoints.removeAll { $0.timestamp < cutoff }
        }
        if snapshot.isWarmingUp {
            endGraphSegment()
            return
        }
        if let last = graphPoints.last {
            let elapsed = now.timeIntervalSince(last.timestamp)
            guard elapsed > 0 else { return }
            if elapsed > 0.75 { endGraphSegment() }
        }
        graphPoints.append(
            ThroughputGraphPoint(
                timestamp: now,
                bitsPerSecond: snapshot.smoothedDownloadBps,
                segment: graphSegment
            )
        )
    }

    private func endGraphSegment() {
        if graphPoints.last?.segment == graphSegment { graphSegment += 1 }
    }
}
