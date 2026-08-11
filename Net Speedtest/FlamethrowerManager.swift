import Foundation
#if canImport(UIKit)
import BackgroundTasks
import UIKit
#endif

final class FlamethrowerManager: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate, ObservableObject {
    static let shared = FlamethrowerManager()

    private enum TransferExecutionMode {
        case foregroundStreaming
        case routeAwareStreaming
        case backgroundDownload
    }

    enum MultipathOption: String, CaseIterable, Identifiable {
        case none
        case handover
        case interactive
        case aggregate

        var id: Self { self }

        var displayName: String {
            switch self {
            case .none:
                return "None"
            case .handover:
                return "Handover"
            case .interactive:
                return "Interactive"
            case .aggregate:
                return "Aggregate"
            }
        }
    }

    enum NetworkSlicingService: String, CaseIterable, Identifiable {
        case responsiveData
        case defaultSlice
        case background

        var id: Self { self }

        var displayName: String {
            switch self {
            case .responsiveData:
                return "Responsive Data"
            case .defaultSlice:
                return "Default Slice"
            case .background:
                return "Background Traffic"
            }
        }

        var networkServiceType: URLRequest.NetworkServiceType {
            switch self {
            case .responsiveData:
                return .responsiveData
            case .defaultSlice:
                return .default
            case .background:
                return .background
            }
        }
    }

    private enum DefaultsKey {
        static let batteryProtectionEnabled = "batteryProtectionEnabled"
        static let parallelDownloads = "parallelDownloads"
        static let useRangeRequests = "useRangeRequests"
        static let networkSlicingService = "networkSlicingService"
        static let multipathService = "multipathService"
        static let legacyMultipathHandover = "multipathHandover"
        static let allowsConstrained = "allowsConstrained"
        static let allowsExpensive = "allowsExpensive"
        static let useBackgroundDownloader = "useBackgroundDownloader"
        static let persistedBackgroundRun = "persistedBackgroundRun"
        static let persistedSettingsSnapshot = "persistedSettingsSnapshot"
    }

    #if os(iOS)
    static let backgroundProcessingTaskIdentifierSuffix = ".processing"
    #endif

    private struct PersistedBackgroundRun: Codable {
        let urlString: String
        let scheduledEndDate: Date
    }

    private struct PersistedSettings: Codable {
        let batteryProtectionEnabled: Bool
        let parallelDownloads: Int
        let useRangeRequests: Bool?
        let networkSlicingServiceRawValue: String?
        let multipathServiceRawValue: String
        let allowsConstrained: Bool
        let allowsExpensive: Bool
        let useBackgroundDownloader: Bool
    }

    private struct MeteredByteSpan {
        let start: ContinuousClock.Instant
        let end: ContinuousClock.Instant
        let totalBytes: Double
        var deliveredBytes: Double
    }

    @Published var batteryProtectionEnabled: Bool = true {
        didSet {
            persistSettings()
            publishStatusSnapshot()
        }
    }

    @Published var parallelDownloads: Int = 4 {
        didSet {
            let clamped = max(1, min(24, parallelDownloads))
            if clamped != parallelDownloads {
                parallelDownloads = clamped
                return
            }

            persistSettings()
            recomputeBackgroundDownloadByteCap()
            if isRunning {
                if usesBackgroundDownloadSessionForCurrentRun {
                    maintainBackgroundTaskPipeline()
                } else {
                    maintainForegroundTaskPipeline()
                }
            } else {
                rebuildSessionsIfIdle()
            }
            publishStatusSnapshot()
        }
    }

    @Published var useRangeRequests: Bool = false {
        didSet {
            persistSettings()
            publishStatusSnapshot()
        }
    }

    @Published private(set) var networkSlicingService: NetworkSlicingService = .responsiveData {
        didSet {
            persistSettings()
            rebuildSessionsIfIdle()
            publishStatusSnapshot()
        }
    }

    func selectNetworkSlicingService(_ service: NetworkSlicingService) {
        guard !isRunning, networkSlicingService != service else { return }
        networkSlicingService = service
    }

    @Published var multipathService: MultipathOption = .handover {
        didSet {
            persistSettings()
            rebuildSessionsIfIdle()
            publishStatusSnapshot()
        }
    }

    @Published var allowsConstrained: Bool = true {
        didSet {
            persistSettings()
            rebuildSessionsIfIdle()
            publishStatusSnapshot()
        }
    }

    @Published var allowsExpensive: Bool = false {
        didSet {
            persistSettings()
            rebuildSessionsIfIdle()
            publishStatusSnapshot()
        }
    }

    @Published var useBackgroundDownloader: Bool = false {
        didSet {
            persistSettings()
            if useBackgroundDownloader {
                persistBackgroundRunIfNeeded()
                #if os(iOS)
                scheduleBackgroundRefreshIfNeeded()
                scheduleBackgroundProcessingIfNeeded()
                #endif
            } else {
                clearPersistedBackgroundRun()
                #if os(iOS)
                cancelBackgroundRefreshTask()
                cancelBackgroundProcessingTask()
                #endif
            }
            publishStatusSnapshot()
        }
    }

    @Published private(set) var isRunning = false
    @Published private(set) var peakDownloadBps = 0.0
    @Published private(set) var currentQuality = NetworkQualitySummary.empty

    var backgroundSessionCompletionHandler: (() -> Void)?
    lazy var measurementStore = MeasurementSessionStore.shared
    lazy var driveTestRecorder = DriveTestRecorder.shared
    lazy var networkPathObserver = NetworkPathObserver.shared
    let endpointInspector = EndpointInspector()
    private let networkQualityMonitor = NetworkQualityMonitor()

    private let clock = ContinuousClock()
    private let throughputEstimator = ThroughputEstimator()

    private var session: URLSession!
    private var backgroundSession: URLSession?
    private var targetURL: URL?

    private var totalBytesReceived: Int64 = 0
    private var runStartInstant: ContinuousClock.Instant?
    private var runDurationSeconds: Double = 0
    private var scheduledEndDate: Date?
    private var currentRunID = UUID()
    private var latestThroughputSnapshot = ThroughputEstimator.Snapshot.zero
    private var isForegroundMetricsActive = false
    private var transferExecutionMode: TransferExecutionMode = .foregroundStreaming
    private var activeMeasurement: ActiveMeasurement?
    private var activeProfileName: String?
    private var lastMeasurementSampleDate: Date?

