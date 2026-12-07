private extension MeasurementSessionStore {
    // This extension is compiled only in the isolated regression executable.
    var gpsOperationRunningForCheck: Bool { gpsHistoryOperationInProgress }
}

@main
private struct GPSHistoryCleanupChecks {
    static let baseDate = Date(timeIntervalSince1970: 1_780_000_000)

    static func check(_ condition: Bool, _ message: String, line: UInt = #line) {
        guard condition else {
            fputs("FAIL at line \(line): \(message)\n", stderr)
            exit(1)
        }
    }

    static func session(count: Int = 40, dirty: Bool = true) -> MeasurementSession {
        let run = ActiveMeasurement(sourceURL: "https://example.invalid/gps-cleanup", configuredDurationMinutes: 1_440,
            profileName: nil, networkSlice: "Default", multipathMode: "None", parallelDownloads: 1,
            backgroundDownloaderEnabled: false, routeRecordingEnabled: true)
        for index in 0..<count {
            let timestamp = baseDate.addingTimeInterval(Double(index))
            var location = MeasurementLocation(latitude: 40 + Double(index) / 1_000_000, longitude: -74,
                speedMetersPerSecond: 10, courseDegrees: 0, horizontalAccuracyMeters: 5, capturedAt: timestamp)
            if dirty {
                if index == 5 { location = MeasurementLocation(latitude: 91, longitude: -74, speedMetersPerSecond: nil, courseDegrees: nil, horizontalAccuracyMeters: 5, capturedAt: timestamp) }
                if index == 10 { location = MeasurementLocation(latitude: 40, longitude: -74, speedMetersPerSecond: nil, courseDegrees: nil, horizontalAccuracyMeters: 800, capturedAt: timestamp) }
                if index == 15 { location.capturedAt = timestamp.addingTimeInterval(-100) }
                if index == 20 { location = MeasurementLocation(latitude: 42, longitude: -74, speedMetersPerSecond: nil, courseDegrees: nil, horizontalAccuracyMeters: 5, capturedAt: timestamp) }
            }
            run.appendSample(timestamp: timestamp, throughputBps: Double(index + 1) * 1_000_000,
                totalBytes: Int64(index * 125_000), observedInterface: "Cellular", location: location)
        }
        var completed = run.completed(at: baseDate.addingTimeInterval(Double(count)),
            totalTransferredBytes: 9_007_199_254_740_993, completionReason: .completed)
        completed.routeLocationSummary = RouteLocationSummary(fixCount: count, firstFixAt: baseDate,
            lastFixAt: baseDate.addingTimeInterval(Double(count - 1)), longestFixIntervalSeconds: 1,
            longestDeliveryIntervalSeconds: 9)
        completed.recordedRoutePointCount = count
        return completed
    }

    static func sessionURL(_ id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent("MeasurementSessions/\(id.uuidString.lowercased()).json")
    }

    static func object(_ data: Data) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    static func firstDifference(_ first: Any, _ second: Any, path: String = "root") -> String? {
        if let first = first as? [String: Any], let second = second as? [String: Any] {
            guard Set(first.keys) == Set(second.keys) else { return "\(path): dictionary keys differ" }
            for key in first.keys.sorted() {
                if let difference = firstDifference(first[key]!, second[key]!, path: "\(path).\(key)") { return difference }
            }
            return nil
        }
        if let first = first as? [Any], let second = second as? [Any] {
            guard first.count == second.count else { return "\(path): array counts differ" }
            for index in first.indices {
                if let difference = firstDifference(first[index], second[index], path: "\(path)[\(index)]") { return difference }
            }
            return nil
        }
        if let first = first as? NSNumber, let second = second as? NSNumber {
            guard first == second else {
                return "\(path): number differs (types \(String(cString: first.objCType))/\(String(cString: second.objCType)), double equal: \(first.doubleValue == second.doubleValue), decimal equal: \(first.decimalValue == second.decimalValue))"
            }
            return nil
        }
        if let first = first as? NSObject, let second = second as? NSObject, first.isEqual(second) { return nil }
        return "\(path): values differ (\(type(of: first))/\(type(of: second)))"
    }

