
private final class HeldDataTask: URLSessionDataTask, @unchecked Sendable {
    let number: Int
    var tag: String?
    var httpStatus = 200
    var responseHeaders: [String: String]?
    var uploaded: Int64 = 0
    var cancelled = false
    init(_ number: Int) { self.number = number; super.init() }
    override var taskIdentifier: Int { number }
    override var taskDescription: String? { get { tag } set { tag = newValue } }
    override var state: URLSessionTask.State { cancelled ? .canceling : .running }
    override var response: URLResponse? { HTTPURLResponse(url: URL(string: "http://127.0.0.1/test")!, statusCode: httpStatus, httpVersion: "HTTP/1.1", headerFields: responseHeaders) }
    override var countOfBytesSent: Int64 { uploaded }
    override func resume() {}
    override func cancel() { cancelled = true }
}

private final class HeldDownloadTask: URLSessionDownloadTask, @unchecked Sendable {
    let number: Int
    var tag: String?
    var cancelled = false
    var received: Int64 = 0
    var httpStatus = 200
    var responseHeaders: [String: String]?
    init(_ number: Int) { self.number = number; super.init() }
    override var taskIdentifier: Int { number }
    override var taskDescription: String? { get { tag } set { tag = newValue } }
    override var state: URLSessionTask.State { cancelled ? .canceling : .running }
    override var countOfBytesReceived: Int64 { received }
    override var response: URLResponse? { HTTPURLResponse(url: URL(string: "http://127.0.0.1/test")!, statusCode: httpStatus, httpVersion: "HTTP/1.1", headerFields: responseHeaders) }
    override func resume() {}
    override func cancel() { cancelled = true }
}

private final class HeldSession: URLSession, @unchecked Sendable {
    var heldTasks: [URLSessionTask] = []
    var callbacks: [@Sendable ([URLSessionTask]) -> Void] = []
    override func getAllTasks(completionHandler: @escaping @Sendable ([URLSessionTask]) -> Void) { callbacks.append(completionHandler) }
    override func dataTask(with request: URLRequest) -> URLSessionDataTask {
        let task = HeldDataTask(heldTasks.count + 1); heldTasks.append(task); return task
    }
    override func downloadTask(with request: URLRequest) -> URLSessionDownloadTask {
        let task = HeldDownloadTask(heldTasks.count + 1); heldTasks.append(task); return task
    }
    override func invalidateAndCancel() { heldTasks.forEach { $0.cancel() } }
    func deliver() {
        let pending = callbacks; callbacks = []
        pending.forEach { $0(heldTasks) }
    }
}

@main
private struct TransferEngineChecks {
    @MainActor
    static func manager(running: Bool = true) -> (FlamethrowerManager, HeldSession, HeldSession) {
        let manager = FlamethrowerManager()
        manager.session.invalidateAndCancel()
        manager.backgroundSession?.invalidateAndCancel()
        let foreground = HeldSession(), background = HeldSession()
        manager.session = foreground
        manager.backgroundSession = background
        manager.measurementStore = MeasurementSessionStore(directory: testRoot.appendingPathComponent(UUID().uuidString))
        if running {
            manager.inspectedLaunchCheckpoint = true
            manager.runParallelGoal = 4
            manager.isRunning = true
            manager.targetURL = URL(string: "http://127.0.0.1:1/test")!
            manager.scheduledEndDate = Date(timeIntervalSinceNow: 120)
            manager.runStartInstant = manager.clock.now
            manager.rateOriginDate = Date()
            manager.activeMeasurement = ActiveMeasurement(sourceURL: manager.targetURL!.absoluteString,
                configuredDurationMinutes: 2, profileName: nil, networkSlice: "Default", multipathMode: "None",
                parallelDownloads: 4, backgroundDownloaderEnabled: false, routeRecordingEnabled: false)
        }
        return (manager, foreground, background)
    }

    @MainActor
    static func multipathCompatibilityChecks() throws {
        precondition(FlamethrowerManager.MultipathOption.allCases.map(\.rawValue) == ["none", "handover", "interactive"])
        precondition(ShortcutMultipathOption.allCases.map(\.rawValue) == ["none", "handover", "interactive"])
        precondition(ShortcutMultipathOption(rawValue: "aggregate") == .handover)
        testDefaults.removePersistentDomain(forName: testSuite)
        testDefaults.set("aggregate", forKey: "multipathService")
        testDefaults.set(false, forKey: "multipathHandover")
        let (legacy, _, _) = manager(running: false)
        precondition(legacy.multipathService == .handover)
        legacy.multipathService = .interactive
        try ShortcutCommandStore.enqueue(ShortcutPendingCommand(kind: .configure,
            settings: ShortcutSettingsPatch(multipathServiceRawValue: "aggregate")))
        legacy.processPendingShortcutCommandsIfNeeded()
        precondition(legacy.multipathService == .handover)
        let snapshot = FlamethrowerManager.PersistedSettings(batteryProtectionEnabled: true,
            parallelDownloads: 4, useRangeRequests: false, networkSlicingServiceRawValue: nil,
            multipathServiceRawValue: "aggregate", allowsConstrained: false,
            allowsExpensive: false, useBackgroundDownloader: false)
        testDefaults.set(try JSONEncoder().encode(snapshot), forKey: "persistedSettingsSnapshot")
        let (restored, _, _) = manager(running: false)
        precondition(restored.multipathService == .handover)
        testDefaults.removePersistentDomain(forName: testSuite)
        print("PASS: only public Multipath options are selectable; legacy Aggregate defaults, snapshots and queued shortcuts use Handover")
    }

