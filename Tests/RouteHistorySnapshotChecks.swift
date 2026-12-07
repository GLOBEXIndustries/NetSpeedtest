@main
private struct RouteHistorySnapshotChecks {
    static func check(_ condition: Bool, _ message: String, line: UInt = #line) {
        guard condition else {
            fputs("FAIL at line \(line): \(message)\n", stderr)
            exit(1)
        }
    }

    static func makeSession(withLocations: Bool = true) -> MeasurementSession {
        let run = ActiveMeasurement(
            sourceURL: "https://example.invalid/route-snapshot", configuredDurationMinutes: 5,
            profileName: nil, networkSlice: "Default", multipathMode: "None", parallelDownloads: 1,
            backgroundDownloaderEnabled: false, routeRecordingEnabled: withLocations
        )
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0..<3 {
            let timestamp = base.addingTimeInterval(Double(index))
            run.appendSample(
                timestamp: timestamp, throughputBps: 100_000_000, totalBytes: Int64(index * 1_000_000),
                observedInterface: "Cellular",
                location: withLocations ? MeasurementLocation(
                    latitude: 40 + Double(index) / 10_000, longitude: -74,
                    speedMetersPerSecond: 10, courseDegrees: 0, horizontalAccuracyMeters: 5,
                    capturedAt: timestamp
                ) : nil
            )
        }
        return run.completed(at: base.addingTimeInterval(3), totalTransferredBytes: 3_000_000, completionReason: .completed)
    }

    static func rejects(_ operation: () throws -> Void) -> Bool {
        do { try operation(); return false } catch { return true }
    }

    static func checkDetailSummary() {
        var session = makeSession(withLocations: false)
        let empty = MeasurementSessionDetailSummary(session: session)
        check(empty.routePointCount == 0 && !empty.hasValidRouteCoordinates, "Unlocated samples do not enable route sharing")
        check(empty.medianLocationAccuracyMeters == nil, "Absent accuracy stays unavailable")
        check(empty.multipathTelemetryText == "0 / 0" && empty.reusedConnectionCount == 0, "Empty telemetry retains zero counts")
        check(empty.remoteAddresses == "Unavailable", "Absent addresses retain the existing placeholder")

        // Count every stored location, including invalid coordinates and unknown
        // accuracy, while only valid coordinates enable the map-sharing toggle.
        let locations: [MeasurementLocation?] = [
            MeasurementLocation(latitude: 91, longitude: -74, speedMetersPerSecond: nil,
                                courseDegrees: nil, horizontalAccuracyMeters: 8),
            MeasurementLocation(latitude: 40, longitude: -74, speedMetersPerSecond: nil,
                                courseDegrees: nil, horizontalAccuracyMeters: nil),
            MeasurementLocation(latitude: 40, longitude: -74, speedMetersPerSecond: nil,
                                courseDegrees: nil, horizontalAccuracyMeters: 2),
            nil
        ]
        let base = session.startedAt
        session.samples = locations.enumerated().map { index, location in
            MeasurementSample(id: UUID(), timestamp: base.addingTimeInterval(Double(index)),
                              throughputBps: 100_000_000, totalBytes: 0,
                              observedInterface: "Cellular", location: location)
        }
        let addresses: [String?] = ["h", "c", "b", "a", "g", "f", "e", "d", "a", nil]
        session.connectionTelemetry = addresses.enumerated().map { index, address in
            ConnectionTelemetry(id: UUID(), taskIdentifier: index, timestamp: base,
                                protocolName: nil, remoteAddress: address,
                                wasReusedConnection: index.isMultiple(of: 2),
                                usedMultipath: index.isMultiple(of: 3), resourceFetchType: "Network",
                                dnsMilliseconds: nil, connectMilliseconds: nil, tlsMilliseconds: nil,
                                requestBodyBytes: 0, responseBodyBytes: 0)
        }
        let summary = MeasurementSessionDetailSummary(session: session)
        check(summary.routePointCount == 3 && summary.hasValidRouteCoordinates, "Any-location counts stay distinct from coordinate validity")
        check(summary.medianLocationAccuracyMeters == 8, "Even accuracy sets keep the existing upper-middle value, including invalid-coordinate accuracy")
        check(summary.multipathTelemetryText == "4 / 10" && summary.reusedConnectionCount == 5, "Retained telemetry flags preserve their exact counts")
        check(summary.remoteAddresses == "a, b, c, d, e, f and 2 more", "Addresses remain sorted, unique, and limited to six with the exact suffix")

        session.samples = [session.samples[0]]
        session.connectionTelemetry = []
        let invalidOnly = MeasurementSessionDetailSummary(session: session)
        check(invalidOnly.routePointCount == 1 && !invalidOnly.hasValidRouteCoordinates, "An invalid stored location remains counted but cannot enable map sharing")
        check(summary.routePointCount == 3 && summary.multipathTelemetryText == "4 / 10", "The prepared summary stays immutable with its loaded session revision")
        print("PASS: saved-result summary preserves route validity, optional/even accuracy, and retained telemetry display values")
    }

