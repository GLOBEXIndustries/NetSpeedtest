
@main
private struct HistoryPersistenceChecks {
    static func check(_ condition: Bool, _ message: String = "", line: UInt = #line) {
        guard condition else {
            fputs("FAIL at line \(line): \(message)\n", stderr)
            exit(1)
        }
    }

    static let baseDate = Date(timeIntervalSince1970: 1_780_000_000)

    static func makeSession(sampleCount: Int = 3) -> MeasurementSession {
        let run = ActiveMeasurement(sourceURL: "https://example.invalid/history-check", configuredDurationMinutes: 1_440,
            profileName: nil, networkSlice: "Default", multipathMode: "None", parallelDownloads: 1,
            backgroundDownloaderEnabled: false, routeRecordingEnabled: true)
        for index in 0..<sampleCount {
            let timestamp = baseDate.addingTimeInterval(Double(index))
            run.appendSample(timestamp: timestamp, throughputBps: 100_000_000, totalBytes: Int64(index * 12_500_000),
                observedInterface: "Cellular", location: MeasurementLocation(latitude: 40, longitude: -74,
                    speedMetersPerSecond: 10, courseDegrees: 0, horizontalAccuracyMeters: 5, capturedAt: timestamp))
        }
        return run.completed(at: Date(), totalTransferredBytes: 10, completionReason: .completed)
    }