    static func checkOnlyLocationsChanged(original: Data, cleaned: Data) throws {
        let decoded = try MeasurementHistoryBackupSnapshot.decodeSession(original)
        let rejected = GPSQualityCleanup.analyze(samples: decoded.samples)
        var expected = try object(original)
        var samples = expected["samples"] as! [[String: Any]]
        for index in rejected.keys { samples[index]["location"] = NSNull() }
        expected["samples"] = samples
        if !rejected.isEmpty {
            expected["recordedRoutePointCount"] = decoded.samples.filter { $0.location != nil }.count - rejected.count
        }
        let actual = try object(cleaned)
        if !NSDictionary(dictionary: expected).isEqual(to: actual) {
            print("JSON difference: \(firstDifference(expected, actual) ?? "Foundation dictionary equality only")")
        }
        check(NSDictionary(dictionary: expected).isEqual(to: actual), "Every non-location JSON value, including unknown fields and Int64 precision, must be preserved")
        check((actual["totalTransferredBytes"] as? NSNumber)?.int64Value == decoded.totalTransferredBytes,
              "Byte totals above 2^53 must remain exact")
    }

    static func checkRawJSONPatch() throws {
        let location = #"{"latitude":40.000000000000001,"longitude":-74,"future":{"text":"quote: \" brace: } slash: \\","array":[1,{"location":false}]}}"#
        let raw = " \n{\r\n \"samp\\u006ces\" : [ { \"lo\\u0063ation\" : " + location + #", "other":9007199254740993, "negativeZero":-0.000, "fraction":0.123456789012345678901 } , {"location":{"latitude":41,"longitude":-75},"keep":"\"samples\": [{\"location\": {}}]"} ], "recordedRoutePointCount" : 2 , "future":{"samples":[{"location":true}]}, "exponent":1.2300000e+25 } "#
        let expected = raw.replacingOccurrences(of: location, with: "null")
            .replacingOccurrences(of: "\"recordedRoutePointCount\" : 2", with: "\"recordedRoutePointCount\" : 1")
        let patched = try GPSHistoryJSONPatch.removingLocations(at: [0], retainedPointCount: 1,
            sampleCount: 2, from: Data(raw.utf8))
        _ = try JSONSerialization.jsonObject(with: Data(raw.utf8))
        _ = try JSONSerialization.jsonObject(with: patched)
        check(patched == Data(expected.utf8), "Only selected value tokens may change; escaped keys, whitespace, decimal spelling and unknown nested fields stay byte-identical")

        let withoutCount = #"{"samples":[{"location":{"latitude":40,"longitude":-74}}],"future":"trailing } in string"   }"#
        let inserted = try GPSHistoryJSONPatch.removingLocations(at: [0], retainedPointCount: 0,
            sampleCount: 1, from: Data(withoutCount.utf8))
        let expectedInserted = #"{"samples":[{"location":null}],"future":"trailing } in string"   ,"recordedRoutePointCount":0}"#
        check(inserted == Data(expectedInserted.utf8), "Insert a missing top-level count without normalizing any other bytes")
        for ambiguous in [
            #"{"samples":[],"samp\u006ces":[]}"#,
            #"{"samples":[{"location":{},"lo\u0063ation":{}}]}"#,
            #"{"samples":[{"location":{}}],"recordedRoutePointCount":1,"recordedRoutePointCount":2}"#,
        ] {
            do {
                _ = try GPSHistoryJSONPatch.removingLocations(at: [0], retainedPointCount: 0,
                    sampleCount: 1, from: Data(ambiguous.utf8))
                check(false, "Ambiguous duplicate member names must be rejected")
            } catch {}
        }
        print("PASS: byte-preserving JSON scanner handles escaped keys/strings, nested decoys, whitespace, numeric spelling, insertion and duplicate rejection")
    }

