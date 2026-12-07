extension TransferEngineChecks {
    @MainActor
    static func transferResponseChecks() async throws {
        let (manager, foreground, _) = Self.manager()
        manager.runParallelGoal = 2
        manager.maintainForegroundTaskPipeline()
        let identity = manager.currentRunID
        let temporaryFailure = foreground.heldTasks[0] as! HeldDataTask
        let healthy = foreground.heldTasks[1] as! HeldDataTask
        temporaryFailure.httpStatus = 503
        temporaryFailure.responseHeaders = ["Retry-After": "5"]
        manager.urlSession(foreground, dataTask: temporaryFailure, didReceive: temporaryFailure.response!) {
            precondition($0 == .cancel)
        }
        manager.urlSession(foreground, dataTask: healthy, didReceive: Data(count: 4_096))
        manager.maintainForegroundTaskPipeline()
        precondition(manager.currentRunID == identity && manager.isRunning && !healthy.cancelled &&
                     manager.foregroundTransfers.count == 1 && manager.totalBytesReceived == 4_096 &&
                     foreground.heldTasks.count == 2 && manager.clock.now.duration(to: manager.serverRetryAt!) > .seconds(4))
        precondition(FlamethrowerManager.retryAfterDelay("Tue, 14 Nov 2023 22:13:25 GMT",
            now: Date(timeIntervalSince1970: 1_700_000_000)) == 5)
        manager.serverRetryAt = manager.clock.now.advanced(by: .seconds(-1))
        manager.maintainForegroundTaskPipeline()
        precondition(foreground.heldTasks.count == 3 && manager.foregroundTransfers.count == 2)
        manager.extinguish()
        try await awaitFinalSave(manager)

        let (empty, emptySession, _) = Self.manager()
        empty.runParallelGoal = 1
        empty.maintainForegroundTaskPipeline()
        for status in [200, 204, 205] {
            let task = emptySession.heldTasks.last as! HeldDataTask
            task.httpStatus = status
            empty.urlSession(emptySession, dataTask: task, didReceive: task.response!) {
                precondition($0 == (status == 200 ? .allow : .cancel))
            }
            empty.urlSession(emptySession, task: task, didCompleteWithError: nil)
            if empty.isRunning {
                let then = emptySession.heldTasks.count
                empty.maintainForegroundTaskPipeline()
                precondition(emptySession.heldTasks.count == then, "Empty replies must back off before any replacement")
                empty.serverRetryAt = empty.clock.now.advanced(by: .seconds(-1))
                empty.maintainForegroundTaskPipeline()
            }
        }
        precondition(!empty.isRunning && empty.totalBytesReceived == 0 &&
                     empty.measurementStore.sessions.first?.completionReason == .transferFailed)
        try await awaitFinalSave(empty)

        let (terminal, terminalSession, _) = Self.manager()
        terminal.maintainForegroundTaskPipeline()
        terminal.urlSession(terminalSession, task: terminalSession.heldTasks[0],
                            didCompleteWithError: URLError(.serverCertificateUntrusted))
        precondition(!terminal.isRunning && terminal.measurementStore.sessions.first?.completionReason == .transferFailed)
        try await awaitFinalSave(terminal)

        let (expired, _, _) = Self.manager()
        expired.scheduledEndDate = Date(timeIntervalSinceNow: -1)
        expired.handleRunStateTick()
        precondition(expired.measurementStore.sessions.first?.completionReason == .transferFailed)
        try await awaitFinalSave(expired)
        print("PASS: retryable HTTP preserves healthy streams and honors Retry-After; empty replies back off; terminal and zero-byte outcomes are failed")
    }

    @MainActor
    static func backgroundCompletionChecks() async throws {
        let (manager, _, daemon) = Self.manager()
        manager.transferExecutionMode = .backgroundDownload
        var refillResults: [Bool] = []
        var wakeCalls = 0
        manager.reconnectBackgroundSessionIfNeeded(identifier: FlamethrowerManager.backgroundSessionIdentifier) {
            wakeCalls += 1
        }
        manager.maintainBackgroundTaskPipeline { refillResults.append($0) }
        manager.maintainBackgroundTaskPipeline { refillResults.append($0) }
        manager.urlSessionDidFinishEvents(forBackgroundURLSession: daemon)
        precondition(daemon.callbacks.count == 1 && daemon.heldTasks.isEmpty &&
                     refillResults.isEmpty && wakeCalls == 0, "Refill waiters and wake completion wait until tasks are queued")
        daemon.deliver()
        try await Task.sleep(for: .milliseconds(35))
        precondition(daemon.heldTasks.count == 4 && refillResults == [true, true] && wakeCalls == 1)

        let rejected = daemon.heldTasks[0] as! HeldDownloadTask
        rejected.httpStatus = 429
        rejected.responseHeaders = ["Retry-After": "5"]
        manager.urlSession(daemon, downloadTask: rejected, didWriteData: 100, totalBytesWritten: 100, totalBytesExpectedToWrite: 100)
        manager.urlSession(daemon, task: rejected, didCompleteWithError: URLError(.cancelled))
        let runningPeer = daemon.heldTasks[1] as! HeldDownloadTask
        manager.urlSession(daemon, downloadTask: runningPeer, didWriteData: 200, totalBytesWritten: 200, totalBytesExpectedToWrite: 400)
        precondition(manager.isRunning && !runningPeer.cancelled && manager.totalBytesReceived == 200 &&
                     manager.activeMeasurement?.totalFailureCount == 1 && daemon.callbacks.isEmpty,
                     "The daemon honors the same server backoff and never credits an error body")
        precondition(manager.loadPersistedBackgroundRun()?.serverRetryNotBefore?.timeIntervalSinceNow ?? 0 > 4)
        let activeID = manager.currentRunID
        manager.persistCheckpointIfNeeded(force: true)
        manager.checkpointQueue.sync {}
        manager.serverRetryAt = nil
        manager.isRunning = false
        manager.restorePersistedBackgroundRunIfNeeded()
        precondition(manager.currentRunID == activeID && manager.isRunning &&
                     (manager.serverRetryAt.map { $0 > manager.clock.now } ?? false) && daemon.callbacks.isEmpty,
                     "The background run must restore the server's outstanding backoff")
        manager.serverRetryAt = manager.clock.now.advanced(by: .seconds(-1))
        manager.maintainBackgroundTaskPipeline()
        daemon.deliver()
        try await Task.sleep(for: .milliseconds(35))
        precondition(daemon.heldTasks.count == 5)

        manager.reconnectBackgroundSessionIfNeeded(identifier: FlamethrowerManager.backgroundSessionIdentifier) {
            wakeCalls += 1
        }
        manager.maintainBackgroundTaskPipeline { refillResults.append($0) }
        manager.checkpointQueue.suspend()
        manager.extinguish()
        precondition(refillResults == [true, true, false])
        manager.urlSessionDidFinishEvents(forBackgroundURLSession: HeldSession())
        precondition(wakeCalls == 1)
        manager.urlSessionDidFinishEvents(forBackgroundURLSession: daemon)
        manager.urlSessionDidFinishEvents(forBackgroundURLSession: daemon)
        precondition(wakeCalls == 1, "A terminal wake must allow its queued checkpoint to run")
        manager.checkpointQueue.resume()
        daemon.deliver()
        for _ in 0..<200 where wakeCalls < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(wakeCalls == 2 && refillResults == [true, true, false],
                     "The old session must finish its wake callback exactly once even after it is replaced")
        try await awaitFinalSave(manager)
        print("PASS: daemon backoff preserves healthy streams; refill completes once for every waiter; late old-session wake completes once")
    }
}
