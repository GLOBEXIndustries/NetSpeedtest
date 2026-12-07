import Combine
import Foundation
#if canImport(UIKit)
import BackgroundTasks
import UIKit
#endif

final class FlamethrowerManager: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate, ObservableObject {
    static let shared = FlamethrowerManager()
    private static let backgroundSessionIdentifier = "com.globex.flamethrower.bg"
    private static let tcpBackgroundSessionIdentifier = "\(backgroundSessionIdentifier).tcp"
    // Set to false to hide and disable every HTTP PUT upload entry point.
    static let uploadTestsEnabled = false

    enum TestDirection: String, CaseIterable, Identifiable {
        case download = "Download"
        case upload = "HTTP PUT Upload"
        var id: Self { self }
    }

    private enum TransferExecutionMode {
        case foregroundStreaming
        case routeAwareStreaming
        case backgroundDownload
    }

    enum MultipathOption: String, CaseIterable, Identifiable {
        case none
        case handover
        case interactive

        var id: Self { self }

        // Older settings and shortcuts may still store the removed experimental mode.
        init?(rawValue: String) {
            switch rawValue {
            case "none": self = .none
            case "handover", "aggregate": self = .handover
            case "interactive": self = .interactive
            default: return nil
            }
        }

        var displayName: String {
            switch self {
            case .none:
                return "None"
            case .handover:
                return "Handover"
            case .interactive:
                return "Interactive"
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
        static let preferHTTP3 = "preferHTTP3"
        static let disableQUIC = "disableQUIC"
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
        var runID: UUID? = nil
        var usesBackgroundSession: Bool? = nil
        var prefersHTTP3: Bool? = nil
        var disablesQUIC: Bool? = nil
        var settings: PersistedSettings? = nil
        var serverRetryNotBefore: Date? = nil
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

        var networkSlice: NetworkSlicingService {
            networkSlicingServiceRawValue.flatMap(NetworkSlicingService.init(rawValue:)) ?? .responsiveData
        }

        var multipath: MultipathOption {
            MultipathOption(rawValue: multipathServiceRawValue) ?? .handover
        }
    }

    private struct RunCheckpoint: Codable {
        let runID: UUID
        let measurement: MeasurementSession
        let backgroundTaskBytes: [Int: Int64]
    }

    private struct ForegroundTransfer {
        let task: URLSessionTask
        var lastProgressAt: ContinuousClock.Instant
        var receivedPayload = false
    }

    private struct BackgroundRefill {
        let id = UUID()
        let session: ObjectIdentifier
        var completions: [(Bool) -> Void] = []
    }

    private enum HTTPFailure {
        case retry(String, after: TimeInterval)
        case emptyDownload
        case terminal(String)
    }

    private var isLoadingSettings = true
    private var runParallelGoal = 4
    private var runSettings: PersistedSettings?
    private var runPrefersHTTP3 = false
    private var runDisablesQUIC = false
    private var backgroundRefill: BackgroundRefill?
    private let checkpointQueue = DispatchQueue(label: "com.globex.netspeedtest.checkpoint", qos: .utility)
    private var lastCheckpointAt: ContinuousClock.Instant?
    private var periodicCheckpointInFlight: UUID?
    private var checkpointResultID: UUID?
    private var inspectedLaunchCheckpoint = false
    private var checkpointURL: URL {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("NetSpeedtest", isDirectory: true)
        return directory.appendingPathComponent("active-run.json")
    }

    @Published var batteryProtectionEnabled: Bool = true {
        didSet {
            guard !isLoadingSettings else { return }
            persistSettings()
            publishStatusSnapshot()
        }
    }

    @Published var parallelDownloads: Int = 4 {
        didSet {
            guard !isLoadingSettings else { return }
            let clamped = max(1, min(24, parallelDownloads))
            if clamped != parallelDownloads {
                parallelDownloads = clamped
                return
            }

            persistSettings()
            // Configuration changes are saved for the next test. Never change
            // the fixed stream count of an already measured run.
            recomputeBackgroundDownloadByteCap()
            rebuildSessionsIfIdle()

            publishStatusSnapshot()
        }
    }

    @Published var useRangeRequests: Bool = false {
        didSet {
            guard !isLoadingSettings else { return }
            persistSettings()
            publishStatusSnapshot()
        }
    }

    @Published var preferHTTP3 = false {
        didSet {
            guard !isLoadingSettings else { return }
            UserDefaults.standard.set(preferHTTP3, forKey: DefaultsKey.preferHTTP3)
        }
    }

    @Published var disableQUIC = false {
        didSet {
            guard !isLoadingSettings else { return }
            UserDefaults.standard.set(disableQUIC, forKey: DefaultsKey.disableQUIC)
            rebuildSessionsIfIdle()
        }
    }

    @Published private(set) var networkSlicingService: NetworkSlicingService = .responsiveData {
        didSet {
            guard !isLoadingSettings else { return }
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
            guard !isLoadingSettings else { return }
            persistSettings()
            rebuildSessionsIfIdle()
            publishStatusSnapshot()
        }
    }

    @Published var allowsConstrained: Bool = true {
        didSet {
            guard !isLoadingSettings else { return }
            persistSettings()
            rebuildSessionsIfIdle()
            publishStatusSnapshot()
        }
    }

    @Published var allowsExpensive: Bool = false {
        didSet {
            guard !isLoadingSettings else { return }
            persistSettings()
            rebuildSessionsIfIdle()
            publishStatusSnapshot()
        }
    }

    @Published var useBackgroundDownloader: Bool = false {
        didSet {
            guard !isLoadingSettings else { return }
            persistSettings()
            publishStatusSnapshot()
        }
    }

    @Published private(set) var isRunning = false
    @Published var testDirection: TestDirection = .download
    @Published private(set) var uploadErrorMessage: String?
    @Published private(set) var isStarting = false
    @Published private(set) var isFinishing = false
    @Published private(set) var peakDownloadBps = 0.0
    @Published private(set) var currentQuality = NetworkQualitySummary.empty

    private var backgroundWakeCompletions: [ObjectIdentifier: [() -> Void]] = [:]
    lazy var measurementStore: MeasurementSessionStore = {
        let store = MeasurementSessionStore.shared
        observeSettledResults(in: store)
        return store
    }() {
        didSet { observeSettledResults(in: measurementStore) }
    }
    lazy var driveTestRecorder = DriveTestRecorder.shared
    lazy var networkPathObserver = NetworkPathObserver.shared
    let endpointInspector = EndpointInspector()
    let preflightInspector = EndpointInspector()
    private let networkQualityMonitor = NetworkQualityMonitor()

    private let clock = ContinuousClock()
    private let throughputEstimator = ThroughputEstimator()
    private let uploadMeter = UploadThroughputMeter()
    private var rateOriginDate = Date()
    private var uploadPayloads: [Int: URL] = [:]

    private var session: URLSession!
    private var backgroundSession: URLSession?
    private var targetURL: URL?
    var activeTestURL: URL? { isRunning ? targetURL : nil }

    private var totalBytesReceived: Int64 = 0
    private var activeTestDirection: TestDirection = .download
    private var uploadTaskIdentifiers: Set<Int> = []
    private var uploadPayloadURL: URL?
    private var runStartInstant: ContinuousClock.Instant?
    private var runDurationSeconds: Double = 0
    private var scheduledEndDate: Date?
    private var currentRunID: UUID {
        didSet { currentRunIDString = currentRunID.uuidString }
    }
    private var currentRunIDString: String
    private var latestThroughputSnapshot = ThroughputEstimator.Snapshot.zero
    private var isForegroundMetricsActive = false
    private var transferExecutionMode: TransferExecutionMode = .foregroundStreaming
    private var activeMeasurement: ActiveMeasurement?
    private var activeProfileName: String?
    private var measurementSampleCadence = MeasurementSampleCadence()

    private var runStateTimer: Timer?
    private var lastRunStateTickAt: ContinuousClock.Instant?
    private var throughputSamplingTimer: Timer?
    private var connectivityObservation: AnyCancellable?
    private var connectivityWasUnavailable = false
    private var interruptedTaskIdentifiers: Set<Int> = []
    private var networkRetryAt: ContinuousClock.Instant?
    private var serverRetryAt: ContinuousClock.Instant?
    private var consecutiveEmptyDownloads = 0
    private var lastBackgroundRefillAt: ContinuousClock.Instant?
    private let maximumParallelDownloads = 24
    private let smallFileParallelDownloadThreshold: Int64 = 512 * 1_024 * 1_024
    private let desiredBackgroundTransferStorageBudget: Int64 = 30 * 1_024 * 1_024 * 1_024
    private let fallbackBackgroundTransferStorageBudget: Int64 = 10 * 1_024 * 1_024 * 1_024
    private let minimumBackgroundDownloadByteCap: Int64 = 1 * 1_024 * 1_024
    private let maximumBackgroundDownloadByteCap: Int64 = 2 * 1_024 * 1_024 * 1_024
    private let backgroundRecycleCapMultipliers: [Double] = [0.78, 0.86, 0.94, 1.06, 1.14, 1.22]
    private var cachedBackgroundTransferStorageBudget: Int64 = 10 * 1_024 * 1_024 * 1_024
    private var cachedBackgroundDownloadByteCap: Int64 = 256 * 1_024 * 1_024 * 1_024
    private var foregroundTransfers: [Int: ForegroundTransfer] = [:]
    private var runEndpointInspection: EndpointInspection?
    private var pendingStartID: UUID?
    private var retiringTaskIdentifiers: Set<Int> = []
    private var backgroundTaskByteCaps: [Int: Int64] = [:]
    private var backgroundTaskLastProgressInstants: [Int: ContinuousClock.Instant] = [:]
    private var backgroundTimeline = TransferRateTimeline()
    private var backgroundTaskReceivedBytes: [Int: Int64] = [:]
    private var nextBackgroundRecycleCapIndex = 0
    #if os(iOS)
    private var backgroundAssertionID: UIBackgroundTaskIdentifier = .invalid
    private let liveActivityController = SpeedTestLiveActivityController()
    #endif

    private var effectiveParallelGoal: Int {
        max(1, min(isRunning ? runParallelGoal : parallelDownloads, maximumParallelDownloads))
    }

    private var effectiveSettings: PersistedSettings {
        runSettings ?? preferredSettings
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

    private var effectiveDisableQUIC: Bool {
        isRunning ? runDisablesQUIC : disableQUIC
    }

    private var backgroundDisablesQUIC: Bool {
        if isRunning { return runDisablesQUIC }
        if let persistedRun = loadPersistedBackgroundRun() { return persistedRun.disablesQUIC == true }
        return disableQUIC
    }

    override init() {
        let initialRunID = UUID()
        currentRunID = initialRunID
        currentRunIDString = initialRunID.uuidString
        super.init()
        loadDefaults()
        parallelDownloads = max(1, min(24, parallelDownloads))
        isLoadingSettings = false
        session = URLSession(configuration: makeDefaultConfiguration(), delegate: self, delegateQueue: .main)
        backgroundSession = URLSession(configuration: makeBackgroundConfiguration(), delegate: self, delegateQueue: .main)
        refreshBackgroundTransferBudgetCache()
        if !hasPersistedBackgroundRun { publishStatusSnapshot() }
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
        guard canStartTest() else { return }
        let duration = clampedDurationMinutes(durationMinutes)
        if Self.uploadTestsEnabled && testDirection == .upload {
            beginUploadRun(url: url, durationMinutes: duration)
            return
        }
        uploadErrorMessage = nil
        beginRunAfterEndpointInspection(url: url, durationMinutes: duration)
    }

    private func canStartTest() -> Bool {
        recoverLaunchCheckpointIfNeeded()
        guard !isRunning, !isStarting, !isFinishing else { return false }
        guard measurementStore.saveError == nil else {
            uploadErrorMessage = "Retry saving the previous result before starting another test."
            return false
        }
        return true
    }

    func recoverLaunchCheckpointIfNeeded() {
        guard !inspectedLaunchCheckpoint, !isRunning, !isFinishing else { return }
        inspectedLaunchCheckpoint = true
        #if os(iOS)
        restorePersistedBackgroundRunIfNeeded()
        #else
        restorePersistedBackgroundRunIfNeeded(allowBackgroundResume: false)
        #endif
    }

    private func beginUploadRun(url: URL, durationMinutes: Int) {
        guard Self.uploadTestsEnabled, !isRunning, pendingStartID == nil else { return }
        do {
            let payloadURL = try prepareUploadPayload()
            uploadErrorMessage = nil
            activeTestDirection = .upload
            uploadPayloadURL = payloadURL
            activeProfileName = "HTTP PUT Upload"
            beginRun(url: url, durationMinutes: durationMinutes)
            maintainForegroundTaskPipeline()
        } catch {
            uploadErrorMessage = "Could not prepare upload data: \(error.localizedDescription)"
        }
    }

    private func prepareUploadPayload() throws -> URL {
        for size in [1, 4, 16].map({ $0 * 1_024 * 1_024 }) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("netspeedtest-put-v2-\(size).bin")
            if (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) != size {
                var block = Data(count: 1_024 * 1_024)
                block.withUnsafeMutableBytes { bytes in arc4random_buf(bytes.baseAddress!, bytes.count) }
                var payload = Data()
                for _ in 0..<(size / block.count) { payload.append(block) }
                try payload.write(to: url, options: .atomic)
            }
            uploadPayloads[size] = url
        }
        return uploadPayloads[1_024 * 1_024]!
    }

    private var nextUploadPayloadSize: Int {
        let perStreamBps = latestThroughputSnapshot.downloadBps / Double(effectiveParallelGoal)
        if perStreamBps > 64_000_000 { return 16 * 1_024 * 1_024 }
        if perStreamBps > 16_000_000 { return 4 * 1_024 * 1_024 }
        return 1_024 * 1_024
    }

    func igniteBackground(url: URL, durationMinutes: Int) {
        guard canStartTest() else { return }
        let duration = clampedDurationMinutes(durationMinutes)
        beginRunAfterEndpointInspection(url: url, durationMinutes: duration)
    }

    func extinguish(reason: MeasurementCompletionReason = .stoppedEarly) {
        guard isRunning || isStarting else { return }
        let endingRunID = currentRunID
        let endInstant = clock.now
        #if os(iOS)
        let endingStartedAt = activeMeasurement?.startedAt
        #endif
        finishMeasurementIfNeeded(reason: reason, at: endInstant)
        #if os(iOS)
        if let endingStartedAt {
            let elapsed = measurementDate(at: endInstant).timeIntervalSince(endingStartedAt)
            let endedAt = Date()
            liveActivityController.finish(
                runID: endingRunID,
                state: .init(
                    throughputBps: elapsed > 0 ? Double(totalBytesReceived) * 8 / elapsed : 0,
                    peakBps: peakDownloadBps,
                    transferredBytes: totalBytesReceived,
                    phase: reason == .transferFailed ? .failed : (reason == .completed ? .completed : .stopped),
                    updatedAt: endedAt,
                    endedAt: endedAt
                ),
                immediately: reason == .replacedByNewTest
            )
        }
        #endif
        isRunning = false
        isStarting = false
        finishBackgroundRefill(success: false)
        lastBackgroundRefillAt = nil
        connectivityObservation = nil
        connectivityWasUnavailable = false
        interruptedTaskIdentifiers.removeAll()
        networkRetryAt = nil
        serverRetryAt = nil
        consecutiveEmptyDownloads = 0
        currentRunID = UUID()
        targetURL = nil
        runStartInstant = nil
        runDurationSeconds = 0
        scheduledEndDate = nil
        transferExecutionMode = .foregroundStreaming
        runSettings = nil
        lastCheckpointAt = nil
        periodicCheckpointInFlight = nil
        foregroundTransfers.removeAll()
        uploadTaskIdentifiers.removeAll()
        uploadPayloadURL = nil
        activeTestDirection = .download
        runEndpointInspection = nil
        activeProfileName = nil
        pendingStartID = nil
        retiringTaskIdentifiers.removeAll()
        backgroundTaskByteCaps.removeAll()
        backgroundTaskLastProgressInstants.removeAll()
        backgroundTimeline = TransferRateTimeline()
        backgroundTaskReceivedBytes.removeAll()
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

        cancelTasks(for: endingRunID)
        rebuildSessionsIfIdle()

        publishStatusSnapshot()
        clearPersistedBackgroundRun()
        #if os(iOS)
        cancelBackgroundRefreshTask()
        cancelBackgroundProcessingTask()
        endBackgroundAssertionIfNeeded()
        #endif
    }

    func reconnectBackgroundSessionIfNeeded(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == Self.backgroundSessionIdentifier || identifier == Self.tcpBackgroundSessionIdentifier else {
            completionHandler()
            return
        }

        let disablesQUIC = identifier == Self.tcpBackgroundSessionIdentifier
        guard disablesQUIC == backgroundDisablesQUIC else {
            let staleSession = URLSession(configuration: makeBackgroundConfiguration(disablesQUIC: disablesQUIC),
                                          delegate: self, delegateQueue: .main)
            backgroundWakeCompletions[ObjectIdentifier(staleSession), default: []].append(completionHandler)
            staleSession.invalidateAndCancel()
            return
        }

        let session = ensureBackgroundSession()
        backgroundWakeCompletions[ObjectIdentifier(session), default: []].append(completionHandler)
        restorePersistedBackgroundRunIfNeeded()
    }

    private func cancelTasks(for runID: UUID?, includeUnowned: Bool = false) {
        let description = runID?.uuidString
        for activeSession in [session, backgroundSession].compactMap({ $0 }) {
            activeSession.getAllTasks { [weak self] tasks in
                DispatchQueue.main.async {
                    let protectedRun = self?.isRunning == true ? self?.currentRunIDString : nil
                    for task in tasks where (description != nil && task.taskDescription == description) ||
                        (includeUnowned && (protectedRun == nil || task.taskDescription != protectedRun)) {
                        task.cancel()
                    }
                }
            }
        }
    }

    private func isCurrentTask(_ task: URLSessionTask, in session: URLSession) -> Bool {
        guard isRunning, task.taskDescription == currentRunIDString else { return false }
        if session == backgroundSession { return usesBackgroundDownloadSessionForCurrentRun }
        return session == self.session && foregroundTransfers[task.taskIdentifier] != nil
    }

    private func validateRunDeadline() -> Bool {
        guard isRunning else { return false }
        if hasRunExpired(at: clock.now) {
            finishExpiredRun()
            return false
        }
        return true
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
        handleBackgroundTask(task, rescheduleProcessing: false)
    }

    func handleBackgroundProcessingTask(_ task: BGProcessingTask) {
        handleBackgroundTask(task, rescheduleProcessing: true)
    }

    private func handleBackgroundTask(_ task: BGTask, rescheduleProcessing: Bool) {
        var didComplete = false
        let finish: (Bool) -> Void = { success in
            guard !didComplete else { return }
            didComplete = true
            task.expirationHandler = nil
            task.setTaskCompleted(success: success)
        }
        task.expirationHandler = { DispatchQueue.main.async { finish(false) } }

        restorePersistedBackgroundRunIfNeeded()
        scheduleBackgroundRefreshIfNeeded()
        if rescheduleProcessing { scheduleBackgroundProcessingIfNeeded() }
        maintainBackgroundTaskPipeline { [weak self] success in
            if let self { self.completeAfterTerminalCheckpoint { finish(success) } }
            else { finish(success) }
        }
    }

    func applicationDidEnterBackground() {
        if isRunning {
            updateThroughputSnapshot()
            refreshLiveActivity()
        }
        persistCheckpointIfNeeded(force: true)
        if isRunning, transferExecutionMode == .routeAwareStreaming {
            maintainForegroundTaskPipeline()
            return
        }
        guard isRunning, usesBackgroundDownloadSessionForCurrentRun else { return }
        persistBackgroundRunIfNeeded()
        scheduleBackgroundRefreshIfNeeded()
        scheduleBackgroundProcessingIfNeeded()
        beginBackgroundAssertion(named: "NetSpeedtestBridge")
        maintainBackgroundTaskPipeline { [weak self] _ in
            self?.endBackgroundAssertionIfNeeded()
        }
    }

    func applicationWillTerminate() {
        persistCheckpointIfNeeded(force: true)
        checkpointQueue.sync {}
        if activeTestDirection == .upload { return }
        persistBackgroundRunIfNeeded()
        scheduleBackgroundRefreshIfNeeded()
        scheduleBackgroundProcessingIfNeeded()
        endBackgroundAssertionIfNeeded()
    }
    #endif

    func restorePersistedBackgroundRunIfNeeded(allowBackgroundResume: Bool = true) {
        guard !isRunning, !isFinishing else { return }
        inspectedLaunchCheckpoint = true
        checkpointQueue.sync {}
        var checkpoint: RunCheckpoint?
        if FileManager.default.fileExists(atPath: checkpointURL.path) {
            do {
                checkpoint = try JSONDecoder().decode(RunCheckpoint.self, from: Data(contentsOf: checkpointURL))
            } catch {
                let backup = checkpointURL.deletingLastPathComponent().appendingPathComponent("active-run-unreadable-\(UUID()).json")
                do {
                    try FileManager.default.moveItem(at: checkpointURL, to: backup)
                    uploadErrorMessage = "The interrupted test checkpoint could not be read. Its file was preserved for recovery."
                } catch {
                    uploadErrorMessage = "The interrupted checkpoint could not be read or preserved: \(error.localizedDescription)"
                    return
                }
            }
        }
        if let checkpoint {
            let id = checkpoint.measurement.id
            checkpointResultID = id
            if measurementStore.hasPendingResult(id) { return }
            if measurementStore.hasDurableResult(id) {
                cancelTasks(for: checkpoint.runID)
                clearPersistedBackgroundRun()
                removeCheckpoint(for: id)
                return
            }
        }
        guard allowBackgroundResume, let persistedRun = loadPersistedBackgroundRun(),
              persistedRun.usesBackgroundSession != false,
              persistedRun.scheduledEndDate > Date(),
              let url = normalizedTestURL(from: persistedRun.urlString),
              let checkpoint, checkpoint.runID == persistedRun.runID else {
            let persisted = loadPersistedBackgroundRun()
            cancelTasks(for: persisted?.runID ?? checkpoint?.runID, includeUnowned: true)
            clearPersistedBackgroundRun()
            if let checkpoint {
                let recovered = ActiveMeasurement(restoring: checkpoint.measurement)
                recovered.appendFailure("The app was interrupted. This result contains the last saved checkpoint; unrecorded progress is excluded.")
                measurementStore.save(recovered.completed(at: checkpoint.measurement.endedAt,
                    totalTransferredBytes: checkpoint.measurement.totalTransferredBytes, completionReason: .interrupted))
            }
            publishStatusSnapshot()
            return
        }
        restoreBackgroundRun(url: url, scheduledEndDate: persistedRun.scheduledEndDate,
                             prefersHTTP3: persistedRun.prefersHTTP3 ?? preferHTTP3,
                             disablesQUIC: persistedRun.disablesQUIC == true,
                             settings: persistedRun.settings, checkpoint: checkpoint)
        if let retry = persistedRun.serverRetryNotBefore {
            let remaining = min(retry, persistedRun.scheduledEndDate).timeIntervalSinceNow
            if remaining > 0 { serverRetryAt = clock.now.advanced(by: .seconds(remaining)) }
        }
        maintainCurrentTaskPipeline()
    }

    private func persistCheckpointIfNeeded(force: Bool = false) {
        guard let activeMeasurement else { return }
        let instant = clock.now
        if !force {
            guard periodicCheckpointInFlight == nil else { return }
            let interval = checkpointInterval(sampleCount: activeMeasurement.samples.count)
            if let lastCheckpointAt, lastCheckpointAt.duration(to: instant) < interval { return }
            periodicCheckpointInFlight = currentRunID
        }
        lastCheckpointAt = instant
        let now = measurementDate(at: instant)
        activeMeasurement.routeLocationSummary = driveTestRecorder.locationSummary
        let checkpoint = RunCheckpoint(runID: currentRunID,
            measurement: activeMeasurement.completed(at: now, totalTransferredBytes: totalBytesReceived,
                                                      completionReason: .interrupted, checkpoint: true),
            backgroundTaskBytes: backgroundTaskReceivedBytes)
        checkpointResultID = checkpoint.measurement.id
        let url = checkpointURL
        checkpointQueue.async { [weak self] in
            let failure: String?
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(checkpoint).write(to: url, options: .atomic)
                failure = nil
            } catch {
                failure = error.localizedDescription
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentRunID == checkpoint.runID else { return }
                if !force { self.periodicCheckpointInFlight = nil }
                if let failure {
                    self.uploadErrorMessage = "Could not checkpoint this test: \(failure)"
                }
            }
        }
    }