    @MainActor
    static func main() async throws {
        setbuf(stdout, nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gps-cleanup-checks-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try checkRawJSONPatch()

        let directory = root.appendingPathComponent("roundtrip")
        let store = MeasurementSessionStore(directory: directory)
        let dirty = session()
        let clean = session(dirty: false)
        check(store.save(dirty) && store.save(clean), "Save synthetic existing history")
        let file = sessionURL(dirty.id, in: directory)
        var originalObject = try object(Data(contentsOf: file))
        originalObject["futureField"] = ["nested": ["large": Int64.max, "flag": true], "array": [1, "two", NSNull()]] as [String: Any]
        var originalSamples = originalObject["samples"] as! [[String: Any]]
        originalSamples[5]["futureSample"] = ["counter": Int64(9_007_199_254_740_995), "name": "keep me"] as [String: Any]
        originalObject["samples"] = originalSamples
        let original = try JSONSerialization.data(withJSONObject: originalObject, options: [.sortedKeys, .prettyPrinted])
        try original.write(to: file, options: .atomic)
        let unchanged = try Data(contentsOf: sessionURL(clean.id, in: directory))

        let result = try await store.cleanGPSHistory()
        check(result.changedSessionCount == 1 && result.removedPointCount == 4, "Remove exactly four confidently bad GPS points")
        check(GPSCleanupReason.allCases.allSatisfy { result.reasonCounts[$0] == 1 }, "Report each rejection reason")
        check(store.gpsCleanupUndoAvailable, "Undo must be available after cleanup")
        let cleaned = try Data(contentsOf: file)
        try checkOnlyLocationsChanged(original: original, cleaned: cleaned)
        check(try Data(contentsOf: sessionURL(clean.id, in: directory)) == unchanged, "Unchanged records must remain byte-identical")
        check(store.sessions.first { $0.id == dirty.id }!.routePointCount == 36, "Refresh route count summaries")
        let full = try store.loadSession(store.sessions.first { $0.id == dirty.id }!)
        check(full.samples.count == 40 && full.routePointCount == 36 && full.routeLocationSummary?.fixCount == 40,
              "Keep all throughput samples and original GPS reception diagnostics")
        let manifestURL = directory.appendingPathComponent("GPSCleanupUndo/current.json")
        let manifestBeforeNoOp = try Data(contentsOf: manifestURL)
        let noOp = try await store.cleanGPSHistory()
        check(noOp.changedSessionCount == 0 && noOp.removedPointCount == 0, "Repeated cleanup must be idempotent")
        check(try Data(contentsOf: manifestURL) == manifestBeforeNoOp, "No-op cleanup must preserve the earlier Undo")
        print("PASS: GPS-only raw JSON edits, exact Int64/unknown fields, counts/diagnostics and idempotence")

        let archive = try store.prepareHistoryBackup().writeArchive()
        defer { try? FileManager.default.removeItem(at: archive.deletingLastPathComponent()) }
        let importedDirectory = root.appendingPathComponent("cleaned-backup")
        let imported = MeasurementSessionStore(directory: importedDirectory)
        check(try imported.importHistoryArchive(from: archive).importedSessionCount == 2, "Cleaned history still exports/imports")
        check(try Data(contentsOf: sessionURL(dirty.id, in: importedDirectory)) == cleaned, "Backup preserves the cleaned raw record")
        let relaunched = MeasurementSessionStore(directory: directory)
        relaunched.reload()
        check(relaunched.gpsCleanupUndoAvailable && relaunched.sessions.first { $0.id == dirty.id }!.routePointCount == 36,
              "Cleaned counts and Undo survive restart")
        let undone = try await relaunched.undoGPSHistoryCleanup()
        check(undone.changedSessionCount == 1 && undone.removedPointCount == 4 && !relaunched.gpsCleanupUndoAvailable,
              "Undo restores GPS and consumes its journal")
        check(try Data(contentsOf: file) == original, "Undo must restore the exact original bytes")
        check(relaunched.sessions.first { $0.id == dirty.id }!.routePointCount == 40, "Undo must refresh summaries")
        print("PASS: cleaned backup roundtrip and persistent exact-byte Undo")

        try await checkConflicts(in: root.appendingPathComponent("conflicts"))
        try await checkInterruptedUndo(in: root.appendingPathComponent("interrupted"))
        try await checkFailures(in: root.appendingPathComponent("failures"))
        try await checkConcurrentChange(in: root.appendingPathComponent("concurrent"))
        if CommandLine.arguments.count > 1 {
            try await checkArchive(URL(fileURLWithPath: CommandLine.arguments[1]), in: root.appendingPathComponent("provided-archive"))
        }
    }

    @MainActor
    static func checkConflicts(in directory: URL) async throws {
        let store = MeasurementSessionStore(directory: directory)
        let deleted = session(), edited = session(), restored = session()
        for item in [deleted, edited, restored] { check(store.save(item), "Save conflict fixture") }
        let restoredOriginal = try Data(contentsOf: sessionURL(restored.id, in: directory))
        _ = try await store.cleanGPSHistory()
        store.delete(store.sessions.first { $0.id == deleted.id }!)
        let editedFile = sessionURL(edited.id, in: directory)
        var editedObject = try object(Data(contentsOf: editedFile))
        editedObject["futureEdit"] = "newer changes must survive"
        let editedBytes = try JSONSerialization.data(withJSONObject: editedObject, options: [.sortedKeys])
        try editedBytes.write(to: editedFile, options: .atomic)
        let newer = session(dirty: false)
        check(store.save(newer), "Save a later test")
        let undone = try await store.undoGPSHistoryCleanup()
        check(undone.changedSessionCount == 1 && undone.skippedSessionCount == 2, "Undo must report edited/deleted records skipped")
        check(!FileManager.default.fileExists(atPath: sessionURL(deleted.id, in: directory).path), "Undo must not resurrect a deleted session")
        check(try Data(contentsOf: editedFile) == editedBytes, "Undo must not overwrite a newer edit")
        check(try Data(contentsOf: sessionURL(restored.id, in: directory)) == restoredOriginal, "Eligible original must be restored")
        check(store.sessions.contains { $0.id == newer.id }, "New tests remain after Undo")
        print("PASS: Undo preserves later tests and skips deleted or changed records")
    }

    @MainActor
    static func checkInterruptedUndo(in directory: URL) async throws {
        let store = MeasurementSessionStore(directory: directory)
        let first = session(), second = session()
        check(store.save(first) && store.save(second), "Save crash recovery fixture")
        let firstBytes = try Data(contentsOf: sessionURL(first.id, in: directory))
        let secondBytes = try Data(contentsOf: sessionURL(second.id, in: directory))
        _ = try await store.cleanGPSHistory()
        // Simulate exit after one original was restored but before the journal
        // was consumed; the other record is still cleaned.
        try firstBytes.write(to: sessionURL(first.id, in: directory), options: .atomic)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("MeasurementSessions/\(first.id.uuidString.lowercased()).summary.json"))
        let restarted = MeasurementSessionStore(directory: directory)
        restarted.reload()
        let result = try await restarted.undoGPSHistoryCleanup()
        check(result.changedSessionCount == 1 && result.removedPointCount == 4, "Resume interrupted Undo without restoring twice")
        check(try Data(contentsOf: sessionURL(first.id, in: directory)) == firstBytes, "Already-original record stays exact")
        check(try Data(contentsOf: sessionURL(second.id, in: directory)) == secondBytes, "Remaining original is restored")
        print("PASS: persistent journal recovers a partial cleanup/Undo across restart")
    }