    @MainActor
    static func connectionRecoveryChecks() async throws {
        let (streaming, foreground, _) = manager()
        streaming.maintainForegroundTaskPipeline()
        let identity = streaming.currentRunID
        let deadline = streaming.scheduledEndDate
        let originalTasks = foreground.heldTasks.map { $0 as! HeldDataTask }
        streaming.networkAvailabilityChanged(false)
        streaming.urlSession(foreground, dataTask: originalTasks[0], didReceive: Data(count: 100))
        streaming.networkAvailabilityChanged(true)
        foreground.deliver()
        try await Task.sleep(for: .milliseconds(30))
        precondition(!originalTasks[0].cancelled && originalTasks.dropFirst().allSatisfy(\.cancelled),
                     "Recovery replaces only the transfers that did not advance through the path loss")
        for task in originalTasks.dropFirst() {
            streaming.urlSession(foreground, task: task, didCompleteWithError: URLError(.cancelled))
        }
        precondition(streaming.foregroundTransfers.count == 4 && foreground.heldTasks.count == 7)
        streaming.urlSession(foreground, task: originalTasks[0], didCompleteWithError: URLError(.networkConnectionLost))
        precondition(streaming.foregroundTransfers.count == 3 && foreground.heldTasks.count == 7,
                     "A transport failure leaves its slot vacant until retry backoff has elapsed")
        streaming.networkRetryAt = streaming.clock.now.advanced(by: .seconds(-1))
        streaming.handleRunStateTick()
        let fresh = foreground.heldTasks.last as! HeldDataTask
        streaming.urlSession(foreground, dataTask: fresh, didReceive: Data(count: 200))
        precondition(streaming.currentRunID == identity && streaming.scheduledEndDate == deadline &&
                     streaming.foregroundTransfers.count == 4 && streaming.totalBytesReceived == 300)
        precondition(streaming.activeMeasurement!.totalFailureCount == 1)
        streaming.foregroundTransfers[fresh.taskIdentifier]?.lastProgressAt = streaming.clock.now.advanced(by: .seconds(-16))
        streaming.handleRunStateTick()
        precondition(fresh.cancelled && streaming.foregroundTransfers.count == 4 && foreground.heldTasks.count == 9,
                     "A silent GET must release its slot even before URLSession acknowledges cancellation")
        streaming.urlSession(foreground, dataTask: fresh, didReceive: Data(count: 100))
        precondition(streaming.totalBytesReceived == 300)
        let latest = foreground.heldTasks.last as! HeldDataTask
        let suspendedAt = streaming.clock.now.advanced(by: .seconds(-16))
        streaming.foregroundTransfers[latest.taskIdentifier]?.lastProgressAt = suspendedAt
        streaming.lastRunStateTickAt = suspendedAt
        streaming.handleRunStateTick()
        precondition(!latest.cancelled && foreground.heldTasks.count == 9,
                     "An unobserved timer gap should give queued progress a chance to arrive")
        streaming.networkAvailabilityChanged(false)
        streaming.urlSession(foreground, task: latest, didCompleteWithError: URLError(.notConnectedToInternet))
        streaming.networkRetryAt = streaming.clock.now.advanced(by: .seconds(-1))
        streaming.handleRunStateTick()
        precondition(foreground.heldTasks.count == 9, "A known unavailable path should pause foreground retries")
        streaming.networkAvailabilityChanged(true)
        precondition(streaming.foregroundTransfers.count == 4 && foreground.heldTasks.count == 13 &&
                     streaming.currentRunID == identity && streaming.scheduledEndDate == deadline)
        streaming.extinguish()
        try await awaitFinalSave(streaming)

        let (background, _, daemon) = manager()
        background.transferExecutionMode = .backgroundDownload
        background.maintainBackgroundTaskPipeline()
        daemon.deliver()
        try await Task.sleep(for: .milliseconds(30))
        let oldDownloads = daemon.heldTasks.map { $0 as! HeldDownloadTask }
        precondition(oldDownloads.count == 4)
        let prior = oldDownloads[0]
        background.urlSession(daemon, downloadTask: prior, didWriteData: 100, totalBytesWritten: 100, totalBytesExpectedToWrite: 300)
        prior.received = 300
        let file = testRoot.appendingPathComponent("completed-download")
        try FileManager.default.createDirectory(at: testRoot, withIntermediateDirectories: true)
        try Data(count: 300).write(to: file)
        background.urlSession(daemon, downloadTask: prior, didFinishDownloadingTo: file)
        precondition(background.totalBytesReceived == 300 && !FileManager.default.fileExists(atPath: file.path),
                     "Completion accounts for a final unreported delta without recounting prior progress")
        background.networkAvailabilityChanged(false)
        background.networkAvailabilityChanged(true)
        daemon.deliver()
        try await Task.sleep(for: .milliseconds(30))
        precondition(oldDownloads.allSatisfy(\.cancelled))
        daemon.deliver()
        try await Task.sleep(for: .milliseconds(30))
        let resumed = daemon.heldTasks.last as! HeldDownloadTask
        background.urlSession(daemon, downloadTask: resumed, didWriteData: 200, totalBytesWritten: 200, totalBytesExpectedToWrite: 400)
        precondition(daemon.heldTasks.count == 8 && background.totalBytesReceived == 500)
        background.extinguish()
        try await awaitFinalSave(background)

        let (encoded, session, _) = manager()
        let encodedTask = HeldDataTask(1)
        encodedTask.taskDescription = encoded.currentRunIDString
        encodedTask.responseHeaders = ["Content-Encoding": "gzip"]
        encoded.foregroundTransfers[encodedTask.taskIdentifier] = .init(task: encodedTask, lastProgressAt: encoded.clock.now)
        var redirected = URLRequest(url: URL(string: "http://127.0.0.1:1/other")!)
        redirected.cachePolicy = .returnCacheDataElseLoad
        redirected.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        encoded.urlSession(session, task: encodedTask, willPerformHTTPRedirection: encodedTask.response as! HTTPURLResponse, newRequest: redirected) {
            precondition($0?.cachePolicy == .reloadIgnoringLocalCacheData && $0?.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
        }
        encoded.urlSession(session, dataTask: encodedTask, didReceive: encodedTask.response!) {
            precondition($0 == .cancel)
        }
        precondition(!encoded.isRunning && encoded.totalBytesReceived == 0)
        print("PASS: stalled and interrupted foreground/background transfers recover fixed concurrency and byte totals; redirect cache/encoding policy and final background bytes")
    }

    static func meterChecks() {
        let meter = UploadThroughputMeter(), clock = ContinuousClock()
        let start = clock.now
        meter.reset(at: start)
        meter.begin(task: 1, bytes: 10_000_000, at: start)
        meter.begin(task: 2, bytes: 10_000_000, at: start)
        meter.begin(task: 3, bytes: 10_000_000, at: start)
        meter.progress(task: 1, cumulativeBytes: 10_000_000)
        precondition(meter.timeline.confirmedBytes == 0)
        precondition(meter.snapshot(at: start.advanced(by: .seconds(1))).downloadBps == 0,
                     "Client buffering must never become an upload speed spike")
        let end = start.advanced(by: .seconds(10))
        precondition(meter.confirm(task: 1, at: end, sentBytes: 10_000_000) != nil)
        precondition(meter.timeline.confirmedBytes == 10_000_000)
        precondition(abs(meter.snapshot(at: end).downloadBps - 8_000_000) < 1)
        precondition(meter.confirm(task: 1, at: end, sentBytes: 10_000_000) == nil)
        precondition(meter.confirm(task: 2, at: end, sentBytes: 1) == nil,
                     "Early success responses must not credit unsent payload bytes")
        meter.progress(task: 3, cumulativeBytes: 10_000_000)
        _ = meter.confirm(task: 3, at: end, sentBytes: 10_000_000)
        precondition(abs(meter.snapshot(at: end).downloadBps - 16_000_000) < 1)
        precondition(meter.snapshot(at: end.advanced(by: .seconds(5))).downloadBps == 0)
        meter.reset(at: end)
        precondition(meter.timeline.confirmedBytes == 0)
        var timeline = TransferRateTimeline()
        timeline.add(bytes: 100_000_000, from: 0, to: 10)
        precondition(abs(timeline.bitsPerSecond(at: 10) - 80_000_000) < 1,
                     "Batched background progress must be distributed over its observation interval")
        precondition(abs(timeline.bitsPerSecond(at: 10.5) - 80_000_000) < 1,
                     "Fractional query times must not double-weight partially observed bins")
        print("PASS: buffered startup, slow confirmations, concurrent streams, early replies, duplicate callbacks, stalls, reset and batched download rates")
    }

    @MainActor
    static func downloadAccuracyChecks() async throws {
        let meter = ThroughputEstimator()
        let start = ContinuousClock().now
        let bytesPerTick: Int64 = 1_250_000
        let expectedRate = 100_000_000.0
        var received: Int64 = 0

        func observe(_ tick: Int, extraBytes: Int64 = 0) -> ThroughputEstimator.Snapshot {
            received += bytesPerTick + extraBytes
            return meter.appendSample(at: start.advanced(by: .milliseconds(100 * tick)), cumulativeReceivedBytes: received)
        }

        meter.reset(at: start, cumulativeReceivedBytes: received)
        for tick in 1..<10 {
            let sample = observe(tick)
            precondition(sample.isWarmingUp && sample.downloadBps == 0,
                         "A partial startup window must never become a graph or peak value")
        }
        precondition(observe(10).downloadBps == expectedRate)

        meter.reset(at: start.advanced(by: .seconds(2)), cumulativeReceivedBytes: received, afterInterruption: true)
        for tick in 21..<35 {
            let sample = observe(tick, extraBytes: tick == 21 ? 25_000_000 : 0)
            precondition(sample.isWarmingUp && sample.downloadBps == 0,
                         "Delayed delegate bytes must drain before the first new window")
        }
        precondition(observe(35).downloadBps == expectedRate)

        let skippedTimer = observe(50, extraBytes: 25_000_000)
        precondition(skippedTimer.isWarmingUp && skippedTimer.downloadBps == 0,
                     "A stalled main queue must rebaseline even without a scene transition")
        for tick in 51..<65 {
            let sample = observe(tick, extraBytes: tick == 52 ? 25_000_000 : 0)
            precondition(sample.isWarmingUp && sample.downloadBps == 0)
        }
        precondition(observe(65).downloadBps == expectedRate)
        for tick in 66...75 {
            _ = meter.appendSample(at: start.advanced(by: .milliseconds(100 * tick)), cumulativeReceivedBytes: received)
        }
        precondition(!meter.snapshot.isWarmingUp && meter.snapshot.downloadBps == 0,
                     "A genuine stall with fresh observations must reach zero")

        let (engine, _, _) = manager()
        engine.transferExecutionMode = .backgroundDownload
        engine.runStartInstant = engine.clock.now
        engine.rateOriginDate = Date(timeIntervalSinceNow: -3_600)
        let origin = engine.runStartInstant!
        engine.backgroundTaskReceivedBytes[1] = 5_000_000
        engine.recordBackgroundProgress(totalBytes: 55_000_000, taskIdentifier: 1, at: origin.advanced(by: .seconds(1)))
        precondition(engine.totalBytesReceived == 50_000_000 && engine.backgroundTimeline.confirmedBytes == 0,
                     "Previously unseen daemon bytes count toward the total with no invented timing")
        engine.recordBackgroundProgress(totalBytes: 85_000_000, taskIdentifier: 1, at: origin.advanced(by: .seconds(4)))
        precondition(abs(engine.backgroundTimeline.bitsPerSecond(at: 4) - 80_000_000) < 1,
                     "Regular daemon progress must use the monotonic interval despite wall-clock offsets")
        precondition(engine.measurementElapsed(at: origin.advanced(by: .seconds(4))) == 4)
        print("PASS: download rate excludes queued resume data, handles missed ticks and true stalls, and times daemon progress monotonically")

        let (peakEngine, _, _) = manager()
        let peakOrigin = peakEngine.runStartInstant!
        peakEngine.throughputEstimator.reset(at: peakOrigin, cumulativeReceivedBytes: 0)
        for tick in 1...10 {
            peakEngine.totalBytesReceived += bytesPerTick
            peakEngine.updateThroughputSnapshot(at: peakOrigin.advanced(by: .milliseconds(100 * tick)))
        }
        peakEngine.recordMeasurementSampleIfNeeded(at: peakOrigin.advanced(by: .seconds(1)))
        precondition(peakEngine.peakDownloadBps == expectedRate)

        let stop = peakOrigin.advanced(by: .milliseconds(1100))
        peakEngine.totalBytesReceived += 25_000_000
        peakEngine.updateThroughputSnapshot(at: stop)
        precondition(peakEngine.latestThroughputSnapshot.downloadBps > expectedRate)
        precondition(peakEngine.peakDownloadBps == expectedRate,
                     "Intermediate display updates must not change the reported download peak")
        peakEngine.finishMeasurementIfNeeded(reason: .stoppedEarly, at: stop)
        let result = peakEngine.measurementStore.sessions[0]
        precondition(result.peakThroughputBps == expectedRate && result.totalTransferredBytes == peakEngine.totalBytesReceived,
                     "Stopping between samples must preserve measured peak and final byte total")
        try await awaitFinalSave(peakEngine)
        print("PASS: the download peak uses the same sampling cadence before and during stop")
    }

    static func uploadCadenceChecks() {
        let origin = ContinuousClock().now
        // Include synchronized replies, unequal stream durations, fractional
        // boundaries, all 24 streams, and PUTs longer than the display window.
        for durations in [[1.048576, 1.048576], [4.0, 4.0], [8.0], [0.07, 4.13, 8.27], Array(repeating: 0.37, count: 24)] {
            let meter = UploadThroughputMeter()
            meter.reset(at: origin)
            var tasks: [(id: Int, duration: Double, end: Double)] = []
            var identifier = 0
            for duration in durations {
                identifier += 1
                meter.begin(task: identifier, bytes: 1_048_576, at: origin)
                tasks.append((identifier, duration, duration))
            }
            let expected = durations.reduce(0) { $0 + 8_388_608 / $1 }
            var rates: [Double] = []
            for tick in 1...240 {
                let elapsed = Double(tick) / 4
                while let index = tasks.indices.min(by: { tasks[$0].end < tasks[$1].end }), tasks[index].end <= elapsed {
                    let task = tasks[index]
                    let end = origin.advanced(by: .seconds(task.end))
                    precondition(meter.confirm(task: task.id, at: end, sentBytes: 1_048_576) != nil)
                    identifier += 1
                    meter.begin(task: identifier, bytes: 1_048_576, at: end)
                    tasks[index] = (identifier, task.duration, task.end + task.duration)
                }
                if elapsed >= max(3, durations.max()!) {
                    rates.append(meter.snapshot(at: origin.advanced(by: .seconds(elapsed))).downloadBps)
                }
            }
            precondition(rates.allSatisfy { abs($0 - expected) < expected * 0.00001 },
                         "Constant server goodput must remain constant between PUT confirmations")
            print("PASS: stable \(durations.count)-stream cadence \(durations); min/max Mbps=\(rates.min()! / 1e6)/\(rates.max()! / 1e6)")
        }

        let meter = UploadThroughputMeter()
        meter.reset(at: origin)
        var task = 0, elapsed = 0.0
        func begin(_ bytes: Int64) {
            task += 1
            meter.begin(task: task, bytes: bytes, at: origin.advanced(by: .seconds(elapsed)))
        }
        func confirm(_ bytes: Int64, after duration: Double) {
            elapsed += duration
            precondition(meter.confirm(task: task, at: origin.advanced(by: .seconds(elapsed)), sentBytes: bytes) != nil)
        }
        func rate(after duration: Double = 0) -> Double {
            meter.snapshot(at: origin.advanced(by: .seconds(elapsed + duration))).downloadBps
        }
        for _ in 0..<5 { begin(1_000_000); confirm(1_000_000, after: 1) }
        begin(4_000_000)
        for tick in 1...16 { precondition(abs(rate(after: Double(tick) / 4) - 8_000_000) < 1) }
        confirm(4_000_000, after: 4)
        begin(4_000_000)
        precondition(abs(rate(after: 6) - 32_000_000 / 6) < 1)
        confirm(4_000_000, after: 8)
        precondition(abs(rate() - 4_000_000) < 1, "A slower confirmed request must lower the measured rate")
        for _ in 0..<2 { begin(4_000_000); confirm(4_000_000, after: 2) }
        precondition(abs(rate() - 16_000_000) < 1, "A real speed increase must remain visible")
        begin(4_000_000)
        meter.progress(task: task, cumulativeBytes: 4_000_000)
        let confirmed = meter.timeline.confirmedBytes
        var previous = rate(after: 2)
        for delay in 3...60 {
            let current = rate(after: Double(delay))
            precondition(current < previous && abs(current - 32_000_000 / Double(delay)) < 1,
                         "A stalled replacement must decay despite buffered send callbacks")
            previous = current
        }
        precondition(meter.timeline.confirmedBytes == confirmed)
        print("PASS: payload-size changes preserve steady rates; genuine speed changes are measured; stalled buffered PUTs decay without crediting bytes")
    }

    @MainActor
    static func displayLifecycleChecks() async throws {
        defer { testDefaults.removePersistentDomain(forName: testSuite) }
        let (engine, _, _) = manager(running: false)
        engine.useBackgroundDownloader = false
        let model = ThroughputViewModel(manager: engine)
        model.setForegroundActive(true)
        try await Task.sleep(for: .milliseconds(20))
        precondition(model.uiTimer == nil, "An idle foreground display must not keep a refresh timer")

        var publications = 0
        let observation = model.objectWillChange.sink { publications += 1 }
        defer { observation.cancel() }
        model.refresh()
        model.refresh()
        precondition(publications == 0, "An unchanged display snapshot must not publish updates")

        engine.isRunning = true
        engine.runStartInstant = engine.clock.now
        engine.runDurationSeconds = 60
        engine.totalBytesReceived = 1_000_000
        engine.latestThroughputSnapshot = .init(downloadBps: 8_000_000, isWarmingUp: false)
        try await Task.sleep(for: .milliseconds(20))
        precondition(model.uiTimer?.timeInterval == 0.25, "A test started without a scene change must retain the existing display cadence")
        precondition(model.downloadText == ThroughputFormatting.bitsPerSecondText(8_000_000))
        precondition(model.totalTransferredText == ThroughputFormatting.gigabytesText(bytes: 1_000_000))
        let pointCount = model.graphPoints.count
        model.uiTimer?.fire()
        try await Task.sleep(for: .milliseconds(20))
        precondition(model.graphPoints.count > pointCount, "Active timer callbacks must continue updating the graph")

        let lastPoint = model.graphPoints.last!
        model.setForegroundActive(false)
        precondition(model.uiTimer == nil)
        model.refresh()
        precondition(model.graphPoints.last?.id == lastPoint.id)
        model.setForegroundActive(true)
        precondition(model.uiTimer?.timeInterval == 0.25)
        precondition(model.isWarmingUp && model.graphPoints.last?.id == lastPoint.id,
                     "Warm-up samples must leave a gap in the graph")
        engine.latestThroughputSnapshot = .init(downloadBps: 8_000_000, isWarmingUp: false)
        model.refresh()
        precondition(model.graphPoints.last?.segment != lastPoint.segment,
                     "A resumed graph must not connect points across the measurement gap")

        engine.totalBytesReceived = 2_000_000
        engine.extinguish()
        try await Task.sleep(for: .milliseconds(20))
        precondition(model.uiTimer == nil && model.graphPoints.isEmpty)
        precondition(model.totalTransferredText == ThroughputFormatting.gigabytesText(bytes: 2_000_000),
                     "Stopping must refresh final values without waiting for another timer tick")
        publications = 0
        model.refresh()
        model.setForegroundActive(true)
        precondition(publications == 0, "Stopped display values must remain quiet after foreground reconciliation")
        model.setForegroundActive(false)
        print("PASS: idle/stopped displays have no refresh timer or unchanged publications; start/stop events refresh values and preserve active 250ms graph updates")
    }

    @MainActor
    static func main() async throws {
        setbuf(stdout, nil)
        defer {
            testDefaults.removePersistentDomain(forName: testSuite)
            try? FileManager.default.removeItem(at: testRoot)
        }
        try multipathCompatibilityChecks()
        try await runPersistenceChecks()
        try await connectionRecoveryChecks()
        try await transferResponseChecks()
        try await backgroundCompletionChecks()
        let (protocolTest, _, _) = manager()
        let https = URL(string: "https://example.invalid/test")!
        protocolTest.targetURL = https
        precondition(!protocolTest.preferHTTP3 && protocolTest.makeRequest()?.assumesHTTP3Capable == false)
        protocolTest.preferHTTP3 = true
        protocolTest.resetRunState(durationMinutes: 1)
        precondition(protocolTest.makeRequest()?.assumesHTTP3Capable == true)
        protocolTest.preferHTTP3 = false
        precondition(protocolTest.makeRequest()?.assumesHTTP3Capable == true, "A run keeps its chosen HTTP/3 preference")
        protocolTest.targetURL = URL(string: "http://127.0.0.1/test")!
        precondition(protocolTest.makeRequest()?.assumesHTTP3Capable == false)
        print("PASS: automatic protocol discovery by default; HTTP/3 preference applies only to HTTPS and stays fixed during a run")
        protocolTest.targetURL = https
        protocolTest.preferHTTP3 = true
        protocolTest.disableQUIC = true
        precondition(protocolTest.makeRequest()?.assumesHTTP3Capable == true, "The transport policy changes with the next test")
        protocolTest.resetRunState(durationMinutes: 1)
        precondition(protocolTest.makeRequest()?.assumesHTTP3Capable == false)
        let tcpConfiguration = protocolTest.makeDefaultConfiguration()
        precondition(tcpConfiguration.tlsMinimumSupportedProtocolVersion == .TLSv12)
        precondition(tcpConfiguration.tlsMaximumSupportedProtocolVersion == .TLSv12)
        let tcpBackgroundConfiguration = protocolTest.makeBackgroundConfiguration()
        precondition(tcpBackgroundConfiguration.identifier?.hasSuffix(".tcp") == true)
        precondition(tcpBackgroundConfiguration.tlsMaximumSupportedProtocolVersion == .TLSv12)
        protocolTest.disableQUIC = false
        precondition(protocolTest.makeDefaultConfiguration().tlsMaximumSupportedProtocolVersion == .TLSv12)
        protocolTest.resetRunState(durationMinutes: 1)
        precondition(protocolTest.makeRequest()?.assumesHTTP3Capable == true, "The saved HTTP/3 preference applies again")
        protocolTest.preferHTTP3 = false
        print("PASS: Disable QUIC overrides the HTTP/3 hint and keeps both session types on TLS 1.2 for the run")
        try await displayLifecycleChecks()
        try await downloadAccuracyChecks()
        meterChecks()
        uploadCadenceChecks()
        testDefaults.set(false, forKey: "batteryProtectionEnabled")
        testDefaults.set(12, forKey: "parallelDownloads")
        testDefaults.set("none", forKey: "multipathService")
        testDefaults.set(true, forKey: "allowsExpensive")
        testDefaults.set(true, forKey: "useBackgroundDownloader")
        let (legacy, _, _) = manager(running: false)
        precondition(legacy.parallelDownloads == 12 && legacy.multipathService == .none && legacy.allowsExpensive && legacy.useBackgroundDownloader)
        let explicit = ShortcutSettingsPatch(batteryProtectionEnabled: true, parallelDownloads: 4,
            multipathServiceRawValue: "handover", allowsConstrained: true, allowsExpensive: false, useBackgroundDownloader: false)
        legacy.applyShortcutSettings(explicit)
        precondition(legacy.batteryProtectionEnabled && legacy.parallelDownloads == 4 && !legacy.allowsExpensive && !legacy.useBackgroundDownloader)
        precondition(legacy.session.configuration.timeoutIntervalForResource > 60)
        precondition(!legacy.session.configuration.waitsForConnectivity)
        legacy.session.invalidateAndCancel()
        testDefaults.removePersistentDomain(forName: testSuite)
        DispatchQueue.concurrentPerform(iterations: 100) { _ in
            try! ShortcutCommandStore.enqueue(ShortcutPendingCommand(kind: .configure, settings: explicit))
        }
        precondition(ShortcutCommandStore.takePendingCommands().count == 100)
        precondition(ShortcutCommandStore.takePendingCommands().isEmpty)
        print("PASS: legacy settings survive loading; explicit Shortcut resets work; concurrent enqueues retain every command; slow uploads have no 60-second resource cutoff")

        let (download, foreground, _) = manager()
        let old = HeldDataTask(90); old.taskDescription = UUID().uuidString
        download.urlSession(foreground, dataTask: old, didReceive: Data(count: 256))
        precondition(download.totalBytesReceived == 0)
        let rejected = HeldDataTask(1); rejected.taskDescription = download.currentRunID.uuidString; rejected.httpStatus = 404
        download.foregroundTransfers[1] = .init(task: rejected, lastProgressAt: download.clock.now)
        var disposition: URLSession.ResponseDisposition?
        download.urlSession(foreground, dataTask: rejected, didReceive: rejected.response!) { disposition = $0 }
        precondition(disposition == .cancel && !download.isRunning && download.totalBytesReceived == 0)
        precondition(download.measurementStore.sessions[0].totalFailureCount == 1)
        download.urlSession(foreground, dataTask: rejected, didReceive: Data(count: 256))
        precondition(download.totalBytesReceived == 0)
        print("PASS: HTTP failures stop without credit; stopped/old-run callbacks cannot change totals")

        let (background, _, daemon) = manager()
        background.transferExecutionMode = .backgroundDownload
        background.cachedBackgroundTransferStorageBudget = 1_024 * 1_024 * 1_024
        background.runParallelGoal = 24
        background.recomputeBackgroundDownloadByteCap()
        precondition(background.backgroundDownloadByteCap * 24 <= background.backgroundTransferStorageBudget)
        background.runParallelGoal = 4
        background.recomputeBackgroundDownloadByteCap()
        background.maintainBackgroundTaskPipeline()
        background.maintainBackgroundTaskPipeline()
        background.maintainBackgroundTaskPipeline()
        precondition(daemon.callbacks.count == 1)
        daemon.deliver()
        try await Task.sleep(for: .milliseconds(30))
        precondition(daemon.heldTasks.count == 4)
        background.parallelDownloads = 1
        precondition(background.effectiveParallelGoal == 4, "An active run keeps its recorded fixed concurrency")
        let task = daemon.heldTasks[0] as! HeldDownloadTask
        background.urlSession(daemon, downloadTask: task, didWriteData: 100, totalBytesWritten: 100, totalBytesExpectedToWrite: 1000)
        background.urlSession(daemon, downloadTask: task, didWriteData: 100, totalBytesWritten: 100, totalBytesExpectedToWrite: 1000)
        precondition(background.totalBytesReceived == 100)
        background.urlSession(daemon, task: task, didCompleteWithError: URLError(.timedOut))
        precondition(background.activeMeasurement!.totalFailureCount == 0,
                     "The intentional background resource deadline must not create a false transfer failure")
        background.scheduledEndDate = Date(timeIntervalSinceNow: -1)
        background.urlSession(daemon, downloadTask: task, didWriteData: 100, totalBytesWritten: 200, totalBytesExpectedToWrite: 1000)
        precondition(!background.isRunning && background.totalBytesReceived == 100)
        precondition(background.measurementStore.sessions[0].completionReason == .completed)
        try await awaitFinalSave(background)
        daemon.deliver()
        try await Task.sleep(for: .milliseconds(30))
        precondition(daemon.heldTasks.allSatisfy { ($0 as! HeldDownloadTask).cancelled })
        print("PASS: bounded background refill/storage, fixed concurrency, cumulative-byte deduplication and callback-driven deadline cancellation")

        let (orphaned, _, orphanSession) = manager(running: false)
        orphaned.useBackgroundDownloader = false
        let orphan = HeldDownloadTask(80); orphan.taskDescription = UUID().uuidString
        orphanSession.heldTasks = [orphan]
        orphaned.restorePersistedBackgroundRunIfNeeded()
        orphanSession.deliver()
        try await Task.sleep(for: .milliseconds(30))
        precondition(orphan.cancelled, "Missing metadata must still cancel orphaned background tasks")

        let (recovery, _, recoveredTasks) = manager()
        recovery.useBackgroundDownloader = true
        recovery.transferExecutionMode = .backgroundDownload
        recovery.runPrefersHTTP3 = true
        recovery.totalBytesReceived = 12345
        recovery.backgroundTaskReceivedBytes[7] = 9000
        let originalID = recovery.activeMeasurement!.id
        recovery.activeMeasurement!.appendSample(timestamp: Date(), throughputBps: 1000, totalBytes: 12345, observedInterface: "Wi-Fi", location: nil)
        recovery.persistBackgroundRunIfNeeded()
        recovery.persistCheckpointIfNeeded(force: true)
        recovery.checkpointQueue.sync {}
        let checkpointData = try Data(contentsOf: recovery.checkpointURL)
        recovery.activeMeasurement = nil
        recovery.isRunning = false
        recovery.runPrefersHTTP3 = false
        recovery.restorePersistedBackgroundRunIfNeeded()
        precondition(recovery.runPrefersHTTP3, "A recovered run keeps its original HTTP/3 preference")
        precondition(recovery.activeMeasurement?.id == originalID && recovery.totalBytesReceived == 12345)
        precondition(recovery.activeMeasurement?.samples.count == 1 && recovery.backgroundTaskReceivedBytes[7] == 9000)
        recovery.extinguish()
        try await awaitFinalSave(recovery)
        recoveredTasks.deliver()
        recovery.checkpointQueue.sync {}
        try checkpointData.write(to: recovery.checkpointURL)
        recovery.restorePersistedBackgroundRunIfNeeded()
        precondition(recovery.measurementStore.sessions[0].completionReason == .stoppedEarly,
                     "A crash before checkpoint deletion must not overwrite an already saved final result")
        recovery.checkpointQueue.sync {}
        try Data("corrupt checkpoint".utf8).write(to: recovery.checkpointURL)
        recovery.restorePersistedBackgroundRunIfNeeded()
        let preserved = try FileManager.default.contentsOfDirectory(at: testRoot, includingPropertiesForKeys: nil)
        precondition(preserved.contains { $0.lastPathComponent.hasPrefix("active-run-unreadable-") })
        print("PASS: interrupted background tests retain identity, prior samples, byte totals and per-task reconciliation counters")

        let probe = NetworkQualityMonitor(), policy = URLSessionConfiguration.ephemeral
        policy.allowsExpensiveNetworkAccess = false
        policy.allowsConstrainedNetworkAccess = false
        policy.networkServiceType = .background
        probe.start(url: URL(string: "http://127.0.0.1:1/probe")!, configuration: policy)
        precondition(probe.session?.configuration.allowsExpensiveNetworkAccess == false &&
                     probe.session?.configuration.allowsConstrainedNetworkAccess == false &&
                     probe.session?.configuration.networkServiceType == .background)
        probe.stop()
        print("PASS: probe sessions inherit payload access restrictions and traffic class; final/corrupt checkpoints preserve existing data")

        let recorder = DriveTestRecorder.shared
        let date = Date()
        recorder.latestLocationTimestamp = date
        recorder.latestLocation = MeasurementLocation(latitude: 40, longitude: -74, speedMetersPerSecond: 1, courseDegrees: 0, horizontalAccuracyMeters: 5, capturedAt: date)
        precondition(recorder.locationForMeasurement(at: date.addingTimeInterval(1)) != nil)
        precondition(recorder.locationForMeasurement(at: date.addingTimeInterval(2)) == nil)
        let active = ActiveMeasurement(sourceURL: "http://127.0.0.1/test", configuredDurationMinutes: 1,
            profileName: nil, networkSlice: "Default", multipathMode: "None", parallelDownloads: 1,
            backgroundDownloaderEnabled: false, routeRecordingEnabled: false)
        for _ in 0..<75 { active.appendFailure("test failure") }
        let result = active.completed(at: Date(), totalTransferredBytes: 0, completionReason: .completed)
        precondition(result.totalFailureCount == 75 && result.failures.count == 50)
        print("PASS: stale GPS coordinates are rejected and bounded diagnostic details preserve true failure totals")

        if CommandLine.arguments.count > 1 {
            let url = URL(string: CommandLine.arguments[1])!
            try await localProbeTiming(url)
            try await localConnectionRecovery(url.deletingLastPathComponent())
            try await liveUpload(url, expectedBps: 16_000_000, ticks: 80, settledAfter: 5)
            try await liveUpload(url.deletingLastPathComponent().appendingPathComponent("cadence"),
                                 expectedBps: 4_194_304, ticks: 96, settledAfter: 9)
            try await liveUpload(url.deletingLastPathComponent().appendingPathComponent("fast"),
                                 expectedBps: 48_000_000, ticks: 64, settledAfter: 6)
            try await slowUpload(url.deletingLastPathComponent().appendingPathComponent("slow"))
            try await rejectedRequests(url.deletingLastPathComponent())
        }
    }

    @MainActor
    static func localProbeTiming(_ url: URL) async throws {
        let monitor = NetworkQualityMonitor()
        defer { monitor.stop() }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                monitor.start(url: url)
                Thread.sleep(forTimeInterval: 1)
                continuation.resume()
            }
        }
        for _ in 0..<100 where monitor.summary.probeCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let latency = monitor.summary.latestRTTMilliseconds else {
            preconditionFailure("The local HEAD request did not report latency")
        }
        precondition(latency < 700, "Reported probe latency must exclude the one-second main queue stall")
        print("PASS: local probe reported \(latency) ms during a one-second main queue stall")
    }

    @MainActor
    static func localConnectionRecovery(_ base: URL) async throws {
        for direction in [FlamethrowerManager.TestDirection.download, .upload] {
            let manager = FlamethrowerManager()
            manager.measurementStore = MeasurementSessionStore(directory: testRoot.appendingPathComponent(UUID().uuidString))
            manager.parallelDownloads = 2
            manager.useBackgroundDownloader = false
            manager.testDirection = direction
            let component = direction == .download ? "recover-download" : "recover-upload"
            manager.ignite(url: base.appendingPathComponent(component), durationMinutes: 1)
            let runID = manager.currentRunID
            let deadline = manager.scheduledEndDate
            for _ in 0..<120 {
                try await Task.sleep(for: .milliseconds(50))
                precondition(manager.isRunning && manager.currentRunID == runID && manager.scheduledEndDate == deadline)
                if manager.totalBytesReceived >= 1_024 * 1_024 { break }
            }
            precondition(manager.activeMeasurement!.totalFailureCount > 0 && manager.totalBytesReceived >= 1_024 * 1_024,
                         "Real interrupted \(direction) requests must resume under the original test")
            print("PASS: local \(direction) resumed in the same test after dropped sockets; \(manager.totalBytesReceived) bytes measured")
            manager.extinguish()
            try await awaitFinalSave(manager)
            manager.checkpointQueue.sync {}
        }

        let manager = FlamethrowerManager()
        manager.measurementStore = MeasurementSessionStore(directory: testRoot.appendingPathComponent(UUID().uuidString))
        manager.useBackgroundDownloader = false
        manager.ignite(url: base.appendingPathComponent("encoded"), durationMinutes: 1)
        for _ in 0..<100 {
            if !manager.isRunning { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(!manager.isRunning && manager.totalBytesReceived == 0 &&
                     manager.uploadErrorMessage?.contains("encoded download") == true)
        try await awaitFinalSave(manager)
        manager.checkpointQueue.sync {}
        print("PASS: real gzip response ignoring Accept-Encoding cannot inflate measured bytes")
    }

    @MainActor
    static func liveUpload(_ url: URL, expectedBps: Double, ticks: Int, settledAfter: Double) async throws {
        let manager = FlamethrowerManager()
        manager.measurementStore = MeasurementSessionStore(directory: testRoot.appendingPathComponent(UUID().uuidString))
        manager.parallelDownloads = 2
        manager.testDirection = .upload
        manager.setForegroundMetricsActive(true)
        manager.ignite(url: url, durationMinutes: 1)
        var peak = 0.0
        var settledRates: [Double] = []
        let start = ContinuousClock().now
        for _ in 0..<ticks {
            try await Task.sleep(for: .milliseconds(250))
            manager.sampleThroughput()
            precondition(manager.isRunning)
            peak = max(peak, manager.latestThroughputSnapshot.downloadBps)
            if start.duration(to: ContinuousClock().now) >= .seconds(settledAfter) {
                settledRates.append(manager.latestThroughputSnapshot.downloadBps)
            }
        }
        manager.extinguish()
        try await awaitFinalSave(manager)
        let summary = manager.measurementStore.sessions[0]
        let full = try manager.measurementStore.loadSession(summary)
        let average = Double(full.totalTransferredBytes) * 8 / full.elapsedDurationSeconds!
        print("LOCAL PUT \(url.lastPathComponent): confirmed bytes=\(full.totalTransferredBytes), peak/average Mbps=\(peak / 1e6)/\(average / 1e6), steady min/max Mbps=\(settledRates.min()! / 1e6)/\(settledRates.max()! / 1e6)")
        precondition(full.totalTransferredBytes > 0 && peak < expectedBps * 1.1 && average > expectedBps * 0.75,
                     "Two server-paced 8 Mbps streams must not produce a startup spike above their combined rate")
        precondition(settledRates.allSatisfy { $0 > expectedBps * 0.90 && $0 < expectedBps * 1.1 },
                     "Constant server goodput must not rhythmically collapse between confirmations")
        precondition(full.samples.allSatisfy { $0.throughputBps < expectedBps * 1.1 })
        if url.lastPathComponent == "fast" {
            precondition(full.connectionTelemetry.contains { $0.requestBodyBytes >= 4 * 1_024 * 1_024 },
                         "The real upload path must stay steady while adaptive payload sizes increase")
        }
        manager.checkpointQueue.sync {}
    }

    @MainActor
    static func slowUpload(_ url: URL) async throws {
        let manager = FlamethrowerManager()
        manager.measurementStore = MeasurementSessionStore(directory: testRoot.appendingPathComponent("slow"))
        manager.parallelDownloads = 1
        manager.testDirection = .upload
        manager.setForegroundMetricsActive(true)
        manager.ignite(url: url, durationMinutes: 2)
        var peak = 0.0
        var confirmedRates: [Double] = []
        for _ in 0..<280 {
            try await Task.sleep(for: .milliseconds(250))
            manager.sampleThroughput()
            precondition(manager.isRunning, "A healthy PUT lasting over 60 seconds must not terminate the test")
            peak = max(peak, manager.latestThroughputSnapshot.downloadBps)
            if manager.totalBytesReceived > 0 { confirmedRates.append(manager.latestThroughputSnapshot.downloadBps) }
        }
        manager.extinguish()
        try await awaitFinalSave(manager)
        let full = try manager.measurementStore.loadSession(manager.measurementStore.sessions[0])
        precondition(full.totalTransferredBytes == 1_024 * 1_024 && full.failures.isEmpty && peak < 160_000)
        precondition(full.samples.filter { $0.throughputBps > 0 }.count > 50,
                     "A delayed confirmation must backfill saved samples rather than create one huge spike")
        precondition(confirmedRates.count > 12 && confirmedRates.allSatisfy { $0 > 120_000 && $0 < 140_000 },
                     "Long requests must not cause the live rate to collapse between confirmations")
        precondition(full.samples.last!.throughputBps == 0,
                     "History must not extrapolate the live observation into an unconfirmed final request")
        print("PASS: real 64-second PUT: no timeout/spike/sawtooth; confirmed bytes=\(full.totalTransferredBytes); steady min/max Mbps=\(confirmedRates.min()! / 1e6)/\(confirmedRates.max()! / 1e6)")
        manager.checkpointQueue.sync {}
    }

    @MainActor
    static func rejectedRequests(_ base: URL) async throws {
        for direction in [FlamethrowerManager.TestDirection.upload, .download] {
            let manager = FlamethrowerManager()
            manager.measurementStore = MeasurementSessionStore(directory: testRoot.appendingPathComponent(UUID().uuidString))
            manager.testDirection = direction
            manager.ignite(url: base.appendingPathComponent("reject"), durationMinutes: 1)
            for _ in 0..<100 {
                if !manager.isRunning && !manager.isStarting { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            precondition(!manager.isRunning && manager.totalBytesReceived == 0)
            precondition(manager.measurementStore.sessions[0].totalFailureCount == 1)
            manager.checkpointQueue.sync {}
        }
        print("PASS: real HTTP upload/download failures stop and credit zero bytes")
    }
}