    private func checkpointInterval(sampleCount: Int) -> Duration {
        .seconds(max(5, min(30, sampleCount / 2_880)))
    }

    private func observeSettledResults(in store: MeasurementSessionStore) {
        store.onResultSettled = { [weak self] id in self?.removeCheckpoint(for: id) }
    }

    private func removeCheckpoint(for resultID: UUID? = nil) {
        if let resultID, checkpointResultID != resultID { return }
        checkpointResultID = nil
        let url = checkpointURL
        checkpointQueue.async { try? FileManager.default.removeItem(at: url) }
    }

    #if os(iOS)
    private func beginBackgroundAssertion(named name: String) {
        guard backgroundAssertionID == .invalid else { return }

        backgroundAssertionID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            DispatchQueue.main.async { self?.endBackgroundAssertionIfNeeded() }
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
        if isRunning, activeTestDirection == .download, !usesBackgroundDownloadSessionForCurrentRun {
            invalidateStreamingThroughput(at: clock.now)
        }

        if isActive, isRunning {
            startThroughputSamplingTimer()
        } else {
            throughputSamplingTimer?.invalidate()
            throughputSamplingTimer = nil
        }

        publishStatusSnapshot()
    }

    func throughputDisplaySnapshot() -> ThroughputDisplaySnapshot {
        let instant = clock.now
        return ThroughputDisplaySnapshot(
            isRunning: isRunning,
            isWarmingUp: isRunning && latestThroughputSnapshot.isWarmingUp,
            smoothedDownloadBps: latestThroughputSnapshot.downloadBps,
            peakDownloadBps: peakDownloadBps,
            totalTransferredBytes: totalBytesReceived,
            timestamp: measurementDate(at: instant),
            timeRemainingText: remainingTimeText(at: instant),
            quality: currentQuality
        )
    }