    @MainActor
    static func main() async throws {
        setbuf(stdout, nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("history-checks-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let preciseRun = ActiveMeasurement(sourceURL: "https://example.invalid/duration", configuredDurationMinutes: 1,
            profileName: "HTTP PUT Upload", networkSlice: "Default", multipathMode: "None", parallelDownloads: 1,
            backgroundDownloaderEnabled: false, routeRecordingEnabled: false)
        let precise = preciseRun.completed(at: preciseRun.startedAt.addingTimeInterval(0.25),
            totalTransferredBytes: 250_000, completionReason: .stoppedEarly)
        let preciseRestored = try decoder.decode(MeasurementSession.self, from: encoder.encode(precise))
        check(preciseRestored.elapsedDurationSeconds == 0.25,
              "Subsecond average throughput must not be lost to ISO8601 date rounding")
        check(Double(preciseRestored.totalTransferredBytes) * 8 / preciseRestored.elapsedDurationSeconds! == 8_000_000)
        print("PASS: precise elapsed duration survives history encoding for accurate upload averages")

        let checkpointRun = ActiveMeasurement(sourceURL: "https://example.invalid/checkpoint", configuredDurationMinutes: 1,
            profileName: nil, networkSlice: "Default", multipathMode: "None", parallelDownloads: 1,
            backgroundDownloaderEnabled: false, routeRecordingEnabled: false, startedAt: baseDate)
        for second in 0...2 {
            checkpointRun.appendSample(timestamp: baseDate.addingTimeInterval(Double(second)),
                throughputBps: second == 0 ? 100_000_000 : 10_000_000, totalBytes: Int64(second * 1_250_000),
                observedInterface: "Cellular", location: nil)
        }
        checkpointRun.backfillThroughput(from: baseDate.addingTimeInterval(1), origin: baseDate) { _ in 80_000_000 }
        let checkpoint = checkpointRun.completed(at: baseDate.addingTimeInterval(2), totalTransferredBytes: 2_500_000,
            completionReason: .interrupted, checkpoint: true)
        let completed = checkpointRun.completed(at: baseDate.addingTimeInterval(2), totalTransferredBytes: 2_500_000,
            completionReason: .completed)
        check(checkpoint.timeBelowThresholdSeconds == 0 && completed.timeBelowThresholdSeconds == 0,
              "Backfill must correct the running duration before either checkpoint or completion")
        check(checkpoint.medianThroughputBps == 0 && checkpoint.p95ThroughputBps == 0)
        check(completed.medianThroughputBps == 80_000_000 && completed.p95ThroughputBps == 100_000_000)
        check(checkpoint.samples == checkpointRun.samples && completed.samples == checkpointRun.samples,
              "Checkpoint and completion must preserve every corrected sample")
        let restoredCheckpoint = try decoder.decode(MeasurementSession.self, from: encoder.encode(checkpoint))
        check(restoredCheckpoint.samples == checkpoint.samples && restoredCheckpoint.timeBelowThresholdSeconds == 0)
        try checkLongRunStatistics()
        print("PASS: chronological compaction, weighted long-run percentiles, backfilled duration, and checkpoint restore")

        // Reproduce the actual old 48 MiB boundary, not a reduced test limit.
        let capacityDirectory = root.appendingPathComponent("capacity")
        let capacity = MeasurementSessionStore(directory: capacityDirectory)
        var resultIDs: [UUID] = []
        for _ in 0..<3 {
            let session = makeSession(sampleCount: 86_401)
            check(capacity.save(session), "A new result must not be rejected because older tests exist")
            resultIDs.append(session.id)
        }
        let small = makeSession()
        check(capacity.save(small))
        let files = try FileManager.default.contentsOfDirectory(at: capacityDirectory.appendingPathComponent("MeasurementSessions"), includingPropertiesForKeys: [.fileSizeKey])
        let totalBytes = try files.reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        check(totalBytes > 48 * 1_024 * 1_024)
        let relaunched = MeasurementSessionStore(directory: capacityDirectory)
        relaunched.reload()
        check(relaunched.sessions.count == 4 && relaunched.saveError == nil)
        check(relaunched.sessions.allSatisfy { $0.samples.isEmpty && $0.connectionTelemetry.isEmpty }, "History must load summaries, not all raw points")
        let full = try relaunched.loadSession(relaunched.sessions.first { $0.id == resultIDs[1] }!)
        check(full.samples.count == 86_401 && full.routePointCount == 86_401)
        let exportedURL = try relaunched.export(relaunched.sessions.first { $0.id == small.id }!, as: .json)
        defer { try? FileManager.default.removeItem(at: exportedURL) }
        check(try decoder.decode(MeasurementSession.self, from: Data(contentsOf: exportedURL)).samples.count == 3)
        print("PASS: \(totalBytes) bytes of history, another new test, cold reload, and full-detail export")

        // Migrate the old combined file and an overflow archive without losing either.
        let migrationDirectory = root.appendingPathComponent("migration")
        try FileManager.default.createDirectory(at: migrationDirectory, withIntermediateDirectories: true)
        let legacy = makeSession()
        let archived = makeSession()
        let legacyData = try encoder.encode([legacy])
        let originalURL = migrationDirectory.appendingPathComponent("measurement-sessions.json")
        try legacyData.write(to: originalURL)
        try encoder.encode([archived]).write(to: migrationDirectory.appendingPathComponent("measurement-sessions.oversized-old.json"))
        let migrated = MeasurementSessionStore(directory: migrationDirectory)
        migrated.reload()
        check(Set(migrated.sessions.map(\.id)) == Set([legacy.id, archived.id]))
        let migrationFiles = try FileManager.default.contentsOfDirectory(at: migrationDirectory, includingPropertiesForKeys: nil)
        let backup = migrationFiles.first { $0.lastPathComponent.hasPrefix("measurement-sessions.migrated-") }!
        check(try Data(contentsOf: backup) == legacyData)
        migrated.reload()
        check(migrated.sessions.count == 2)
        let archiveData = try migrated.historyArchiveData()
        let imported = MeasurementSessionStore(directory: root.appendingPathComponent("imported"))
        check(try imported.importHistoryArchive(data: archiveData).importedSessionCount == 2)
        check(try imported.importHistoryArchive(data: archiveData).duplicateSessionCount == 2)
        print("PASS: legacy migration, preserved original bytes, overflow recovery, archive round trip and deduplication")

        // A corrupt/missing summary must never hide an otherwise intact full result.
        let summaryFile = migrationDirectory.appendingPathComponent("MeasurementSessions/\(legacy.id.uuidString.lowercased()).summary.json")
        try Data("broken summary".utf8).write(to: summaryFile)
        migrated.reload()
        check(migrated.sessions.count == 2)
        let recovered = try migrated.loadSession(migrated.sessions.first { $0.id == legacy.id }!)
        check(recovered.samples.count == 3)
        try await checkBackgroundSaving(in: root.appendingPathComponent("background-saving"))
        try checkRecoveryCopyPurge(in: root.appendingPathComponent("purge"))
        print("PASS: summary recovery reads the durable session file")

        let partialDirectory = root.appendingPathComponent("partial-legacy")
        try FileManager.default.createDirectory(at: partialDirectory, withIntermediateDirectories: true)
        let validRecord = try JSONSerialization.jsonObject(with: encoder.encode(legacy))
        let mixedData = try JSONSerialization.data(withJSONObject: [validRecord, ["invalid": true]])
        try mixedData.write(to: partialDirectory.appendingPathComponent("measurement-sessions.json"))
        let partialStore = MeasurementSessionStore(directory: partialDirectory)
        partialStore.reload()
        check(partialStore.sessions.count == 1 && partialStore.loadWarning != nil)
        check(partialStore.save(makeSession()))
        partialStore.reload()
        check(partialStore.sessions.count == 2 && partialStore.loadWarning != nil)
        check((try? partialStore.prepareHistoryBackup()) == nil, "Incomplete legacy recovery must remain visible across reloads")
        partialStore.delete(legacy)
        partialStore.reload()
        check(!partialStore.sessions.contains { $0.id == legacy.id }, "A partially damaged migration must not resurrect explicit deletions")
        print("PASS: a damaged legacy record does not hide healthy old or new tests")

        // Force a real filesystem write error. Reload must retain both result and warning.
        let failureDirectory = root.appendingPathComponent("failed-write")
        try FileManager.default.createDirectory(at: failureDirectory, withIntermediateDirectories: true)
        let blocker = failureDirectory.appendingPathComponent("MeasurementSessions")
        try Data("not a directory".utf8).write(to: blocker)
        let failedStore = MeasurementSessionStore(directory: failureDirectory)
        let pending = makeSession()
        check(!failedStore.save(pending))
        check(failedStore.saveError != nil && failedStore.sessions.count == 1)
        failedStore.reload()
        check(failedStore.saveError != nil && failedStore.sessions.count == 1)
        check(try failedStore.loadSession(failedStore.sessions[0]).samples.count == 3)
        try FileManager.default.removeItem(at: blocker)
        failedStore.retryUnsavedSessions()
        check(failedStore.saveError == nil)
        let afterRetry = MeasurementSessionStore(directory: failureDirectory)
        afterRetry.reload()
        check(afterRetry.sessions.count == 1 && afterRetry.sessions[0].id == pending.id)
        print("PASS: disk failure preserves the result and visible error; retry survives relaunch")

        // Encoding errors must be visible too, rather than being misreported as capacity.
        var invalid = makeSession()
        invalid.samples[0].location = MeasurementLocation(latitude: .infinity, longitude: -74,
            speedMetersPerSecond: nil, courseDegrees: nil, horizontalAccuracyMeters: nil)
        check(!afterRetry.save(invalid) && afterRetry.saveError != nil)
        afterRetry.reload()
        check(afterRetry.sessions.contains { $0.id == invalid.id })
        afterRetry.delete(invalid)
        check(afterRetry.saveError == nil)
        migrated.deleteAll()
        migrated.reload()
        check(migrated.sessions.isEmpty, "Deleted results must not reappear from migration backups")
        print("PASS: encoding errors are surfaced and explicit deletions survive reload")
    }

    static func checkLongRunStatistics() throws {
        let run = ActiveMeasurement(sourceURL: "https://example.invalid/long-checkpoint", configuredDurationMinutes: 1440,
            profileName: nil, networkSlice: "Default", multipathMode: "None", parallelDownloads: 1,
            backgroundDownloaderEnabled: true, routeRecordingEnabled: false, startedAt: baseDate)
        let step = 1.00001
        let count = 86_405
        var below = 0.0
        for index in 0..<count {
            let date = baseDate.addingTimeInterval(Double(index) * step)
            let rate: Double
            if index < 12_000 && !index.isMultiple(of: 2) {
                rate = 120_000_000
            } else if index < 14_000 || !index.isMultiple(of: 2) || index >= 82_000 {
                rate = 10_000_000
            } else {
                rate = 70_000_000
            }
            if index > 0 && rate < 50_000_000 {
                below += date.timeIntervalSince(baseDate.addingTimeInterval(Double(index - 1) * step))
            }
            run.appendSample(timestamp: date, throughputBps: rate, totalBytes: 0, observedInterface: "Wi-Fi", location: nil)
        }
        let end = baseDate.addingTimeInterval(Double(count - 1) * step)
        check(run.samples.count < count, "The test must actually compact")
        let checkpoint = run.completed(at: end, totalTransferredBytes: 0, completionReason: .interrupted, checkpoint: true)
        let reopened = try JSONDecoder().decode(MeasurementSession.self, from: JSONEncoder().encode(checkpoint))
        let resumed = ActiveMeasurement(restoring: reopened)
        let measured = resumed.completed(at: end, totalTransferredBytes: 0, completionReason: .completed)
        check(abs(measured.timeBelowThresholdSeconds - below) < 0.001)
        check(measured.medianThroughputBps == 10_000_000 && measured.p95ThroughputBps == 120_000_000,
              "Retained chart points alone would give both percentiles a different answer")
        check(measured.statisticsCheckpoint == nil && measured.historySummary.statisticsCheckpoint == nil,
              "Result files and summary caches should not retain recovery-only statistics")
        resumed.backfillThroughput(from: end, origin: baseDate) { _ in 75_000_000 }
        let corrected = resumed.completed(at: end, totalTransferredBytes: 0, completionReason: .completed)
        check(abs(corrected.timeBelowThresholdSeconds - (below - step)) < 0.001)
        check(corrected.medianThroughputBps == measured.medianThroughputBps &&
            corrected.p95ThroughputBps == measured.p95ThroughputBps)
    }

    @MainActor
    static func checkBackgroundSaving(in directory: URL) async throws {
        let store = MeasurementSessionStore(directory: directory)
        var settled: [UUID] = []
        store.onResultSettled = { settled.append($0) }
        let session = makeSession()
        let sidecar = directory.appendingPathComponent("MeasurementSessions/\(session.id.uuidString.lowercased()).summary.json")
        try FileManager.default.createDirectory(at: sidecar, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: sidecar.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: sidecar.path) }
        let saved = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            store.saveInBackground(session) { continuation.resume(returning: $0) }
            check(store.sessions.contains { $0.id == session.id } && !store.hasDurableResult(session.id))
            check(store.hasPendingResult(session.id) && settled.isEmpty)
            check((try? store.loadSession(store.sessions[0]).samples.count) == 3,
                  "A queued save must remain openable while its raw file is prepared")
        }
        check(saved && store.hasDurableResult(session.id) && store.saveError == nil,
              "A summary-only write failure must not turn a durable result into a failed save")
        check(!store.hasPendingResult(session.id) && settled == [session.id])
        let reopen = MeasurementSessionStore(directory: directory)
        reopen.reload()
        check(reopen.sessions.first?.id == session.id)
        check(try reopen.loadSession(reopen.sessions[0]).samples.count == 3)