    @MainActor
    static func checkFailures(in directory: URL) async throws {
        let store = MeasurementSessionStore(directory: directory)
        let item = session()
        check(store.save(item), "Save failure fixture")
        let file = sessionURL(item.id, in: directory)
        let original = try Data(contentsOf: file)
        var invalid = session()
        invalid.samples[0].location = MeasurementLocation(latitude: .infinity, longitude: 0,
            speedMetersPerSecond: nil, courseDegrees: nil, horizontalAccuracyMeters: nil)
        check(!store.save(invalid), "Produce an unsaved in-memory test")
        do { _ = try await store.cleanGPSHistory(); check(false, "Unsaved history must block cleanup") } catch {}
        check(try Data(contentsOf: file) == original, "Unsaved-history error must leave saved data unchanged")
        store.delete(invalid)
        _ = try await store.cleanGPSHistory()
        let cleaned = try Data(contentsOf: file)
        let manifest = try JSONDecoder().decode(GPSHistoryCleanupManifest.self,
            from: Data(contentsOf: directory.appendingPathComponent("GPSCleanupUndo/current.json")))
        let originalFile = directory.appendingPathComponent("GPSCleanupUndo/\(manifest.transactionID.uuidString.lowercased())/\(item.id.uuidString.lowercased()).original.json")
        try Data("damaged undo".utf8).write(to: originalFile)
        do { _ = try await store.undoGPSHistoryCleanup(); check(false, "Corrupt undo must be rejected before changing history") } catch {}
        check(try Data(contentsOf: file) == cleaned && store.gpsCleanupUndoAvailable, "Rejected Undo preserves current history and recovery files")
        try original.write(to: originalFile, options: .atomic)
        _ = try await store.undoGPSHistoryCleanup()
        check(try Data(contentsOf: file) == original, "Repaired undo data must remain usable")
        let records = directory.appendingPathComponent("MeasurementSessions")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: records.path)
        do {
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: records.path) }
            do { _ = try await store.cleanGPSHistory(); check(false, "A real filesystem replacement error must be surfaced") } catch {}
            check(try Data(contentsOf: file) == original, "A failed first replacement must preserve the original")
            check(!store.gpsCleanupUndoAvailable, "A completely unapplied cleanup must not install a new Undo")
        }
        _ = try await store.cleanGPSHistory()
        let previousUndo = try Data(contentsOf: directory.appendingPathComponent("GPSCleanupUndo/current.json"))
        let later = session()
        check(store.save(later), "Save a new dirty test after the prior successful cleanup")
        let laterBytes = try Data(contentsOf: sessionURL(later.id, in: directory))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: records.path)
        do {
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: records.path) }
            do { _ = try await store.cleanGPSHistory(); check(false, "Second cleanup write failure must be surfaced") } catch {}
            check(try Data(contentsOf: directory.appendingPathComponent("GPSCleanupUndo/current.json")) == previousUndo,
                  "Failed first replacement of a second cleanup must preserve the earlier Undo")
        }
        let recovered = try await store.undoGPSHistoryCleanup()
        check(recovered.changedSessionCount == 1 && !store.gpsCleanupUndoAvailable, "The earlier successful cleanup remains undoable")
        check(try Data(contentsOf: file) == original, "Previous Undo restores exact original bytes")
        check(try Data(contentsOf: sessionURL(later.id, in: directory)) == laterBytes, "Never-cleaned later data remains untouched")
        print("PASS: unsaved-history, corrupt-undo and real filesystem-write failures preserve history")
    }

    @MainActor
    static func checkConcurrentChange(in directory: URL) async throws {
        for dirty in [true, false] {
            let runDirectory = directory.appendingPathComponent(dirty ? "changed" : "no-op")
            let store = MeasurementSessionStore(directory: runDirectory)
            let large = session(count: 30_000, dirty: dirty)
            check(store.save(large), "Save concurrency fixture")
            let file = sessionURL(large.id, in: runDirectory)
            let original = try Data(contentsOf: file)
            let operation = Task { try await store.cleanGPSHistory() }
            for _ in 0..<1_000 {
                if store.gpsOperationRunningForCheck { break }
                await Task.yield()
            }
            check(store.gpsOperationRunningForCheck, "Observe background staging")
            check(store.save(session()), "Save while staging")
            do { _ = try await operation.value; check(false, "Concurrent mutation must invalidate changed and no-op analyses") } catch {}
            check(try Data(contentsOf: file) == original && !store.gpsCleanupUndoAvailable,
                  "Invalidated cleanup must preserve raw history without installing Undo")
        }
        print("PASS: a concurrent saved test invalidates changed/no-op analyses without overwritten history")
    }

    @MainActor
    static func checkArchive(_ source: URL, in directory: URL) async throws {
        let sourceBefore = try Data(contentsOf: source)
        let sourceHash = GPSHistoryPreparedOperation.hash(sourceBefore)
        let store = MeasurementSessionStore(directory: directory)
        let imported = try store.importHistoryArchive(from: source)
        let originalDirectory = directory.appendingPathComponent("BeforeCleanup")
        try FileManager.default.createDirectory(at: originalDirectory, withIntermediateDirectories: true)
        for summary in store.sessions {
            try FileManager.default.copyItem(at: sessionURL(summary.id, in: directory),
                to: originalDirectory.appendingPathComponent("\(summary.id).json"))
        }
        let result = try await store.cleanGPSHistory()
        for summary in store.sessions {
            try autoreleasepool {
                try checkOnlyLocationsChanged(
                    original: Data(contentsOf: originalDirectory.appendingPathComponent("\(summary.id).json")),
                    cleaned: Data(contentsOf: sessionURL(summary.id, in: directory)))
            }
        }
        if store.gpsCleanupUndoAvailable { _ = try await store.undoGPSHistoryCleanup() }
        for summary in store.sessions {
            check(try Data(contentsOf: sessionURL(summary.id, in: directory)) == Data(contentsOf: originalDirectory.appendingPathComponent("\(summary.id).json")),
                  "Provided history must undo to exact original bytes")
        }
        check(try GPSHistoryPreparedOperation.hash(Data(contentsOf: source)) == sourceHash, "The provided source archive must remain untouched")
        print("PASS: provided archive \(imported.importedSessionCount) sessions; cleaned \(result.changedSessionCount) sessions / \(result.removedPointCount) GPS points; all other JSON preserved and exact Undo verified")
    }
}
