
import Darwin

@main
private struct HistoryBackupChecks {
    static let mib = 1_024 * 1_024
    static let baseDate = Date(timeIntervalSince1970: 1_780_000_000)

    static func check(_ condition: Bool, _ message: String, line: UInt = #line) {
        guard condition else {
            fputs("FAIL at line \(line): \(message)\n", stderr)
            exit(1)
        }
    }

    static func makeSession() -> MeasurementSession {
        let run = ActiveMeasurement(sourceURL: "https://example.invalid/history-backup", configuredDurationMinutes: 17,
            profileName: "Backup regression", networkSlice: "Default", multipathMode: "Handover", parallelDownloads: 4,
            backgroundDownloaderEnabled: true, routeRecordingEnabled: true)
        run.appendSample(timestamp: baseDate, throughputBps: 123_456_789.125, totalBytes: 12_345_678,
            observedInterface: "Cellular", location: MeasurementLocation(latitude: 40.1234567890123,
                longitude: -74.9876543210987, speedMetersPerSecond: 11.125, courseDegrees: 182.75,
                horizontalAccuracyMeters: 3.25, capturedAt: baseDate.addingTimeInterval(-1)))
        // This is the original location shape, before capturedAt was introduced.
        run.appendSample(timestamp: baseDate.addingTimeInterval(1), throughputBps: 23_456_789, totalBytes: 15_277_776,
            observedInterface: "Wi-Fi", location: MeasurementLocation(latitude: 40.2, longitude: -74.9,
                speedMetersPerSecond: nil, courseDegrees: nil, horizontalAccuracyMeters: 9))
        run.appendSample(timestamp: baseDate.addingTimeInterval(2), throughputBps: 0, totalBytes: 15_277_776,
            observedInterface: "Unknown", location: nil)
        run.routeLocationSummary = RouteLocationSummary(fixCount: 2, firstFixAt: baseDate,
            lastFixAt: baseDate.addingTimeInterval(1), longestFixIntervalSeconds: 1,
            longestDeliveryIntervalSeconds: 2.5)
        run.quality = NetworkQualitySummary(probeCount: 9, failedProbeCount: 1, latestRTTMilliseconds: 21.5,
            medianRTTMilliseconds: 22.5, jitterMilliseconds: 2.25, lastRecoveryMilliseconds: 100.75)
        run.appendTelemetry(ConnectionTelemetry(id: UUID(), taskIdentifier: 42, timestamp: baseDate,
            protocolName: "h2", remoteAddress: "192.0.2.8", wasReusedConnection: true, usedMultipath: true,
            resourceFetchType: "Network", dnsMilliseconds: 2.25, connectMilliseconds: 15.75,
            tlsMilliseconds: 19.5, requestBodyBytes: 12, responseBodyBytes: 15_277_776))
        run.endpointInspection = EndpointInspection(id: UUID(), inspectedAt: baseDate,
            originalURL: run.sourceURL, finalURL: "https://example.invalid/final", statusCode: 200,
            redirectCount: 1, protocolName: "h2", server: "example", isCloudflare: true,
            cfCacheStatus: "HIT", cfEdgeDatacenter: "EWR", cacheControl: "public",
            contentEncoding: nil, supportsByteRanges: true, contentLength: 1_073_741_824,
            setsCookies: false, errorDescription: nil)
        run.appendFailure("A saved diagnostic, including Unicode: café 🗺️")
        return run.completed(at: baseDate.addingTimeInterval(17 * 60), totalTransferredBytes: 15_277_776,
            completionReason: .stoppedEarly)
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func fullFile(_ directory: URL, _ id: UUID) -> URL {
        directory.appendingPathComponent("MeasurementSessions/\(id.uuidString.lowercased()).json")
    }

    static func fullFiles(_ directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory.appendingPathComponent("MeasurementSessions"),
            includingPropertiesForKeys: nil).filter {
                $0.pathExtension == "json" && !$0.lastPathComponent.hasSuffix(".summary.json")
            }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func assertFilesEqual(_ first: URL, _ second: URL) throws {
        let left = try FileHandle(forReadingFrom: first)
        let right = try FileHandle(forReadingFrom: second)
        defer { try? left.close(); try? right.close() }
        while true {
            let finished = try autoreleasepool {
                let a = try left.read(upToCount: mib) ?? Data()
                let b = try right.read(upToCount: mib) ?? Data()
                check(a == b, "A restored complete session must preserve every original byte: \(first.lastPathComponent)")
                return a.isEmpty
            }
            if finished { break }
        }
    }

    static func peakResidentBytes() -> Int64 {
        var usage = rusage()
        check(getrusage(RUSAGE_SELF, &usage) == 0, "Read the process memory high-water mark")
        return Int64(usage.ru_maxrss)
    }

    static func main() throws {
        setbuf(stdout, nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("history-backup-checks-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceDirectory = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        let legacy = makeSession()
        try encoder().encode([legacy]).write(to: sourceDirectory.appendingPathComponent("measurement-sessions.json"))
        let source = MeasurementSessionStore(directory: sourceDirectory)
        source.reload()
        check(source.sessions.count == 1, "Already-existing legacy history must be discovered")
        let current = makeSession()
        check(source.save(current), "Save the current-format fixture")
        let currentFile = fullFile(sourceDirectory, current.id)
        var record = try JSONSerialization.jsonObject(with: Data(contentsOf: currentFile)) as! [String: Any]
        record["futureBackupMarker"] = "preserve-this-field"
        record["unknownNestedMetadata"] = ["route": [1, 2, 3], "note": "Existing data survives unchanged"]
        try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]).write(to: currentFile, options: .atomic)
        source.reload()

        let archive = try source.prepareHistoryBackup().writeArchive()
        defer { try? FileManager.default.removeItem(at: archive) }
        check(archive.pathExtension == "netspeedtestbackup", "The complete backup must use its own file type")
        let restoredDirectory = root.appendingPathComponent("restored")
        let restored = MeasurementSessionStore(directory: restoredDirectory)
        let result = try restored.importHistoryArchive(from: archive)
        check(result.importedSessionCount == 2 && result.totalSessionCount == 2, "Restore old and current tests")
        for summary in source.sessions {
            try assertFilesEqual(fullFile(sourceDirectory, summary.id), fullFile(restoredDirectory, summary.id))
            let original = try source.loadSession(summary)
            let restoredSummary = restored.sessions.first { $0.id == summary.id }!
            let recovered = try restored.loadSession(restoredSummary)
            check(try encoder().encode(original) == encoder().encode(recovered),
                "All locations, dates, telemetry, diagnostics, settings, and results must round trip")
            check(recovered.samples[1].location?.capturedAt == nil,
                "Locations saved before location timestamps existed must still decode")
            check(recovered.samples.count == 3 && recovered.routePointCount == 2 && recovered.connectionTelemetry.count == 1,
                "The backup must hydrate full records instead of exporting history summaries")
        }
        let relaunched = MeasurementSessionStore(directory: restoredDirectory)
        relaunched.reload()
        check(relaunched.sessions.count == 2 && relaunched.sessions.allSatisfy { $0.samples.isEmpty },
            "Restored history must survive a cold reload with lightweight summaries")
        print("PASS: existing legacy/current history, exact raw bytes and unknown fields, full location/telemetry data, cold reload")

        var changedExisting = try restored.loadSession(restored.sessions.first { $0.id == current.id }!)
        changedExisting.samples.removeLast()
        check(restored.save(changedExisting), "Create a locally changed session with an existing UUID")
        let existingBytes = try Data(contentsOf: fullFile(restoredDirectory, current.id))
        let repeated = try restored.importHistoryArchive(from: archive)
        check(repeated.importedSessionCount == 0 && repeated.duplicateSessionCount == 2 && repeated.totalSessionCount == 2,
            "Reimporting the same archive must skip existing UUIDs")
        check(try Data(contentsOf: fullFile(restoredDirectory, current.id)) == existingBytes,
            "Import must preserve the device's existing session when its UUID matches")
        print("PASS: duplicate imports preserve existing local sessions")

        let rejectionDirectory = root.appendingPathComponent("rejected")
        let rejecting = MeasurementSessionStore(directory: rejectionDirectory)
        let baseline = makeSession()
        check(rejecting.save(baseline), "Save rejection baseline")
        let baselineBytes = try Data(contentsOf: fullFile(rejectionDirectory, baseline.id))
        let cleanData = try Data(contentsOf: archive)
        var tampered = cleanData
        let marker = Data("preserve-this-field".utf8)
        guard let markerRange = tampered.range(of: marker) else {
            fatalError("The backup must contain the raw persisted session fixture")
        }
        tampered[markerRange.lowerBound] = UInt8(ascii: "x")
        let invalidArchives = [
            ("truncated", Data(cleanData.dropLast(17))),
            ("tampered", tampered),
            ("trailing-data", cleanData + Data("unexpected trailing bytes".utf8)),
        ]
        for (name, bytes) in invalidArchives {
            let file = root.appendingPathComponent("\(name).netspeedtestbackup")
            try bytes.write(to: file)
            do {
                _ = try rejecting.importHistoryArchive(from: file)
                check(false, "Reject a \(name) backup")
            } catch { }
            check(Set(rejecting.sessions.map(\.id)) == [baseline.id],
                "A \(name) backup must not partially import any sessions")
            check(try Data(contentsOf: fullFile(rejectionDirectory, baseline.id)) == baselineBytes,
                "A \(name) backup must leave existing history unchanged")
            check(try fullFiles(rejectionDirectory).count == 1,
                "A failed import must not leave committed session files behind")
            rejecting.reload()
            check(Set(rejecting.sessions.map(\.id)) == [baseline.id], "Failed imports must remain absent after reload")
        }
        print("PASS: truncated, checksum-tampered, and trailing-data archives make no history changes")
        try checkImportStorageFailures(root: root, archive: archive, incomingID: legacy.id)

        let oldJSONStore = MeasurementSessionStore(directory: root.appendingPathComponent("old-json"))
        let singleJSON = root.appendingPathComponent("single.json")
        try encoder().encode(legacy).write(to: singleJSON)
        check(try oldJSONStore.importHistoryArchive(from: singleJSON).importedSessionCount == 1,
            "Import a previously exported individual JSON test")
        check(try oldJSONStore.importHistoryArchive(data: encoder().encode([current])).importedSessionCount == 1,
            "Import an older combined JSON array")
        check(try oldJSONStore.importHistoryArchive(data: source.historyArchiveData()).duplicateSessionCount == 2,
            "Continue accepting the versioned JSON archive")
        let validThenSummary = [makeSession(), makeSession().historySummary]
        do {
            _ = try oldJSONStore.importHistoryArchive(data: encoder().encode(validThenSummary))
            check(false, "Reject summary-only entries in legacy JSON")
        } catch { }
        check(oldJSONStore.sessions.count == 2, "A later invalid JSON record must not partially import earlier records")
        print("PASS: old single-session, array, and versioned JSON compatibility; invalid records are atomic")

        try checkLargeBackup(root: root)
    }

    static func checkImportStorageFailures(root: URL, archive: URL, incomingID: UUID) throws {
        let directory = root.appendingPathComponent("write-failure")
        let store = MeasurementSessionStore(directory: directory)
        let existing = makeSession()
        check(store.save(existing), "Save the import write-failure baseline")
        let existingBytes = try Data(contentsOf: fullFile(directory, existing.id))
        let sessionsDirectory = directory.appendingPathComponent("MeasurementSessions")
        let preservedDirectory = directory.appendingPathComponent("PreservedSessions")
        try FileManager.default.moveItem(at: sessionsDirectory, to: preservedDirectory)
        let blockerBytes = Data("A regular file blocks the history directory".utf8)
        try blockerBytes.write(to: sessionsDirectory)
        do {
            _ = try store.importHistoryArchive(from: archive)
            check(false, "A blocked history directory must report the import write error")
        } catch { }
        check(Set(store.sessions.map(\.id)) == [existing.id], "A disk write failure must leave live history unchanged")
        check(try Data(contentsOf: sessionsDirectory) == blockerBytes, "Import must not replace a blocking regular file")
        try FileManager.default.removeItem(at: sessionsDirectory)
        try FileManager.default.moveItem(at: preservedDirectory, to: sessionsDirectory)
        let retried = try store.importHistoryArchive(from: archive)
        check(retried.importedSessionCount == 2 && retried.totalSessionCount == 3,
            "Retrying the same archive after storage recovery must restore all missing tests")
        check(try Data(contentsOf: fullFile(directory, existing.id)) == existingBytes,
            "Retry must preserve the previously saved test")
        store.reload()
        check(store.sessions.count == 3 && store.loadWarning == nil, "The successful retry must survive reload")

        let conflictDirectory = root.appendingPathComponent("unreadable-conflict")
        let conflictStore = MeasurementSessionStore(directory: conflictDirectory)
        let baseline = makeSession()
        check(conflictStore.save(baseline), "Save the unreadable-file conflict baseline")
        let baselineBytes = try Data(contentsOf: fullFile(conflictDirectory, baseline.id))
        let unreadableFile = fullFile(conflictDirectory, incomingID)
        let unreadableBytes = Data("Preserve this unreadable existing test for recovery".utf8)
        try unreadableBytes.write(to: unreadableFile)
        conflictStore.reload()
        check(Set(conflictStore.sessions.map(\.id)) == [baseline.id] && conflictStore.loadWarning != nil,
            "An unreadable incoming UUID must be absent from loaded history, with a visible warning")
        do {
            _ = try conflictStore.importHistoryArchive(from: archive)
            check(false, "Import must report a conflict with an unreadable existing test file")
        } catch { }
        check(try Data(contentsOf: unreadableFile) == unreadableBytes,
            "Import must never overwrite an unreadable existing file with a matching incoming UUID")
        check(try Data(contentsOf: fullFile(conflictDirectory, baseline.id)) == baselineBytes,
            "A file conflict must preserve readable existing history")
        check(try Set(conflictStore.sessions.map(\.id)) == [baseline.id] && fullFiles(conflictDirectory).count == 2,
            "A file conflict must roll back any other newly imported session files")
        conflictStore.reload()
        check(Set(conflictStore.sessions.map(\.id)) == [baseline.id], "A failed conflicting import must stay absent after reload")
        print("PASS: disk write failure preserves history and retry succeeds; unreadable existing UUID files are never overwritten")
    }

    static func checkLargeBackup(root: URL) throws {
        let initialPeak = peakResidentBytes()
        let sourceDirectory = root.appendingPathComponent("large-source")
        let source = MeasurementSessionStore(directory: sourceDirectory)
        let chunk = Data(repeating: UInt8(ascii: "p"), count: mib)
        for _ in 0..<12 {
            let session = makeSession()
            check(source.save(session), "Create a valid large-history session")
            let file = fullFile(sourceDirectory, session.id)
            var prefix = try Data(contentsOf: file)
            check(prefix.last == UInt8(ascii: "}"), "Append padding only to a JSON object")
            prefix.removeLast()
            prefix.append(Data(",\"unknownLargeMetadata\":\"".utf8))
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: prefix)
            for _ in 0..<24 { try handle.write(contentsOf: chunk) }
            try handle.write(contentsOf: Data("\"}".utf8))
            try handle.close()
        }
        source.reload()
        check(source.sessions.count == 12 && source.loadWarning == nil, "Load all large pre-existing sessions")
        let archive = try source.prepareHistoryBackup().writeArchive()
        defer { try? FileManager.default.removeItem(at: archive) }
        let archiveBytes = try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize!
        check(archiveBytes > 256 * mib, "Exercise an archive beyond the previous 256 MiB import ceiling")
        let destinationDirectory = root.appendingPathComponent("large-restored")
        let destination = MeasurementSessionStore(directory: destinationDirectory)
        let result = try destination.importHistoryArchive(from: archive)
        check(result.importedSessionCount == 12 && result.totalSessionCount == 12,
            "Restore the entire history beyond the former archive limit")
        let extraPeak = max(0, peakResidentBytes() - initialPeak)
        for original in try fullFiles(sourceDirectory) {
            let copy = destinationDirectory.appendingPathComponent("MeasurementSessions/\(original.lastPathComponent)")
            try assertFilesEqual(original, copy)
        }
        destination.reload()
        check(destination.sessions.count == 12 && destination.loadWarning == nil,
            "Every restored large session must survive reload")
        check(extraPeak < Int64(256 * mib),
            "Archive operations must use bounded session-sized memory, not load the whole archive (extra peak \(extraPeak) bytes)")
        print("PASS: \(archiveBytes) byte backup restored byte-for-byte; extra peak resident memory \(extraPeak) bytes")
    }
}