    #if os(iOS)
    /// Called after restoration and whenever the app returns to the foreground.
    func reconcileLiveActivity() {
        if isRunning {
            updateThroughputSnapshot()
            refreshLiveActivity()
        } else {
            liveActivityController.dismissAll()
        }
    }

    func liveActivityPreferenceChanged() {
        if liveActivityController.isEnabled {
            refreshLiveActivity()
        } else {
            liveActivityController.dismissAll()
        }
    }

    private func refreshLiveActivity() {
        guard isRunning, let targetURL, let scheduledEndDate, let activeMeasurement else { return }
        liveActivityController.synchronize(
            attributes: .init(
                runID: currentRunID,
                direction: activeTestDirection == .upload ? "Upload" : "Download",
                serverName: targetURL.host ?? "Test server",
                startedAt: activeMeasurement.startedAt,
                expectedEndAt: scheduledEndDate
            ),
            state: .init(
                throughputBps: latestThroughputSnapshot.downloadBps,
                peakBps: peakDownloadBps,
                transferredBytes: totalBytesReceived,
                phase: latestThroughputSnapshot.isWarmingUp ? .preparing : .measuring,
                updatedAt: Date()
            )
        )
    }
    #endif

    func inspectEndpoint(_ url: URL) {
        endpointInspector.inspect(url, configuration: makeDefaultConfiguration(), preferHTTP3: !effectiveDisableQUIC) { [weak self] inspection in
            guard let self, self.activeTestURL?.absoluteString == inspection.originalURL else { return }
            self.activeMeasurement?.endpointInspection = inspection
        }
    }