    private var runStateTimer: Timer?
    private var throughputSamplingTimer: Timer?
    private let maximumParallelDownloads = 24
    private let minimumBackgroundTransferStorageBudget: Int64 = 10 * 1_024 * 1_024 * 1_024
    private let desiredBackgroundTransferStorageBudget: Int64 = 30 * 1_024 * 1_024 * 1_024
    private let fallbackBackgroundTransferStorageBudget: Int64 = 10 * 1_024 * 1_024 * 1_024
    private let minimumBackgroundDownloadByteCap: Int64 = 256 * 1_024 * 1_024
    private let maximumBackgroundDownloadByteCap: Int64 = 2 * 1_024 * 1_024 * 1_024
    private let backgroundRecycleCapMultipliers: [Double] = [0.78, 0.86, 0.94, 1.06, 1.14, 1.22]
    private var cachedBackgroundTransferStorageBudget: Int64 = 10 * 1_024 * 1_024 * 1_024
    private var cachedBackgroundDownloadByteCap: Int64 = 256 * 1_024 * 1_024 * 1_024
    private var foregroundTaskIdentifiers: Set<Int> = []
    private var recyclingBackgroundTaskIdentifiers: Set<Int> = []
    private var backgroundTaskByteCaps: [Int: Int64] = [:]
    private var backgroundTaskLastProgressInstants: [Int: ContinuousClock.Instant] = [:]
    private var backgroundMeteredByteSpans: [MeteredByteSpan] = []
    private var meteredReceivedBytes: Double = 0
    private var nextBackgroundRecycleCapIndex = 0
    #if os(iOS)
    private var backgroundAssertionID: UIBackgroundTaskIdentifier = .invalid
    #endif

    private var effectiveParallelGoal: Int {
        max(1, min(parallelDownloads, maximumParallelDownloads))
    }

    private var backgroundTransferStorageBudget: Int64 {
        cachedBackgroundTransferStorageBudget
    }

    private var backgroundDownloadByteCap: Int64 {
        cachedBackgroundDownloadByteCap
    }

    private var desiredConnectionCountPerHost: Int {
        effectiveParallelGoal
    }

    private var desiredForegroundTaskBacklogCount: Int {
        effectiveParallelGoal
    }

    private var desiredBackgroundTaskBacklogCount: Int {
        effectiveParallelGoal
    }

    private var usesBackgroundDownloadSessionForCurrentRun: Bool {
        transferExecutionMode == .backgroundDownload
    }

    override init() {
        super.init()
        loadDefaults()
        session = URLSession(configuration: makeDefaultConfiguration(), delegate: self, delegateQueue: .main)
        backgroundSession = URLSession(configuration: makeBackgroundConfiguration(), delegate: self, delegateQueue: .main)
        refreshBackgroundTransferBudgetCache()
        publishStatusSnapshot()
    }

    func setupHardwareMonitoring() {
        #if os(iOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        #endif
    }

    func normalizedTestURL(from rawValue: String) -> URL? {
        ShortcutCommandStore.normalizedURL(from: rawValue)
    }

    func ignite(url: URL, durationMinutes: Int) {
        let duration = clampedDurationMinutes(durationMinutes)
        beginRun(url: url, durationMinutes: duration)
        maintainCurrentTaskPipeline()
    }

    func igniteBackground(url: URL, durationMinutes: Int) {
        let duration = clampedDurationMinutes(durationMinutes)
        beginRun(url: url, durationMinutes: duration)
        maintainCurrentTaskPipeline()
    }

