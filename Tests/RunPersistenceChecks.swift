extension TransferEngineChecks {
    @MainActor
    static func awaitFinalSave(_ engine: FlamethrowerManager) async throws {
        for _ in 0..<300 where engine.isFinishing {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(!engine.isFinishing, "The final save must release the next test")
    }

    @MainActor
    static func runPersistenceChecks() async throws {
        let (engine, _, _) = manager()
        engine.useBackgroundDownloader = true
        engine.allowsExpensive = true
        engine.runSettings = engine.preferredSettings
        engine.transferExecutionMode = .backgroundDownload
        engine.totalBytesReceived = 4_096
        let source = engine.targetURL!
        let history = engine.measurementStore
        let resultID = engine.activeMeasurement!.id
        engine.persistBackgroundRunIfNeeded()
        engine.persistCheckpointIfNeeded(force: true)
        engine.checkpointQueue.sync {}

        engine.applyShortcutSettings(ShortcutSettingsPatch(parallelDownloads: 12, allowsExpensive: false,
                                                            useBackgroundDownloader: false))
        let status = ShortcutCommandStore.loadStatusSnapshot()!
        precondition(status.isRunning && status.useBackgroundDownloader && status.parallelDownloads == 4 && status.allowsExpensive)
        precondition(engine.parallelDownloads == 12 && !engine.useBackgroundDownloader && engine.loadPersistedBackgroundRun() != nil)
        precondition(engine.makeBackgroundConfiguration().allowsExpensiveNetworkAccess)

        let (restored, _, daemon) = manager(running: false)
        restored.measurementStore = history
        restored.restorePersistedBackgroundRunIfNeeded()
        precondition(restored.isRunning && restored.activeMeasurement?.id == resultID &&
                     restored.effectiveParallelGoal == 4 && !restored.useBackgroundDownloader)
        precondition(restored.makeBackgroundConfiguration().allowsExpensiveNetworkAccess)
        restored.extinguish()
        precondition(restored.isFinishing && !restored.isRunning && history.sessions.first?.id == resultID)
        restored.ignite(url: source, durationMinutes: 1)
        precondition(!restored.isRunning, "A new run must wait for the only recovery checkpoint to become expendable")
        daemon.deliver()
        try await awaitFinalSave(restored)
        restored.checkpointQueue.sync {}
        precondition(history.hasDurableResult(resultID) && !FileManager.default.fileExists(atPath: restored.checkpointURL.path))

        let (previousDesktopRun, _, _) = manager()
        previousDesktopRun.totalBytesReceived = 8_192
        let previousID = previousDesktopRun.activeMeasurement!.id
        let desktopHistory = previousDesktopRun.measurementStore
        previousDesktopRun.persistCheckpointIfNeeded(force: true)
        previousDesktopRun.checkpointQueue.sync {}
        let (desktop, _, _) = manager(running: false)
        desktop.measurementStore = desktopHistory
        desktop.processPendingShortcutCommandsIfNeeded()
        precondition(desktopHistory.sessions.first?.id == previousID &&
                     desktopHistory.sessions.first?.completionReason == .interrupted &&
                     desktopHistory.sessions.first?.totalTransferredBytes == 8_192)
        desktop.checkpointQueue.sync {}

        let (unsaved, _, _) = manager()
        let blockedStorage = testRoot.appendingPathComponent(UUID().uuidString)
        try Data().write(to: blockedStorage)
        unsaved.measurementStore = MeasurementSessionStore(directory: blockedStorage)
        let unsavedID = unsaved.activeMeasurement!.id
        unsaved.totalBytesReceived = 16_384
        unsaved.extinguish()
        try await awaitFinalSave(unsaved)
        precondition(unsaved.measurementStore.hasPendingResult(unsavedID))
        unsaved.restorePersistedBackgroundRunIfNeeded(allowBackgroundResume: false)
        precondition(unsaved.measurementStore.sessions.first?.completionReason == .stoppedEarly,
                     "Reactivation must preserve the final in-memory result when its save failed")

        try FileManager.default.removeItem(at: blockedStorage)
        unsaved.measurementStore.retryUnsavedSessionsInBackground()
        for _ in 0..<300 where unsaved.measurementStore.hasPendingResult(unsavedID) {
            try await Task.sleep(for: .milliseconds(10))
        }
        unsaved.checkpointQueue.sync {}
        precondition(unsaved.measurementStore.hasDurableResult(unsavedID) &&
                     !FileManager.default.fileExists(atPath: unsaved.checkpointURL.path),
                     "Retry Saving must retire the matching checkpoint so a later Clear cannot resurrect it")

        let (longRun, _, _) = manager()
        precondition(longRun.checkpointInterval(sampleCount: 0) == .seconds(5) &&
                     longRun.checkpointInterval(sampleCount: 86_400) == .seconds(30))
        longRun.totalBytesReceived = 100
        longRun.persistCheckpointIfNeeded()
        longRun.totalBytesReceived = 200
        longRun.lastCheckpointAt = longRun.clock.now.advanced(by: .seconds(-60))
        longRun.persistCheckpointIfNeeded()
        longRun.checkpointQueue.sync {}
        let checkpoint = try JSONDecoder().decode(FlamethrowerManager.RunCheckpoint.self,
                                                  from: Data(contentsOf: longRun.checkpointURL))
        precondition(checkpoint.measurement.totalTransferredBytes == 100,
                     "Scheduled checkpoint work must not accumulate while a write is in flight")
        longRun.removeCheckpoint()
        longRun.checkpointQueue.sync {}

        var newerStatus = status
        newerStatus.totalTransferredBytes += 5_000
        ShortcutCommandStore.saveStatusSnapshot(status)
        let storedStatus = testDefaults.data(forKey: ShortcutCommandStore.statusSnapshotKey)
        ShortcutCommandStore.saveStatusSnapshot(newerStatus, force: false)
        precondition(ShortcutCommandStore.loadStatusSnapshot()?.totalTransferredBytes == newerStatus.totalTransferredBytes)
        precondition(testDefaults.data(forKey: ShortcutCommandStore.statusSnapshotKey) == storedStatus)
        ShortcutCommandStore.liveStatus = nil
        newerStatus.recordedAt = Date().addingTimeInterval(-31)
        testDefaults.set(try JSONEncoder().encode(newerStatus), forKey: ShortcutCommandStore.statusSnapshotKey)
        precondition(ShortcutCommandStore.loadStatusSnapshot()?.isStale == true)
        print("PASS: active run settings, desktop checkpoint salvage, async final save, adaptive checkpoint writes and fresh Shortcut status")
    }
}