    func apply(_ profile: TestProfile) {
        guard !isRunning, !isStarting, !isFinishing else { return }

        activeProfileName = profile.name
        parallelDownloads = profile.parallelDownloads
        useBackgroundDownloader = profile.useBackgroundDownloader
        batteryProtectionEnabled = profile.batteryProtectionEnabled
        multipathService = profile.multipathMode
        allowsConstrained = profile.allowsConstrained
        allowsExpensive = profile.allowsExpensive
        DriveTestRecorder.setRouteRecordingEnabled(profile.recordRoute)
    }

    func startManualConcurrencySweep(url: URL, durationMinutes: Int, streams: Int) {
        guard canStartTest() else { return }
        testDirection = .download
        let fixedStreamCount = max(1, min(maximumParallelDownloads, streams))
        activeProfileName = "Concurrency Sweep - \(fixedStreamCount) streams"
        parallelDownloads = fixedStreamCount
        uploadErrorMessage = nil
        beginRunAfterEndpointInspection(url: url, durationMinutes: clampedDurationMinutes(durationMinutes))
    }

    private func failTransfer(_ message: String) {
        uploadErrorMessage = message
        activeMeasurement?.appendFailure(message)
        extinguish(reason: .transferFailed)
    }

    private func finishExpiredRun() {
        if totalBytesReceived > 0 {
            extinguish(reason: .completed)
        } else {
            failTransfer("The test ended without transferring any data.")
        }
    }

    private func httpFailure(for response: URLResponse?) -> HTTPFailure? {
        let direction = activeTestDirection == .upload ? "PUT" : "Download"
        guard let http = response as? HTTPURLResponse else {
            return .terminal("\(direction) failed: HTTP response unavailable")
        }
        switch http.statusCode {
        case 408, 425, 429, 500, 502, 503, 504:
            let delay = Self.retryAfterDelay(http.value(forHTTPHeaderField: "Retry-After"))
            return .retry("\(direction) temporarily failed: HTTP \(http.statusCode)", after: delay)
        case 200...299:
            if activeTestDirection == .download {
                if http.statusCode == 204 || http.statusCode == 205 { return .emptyDownload }
                if let encoding = http.value(forHTTPHeaderField: "Content-Encoding"),
                   encoding.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "identity" {
                    return .terminal("The server returned an encoded download (\(encoding)). Decoded bytes cannot be used to measure network throughput.")
                }
            }
            return nil
        default:
            return .terminal("\(direction) failed: HTTP \(http.statusCode)")
        }
    }