    func extinguish(reason: MeasurementCompletionReason = .stoppedEarly) {
        finishMeasurementIfNeeded(reason: reason)
        isRunning = false
        currentRunID = UUID()
        targetURL = nil
        runStartInstant = nil
        runDurationSeconds = 0
        scheduledEndDate = nil
        transferExecutionMode = .foregroundStreaming
        foregroundTaskIdentifiers.removeAll()
        recyclingBackgroundTaskIdentifiers.removeAll()
        backgroundTaskByteCaps.removeAll()
        backgroundTaskLastProgressInstants.removeAll()
        backgroundMeteredByteSpans.removeAll()
        meteredReceivedBytes = 0
        nextBackgroundRecycleCapIndex = 0
        latestThroughputSnapshot = .zero
        peakDownloadBps = 0
        currentQuality = .empty
        throughputEstimator.reset(
            at: clock.now,
            cumulativeReceivedBytes: totalBytesReceived
        )

        runStateTimer?.invalidate()
        runStateTimer = nil
        throughputSamplingTimer?.invalidate()
        throughputSamplingTimer = nil

        session.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }
        backgroundSession?.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }

        publishStatusSnapshot()
        clearPersistedBackgroundRun()
        #if os(iOS)
        cancelBackgroundRefreshTask()
        cancelBackgroundProcessingTask()
        endBackgroundAssertionIfNeeded()
        #endif
    }

    func reconnectBackgroundSessionIfNeeded(identifier: String) {
        let expectedIdentifier = "com.globex.flamethrower.bg"
        guard identifier == expectedIdentifier else { return }

        backgroundSession = URLSession(
            configuration: makeBackgroundConfiguration(),
            delegate: self,
            delegateQueue: .main
        )
    }

    #if os(iOS)
    func backgroundRefreshTaskIdentifier() -> String? {
        Bundle.main.bundleIdentifier
    }

    func backgroundProcessingTaskIdentifier() -> String? {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else { return nil }
        return bundleIdentifier + Self.backgroundProcessingTaskIdentifierSuffix
    }

    func scheduleBackgroundRefreshIfNeeded() {
        guard usesBackgroundDownloadSessionForCurrentRun, hasPersistedBackgroundRun else { return }
        guard let identifier = backgroundRefreshTaskIdentifier() else { return }

        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)

        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15)

        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            #if DEBUG
            print("Failed to schedule background refresh task: \(error)")
            #endif
        }
    }

    func scheduleBackgroundProcessingIfNeeded() {
        guard usesBackgroundDownloadSessionForCurrentRun, hasPersistedBackgroundRun else { return }
        guard let identifier = backgroundProcessingTaskIdentifier() else { return }

        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)

        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15)

        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            #if DEBUG
            print("Failed to schedule background processing task: \(error)")
            #endif
        }
    }

    func cancelBackgroundProcessingTask() {
        guard let identifier = backgroundProcessingTaskIdentifier() else { return }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
    }

    func cancelBackgroundRefreshTask() {
        guard let identifier = backgroundRefreshTaskIdentifier() else { return }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
    }

    func handleBackgroundRefreshTask(_ task: BGAppRefreshTask) {
        scheduleBackgroundRefreshIfNeeded()
        task.expirationHandler = { [weak self] in
            self?.endBackgroundAssertionIfNeeded()
        }

        restorePersistedBackgroundRunIfNeeded()
        beginBackgroundAssertion(named: "NetSpeedtestRefresh")
        replenishBackgroundDownloadsIfNeeded { [weak self] success in
            self?.endBackgroundAssertionIfNeeded()
            task.setTaskCompleted(success: success)
        }
    }

    func handleBackgroundProcessingTask(_ task: BGProcessingTask) {
        scheduleBackgroundRefreshIfNeeded()
        scheduleBackgroundProcessingIfNeeded()

        task.expirationHandler = { [weak self] in
            self?.endBackgroundAssertionIfNeeded()
        }

        restorePersistedBackgroundRunIfNeeded()
        beginBackgroundAssertion(named: "NetSpeedtestProcessing")
        replenishBackgroundDownloadsIfNeeded { [weak self] success in
            self?.endBackgroundAssertionIfNeeded()
            task.setTaskCompleted(success: success)
        }
    }

    func applicationDidEnterBackground() {
        guard useBackgroundDownloader else { return }
        persistBackgroundRunIfNeeded()

        if transferExecutionMode == .routeAwareStreaming {
            maintainForegroundTaskPipeline()
            return
        }

        scheduleBackgroundRefreshIfNeeded()
        scheduleBackgroundProcessingIfNeeded()
        beginBackgroundAssertion(named: "NetSpeedtestBridge")
        replenishBackgroundDownloadsIfNeeded { [weak self] _ in
            self?.endBackgroundAssertionIfNeeded()
        }
    }

    func applicationWillTerminate() {
        persistBackgroundRunIfNeeded()
        scheduleBackgroundRefreshIfNeeded()
        scheduleBackgroundProcessingIfNeeded()
        endBackgroundAssertionIfNeeded()
    }
    #endif

    func restorePersistedBackgroundRunIfNeeded() {
        guard useBackgroundDownloader, !isRunning else { return }
        guard let persistedRun = loadPersistedBackgroundRun() else { return }
        guard persistedRun.scheduledEndDate > Date() else {
            clearPersistedBackgroundRun()
            return
        }
        guard let url = normalizedTestURL(from: persistedRun.urlString) else {
            clearPersistedBackgroundRun()
            return
        }

        restoreBackgroundRun(url: url, scheduledEndDate: persistedRun.scheduledEndDate)
        maintainCurrentTaskPipeline()
    }

    #if os(iOS)
    private func beginBackgroundAssertion(named name: String) {
        guard backgroundAssertionID == .invalid else { return }

        backgroundAssertionID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.endBackgroundAssertionIfNeeded()
        }
    }

    private func endBackgroundAssertionIfNeeded() {
        guard backgroundAssertionID != .invalid else { return }
        let identifier = backgroundAssertionID
        backgroundAssertionID = .invalid
        UIApplication.shared.endBackgroundTask(identifier)
    }
    #endif

    func setForegroundMetricsActive(_ isActive: Bool) {
        guard isForegroundMetricsActive != isActive else { return }

        isForegroundMetricsActive = isActive

        if isActive, isRunning {
            let meteredBytes = meteredCumulativeReceivedBytes(at: clock.now)
            throughputEstimator.reset(
                at: clock.now,
                cumulativeReceivedBytes: meteredBytes
            )
            latestThroughputSnapshot = throughputEstimator.currentSnapshot(at: clock.now)
            startThroughputSamplingTimer()
        } else {
            throughputSamplingTimer?.invalidate()
            throughputSamplingTimer = nil
            latestThroughputSnapshot = ThroughputEstimator.Snapshot.zero
        }

        publishStatusSnapshot()
    }

    func throughputDisplaySnapshot() -> ThroughputDisplaySnapshot {
        ThroughputDisplaySnapshot(
            isRunning: isRunning,
            isWarmingUp: isRunning && isForegroundMetricsActive && latestThroughputSnapshot.isWarmingUp,
            smoothedDownloadBps: latestThroughputSnapshot.downloadBps,
            peakDownloadBps: peakDownloadBps,
            totalTransferredBytes: totalBytesReceived,
            timeRemainingText: remainingTimeText(at: clock.now),
            quality: currentQuality
        )
    }

    func inspectEndpoint(_ url: URL) {
        endpointInspector.inspect(url)
    }

    func apply(_ profile: TestProfile) {
        guard !isRunning else { return }

        activeProfileName = profile.name
        parallelDownloads = profile.parallelDownloads
        useBackgroundDownloader = profile.useBackgroundDownloader
        batteryProtectionEnabled = profile.batteryProtectionEnabled
        multipathService = profile.multipathMode
        allowsConstrained = profile.allowsConstrained
        allowsExpensive = profile.allowsExpensive
        DriveTestRecorder.setRouteRecordingEnabled(profile.recordRoute)
    }

    func prepareManualConcurrencySweep(streams: Int) {
        guard !isRunning else { return }
        let fixedStreamCount = max(1, min(maximumParallelDownloads, streams))
        activeProfileName = "Concurrency Sweep - \(fixedStreamCount) streams"
        parallelDownloads = fixedStreamCount
    }

    func startManualConcurrencySweep(url: URL, durationMinutes: Int, streams: Int) {
        guard !isRunning else { return }
        prepareManualConcurrencySweep(streams: streams)
        ignite(url: url, durationMinutes: durationMinutes)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        recordReceived(bytes: Int64(data.count))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard isRunning else { return }
        let wasIntentionalRecycle = recyclingBackgroundTaskIdentifiers.remove(task.taskIdentifier) != nil
        backgroundTaskByteCaps.removeValue(forKey: task.taskIdentifier)
        backgroundTaskLastProgressInstants.removeValue(forKey: task.taskIdentifier)

        if let error, !wasIntentionalRecycle {
            activeMeasurement?.appendFailure(error.localizedDescription)
        }

        if session == backgroundSession {
            maintainBackgroundTaskPipeline()
        } else {
            foregroundTaskIdentifiers.remove(task.taskIdentifier)
            maintainForegroundTaskPipeline()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard isRunning else { return }

        for transaction in metrics.transactionMetrics {
            activeMeasurement?.appendTelemetry(
                ConnectionTelemetry(
                    id: UUID(),
                    taskIdentifier: task.taskIdentifier,
                    timestamp: Date(),
                    protocolName: transaction.networkProtocolName,
                    remoteAddress: transaction.remoteAddress,
                    wasReusedConnection: transaction.isReusedConnection,
                    usedMultipath: transaction.isMultipath,
                    resourceFetchType: String(describing: transaction.resourceFetchType),
                    dnsMilliseconds: milliseconds(from: transaction.domainLookupStartDate, to: transaction.domainLookupEndDate),
                    connectMilliseconds: milliseconds(from: transaction.connectStartDate, to: transaction.connectEndDate),
                    tlsMilliseconds: milliseconds(from: transaction.secureConnectionStartDate, to: transaction.secureConnectionEndDate),
                    requestBodyBytes: transaction.countOfRequestBodyBytesSent,
                    responseBodyBytes: transaction.countOfResponseBodyBytesReceived
                )
            )
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        try? FileManager.default.removeItem(at: location)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var sanitizedRequest = request
        sanitizedRequest.httpShouldHandleCookies = false
        sanitizedRequest.setValue(nil, forHTTPHeaderField: "Cookie")
        completionHandler(sanitizedRequest)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard isRunning else { return }
        recordBackgroundProgress(
            bytes: bytesWritten,
            taskIdentifier: downloadTask.taskIdentifier,
            at: clock.now
        )

        guard session == backgroundSession else { return }
        let recycleByteCap = backgroundTaskByteCaps[downloadTask.taskIdentifier] ?? backgroundDownloadByteCap
        guard totalBytesWritten >= recycleByteCap else { return }

        if recyclingBackgroundTaskIdentifiers.insert(downloadTask.taskIdentifier).inserted {
            downloadTask.cancel()
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard session == backgroundSession else { return }

        let handler = backgroundSessionCompletionHandler
        backgroundSessionCompletionHandler = nil
        handler?()
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        if session == backgroundSession {
            backgroundSession = nil
        } else if session == self.session {
            self.session = URLSession(configuration: makeDefaultConfiguration(), delegate: self, delegateQueue: .main)
        }
    }

    @MainActor
    func processPendingShortcutCommandsIfNeeded() {
        let commands = ShortcutCommandStore.takePendingCommands()
        guard !commands.isEmpty else { return }

        for command in commands {
            performShortcutCommand(command)
        }

        publishStatusSnapshot()
    }

    @MainActor
    func performShortcutCommand(_ command: ShortcutPendingCommand) {
        applyShortcutSettings(command.settings)

        switch command.kind {
        case .configure:
            break
        case .startTest:
            let preferredStartConfiguration = ShortcutCommandStore.loadPreferredStartConfiguration()
            let resolvedURLString = command.urlString ?? preferredStartConfiguration.urlString
            let resolvedDuration = command.durationMinutes ?? preferredStartConfiguration.durationMinutes

            guard let resolvedURLString,
                  let url = normalizedTestURL(from: resolvedURLString) else {
                return
            }

            ignite(url: url, durationMinutes: clampedDurationMinutes(resolvedDuration))
        case .stopTest:
            extinguish(reason: .stoppedEarly)
        }

        publishStatusSnapshot()
    }

    @MainActor
    func applyShortcutSettings(_ settings: ShortcutSettingsPatch) {
        if let value = settings.batteryProtectionEnabled {
            batteryProtectionEnabled = value
        }

        if let value = settings.parallelDownloads {
            parallelDownloads = value
        }

        if let rawValue = settings.multipathServiceRawValue,
           let option = MultipathOption(rawValue: rawValue) {
            multipathService = option
        }

        if let value = settings.allowsConstrained {
            allowsConstrained = value
        }

        if let value = settings.allowsExpensive {
            allowsExpensive = value
        }

        if let value = settings.useBackgroundDownloader {
            useBackgroundDownloader = value
        }
    }

    private func beginRun(url: URL, durationMinutes: Int) {
        if isRunning {
            extinguish(reason: .replacedByNewTest)
        }
        resetRunState(durationMinutes: durationMinutes)
        transferExecutionMode = selectedTransferExecutionMode()
        targetURL = url
        beginMeasurement(url: url, durationMinutes: durationMinutes)
        ShortcutCommandStore.recordStartedURL(url.absoluteString)
        startRunStateTimer()

        if isForegroundMetricsActive {
            startThroughputSamplingTimer()
        }

        publishStatusSnapshot()
        persistBackgroundRunIfNeeded()
        #if os(iOS)
        scheduleBackgroundRefreshIfNeeded()
        scheduleBackgroundProcessingIfNeeded()
        #endif
    }

    private func resetRunState(durationMinutes: Int) {
        totalBytesReceived = 0
        runStartInstant = clock.now
        runDurationSeconds = Double(durationMinutes) * 60
        scheduledEndDate = Date().addingTimeInterval(runDurationSeconds)
        foregroundTaskIdentifiers.removeAll()
        recyclingBackgroundTaskIdentifiers.removeAll()
        backgroundTaskByteCaps.removeAll()
        backgroundTaskLastProgressInstants.removeAll()
        backgroundMeteredByteSpans.removeAll()
        meteredReceivedBytes = 0
        nextBackgroundRecycleCapIndex = 0
        isRunning = true
        currentRunID = UUID()
        peakDownloadBps = 0
        currentQuality = .empty
        lastMeasurementSampleDate = nil

        throughputEstimator.reset(
            at: clock.now,
            cumulativeReceivedBytes: 0
        )
        latestThroughputSnapshot = throughputEstimator.currentSnapshot(at: clock.now)

        runStateTimer?.invalidate()
        runStateTimer = nil
        throughputSamplingTimer?.invalidate()
        throughputSamplingTimer = nil

        refreshBackgroundTransferBudgetCache()
    }

    private func restoreBackgroundRun(url: URL, scheduledEndDate: Date) {
        totalBytesReceived = 0
        targetURL = url
        runStartInstant = clock.now
        runDurationSeconds = max(1, scheduledEndDate.timeIntervalSinceNow)
        self.scheduledEndDate = scheduledEndDate
        foregroundTaskIdentifiers.removeAll()
        recyclingBackgroundTaskIdentifiers.removeAll()
        backgroundTaskByteCaps.removeAll()
        backgroundTaskLastProgressInstants.removeAll()
        backgroundMeteredByteSpans.removeAll()
        meteredReceivedBytes = 0
        nextBackgroundRecycleCapIndex = 0
        transferExecutionMode = selectedTransferExecutionMode()
        isRunning = true
        currentRunID = UUID()
        peakDownloadBps = 0
        currentQuality = .empty
        lastMeasurementSampleDate = nil

        throughputEstimator.reset(
            at: clock.now,
            cumulativeReceivedBytes: 0
        )
        latestThroughputSnapshot = throughputEstimator.currentSnapshot(at: clock.now)

        runStateTimer?.invalidate()
        runStateTimer = nil
        throughputSamplingTimer?.invalidate()
        throughputSamplingTimer = nil

        refreshBackgroundTransferBudgetCache()

        beginMeasurement(url: url, durationMinutes: max(1, Int((scheduledEndDate.timeIntervalSinceNow / 60).rounded(.up))))

        startRunStateTimer()

        if isForegroundMetricsActive {
            startThroughputSamplingTimer()
        }

        publishStatusSnapshot()
        #if os(iOS)
        scheduleBackgroundRefreshIfNeeded()
        scheduleBackgroundProcessingIfNeeded()
        #endif
    }

    @discardableResult
    private func burn() -> Bool {
        guard isRunning, let request = makeRequest(), let session else {
            if isRunning {
                extinguish()
            }
            return false
        }

        let task = session.dataTask(with: request)
        foregroundTaskIdentifiers.insert(task.taskIdentifier)
        task.resume()
        return true
    }

    @discardableResult
    private func burnBackground() -> Bool {
        guard isRunning, let request = makeRequest() else {
            if isRunning {
                extinguish()
            }
            return false
        }

        let task = ensureBackgroundSession().downloadTask(with: request)
        backgroundTaskByteCaps[task.taskIdentifier] = nextBackgroundDownloadByteCap()
        backgroundTaskLastProgressInstants[task.taskIdentifier] = clock.now
        task.resume()
        return true
    }

    private func makeRequest() -> URLRequest? {
        guard let url = targetURL, !hasRunExpired(at: clock.now) else { return nil }

        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.networkServiceType = networkSlicingService.networkServiceType
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.addValue(UUID().uuidString, forHTTPHeaderField: "X-Scorpio-Burst")

        if useRangeRequests,
           let inspection = endpointInspector.latestInspection,
           inspection.originalURL == url.absoluteString,
           inspection.supportsByteRanges,
           let contentLength = inspection.contentLength,
           contentLength > 0 {
            let rangeLength: Int64 = min(contentLength, 512 * 1_024 * 1_024)
            let maximumStart = max(0, contentLength - rangeLength)
            let start = Int64.random(in: 0...maximumStart)
            let end = min(contentLength - 1, start + rangeLength - 1)
            request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        }
        return request
    }

    private func maintainForegroundTaskPipeline() {
        guard isRunning, !usesBackgroundDownloadSessionForCurrentRun else { return }

        while foregroundTaskIdentifiers.count < desiredForegroundTaskBacklogCount {
            guard burn() else { return }
        }
    }

    private func maintainBackgroundTaskPipeline() {
        guard isRunning, usesBackgroundDownloadSessionForCurrentRun else { return }

        let runID = currentRunID
        let desiredTaskCount = desiredBackgroundTaskBacklogCount
        let session = ensureBackgroundSession()

        // Keep a backlog queued so the background daemon can roll straight into
        // the next transfer without waiting for the app to wake and refill it.
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }

            let scheduledCount = tasks.filter { $0.state != .completed }.count
            let deficit = max(0, desiredTaskCount - scheduledCount)
            guard deficit > 0 else { return }

            DispatchQueue.main.async {
                guard self.isRunning, self.currentRunID == runID else { return }

                for _ in 0..<deficit {
                    guard self.burnBackground() else { return }
                }
            }
        }
    }

    private func replenishBackgroundDownloadsIfNeeded(completion: @escaping (Bool) -> Void) {
        guard usesBackgroundDownloadSessionForCurrentRun else {
            maintainForegroundTaskPipeline()
            completion(true)
            return
        }

        restorePersistedBackgroundRunIfNeeded()

        guard isRunning, targetURL != nil else {
            completion(true)
            return
        }

        let session = ensureBackgroundSession()
        session.getAllTasks { [weak self] tasks in
            guard let self else {
                completion(false)
                return
            }

            let scheduledCount = tasks.filter { $0.state != .completed }.count
            let deficit = max(0, self.desiredBackgroundTaskBacklogCount - scheduledCount)

            DispatchQueue.main.async {
                for _ in 0..<deficit {
                    guard self.burnBackground() else { break }
                }
                completion(true)
            }
        }
    }

    private func startRunStateTimer() {
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.handleRunStateTick()
        }
        runStateTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func startThroughputSamplingTimer() {
        throughputSamplingTimer?.invalidate()

        guard isRunning, isForegroundMetricsActive else { return }

        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.sampleThroughput()
        }
        throughputSamplingTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        sampleThroughput()
    }

    private func sampleThroughput() {
        guard isRunning, isForegroundMetricsActive else { return }

        latestThroughputSnapshot = throughputEstimator.appendSample(
            at: clock.now,
            cumulativeReceivedBytes: meteredCumulativeReceivedBytes(at: clock.now)
        )
        recordMeasurementSampleIfNeeded()
    }

    private func handleRunStateTick() {
        guard isRunning else { return }

        #if os(iOS)
        if batteryProtectionEnabled {
            let batteryLevel = UIDevice.current.batteryLevel
            if batteryLevel > 0 && batteryLevel < 0.20 {
                extinguish(reason: .batteryProtection)
                return
            }
        }
        #endif

        if hasRunExpired(at: clock.now) {
            extinguish(reason: .completed)
            return
        }

        if !usesBackgroundDownloadSessionForCurrentRun {
            maintainForegroundTaskPipeline()
        }

        if !isForegroundMetricsActive {
            latestThroughputSnapshot = throughputEstimator.appendSample(
                at: clock.now,
                cumulativeReceivedBytes: meteredCumulativeReceivedBytes(at: clock.now)
            )
            recordMeasurementSampleIfNeeded()
        }

        publishStatusSnapshot()
    }

    private func rebuildSessionsIfIdle() {
        let rebuild = {
            guard !self.isRunning, self.session != nil else { return }

            self.session.invalidateAndCancel()
            self.backgroundSession?.invalidateAndCancel()
            self.session = URLSession(configuration: self.makeDefaultConfiguration(), delegate: self, delegateQueue: .main)
            self.backgroundSession = URLSession(configuration: self.makeBackgroundConfiguration(), delegate: self, delegateQueue: .main)
        }

        if Thread.isMainThread {
            rebuild()
        } else {
            DispatchQueue.main.async(execute: rebuild)
        }
    }

    private func selectedTransferExecutionMode() -> TransferExecutionMode {
        guard useBackgroundDownloader else { return .foregroundStreaming }
        return DriveTestRecorder.isReadyForRouteRecording ? .routeAwareStreaming : .backgroundDownload
    }

    private func maintainCurrentTaskPipeline() {
        if usesBackgroundDownloadSessionForCurrentRun {
            maintainBackgroundTaskPipeline()
        } else {
            maintainForegroundTaskPipeline()
        }
    }

    private func loadDefaults() {
        let defaults = UserDefaults.standard

        if let settings = loadPersistedSettings() {
            batteryProtectionEnabled = settings.batteryProtectionEnabled
            parallelDownloads = settings.parallelDownloads
            useRangeRequests = settings.useRangeRequests ?? false
            networkSlicingService = NetworkSlicingService(rawValue: settings.networkSlicingServiceRawValue ?? "") ?? .responsiveData
            multipathService = MultipathOption(rawValue: settings.multipathServiceRawValue) ?? .handover
            allowsConstrained = settings.allowsConstrained
            allowsExpensive = settings.allowsExpensive
            useBackgroundDownloader = settings.useBackgroundDownloader
            return
        }

        if defaults.object(forKey: DefaultsKey.batteryProtectionEnabled) != nil {
            batteryProtectionEnabled = defaults.bool(forKey: DefaultsKey.batteryProtectionEnabled)
        } else {
            defaults.set(true, forKey: DefaultsKey.batteryProtectionEnabled)
        }

        if defaults.object(forKey: DefaultsKey.parallelDownloads) != nil {
            parallelDownloads = defaults.integer(forKey: DefaultsKey.parallelDownloads)
        } else {
            defaults.set(4, forKey: DefaultsKey.parallelDownloads)
        }

        if defaults.object(forKey: DefaultsKey.useRangeRequests) != nil {
            useRangeRequests = defaults.bool(forKey: DefaultsKey.useRangeRequests)
        } else {
            defaults.set(false, forKey: DefaultsKey.useRangeRequests)
        }

        if let rawValue = defaults.string(forKey: DefaultsKey.networkSlicingService),
           let service = NetworkSlicingService(rawValue: rawValue) {
            networkSlicingService = service
        } else {
            defaults.set(NetworkSlicingService.responsiveData.rawValue, forKey: DefaultsKey.networkSlicingService)
        }

        if let raw = defaults.string(forKey: DefaultsKey.multipathService),
           let option = MultipathOption(rawValue: raw) {
            multipathService = option
        } else if defaults.object(forKey: DefaultsKey.legacyMultipathHandover) != nil {
            multipathService = defaults.bool(forKey: DefaultsKey.legacyMultipathHandover) ? .handover : .none
            defaults.set(multipathService.rawValue, forKey: DefaultsKey.multipathService)
        } else {
            defaults.set(MultipathOption.handover.rawValue, forKey: DefaultsKey.multipathService)
        }

        if defaults.object(forKey: DefaultsKey.allowsConstrained) != nil {
            allowsConstrained = defaults.bool(forKey: DefaultsKey.allowsConstrained)
        } else {
            defaults.set(true, forKey: DefaultsKey.allowsConstrained)
        }

        if defaults.object(forKey: DefaultsKey.allowsExpensive) != nil {
            allowsExpensive = defaults.bool(forKey: DefaultsKey.allowsExpensive)
        } else {
            defaults.set(false, forKey: DefaultsKey.allowsExpensive)
        }

        if defaults.object(forKey: DefaultsKey.useBackgroundDownloader) != nil {
            useBackgroundDownloader = defaults.bool(forKey: DefaultsKey.useBackgroundDownloader)
        } else {
            defaults.set(false, forKey: DefaultsKey.useBackgroundDownloader)
        }
    }

    private func makeDefaultConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        applyNetworkingSettings(to: configuration)
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.httpMaximumConnectionsPerHost = desiredConnectionCountPerHost
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    private func makeBackgroundConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.background(withIdentifier: "com.globex.flamethrower.bg")
        applyNetworkingSettings(to: configuration)
        configuration.sessionSendsLaunchEvents = true
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 604800
        configuration.httpMaximumConnectionsPerHost = desiredConnectionCountPerHost
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    private func ensureBackgroundSession() -> URLSession {
        if let existing = backgroundSession {
            return existing
        }

        let newSession = URLSession(configuration: makeBackgroundConfiguration(), delegate: self, delegateQueue: .main)
        backgroundSession = newSession
        return newSession
    }

    private func refreshBackgroundTransferBudgetCache() {
        let budget: Int64

        if let availableCapacity = availableBackgroundTransferCapacity() {
            // Keep at least 10 GB available for transfer chunks on devices that can
            // support it, while still scaling higher on roomy devices.
            let minimumBudget = min(
                minimumBackgroundTransferStorageBudget,
                max(availableCapacity, minimumBackgroundDownloadByteCap)
            )
            let storageAwareBudget = max(minimumBudget, availableCapacity / 4)
            budget = min(desiredBackgroundTransferStorageBudget, storageAwareBudget)
        } else {
            budget = fallbackBackgroundTransferStorageBudget
        }

        cachedBackgroundTransferStorageBudget = budget
        recomputeBackgroundDownloadByteCap()
    }

    private func recomputeBackgroundDownloadByteCap() {
        let derivedCap = cachedBackgroundTransferStorageBudget / Int64(max(effectiveParallelGoal, 1))
        cachedBackgroundDownloadByteCap = min(
            max(derivedCap, minimumBackgroundDownloadByteCap),
            maximumBackgroundDownloadByteCap
        )
    }

    private func nextBackgroundDownloadByteCap() -> Int64 {
        let multiplier = backgroundRecycleCapMultipliers[
            nextBackgroundRecycleCapIndex % backgroundRecycleCapMultipliers.count
        ]
        nextBackgroundRecycleCapIndex += 1

        let adjustedCap = Int64((Double(backgroundDownloadByteCap) * multiplier).rounded(.toNearestOrAwayFromZero))
        return min(
            max(adjustedCap, minimumBackgroundDownloadByteCap),
            maximumBackgroundDownloadByteCap
        )
    }

    private func availableBackgroundTransferCapacity() -> Int64? {
        let candidateURLs = [
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
            URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        ].compactMap { $0 }

        for candidateURL in candidateURLs {
            if let values = try? candidateURL.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey,
            ]) {
                if let importantCapacity = values.volumeAvailableCapacityForImportantUsage {
                    return importantCapacity
                }

                if let availableCapacity = values.volumeAvailableCapacity {
                    return Int64(availableCapacity)
                }
            }
        }

        return nil
    }

    private func applyNetworkingSettings(to configuration: URLSessionConfiguration) {
        configuration.networkServiceType = networkSlicingService.networkServiceType
        #if os(iOS)
        configuration.multipathServiceType = sessionMultipathType(for: multipathService)
        #endif
        configuration.allowsConstrainedNetworkAccess = allowsConstrained
        configuration.allowsExpensiveNetworkAccess = allowsExpensive
        configuration.waitsForConnectivity = true
        configuration.isDiscretionary = false
    }

    private func beginMeasurement(url: URL, durationMinutes: Int) {
        let routeRecordingEnabled = DriveTestRecorder.isReadyForRouteRecording
        activeMeasurement = ActiveMeasurement(
            sourceURL: url.absoluteString,
            configuredDurationMinutes: durationMinutes,
            profileName: activeProfileName,
            networkSlice: networkSlicingService.displayName,
            multipathMode: multipathService.displayName,
            parallelDownloads: effectiveParallelGoal,
            backgroundDownloaderEnabled: useBackgroundDownloader,
            routeRecordingEnabled: routeRecordingEnabled
        )
        if routeRecordingEnabled {
            driveTestRecorder.startIfEnabled()
        }
        networkQualityMonitor.start(url: url)
    }

    private func finishMeasurementIfNeeded(reason: MeasurementCompletionReason) {
        guard let activeMeasurement else { return }

        recordMeasurementSampleIfNeeded(force: true)
        activeMeasurement.quality = networkQualityMonitor.summary
        if let inspection = endpointInspector.latestInspection,
           inspection.originalURL == targetURL?.absoluteString {
            activeMeasurement.endpointInspection = inspection
        }
        measurementStore.save(
            activeMeasurement.completed(
                at: Date(),
                totalTransferredBytes: totalBytesReceived,
                completionReason: reason
            )
        )
        self.activeMeasurement = nil
        activeProfileName = nil
        if activeMeasurement.routeRecordingEnabled {
            driveTestRecorder.stop()
        }
        networkQualityMonitor.stop()
    }

    private func recordMeasurementSampleIfNeeded(force: Bool = false) {
        guard let activeMeasurement else { return }

        let now = Date()
        if !force,
           let lastMeasurementSampleDate,
           now.timeIntervalSince(lastMeasurementSampleDate) < 1 {
            return
        }

        currentQuality = networkQualityMonitor.summary
        activeMeasurement.quality = currentQuality
        if let inspection = endpointInspector.latestInspection,
           inspection.originalURL == targetURL?.absoluteString {
            activeMeasurement.endpointInspection = inspection
        }
        activeMeasurement.appendSample(
            timestamp: now,
            throughputBps: latestThroughputSnapshot.downloadBps,
            totalBytes: totalBytesReceived,
            observedInterface: networkPathObserver.interfaceName,
            location: activeMeasurement.routeRecordingEnabled
                ? driveTestRecorder.locationForMeasurement(at: now)
                : nil
        )
        peakDownloadBps = activeMeasurement.peakThroughputBps
        lastMeasurementSampleDate = now
    }

    private func milliseconds(from start: Date?, to end: Date?) -> Double? {
        guard let start, let end else { return nil }
        return max(0, end.timeIntervalSince(start) * 1_000)
    }

    #if os(iOS)
    private func sessionMultipathType(for option: MultipathOption) -> URLSessionConfiguration.MultipathServiceType {
        switch option {
        case .none:
            return .none
        case .handover:
            return .handover
        case .interactive:
            return .interactive
        case .aggregate:
            return .aggregate
        }
    }
    #endif

    private func recordReceived(bytes: Int64) {
        guard bytes > 0 else { return }
        totalBytesReceived += bytes
    }

    private func recordBackgroundProgress(
        bytes: Int64,
        taskIdentifier: Int,
        at instant: ContinuousClock.Instant
    ) {
        guard bytes > 0 else { return }

        totalBytesReceived += bytes

        guard isForegroundMetricsActive else {
            meteredReceivedBytes = Double(totalBytesReceived)
            backgroundMeteredByteSpans.removeAll(keepingCapacity: true)
            backgroundTaskLastProgressInstants[taskIdentifier] = instant
            latestThroughputSnapshot = throughputEstimator.appendSample(
                at: instant,
                cumulativeReceivedBytes: totalBytesReceived
            )
            recordMeasurementSampleIfNeeded()
            return
        }

        guard let previousInstant = backgroundTaskLastProgressInstants[taskIdentifier],
              previousInstant < instant else {
            meteredReceivedBytes += Double(bytes)
            backgroundTaskLastProgressInstants[taskIdentifier] = instant
            return
        }

        backgroundMeteredByteSpans.append(
            MeteredByteSpan(
                start: previousInstant,
                end: instant,
                totalBytes: Double(bytes),
                deliveredBytes: 0
            )
        )
        backgroundTaskLastProgressInstants[taskIdentifier] = instant
    }

    private func meteredCumulativeReceivedBytes(at instant: ContinuousClock.Instant) -> Int64 {
        guard usesBackgroundDownloadSessionForCurrentRun else { return totalBytesReceived }

        integrateBackgroundMetering(upTo: instant)
        let clampedBytes = min(Double(totalBytesReceived), max(0, meteredReceivedBytes))
        return Int64(clampedBytes.rounded(.down))
    }

    private func integrateBackgroundMetering(upTo instant: ContinuousClock.Instant) {
        guard !backgroundMeteredByteSpans.isEmpty else { return }

        var retainedSpans: [MeteredByteSpan] = []
        retainedSpans.reserveCapacity(backgroundMeteredByteSpans.count)

        for var span in backgroundMeteredByteSpans {
            let totalSeconds = max(durationToSeconds(span.start.duration(to: span.end)), 0.001)
            let elapsedSeconds = max(0, durationToSeconds(span.start.duration(to: instant)))
            let progress = min(1, elapsedSeconds / totalSeconds)
            let targetDeliveredBytes = span.totalBytes * progress
            let newlyDeliveredBytes = max(0, targetDeliveredBytes - span.deliveredBytes)

            if newlyDeliveredBytes > 0 {
                meteredReceivedBytes += newlyDeliveredBytes
                span.deliveredBytes = targetDeliveredBytes
            }

            if progress < 1 || span.deliveredBytes + 1 < span.totalBytes {
                retainedSpans.append(span)
            }
        }

        backgroundMeteredByteSpans = retainedSpans
    }

    private func hasRunExpired(at instant: ContinuousClock.Instant) -> Bool {
        guard isRunning else { return true }

        if let scheduledEndDate {
            return Date() >= scheduledEndDate
        }

        guard let runStartInstant else { return true }
        return durationToSeconds(runStartInstant.duration(to: instant)) >= runDurationSeconds
    }

    private func remainingTimeText(at instant: ContinuousClock.Instant) -> String {
        guard isRunning else { return "00:00" }

        if let scheduledEndDate {
            let remainingSeconds = max(0, Int(scheduledEndDate.timeIntervalSinceNow.rounded(.down)))
            let minutes = remainingSeconds / 60
            let seconds = remainingSeconds % 60
            return String(format: "%02d:%02d", minutes, seconds)
        }

        guard let runStartInstant else { return "00:00" }

        let elapsedSeconds = durationToSeconds(runStartInstant.duration(to: instant))
        let remainingSeconds = max(0, Int((runDurationSeconds - elapsedSeconds).rounded(.down)))
        let minutes = remainingSeconds / 60
        let seconds = remainingSeconds % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    private func durationToSeconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + (Double(components.attoseconds) / 1_000_000_000_000_000_000)
    }

    private func clampedDurationMinutes(_ durationMinutes: Int) -> Int {
        min(ShortcutCommandStore.maximumDurationMinutes, max(1, durationMinutes))
    }

    private func publishStatusSnapshot() {
        let snapshot = throughputDisplaySnapshot()

        ShortcutCommandStore.saveStatusSnapshot(
            ShortcutStatusSnapshot(
                isRunning: snapshot.isRunning,
                currentURLString: targetURL?.absoluteString,
                currentDownloadBps: snapshot.smoothedDownloadBps,
                peakDownloadBps: snapshot.peakDownloadBps,
                totalTransferredBytes: snapshot.totalTransferredBytes,
                timeRemainingText: snapshot.timeRemainingText,
                batteryProtectionEnabled: batteryProtectionEnabled,
                parallelDownloads: parallelDownloads,
                networkSlicingServiceRawValue: networkSlicingService.rawValue,
                multipathServiceRawValue: multipathService.rawValue,
                allowsConstrained: allowsConstrained,
                allowsExpensive: allowsExpensive,
                useBackgroundDownloader: useBackgroundDownloader
            )
        )
    }

    private func persistSettings() {
        let defaults = UserDefaults.standard
        defaults.set(batteryProtectionEnabled, forKey: DefaultsKey.batteryProtectionEnabled)
        defaults.set(parallelDownloads, forKey: DefaultsKey.parallelDownloads)
        defaults.set(useRangeRequests, forKey: DefaultsKey.useRangeRequests)
        defaults.set(networkSlicingService.rawValue, forKey: DefaultsKey.networkSlicingService)
        defaults.set(multipathService.rawValue, forKey: DefaultsKey.multipathService)
        defaults.set(allowsConstrained, forKey: DefaultsKey.allowsConstrained)
        defaults.set(allowsExpensive, forKey: DefaultsKey.allowsExpensive)
        defaults.set(useBackgroundDownloader, forKey: DefaultsKey.useBackgroundDownloader)

        let settings = PersistedSettings(
            batteryProtectionEnabled: batteryProtectionEnabled,
            parallelDownloads: parallelDownloads,
            useRangeRequests: useRangeRequests,
            networkSlicingServiceRawValue: networkSlicingService.rawValue,
            multipathServiceRawValue: multipathService.rawValue,
            allowsConstrained: allowsConstrained,
            allowsExpensive: allowsExpensive,
            useBackgroundDownloader: useBackgroundDownloader
        )

        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: DefaultsKey.persistedSettingsSnapshot)
        }

        defaults.synchronize()
    }

    private func loadPersistedSettings() -> PersistedSettings? {
        guard let data = UserDefaults.standard.data(forKey: DefaultsKey.persistedSettingsSnapshot) else {
            return nil
        }

        return try? JSONDecoder().decode(PersistedSettings.self, from: data)
    }

    private var hasPersistedBackgroundRun: Bool {
        UserDefaults.standard.data(forKey: DefaultsKey.persistedBackgroundRun) != nil
    }

    private func persistBackgroundRunIfNeeded() {
        guard useBackgroundDownloader,
              isRunning,
              let targetURL,
              let scheduledEndDate else {
            clearPersistedBackgroundRun()
            return
        }

        let persistedRun = PersistedBackgroundRun(
            urlString: targetURL.absoluteString,
            scheduledEndDate: scheduledEndDate
        )

        guard let encoded = try? JSONEncoder().encode(persistedRun) else { return }
        UserDefaults.standard.set(encoded, forKey: DefaultsKey.persistedBackgroundRun)
    }

    private func loadPersistedBackgroundRun() -> PersistedBackgroundRun? {
        guard let data = UserDefaults.standard.data(forKey: DefaultsKey.persistedBackgroundRun) else {
            return nil
        }

        return try? JSONDecoder().decode(PersistedBackgroundRun.self, from: data)
    }

    private func clearPersistedBackgroundRun() {
        UserDefaults.standard.removeObject(forKey: DefaultsKey.persistedBackgroundRun)
    }
}