    static func checkSaturationSweep() {
        let endpoint = URL(string: "https://example.invalid/sweep")!
        let origin = Date(timeIntervalSince1970: 1_800_000_000)
        func result(url: URL? = nil, streams: Int, at offset: Double, rate: Double,
                    reason: MeasurementCompletionReason = .completed, failure: Bool = false) -> MeasurementSession {
            let end = origin.addingTimeInterval(offset)
            let run = ActiveMeasurement(
                sourceURL: (url ?? endpoint).absoluteString, configuredDurationMinutes: 1,
                profileName: "Concurrency Sweep - 24 streams", networkSlice: "Default", multipathMode: "None",
                parallelDownloads: streams, backgroundDownloaderEnabled: false, routeRecordingEnabled: false,
                startedAt: end.addingTimeInterval(-60)
            )
            if rate > 0 {
                run.appendSample(timestamp: end, throughputBps: rate, totalBytes: 1_000_000,
                                 observedInterface: "Wi-Fi", location: nil)
            }
            if failure { run.appendFailure("Transfer failed") }
            return run.completed(at: end, totalTransferredBytes: rate > 0 ? 1_000_000 : 0,
                                 completionReason: reason).historySummary
        }

        let results = [
            result(streams: 4, at: 120, rate: 2_000_000),
            result(streams: 4, at: 300, rate: 0),
            result(streams: 4, at: 240, rate: 3_000_000),
            result(streams: 4, at: 360, rate: 9_000_000, reason: .stoppedEarly, failure: true),
            result(streams: 4, at: 400, rate: 9_000_000, reason: .transferFailed),
            result(streams: 2, at: 120, rate: 1_000_000, reason: .stoppedEarly),
            result(url: URL(string: "https://example.invalid/other")!, streams: 8, at: 420, rate: 8_000_000)
        ]
        check(SweepPoint.results(for: nil, sessions: results).isEmpty, "An unselected endpoint must not show mixed results")
        let points = SweepPoint.results(for: endpoint, sessions: results)
        check(points.map(\.streams) == [2, 4], "Use recorded concurrency and the exact endpoint")
        check(points.map(\.peakBps) == [1_000_000, 3_000_000], "Use usable results and choose the newest one per stream count")
        print("PASS: saturation curve uses the exact endpoint, actual concurrency, and the latest usable result")
    }