        let removed = makeSession()
        _ = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            store.saveInBackground(removed) { continuation.resume(returning: $0) }
            store.delete(removed)
        }
        check(!store.hasDurableResult(removed.id) && !store.sessions.contains { $0.id == removed.id },
              "A queued result must not reappear after deletion")
        check(!store.hasPendingResult(removed.id) && settled == [session.id, removed.id])
        print("PASS: asynchronous saves expose pending results, tolerate disposable cache failure, and honor concurrent deletion")
    }

    @MainActor
    static func checkRecoveryCopyPurge(in directory: URL) throws {
        let history = directory.appendingPathComponent("history")
        let temporary = directory.appendingPathComponent("prepared-exports")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let store = MeasurementSessionStore(directory: history, exportTemporaryDirectory: temporary)
        let session = makeSession()
        check(store.save(session))
        let preparedTest = try store.export(session, as: .geoJSON)
        let backupDirectory = temporary.appendingPathComponent("history-export-\(UUID().uuidString)")
        let undoDirectory = history.appendingPathComponent("GPSCleanupUndo")
        try FileManager.default.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: undoDirectory, withIntermediateDirectories: true)
        let legacy = history.appendingPathComponent("measurement-sessions.migrated-\(UUID().uuidString).json")
        let checkpoint = history.appendingPathComponent("active-run.json")
        let externalBackup = directory.appendingPathComponent("kept.netspeedtestbackup")
        let unownedTemporary = temporary.appendingPathComponent("net-speedtest-other.csv")
        let sessionsDirectory = history.appendingPathComponent("MeasurementSessions")
        let orphanedSave = sessionsDirectory.appendingPathComponent(".pending-\(UUID().uuidString).json")
        let unrelatedHiddenFile = sessionsDirectory.appendingPathComponent(".pending-not-a-save.json")
        for file in [legacy, checkpoint, externalBackup, unownedTemporary, orphanedSave, unrelatedHiddenFile] {
            try Data([1]).write(to: file)
        }
        try store.purgeLocalRecoveryCopies()
        for file in [legacy, preparedTest, backupDirectory, undoDirectory, orphanedSave] {
            check(!FileManager.default.fileExists(atPath: file.path))
        }
        for file in [checkpoint, externalBackup, unownedTemporary, unrelatedHiddenFile] {
            check(FileManager.default.fileExists(atPath: file.path))
        }
        check(store.hasDurableResult(session.id) && store.sessions.count == 1)
        print("PASS: deliberate purge removes app-owned recovery copies and prepared exports within scope")
    }
}