    private static func retryAfterDelay(_ header: String?, now: Date = Date()) -> TimeInterval {
        guard let value = header?.trimmingCharacters(in: .whitespacesAndNewlines) else { return 1 }
        let maximum = Double(ShortcutCommandStore.maximumDurationMinutes) * 60
        if let seconds = UInt64(value) {
            return min(maximum, max(1, Double(seconds)))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let date = formatter.date(from: value) else { return 1 }
        return min(maximum, max(1, date.timeIntervalSince(now)))
    }

    private func handleHTTPFailure(_ failure: HTTPFailure) -> Bool {
        let delay: TimeInterval
        switch failure {
        case let .retry(message, after):
            activeMeasurement?.appendFailure(message)
            delay = after
        case .emptyDownload:
            consecutiveEmptyDownloads += 1
            let message = "The server returned an empty download."
            // Allow three attempts per available stream before giving up when
            // no peer has made progress.
            guard consecutiveEmptyDownloads < effectiveParallelGoal * 3 else {
                failTransfer(message)
                return false
            }
            activeMeasurement?.appendFailure(message)
            delay = 1
        case let .terminal(message):
            failTransfer(message)
            return false
        }
        // Honor the longest server delay across concurrent replies.
        let next = clock.now.advanced(by: .seconds(delay))
        if serverRetryAt.map({ $0 < next }) ?? true {
            serverRetryAt = next
            if usesBackgroundDownloadSessionForCurrentRun { persistBackgroundRunIfNeeded() }
        }
        return true
    }

    private func isRetryableTransportError(_ error: Error) -> Bool {
        switch (error as? URLError)?.code {
        case .cancelled, .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
             .dnsLookupFailed, .resourceUnavailable, .notConnectedToInternet, .internationalRoamingOff,
             .callIsActive, .dataNotAllowed:
            return true
        default:
            return false
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard isCurrentTask(dataTask, in: session), validateRunDeadline() else {
            completionHandler(.cancel)
            return
        }
        if let failure = httpFailure(for: response) {
            completionHandler(.cancel)
            if handleHTTPFailure(failure) {
                retireForegroundTransfer(dataTask.taskIdentifier)
            }
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard isCurrentTask(dataTask, in: session), validateRunDeadline(), activeTestDirection == .download,
              !data.isEmpty, httpFailure(for: dataTask.response) == nil else { return }
        foregroundTransfers[dataTask.taskIdentifier]?.lastProgressAt = clock.now
        foregroundTransfers[dataTask.taskIdentifier]?.receivedPayload = true
        consecutiveEmptyDownloads = 0
        interruptedTaskIdentifiers.remove(dataTask.taskIdentifier)
        recordReceived(bytes: Int64(data.count))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard isCurrentTask(task, in: session), validateRunDeadline(), activeTestDirection == .upload else { return }
        interruptedTaskIdentifiers.remove(task.taskIdentifier)
        uploadMeter.progress(task: task.taskIdentifier, cumulativeBytes: totalBytesSent)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard isCurrentTask(task, in: session), validateRunDeadline() else { return }
        let taskID = task.taskIdentifier
        let isBackground = session == backgroundSession
        interruptedTaskIdentifiers.remove(taskID)
        let wasIntentionalRecycle = retiringTaskIdentifiers.remove(taskID) != nil
        let receivedPayload = isBackground ? (backgroundTaskReceivedBytes[taskID] ?? 0) > 0
            : foregroundTransfers[taskID]?.receivedPayload == true
        if !wasIntentionalRecycle {
            if let response = task.response, let failure = httpFailure(for: response) {
                guard handleHTTPFailure(failure) else { return }
            } else if let error {
                // A daemon resource timeout after progress is a regular chunk
                // boundary. A timeout without progress uses normal retry pacing.
                let boundedBackgroundRotation = isBackground && receivedPayload && (error as? URLError)?.code == .timedOut
                if !boundedBackgroundRotation {
                    guard isRetryableTransportError(error) else {
                        failTransfer(error.localizedDescription)
                        return
                    }
                    activeMeasurement?.appendFailure(error.localizedDescription)
                    let next = clock.now.advanced(by: .seconds(1))
                    networkRetryAt = max(networkRetryAt ?? next, next)
                }
            } else if task.response == nil {
                let direction = activeTestDirection == .upload ? "PUT" : "Download"
                failTransfer("\(direction) failed: HTTP response unavailable")
                return
            } else if activeTestDirection == .upload {
                guard let span = uploadMeter.confirm(task: taskID, at: clock.now, sentBytes: task.countOfBytesSent) else {
                    failTransfer("The server responded before the complete upload body was sent. No throughput was credited.")
                    return
                }
                totalBytesReceived = uploadMeter.timeline.confirmedBytes
                activeMeasurement?.backfillThroughput(from: rateOriginDate.addingTimeInterval(span.start),
                    origin: rateOriginDate, rate: uploadMeter.timeline.bitsPerSecond)
            } else if !receivedPayload {
                guard handleHTTPFailure(.emptyDownload) else { return }
            }
        }
        if activeTestDirection == .upload {
            uploadMeter.discard(task: taskID)
            uploadTaskIdentifiers.remove(taskID)
            latestThroughputSnapshot = uploadMeter.snapshot(at: clock.now)
            #if os(iOS)
            refreshLiveActivity()
            #endif
        }
        if isBackground {
            backgroundTaskByteCaps.removeValue(forKey: taskID)
            backgroundTaskLastProgressInstants.removeValue(forKey: taskID)
            backgroundTaskReceivedBytes.removeValue(forKey: taskID)
            maintainBackgroundTaskPipeline()
        } else {
            foregroundTransfers.removeValue(forKey: taskID)
            maintainForegroundTaskPipeline()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard isCurrentTask(task, in: session) else { return }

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
        defer { try? FileManager.default.removeItem(at: location) }
        guard isCurrentTask(downloadTask, in: session), validateRunDeadline() else { return }
        if let failure = httpFailure(for: downloadTask.response) {
            // didComplete handles the final status, after the system releases the file.
            if case let .terminal(message) = failure { failTransfer(message) }
            return
        }
        if downloadTask.countOfBytesReceived > 0 { consecutiveEmptyDownloads = 0 }
        recordBackgroundProgress(totalBytes: downloadTask.countOfBytesReceived,
                                 taskIdentifier: downloadTask.taskIdentifier, at: clock.now)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard isCurrentTask(task, in: session), validateRunDeadline() else { completionHandler(nil); return }
        if activeTestDirection == .upload {
            completionHandler(nil)
            return
        }
        var redirectedRequest = request
        applyTransferPolicy(to: &redirectedRequest)
        redirectedRequest.setValue(nil, forHTTPHeaderField: "Cookie")
        completionHandler(redirectedRequest)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard isCurrentTask(downloadTask, in: session), validateRunDeadline(),
              let response = downloadTask.response else { return }
        if let failure = httpFailure(for: response) {
            if retiringTaskIdentifiers.insert(downloadTask.taskIdentifier).inserted,
               handleHTTPFailure(failure) {
                downloadTask.cancel()
            }
            return
        }
        if totalBytesWritten > backgroundTaskReceivedBytes[downloadTask.taskIdentifier, default: 0] {
            consecutiveEmptyDownloads = 0
        }
        interruptedTaskIdentifiers.remove(downloadTask.taskIdentifier)
        recordBackgroundProgress(
            totalBytes: totalBytesWritten,
            taskIdentifier: downloadTask.taskIdentifier,
            at: clock.now
        )

        guard session == backgroundSession else { return }
        let recycleByteCap = backgroundTaskByteCaps[downloadTask.taskIdentifier] ?? backgroundDownloadByteCap
        guard totalBytesWritten >= recycleByteCap else { return }

        if retiringTaskIdentifiers.insert(downloadTask.taskIdentifier).inserted {
            downloadTask.cancel()
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        finishBackgroundWake(for: session)
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        finishBackgroundWake(for: session)
        if session == backgroundSession {
            backgroundSession = nil
            finishBackgroundRefill(success: false)
            if isRunning, usesBackgroundDownloadSessionForCurrentRun {
                retiringTaskIdentifiers.removeAll()
                interruptedTaskIdentifiers.removeAll()
                maintainBackgroundTaskPipeline()
            }
        } else if session == self.session {
            let configuration = isRunning ? session.configuration : makeDefaultConfiguration()
            self.session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
            if isRunning, !usesBackgroundDownloadSessionForCurrentRun {
                for taskID in uploadTaskIdentifiers { uploadMeter.discard(task: taskID) }
                uploadTaskIdentifiers.removeAll()
                foregroundTransfers.removeAll()
                retiringTaskIdentifiers.removeAll()
                interruptedTaskIdentifiers.removeAll()
                maintainForegroundTaskPipeline()
            }
        }
    }

    private func finishBackgroundWake(for session: URLSession) {
        let identifier = ObjectIdentifier(session)
        guard let completions = backgroundWakeCompletions.removeValue(forKey: identifier) else { return }
        // The wake belongs to this session even if it has been replaced.
        let complete = { [weak self] in
            let deliver = { completions.forEach { $0() } }
            if let self { self.completeAfterTerminalCheckpoint(deliver) }
            else { deliver() }
        }
        if backgroundRefill?.session == identifier {
            backgroundRefill?.completions.append { _ in complete() }
        } else {
            complete()
        }
    }

    private func completeAfterTerminalCheckpoint(_ completion: @escaping () -> Void) {
        guard isFinishing else { completion(); return }
        // A terminal callback may put the app back to sleep. Let the queued
        // recovery checkpoint finish first, with a finite limit for disk I/O.
        var didComplete = false
        let finish = {
            guard !didComplete else { return }
            didComplete = true
            completion()
        }
        checkpointQueue.async { DispatchQueue.main.async(execute: finish) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: finish)
    }

    private func observeConnectivity() {
        connectivityObservation = networkPathObserver.$isAvailable
            .removeDuplicates()
            .sink { [weak self] isAvailable in
                if let isAvailable { self?.networkAvailabilityChanged(isAvailable) }
            }
    }

    private func networkAvailabilityChanged(_ isAvailable: Bool) {
        guard isRunning, connectivityWasUnavailable == isAvailable, validateRunDeadline() else { return }
        connectivityWasUnavailable = !isAvailable
        if !isAvailable {
            interruptedTaskIdentifiers = usesBackgroundDownloadSessionForCurrentRun
                ? Set(backgroundTaskReceivedBytes.keys) : Set(foregroundTransfers.keys)
            if activeTestDirection == .upload {
                uploadMeter.invalidateLiveRates()
                updateThroughputSnapshot()
            } else if !usesBackgroundDownloadSessionForCurrentRun {
                invalidateStreamingThroughput(at: clock.now)
            }
            return
        }

        networkRetryAt = nil
        if !usesBackgroundDownloadSessionForCurrentRun {
            if activeTestDirection == .download { invalidateStreamingThroughput(at: clock.now) }
            let candidates = interruptedTaskIdentifiers
            for taskID in candidates { retireForegroundTransfer(taskID) }
            interruptedTaskIdentifiers.removeAll()
            maintainForegroundTaskPipeline()
            return
        }
        let candidates = interruptedTaskIdentifiers
        guard !candidates.isEmpty, let backgroundSession else {
            maintainBackgroundTaskPipeline()
            return
        }
        let runID = currentRunID
        backgroundSession.getAllTasks { [weak self] tasks in
            DispatchQueue.main.async {
                guard let self, self.currentRunID == runID, !self.connectivityWasUnavailable,
                      self.backgroundSession == backgroundSession, self.validateRunDeadline() else { return }
                for task in tasks where candidates.contains(task.taskIdentifier) &&
                    self.interruptedTaskIdentifiers.contains(task.taskIdentifier) &&
                    self.isCurrentTask(task, in: backgroundSession) &&
                    (task.state == .running || task.state == .suspended) {
                    if self.retiringTaskIdentifiers.insert(task.taskIdentifier).inserted { task.cancel() }
                }
                self.interruptedTaskIdentifiers.subtract(candidates)
                self.maintainBackgroundTaskPipeline()
            }
        }
    }

    private func retireForegroundTransfer(_ taskID: Int) {
        guard let transfer = foregroundTransfers.removeValue(forKey: taskID) else { return }
        interruptedTaskIdentifiers.remove(taskID)
        if uploadTaskIdentifiers.remove(taskID) != nil { uploadMeter.discard(task: taskID) }
        // Free the slot now, even when the transport never reports cancellation.
        transfer.task.cancel()
    }

    @MainActor
    func processPendingShortcutCommandsIfNeeded() {
        recoverLaunchCheckpointIfNeeded()
        guard !isFinishing else { return }
        let commands = ShortcutCommandStore.takePendingCommands()
        guard !commands.isEmpty else { return }

        for command in commands {
            if isFinishing {
                try? ShortcutCommandStore.enqueue(command)
            } else {
                performShortcutCommand(command)
            }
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

    private func beginRunAfterEndpointInspection(url: URL, durationMinutes: Int) {
        guard !isRunning, pendingStartID == nil else { return }
        activeTestDirection = .download
        let settings = preferredSettings

        // A non-range test already uses independent full-file tasks, so it does
        // not need a preflight before it can start.
        guard settings.useRangeRequests == true else {
            beginRun(url: url, durationMinutes: durationMinutes, settings: settings)
            maintainCurrentTaskPipeline()
            return
        }

        let startID = UUID()
        pendingStartID = startID
        isStarting = true
        preflightInspector.inspect(url, configuration: makeDefaultConfiguration(settings: settings), preferHTTP3: preferHTTP3 && !disableQUIC) { [weak self] inspection in
            guard let self,
                  self.pendingStartID == startID,
                  !self.isRunning else { return }

            self.pendingStartID = nil
            self.isStarting = false
            self.beginRun(url: url, durationMinutes: durationMinutes, settings: settings, endpointInspection: inspection)
            self.maintainCurrentTaskPipeline()
        }
    }

    private func beginRun(
        url: URL,
        durationMinutes: Int,
        settings: PersistedSettings? = nil,
        endpointInspection: EndpointInspection? = nil
    ) {
        let settings = settings ?? preferredSettings
        rebuildSessionsIfIdle(settings: settings)
        resetRunState(durationMinutes: durationMinutes, settings: settings)
        setupHardwareMonitoring()
        transferExecutionMode = selectedTransferExecutionMode()
        targetURL = url
        runEndpointInspection = endpointInspection
        beginMeasurement(url: url, durationMinutes: durationMinutes)
        activeMeasurement?.endpointInspection = endpointInspection
        if endpointInspection == nil, let inspection = endpointInspector.latestInspection,
           inspection.originalURL == url.absoluteString {
            activeMeasurement?.endpointInspection = inspection
        }
        ShortcutCommandStore.recordStartedURL(url.absoluteString)
        observeConnectivity()
        startRunStateTimer()

        if isForegroundMetricsActive {
            startThroughputSamplingTimer()
        }

        publishStatusSnapshot()
        persistBackgroundRunIfNeeded()
        persistCheckpointIfNeeded(force: true)
        #if os(iOS)
        refreshLiveActivity()
        scheduleBackgroundRefreshIfNeeded()
        scheduleBackgroundProcessingIfNeeded()
        #endif
    }

    private func resetRunState(durationMinutes: Int, settings: PersistedSettings? = nil) {
        let settings = settings ?? preferredSettings
        runSettings = settings
        totalBytesReceived = 0
        runParallelGoal = settings.parallelDownloads
        runDisablesQUIC = disableQUIC
        runPrefersHTTP3 = preferHTTP3 && !runDisablesQUIC
        let start = clock.now
        runStartInstant = start
        lastCheckpointAt = nil
        rateOriginDate = Date()
        uploadMeter.reset(at: start)
        runDurationSeconds = Double(durationMinutes) * 60
        scheduledEndDate = rateOriginDate.addingTimeInterval(runDurationSeconds)
        foregroundTransfers.removeAll()
        uploadTaskIdentifiers.removeAll()
        runEndpointInspection = nil
        retiringTaskIdentifiers.removeAll()
        backgroundTaskByteCaps.removeAll()
        backgroundTaskLastProgressInstants.removeAll()
        backgroundTimeline = TransferRateTimeline()
        backgroundTaskReceivedBytes.removeAll()
        nextBackgroundRecycleCapIndex = 0
        isRunning = true
        currentRunID = UUID()
        peakDownloadBps = 0
        currentQuality = .empty
        measurementSampleCadence = MeasurementSampleCadence()

        throughputEstimator.reset(
            at: start,
            cumulativeReceivedBytes: 0
        )
        latestThroughputSnapshot = .warmingUp

        runStateTimer?.invalidate()
        runStateTimer = nil
        throughputSamplingTimer?.invalidate()
        throughputSamplingTimer = nil

        refreshBackgroundTransferBudgetCache()
    }

    private func restoreBackgroundRun(url: URL, scheduledEndDate: Date, prefersHTTP3: Bool, disablesQUIC: Bool,
                                      settings: PersistedSettings?, checkpoint: RunCheckpoint) {
        runSettings = settings ?? preferredSettings
        runEndpointInspection = checkpoint.measurement.endpointInspection
        totalBytesReceived = checkpoint.measurement.totalTransferredBytes
        targetURL = url
        runStartInstant = clock.now
        lastCheckpointAt = nil
        runDurationSeconds = max(1, scheduledEndDate.timeIntervalSinceNow)
        self.scheduledEndDate = scheduledEndDate
        foregroundTransfers.removeAll()
        retiringTaskIdentifiers.removeAll()
        backgroundTaskByteCaps.removeAll()
        backgroundTaskLastProgressInstants.removeAll()
        backgroundTimeline = TransferRateTimeline()
        backgroundTaskReceivedBytes.removeAll()
        nextBackgroundRecycleCapIndex = 0
        transferExecutionMode = .backgroundDownload
        runParallelGoal = checkpoint.measurement.parallelDownloads
        runDisablesQUIC = disablesQUIC
        runPrefersHTTP3 = prefersHTTP3 && !disablesQUIC
        isRunning = true
        currentRunID = checkpoint.runID
        rateOriginDate = Date()
        backgroundTaskReceivedBytes = checkpoint.backgroundTaskBytes
        peakDownloadBps = checkpoint.measurement.peakThroughputBps
        currentQuality = .empty
        measurementSampleCadence = MeasurementSampleCadence()

        throughputEstimator.reset(
            at: clock.now,
            cumulativeReceivedBytes: 0
        )
        latestThroughputSnapshot = .warmingUp

        runStateTimer?.invalidate()
        runStateTimer = nil
        throughputSamplingTimer?.invalidate()
        throughputSamplingTimer = nil

        refreshBackgroundTransferBudgetCache()

        activeMeasurement = ActiveMeasurement(restoring: checkpoint.measurement)
        activeMeasurement?.appendFailure("Background recording resumed after app interruption. Unsampled intervals remain gaps.")
        setupHardwareMonitoring()
        networkQualityMonitor.start(url: url, configuration: makeDefaultConfiguration(), preferHTTP3: runPrefersHTTP3)

        observeConnectivity()
        startRunStateTimer()

        if isForegroundMetricsActive {
            startThroughputSamplingTimer()
        }

        publishStatusSnapshot()
        #if os(iOS)
        refreshLiveActivity()
        scheduleBackgroundRefreshIfNeeded()
        scheduleBackgroundProcessingIfNeeded()
        #endif
    }

    @discardableResult
    private func burn() -> Bool {
        guard isRunning, let request = makeRequest(), let session else {
            if isRunning {
                if hasRunExpired(at: clock.now) { finishExpiredRun() }
                else { failTransfer("The transfer could not be started.") }
            }
            return false
        }

        let task: URLSessionTask
        if activeTestDirection == .upload {
            let payloadSize = nextUploadPayloadSize
            guard let uploadPayloadURL = uploadPayloads[payloadSize] else { return false }
            var putRequest = request
            putRequest.httpMethod = "PUT"
            putRequest.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            putRequest.setValue(String(payloadSize), forHTTPHeaderField: "Content-Length")
            task = session.uploadTask(with: putRequest, fromFile: uploadPayloadURL)
            uploadTaskIdentifiers.insert(task.taskIdentifier)
            uploadMeter.begin(task: task.taskIdentifier, bytes: Int64(payloadSize), at: clock.now)
        } else {
            task = session.dataTask(with: request)
        }
        foregroundTransfers[task.taskIdentifier] = ForegroundTransfer(task: task, lastProgressAt: clock.now)
        task.taskDescription = currentRunIDString
        task.resume()
        return true
    }

    @discardableResult
    private func burnBackground() -> Bool {
        guard isRunning, let request = makeRequest() else {
            if isRunning {
                if hasRunExpired(at: clock.now) { finishExpiredRun() }
                else { failTransfer("The background transfer could not be started.") }
            }
            return false
        }

        guard backgroundDownloadByteCap >= minimumBackgroundDownloadByteCap else {
            failTransfer("Not enough free storage for the selected number of background streams.")
            return false
        }
        let task = ensureBackgroundSession().downloadTask(with: request)
        task.taskDescription = currentRunIDString
        backgroundTaskReceivedBytes[task.taskIdentifier] = 0
        backgroundTaskByteCaps[task.taskIdentifier] = nextBackgroundDownloadByteCap()
        backgroundTaskLastProgressInstants[task.taskIdentifier] = clock.now
        task.resume()
        return true
    }

    private func makeRequest() -> URLRequest? {
        guard let url = targetURL, !hasRunExpired(at: clock.now) else { return nil }

        var request = URLRequest(url: url)
        applyTransferPolicy(to: &request)
        request.addValue(UUID().uuidString, forHTTPHeaderField: "X-Scorpio-Burst")

        if usesByteRangesForCurrentRun,
           let inspection = runEndpointInspection,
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

    private func applyTransferPolicy(to request: inout URLRequest) {
        request.preferHTTP3(runPrefersHTTP3)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.networkServiceType = effectiveSettings.networkSlice.networkServiceType
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if activeTestDirection == .download, !usesBackgroundDownloadSessionForCurrentRun {
            // Replace a silent foreground GET without imposing a deadline on an advancing stream.
            request.timeoutInterval = 15
        }
    }

    private var usesByteRangesForCurrentRun: Bool {
        guard activeTestDirection == .download, effectiveSettings.useRangeRequests == true,
              let inspection = runEndpointInspection,
              inspection.originalURL == targetURL?.absoluteString,
              inspection.supportsByteRanges,
              let contentLength = inspection.contentLength else {
            return false
        }

        return contentLength >= smallFileParallelDownloadThreshold
    }

    private func maintainForegroundTaskPipeline() {
        guard isRunning, !usesBackgroundDownloadSessionForCurrentRun, !connectivityWasUnavailable,
              transferBackoffHasElapsed() else { return }

        while foregroundTransfers.count < desiredForegroundTaskBacklogCount {
            guard burn() else { return }
        }
    }

    private func maintainBackgroundTaskPipeline(completion: ((Bool) -> Void)? = nil) {
        guard isRunning, usesBackgroundDownloadSessionForCurrentRun, validateRunDeadline() else { completion?(false); return }
        if backgroundRefill != nil, let lastBackgroundRefillAt {
            if lastBackgroundRefillAt.duration(to: clock.now) < .seconds(10) {
                if let completion { backgroundRefill?.completions.append(completion) }
                return
            }
            finishBackgroundRefill(success: false)
        }
        guard transferBackoffHasElapsed() else { completion?(false); return }
        let session = ensureBackgroundSession()
        let refill = BackgroundRefill(session: ObjectIdentifier(session), completions: completion.map { [$0] } ?? [])
        backgroundRefill = refill
        lastBackgroundRefillAt = clock.now
        let refillID = refill.id
        let runID = currentRunID
        let runIDString = currentRunIDString
        session.getAllTasks { [weak self] tasks in
            DispatchQueue.main.async {
                guard let self, self.backgroundRefill?.id == refillID else { return }
                guard self.currentRunID == runID, self.validateRunDeadline() else {
                    self.finishBackgroundRefill(success: false)
                    return
                }
                let count = tasks.filter {
                    $0.taskDescription == runIDString && ($0.state == .running || $0.state == .suspended) &&
                        !self.retiringTaskIdentifiers.contains($0.taskIdentifier)
                }.count
                let missing = max(0, self.desiredBackgroundTaskBacklogCount - count)
                if missing > 0, !self.transferBackoffHasElapsed() {
                    self.finishBackgroundRefill(success: false)
                    return
                }
                for _ in 0..<missing {
                    guard self.burnBackground() else {
                        self.finishBackgroundRefill(success: false)
                        return
                    }
                }
                self.finishBackgroundRefill(success: true)
            }
        }
    }

    private func finishBackgroundRefill(success: Bool) {
        let completions = backgroundRefill?.completions ?? []
        backgroundRefill = nil
        completions.forEach { $0(success) }
    }

    private func transferBackoffHasElapsed() -> Bool {
        let now = clock.now
        if let networkRetryAt, now < networkRetryAt { return false }
        if let serverRetryAt, now < serverRetryAt { return false }
        networkRetryAt = nil
        serverRetryAt = nil
        return true
    }

    private func startRunStateTimer() {
        lastRunStateTickAt = nil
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

    private func updateThroughputSnapshot(at instant: ContinuousClock.Instant? = nil) {
        let instant = instant ?? clock.now
        if activeTestDirection == .upload {
            latestThroughputSnapshot = uploadMeter.snapshot(at: instant)
        } else if usesBackgroundDownloadSessionForCurrentRun {
            let elapsed = measurementElapsed(at: instant)
            latestThroughputSnapshot = .init(downloadBps: backgroundTimeline.bitsPerSecond(at: elapsed),
                                              isWarmingUp: elapsed < TransferRateTimeline.window)
        } else {
            latestThroughputSnapshot = throughputEstimator.appendSample(at: instant, cumulativeReceivedBytes: totalBytesReceived)
        }
    }

    private func invalidateStreamingThroughput(at instant: ContinuousClock.Instant) {
        throughputEstimator.reset(at: instant, cumulativeReceivedBytes: totalBytesReceived, afterInterruption: true)
        latestThroughputSnapshot = .warmingUp
    }

    private func sampleThroughput() {
        guard isRunning, isForegroundMetricsActive else { return }
        updateThroughputSnapshot()
        recordMeasurementSampleIfNeeded()
    }

    private func handleRunStateTick() {
        guard isRunning else { return }

        #if os(iOS)
        if effectiveSettings.batteryProtectionEnabled {
            let batteryLevel = UIDevice.current.batteryLevel
            if batteryLevel > 0 && batteryLevel < 0.20 {
                extinguish(reason: .batteryProtection)
                return
            }
        }
        #endif

        let now = clock.now
        let timerWasInterrupted = lastRunStateTickAt.map { $0.duration(to: now) > .seconds(1) } ?? false
        lastRunStateTickAt = now
        if hasRunExpired(at: now) {
            finishExpiredRun()
            return
        }

        if usesBackgroundDownloadSessionForCurrentRun {
            if lastBackgroundRefillAt.map({ $0.duration(to: clock.now) >= .seconds(3) }) ?? true {
                maintainBackgroundTaskPipeline()
            }
        } else {
            if activeTestDirection == .download, !connectivityWasUnavailable {
                // Give queued delegate callbacks time to arrive after app suspension.
                if timerWasInterrupted {
                    for taskID in foregroundTransfers.keys {
                        foregroundTransfers[taskID]?.lastProgressAt = now
                    }
                }
                let stalledTasks = foregroundTransfers.values.filter {
                    $0.lastProgressAt.duration(to: now) >= .seconds(15)
                }
                for transfer in stalledTasks {
                    retireForegroundTransfer(transfer.task.taskIdentifier)
                    activeMeasurement?.appendFailure("A download stream stopped receiving data and was restarted.")
                }
            }
            maintainForegroundTaskPipeline()
        }

        if !isForegroundMetricsActive {
            updateThroughputSnapshot()
            recordMeasurementSampleIfNeeded()
        }

        persistCheckpointIfNeeded()
        publishStatusSnapshot(periodic: true)
        #if os(iOS)
        refreshLiveActivity()
        #endif
    }

    private func rebuildSessionsIfIdle(settings: PersistedSettings? = nil) {
        let rebuild = {
            guard !self.isLoadingSettings, !self.isRunning, self.session != nil else { return }

            self.session.invalidateAndCancel()
            self.backgroundSession?.invalidateAndCancel()
            self.backgroundSession = nil
            self.session = URLSession(configuration: self.makeDefaultConfiguration(settings: settings), delegate: self, delegateQueue: .main)
        }

        if Thread.isMainThread {
            rebuild()
        } else {
            DispatchQueue.main.async(execute: rebuild)
        }
    }

    private func selectedTransferExecutionMode() -> TransferExecutionMode {
        if activeTestDirection == .upload { return .foregroundStreaming }
        guard effectiveSettings.useBackgroundDownloader else { return .foregroundStreaming }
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
        preferHTTP3 = defaults.bool(forKey: DefaultsKey.preferHTTP3)
        disableQUIC = defaults.bool(forKey: DefaultsKey.disableQUIC)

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

    private func makeDefaultConfiguration(settings: PersistedSettings? = nil) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        applyNetworkingSettings(to: configuration, disablesQUIC: effectiveDisableQUIC, settings: settings ?? effectiveSettings)
        // The engine owns retries. Don't let an unavailable origin hold a slot in CFNetwork.
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 300
        configuration.timeoutIntervalForResource = 604800
        configuration.httpMaximumConnectionsPerHost = settings?.parallelDownloads ?? desiredConnectionCountPerHost
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    private func makeBackgroundConfiguration(disablesQUIC: Bool? = nil) -> URLSessionConfiguration {
        let disablesQUIC = disablesQUIC ?? backgroundDisablesQUIC
        let settings = isRunning ? runSettings : loadPersistedBackgroundRun()?.settings
        let identifier = disablesQUIC ? Self.tcpBackgroundSessionIdentifier : Self.backgroundSessionIdentifier
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        applyNetworkingSettings(to: configuration, disablesQUIC: disablesQUIC, settings: settings ?? effectiveSettings)
        configuration.waitsForConnectivity = true
        configuration.sessionSendsLaunchEvents = true
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 60
        configuration.httpMaximumConnectionsPerHost = isRunning ? desiredConnectionCountPerHost : (settings?.parallelDownloads ?? desiredConnectionCountPerHost)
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
        let available = availableBackgroundTransferCapacity() ?? fallbackBackgroundTransferStorageBudget
        // Reserve storage for the OS and history rather than consuming all free
        // space. The per-stream allowance must never enlarge the total budget.
        cachedBackgroundTransferStorageBudget = min(desiredBackgroundTransferStorageBudget, max(0, available / 4))
        recomputeBackgroundDownloadByteCap()
    }

    private func recomputeBackgroundDownloadByteCap() {
        let derivedCap = cachedBackgroundTransferStorageBudget / Int64(max(effectiveParallelGoal, 1))
        cachedBackgroundDownloadByteCap = min(max(0, derivedCap), maximumBackgroundDownloadByteCap)
    }

    private func nextBackgroundDownloadByteCap() -> Int64 {
        let multiplier = backgroundRecycleCapMultipliers[
            nextBackgroundRecycleCapIndex % backgroundRecycleCapMultipliers.count
        ]
        nextBackgroundRecycleCapIndex += 1

        let adjustedCap = Int64((Double(backgroundDownloadByteCap) * multiplier).rounded(.toNearestOrAwayFromZero))
        return min(max(0, adjustedCap), backgroundDownloadByteCap)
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

    private func applyNetworkingSettings(to configuration: URLSessionConfiguration, disablesQUIC: Bool,
                                         settings: PersistedSettings) {
        configuration.networkServiceType = settings.networkSlice.networkServiceType
        #if os(iOS)
        configuration.multipathServiceType = sessionMultipathType(for: settings.multipath)
        #endif
        configuration.allowsConstrainedNetworkAccess = settings.allowsConstrained
        configuration.allowsExpensiveNetworkAccess = settings.allowsExpensive
        configuration.isDiscretionary = false
        if disablesQUIC {
            // QUIC requires TLS 1.3 or newer. Keep HTTPS on TLS 1.2 over TCP.
            configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
            configuration.tlsMaximumSupportedProtocolVersion = .TLSv12
        }
    }

    private func beginMeasurement(url: URL, durationMinutes: Int) {
        let routeRecordingEnabled = DriveTestRecorder.isReadyForRouteRecording
        activeMeasurement = ActiveMeasurement(
            sourceURL: url.absoluteString,
            configuredDurationMinutes: durationMinutes,
            profileName: activeTestDirection == .upload ? "HTTP PUT Upload" : activeProfileName,
            networkSlice: effectiveSettings.networkSlice.displayName,
            multipathMode: effectiveSettings.multipath.displayName,
            parallelDownloads: effectiveParallelGoal,
            backgroundDownloaderEnabled: activeTestDirection == .download && effectiveSettings.useBackgroundDownloader,
            routeRecordingEnabled: routeRecordingEnabled,
            startedAt: rateOriginDate
        )
        if routeRecordingEnabled {
            driveTestRecorder.onLocationsReceived = { [weak self] locations in
                self?.activeMeasurement?.applyRouteLocations(locations)
            }
            driveTestRecorder.startIfEnabled()
        }
        activeMeasurement?.throughputMeasurement = activeTestDirection == .upload
            ? "Server-confirmed PUT goodput; recent confirmed live rate; completed-request history" : nil
        networkQualityMonitor.start(url: url, configuration: makeDefaultConfiguration(), preferHTTP3: runPrefersHTTP3)
    }

    private func finishMeasurementIfNeeded(reason: MeasurementCompletionReason, at instant: ContinuousClock.Instant) {
        guard let activeMeasurement else { return }

        updateThroughputSnapshot(at: instant)
        // Use the same download cadence through stop so a brief, off-cadence
        // observation does not change the saved peak or percentiles.
        recordMeasurementSampleIfNeeded(at: instant, force: activeTestDirection == .upload)
        persistCheckpointIfNeeded(force: true)
        if activeMeasurement.routeRecordingEnabled {
            activeMeasurement.routeLocationSummary = driveTestRecorder.locationSummary
        }
        activeMeasurement.quality = networkQualityMonitor.summary
        let result = activeMeasurement.completed(
            at: measurementDate(at: instant),
            totalTransferredBytes: totalBytesReceived,
            completionReason: reason
        )
        isFinishing = true
        measurementStore.saveInBackground(result) { [weak self] _ in
            guard let self else { return }
            // The next run may replace the checkpoint once the raw record is durable.
            self.isFinishing = false
            Task { @MainActor in self.processPendingShortcutCommandsIfNeeded() }
        }
        self.activeMeasurement = nil
        activeProfileName = nil
        if activeMeasurement.routeRecordingEnabled {
            driveTestRecorder.onLocationsReceived = nil
            driveTestRecorder.stop()
        }
        networkQualityMonitor.stop()
    }

    private func recordMeasurementSampleIfNeeded(at instant: ContinuousClock.Instant? = nil, force: Bool = false) {
        guard let activeMeasurement else { return }

        let instant = instant ?? clock.now
        let now = measurementDate(at: instant)
        if activeTestDirection == .upload {
            guard uploadMeter.elapsed(at: instant) >= TransferRateTimeline.window else { return }
        } else {
            if latestThroughputSnapshot.isWarmingUp {
                activeMeasurement.markThroughputGap()
                return
            }
        }
        guard measurementSampleCadence.shouldRecord(at: now, force: force) else { return }

        currentQuality = networkQualityMonitor.summary
        activeMeasurement.quality = currentQuality
        activeMeasurement.appendSample(
            timestamp: now,
            // Live upload rates hold the latest confirmed observation. History
            // attributes only accepted bytes to their original transfer times;
            // confirmations backfill it, leaving unfinished tails uncredited.
            throughputBps: activeTestDirection == .upload
                ? uploadMeter.timeline.bitsPerSecond(at: uploadMeter.elapsed(at: instant))
                : latestThroughputSnapshot.downloadBps,
            totalBytes: totalBytesReceived,
            observedInterface: networkPathObserver.interfaceName,
            location: activeMeasurement.routeRecordingEnabled
                ? driveTestRecorder.locationForMeasurement(at: now)
                : nil
        )
        updatePeak(from: activeMeasurement)
    }

    private func updatePeak(from measurement: ActiveMeasurement) {
        if peakDownloadBps != measurement.peakThroughputBps {
            peakDownloadBps = measurement.peakThroughputBps
        }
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
        }
    }
    #endif

    private func recordReceived(bytes: Int64) {
        guard bytes > 0 else { return }
        totalBytesReceived += bytes
    }

    private func recordBackgroundProgress(totalBytes: Int64, taskIdentifier: Int, at instant: ContinuousClock.Instant) {
        let previousBytes = backgroundTaskReceivedBytes[taskIdentifier, default: 0]
        let bytes = max(0, totalBytes - previousBytes)
        guard bytes > 0 else { return }
        backgroundTaskReceivedBytes[taskIdentifier] = max(totalBytes, previousBytes)
        totalBytesReceived += bytes
        let previousInstant = backgroundTaskLastProgressInstants[taskIdentifier]
        backgroundTaskLastProgressInstants[taskIdentifier] = instant
        // A reattached daemon task can report bytes received before relaunch.
        // Its first cumulative callback establishes the timing baseline only.
        if let previousInstant {
            let start = measurementElapsed(at: previousInstant)
            let end = measurementElapsed(at: instant)
            backgroundTimeline.add(bytes: bytes, from: start, to: end)
            activeMeasurement?.backfillThroughput(from: rateOriginDate.addingTimeInterval(start), origin: rateOriginDate,
                                                   rate: backgroundTimeline.bitsPerSecond)
        }
        updateThroughputSnapshot()
        recordMeasurementSampleIfNeeded()
        #if os(iOS)
        refreshLiveActivity()
        #endif
    }

    private func measurementElapsed(at instant: ContinuousClock.Instant) -> Double {
        guard let runStartInstant else { return 0 }
        return max(0, durationToSeconds(runStartInstant.duration(to: instant)))
    }

    private func measurementDate(at instant: ContinuousClock.Instant) -> Date {
        guard runStartInstant != nil else { return Date() }
        return rateOriginDate.addingTimeInterval(measurementElapsed(at: instant))
    }

    private func hasRunExpired(at instant: ContinuousClock.Instant) -> Bool {
        guard isRunning else { return true }

        if let scheduledEndDate {
            return measurementDate(at: instant) >= scheduledEndDate
        }

        guard let runStartInstant else { return true }
        return durationToSeconds(runStartInstant.duration(to: instant)) >= runDurationSeconds
    }

    private func remainingTimeText(at instant: ContinuousClock.Instant) -> String {
        guard isRunning else { return "00:00" }

        if let scheduledEndDate {
            let remainingSeconds = max(0, Int(scheduledEndDate.timeIntervalSince(measurementDate(at: instant)).rounded(.down)))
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

    private func publishStatusSnapshot(periodic: Bool = false) {
        let snapshot = throughputDisplaySnapshot()
        let settings = effectiveSettings

        ShortcutCommandStore.saveStatusSnapshot(
            ShortcutStatusSnapshot(
                isRunning: snapshot.isRunning,
                currentURLString: targetURL?.absoluteString,
                currentDownloadBps: snapshot.smoothedDownloadBps,
                peakDownloadBps: snapshot.peakDownloadBps,
                totalTransferredBytes: snapshot.totalTransferredBytes,
                timeRemainingText: snapshot.timeRemainingText,
                batteryProtectionEnabled: settings.batteryProtectionEnabled,
                parallelDownloads: effectiveParallelGoal,
                networkSlicingServiceRawValue: settings.networkSlice.rawValue,
                multipathServiceRawValue: settings.multipath.rawValue,
                allowsConstrained: settings.allowsConstrained,
                allowsExpensive: settings.allowsExpensive,
                useBackgroundDownloader: isRunning ? usesBackgroundDownloadSessionForCurrentRun : settings.useBackgroundDownloader
            ),
            force: !periodic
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

        if let data = try? JSONEncoder().encode(preferredSettings) {
            defaults.set(data, forKey: DefaultsKey.persistedSettingsSnapshot)
        }
    }

    private var preferredSettings: PersistedSettings {
        PersistedSettings(
            batteryProtectionEnabled: batteryProtectionEnabled,
            parallelDownloads: parallelDownloads,
            useRangeRequests: useRangeRequests,
            networkSlicingServiceRawValue: networkSlicingService.rawValue,
            multipathServiceRawValue: multipathService.rawValue,
            allowsConstrained: allowsConstrained,
            allowsExpensive: allowsExpensive,
            useBackgroundDownloader: useBackgroundDownloader
        )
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
        guard activeTestDirection == .download,
              usesBackgroundDownloadSessionForCurrentRun,
              isRunning,
              let targetURL,
              let scheduledEndDate else {
            clearPersistedBackgroundRun()
            return
        }

        let persistedRun = PersistedBackgroundRun(
            urlString: targetURL.absoluteString,
            scheduledEndDate: scheduledEndDate,
            runID: currentRunID,
            usesBackgroundSession: usesBackgroundDownloadSessionForCurrentRun,
            prefersHTTP3: runPrefersHTTP3,
            disablesQUIC: runDisablesQUIC,
            settings: runSettings,
            serverRetryNotBefore: serverRetryAt.flatMap { retryAt in
                let remaining = durationToSeconds(clock.now.duration(to: retryAt))
                return remaining > 0 ? Date(timeIntervalSinceNow: remaining) : nil
            }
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