    @MainActor
    static func main() async throws {
        checkDetailSummary()
        checkSaturationSweep()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("route-snapshots-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        let normalDirectory = root.appendingPathComponent("normal")
        let writer = MeasurementSessionStore(directory: normalDirectory)
        let located = makeSession()
        let unlocated = makeSession(withLocations: false)
        check(writer.save(located) && writer.save(unlocated), "Fixtures should persist")
        let reader = MeasurementSessionStore(directory: normalDirectory)
        let snapshot = reader.prepareRouteHistorySnapshot()
        check(snapshot.count == 1 && snapshot[0].id == located.id, "Cold snapshot includes route tests only")
        check(snapshot[0].inMemorySession == nil, "Persisted tests must remain disk-backed")
        check(reader.sessions.allSatisfy { $0.samples.isEmpty }, "Capturing sources must not retain full history samples")
        let loaded = try await Task.detached { try snapshot[0].loadSession() }.value
        check(loaded.samples.count == 3 && loaded.routePointCount == 3, "Immutable source loads from detached task")
        print("PASS: cold route-only snapshot keeps full history on disk and loads through detached task")

        let before = try Data(contentsOf: snapshot[0].url)
        _ = try snapshot[0].loadSession()
        check(try Data(contentsOf: snapshot[0].url) == before, "Route reads must never rewrite stored records")
        var replacement = located
        replacement.samples.removeLast()
        check(writer.save(replacement), "Atomic replacement should persist")
        check(try snapshot[0].loadSession().samples.count == 2, "Old disk source loads current same-ID atomic revision")
        check(snapshot.count == 1, "Snapshot membership does not mutate with store changes")
        let newSession = makeSession()
        check(reader.save(newSession), "Additional test should save")
        check(snapshot.count == 1 && reader.prepareRouteHistorySnapshot().count == 2, "Subsequent saves require a new source snapshot")
        writer.delete(replacement)
        check(rejects { _ = try snapshot[0].loadSession() }, "Deletion becomes a local read failure rather than stale data")
        print("PASS: sources survive store mutations safely, observe atomic revisions, and surface deletion")

        let pendingDirectory = root.appendingPathComponent("pending")
        try FileManager.default.createDirectory(at: pendingDirectory, withIntermediateDirectories: true)
        let blocker = pendingDirectory.appendingPathComponent("MeasurementSessions")
        try Data("not a directory".utf8).write(to: blocker)
        let pendingStore = MeasurementSessionStore(directory: pendingDirectory)
        var pending = makeSession()
        check(!pendingStore.save(pending), "Fixture must exercise a real filesystem save failure")
        let pendingSnapshot = pendingStore.prepareRouteHistorySnapshot()
        check(pendingSnapshot.count == 1 && pendingSnapshot[0].inMemorySession != nil, "Unsaved route remains in snapshot despite load warning")
        pending.samples.removeLast()
        check(!pendingStore.save(pending), "Replacing pending test still fails while blocked")
        try FileManager.default.removeItem(at: blocker)
        pendingStore.retryUnsavedSessions()
        check(pendingStore.saveError == nil, "Pending replacement saves after recovery")
        check(try pendingSnapshot[0].loadSession().samples.count == 3, "Earlier in-memory snapshot remains an immutable value")
        check(try pendingStore.prepareRouteHistorySnapshot()[0].loadSession().samples.count == 2, "New snapshot sees latest saved data")
        print("PASS: pending saves remain readable by value across replacement and disk recovery")

        let damagedDirectory = root.appendingPathComponent("damaged")
        let damagedWriter = MeasurementSessionStore(directory: damagedDirectory)
        let healthy = makeSession()
        let corrupt = makeSession()
        check(damagedWriter.save(healthy) && damagedWriter.save(corrupt), "Healthy and damaged fixtures should begin persisted")
        let sessionsDirectory = damagedDirectory.appendingPathComponent("MeasurementSessions")
        let corruptURL = sessionsDirectory.appendingPathComponent("\(corrupt.id.uuidString.lowercased()).json")
        try Data("invalid JSON".utf8).write(to: corruptURL, options: .atomic)
        try FileManager.default.removeItem(at: sessionsDirectory.appendingPathComponent("\(corrupt.id.uuidString.lowercased()).summary.json"))
        let damagedReader = MeasurementSessionStore(directory: damagedDirectory)
        let healthySources = damagedReader.prepareRouteHistorySnapshot()
        check(damagedReader.loadWarning != nil && healthySources.count == 1, "Unrelated unreadable history must not block healthy routes")
        check(try healthySources[0].loadSession().id == healthy.id, "Healthy route stays available with history warning")

        let source = healthySources[0]
        try encoder.encode(corrupt).write(to: source.url, options: .atomic)
        check(rejects { _ = try source.loadSession() }, "Wrong record ID must be rejected")
        try encoder.encode(healthy.historySummary).write(to: source.url, options: .atomic)
        check(rejects { _ = try source.loadSession() }, "Summary cannot substitute for full route data")
        let handle = try FileHandle(forWritingTo: source.url)
        try handle.truncate(atOffset: UInt64(MeasurementHistoryBackupSnapshot.maximumSessionBytes + 1))
        try handle.close()
        check(rejects { _ = try source.loadSession() }, "Oversized source must be rejected before decode")
        print("PASS: partial-history warning preserves healthy routes; wrong IDs, summaries, and oversized files fail per source")
    }
}
