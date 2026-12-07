
import CryptoKit

@main
private struct GPSQualityCleanupChecks {
    static let epoch = Date(timeIntervalSince1970: 1_780_000_000)

    static func check(_ condition: Bool, _ message: String, line: UInt = #line) {
        guard condition else {
            fputs("FAIL at line \(line): \(message)\n", stderr)
            exit(1)
        }
    }

    // Synthetic coordinates use a generic reference unrelated to any real history.
    static func sample(_ second: Double, meters: Double = 0, accuracy: Double? = 5,
                       fixAge: Double? = 0, speed: Double? = nil) -> MeasurementSample {
        let timestamp = epoch.addingTimeInterval(second)
        return MeasurementSample(id: UUID(), timestamp: timestamp, throughputBps: 123_456_789.25,
            totalBytes: 123_456, observedInterface: "Regression network", location: MeasurementLocation(
                latitude: 10 + meters / 111_195, longitude: 20, speedMetersPerSecond: speed,
                courseDegrees: 0, horizontalAccuracyMeters: accuracy,
                capturedAt: fixAge.map { timestamp.addingTimeInterval(-$0) }))
    }

    static func location(_ latitude: Double = 10, longitude: Double = 20,
                         accuracy: Double? = 5) -> MeasurementLocation {
        MeasurementLocation(latitude: latitude, longitude: longitude, speedMetersPerSecond: nil,
            courseDegrees: nil, horizontalAccuracyMeters: accuracy, capturedAt: epoch)
    }

    static func checkKept(_ samples: [MeasurementSample], _ explanation: String) {
        check(GPSQualityCleanup.analyze(samples: samples).isEmpty, explanation)
    }

    static func checkJump(_ samples: [MeasurementSample], indices: Set<Int>, _ explanation: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let original = try encoder.encode(samples)
        let reasons = GPSQualityCleanup.analyze(samples: samples)
        check(Set(reasons.keys) == indices && reasons.values.allSatisfy { $0 == .isolatedJump }, explanation)
        check(try encoder.encode(samples) == original, "Analysis must leave sample values untouched")
        var cleaned = samples
        for index in reasons.keys { cleaned[index].location = nil }
        checkKept(cleaned, "Applying the proposed pruning once must be idempotent")
        check(cleaned.count == samples.count, "GPS cleanup must retain throughput samples")
        for (before, after) in zip(samples, cleaned) {
            check(before.id == after.id && before.timestamp == after.timestamp &&
                before.throughputBps == after.throughputBps && before.totalBytes == after.totalBytes &&
                before.observedInterface == after.observedInterface,
                "GPS pruning must preserve each sample's identity, timing, throughput, byte count, and interface")
        }
    }

    static func main() throws {
        setbuf(stdout, nil)
        let valid = [sample(0, accuracy: nil, fixAge: nil), sample(1, accuracy: 0), sample(2, accuracy: 500),
            sample(3, fixAge: -3), sample(4, fixAge: 30)]
        checkKept(valid, "Unknown accuracy/legacy timestamps and exact quality/time boundaries are retained")

        var invalid = (0..<9).map { sample(Double($0)) }
        invalid[0].location = location(91)
        invalid[1].location = location(longitude: 181)
        invalid[2].location = location(.nan)
        invalid[3].location = location(longitude: .infinity)
        invalid[4].location = location(accuracy: -1)
        invalid[5].location = location(accuracy: .infinity)
        invalid[6].location = location(accuracy: .nan)
        invalid[7] = sample(7, accuracy: 500.001)
        invalid[8].location = nil
        let invalidReasons = GPSQualityCleanup.analyze(samples: invalid)
        check(Set(invalidReasons.keys) == Set(0..<8), "Flag invalid values and poor accuracy, but ignore absent locations")
        check((0..<7).allSatisfy { invalidReasons[$0] == .invalidCoordinate }, "Invalid coordinates/accuracy have the correct reason")
        check(invalidReasons[7] == .poorAccuracy, "Coarse accuracy has the correct reason")
        let stale = [sample(0, fixAge: -3.001), sample(1, fixAge: 30.001), sample(2, fixAge: nil)]
        let staleReasons = GPSQualityCleanup.analyze(samples: stale)
        check(Set(staleReasons.keys) == [0, 1] && staleReasons.values.allSatisfy { $0 == .staleTimestamp },
            "Reject stale and excessively future-dated fixes without rejecting legacy locations")
        print("PASS: invalid values, poor-accuracy boundaries, stale/future fix timestamps, and legacy unknown metadata")

        checkKept((0..<20).map { sample(Double($0), meters: Double($0) * 40, speed: 40) },
            "Preserve continuous driving at 40 m/s")
        checkKept((0..<20).map { sample(Double($0), meters: Double($0) * 250, speed: 250) },
            "A continuous fast trajectory without a return is not an isolated GPS jump")
        checkKept([sample(0), sample(1, meters: 25), sample(7_200, meters: 200_000), sample(7_201, meters: 200_025)],
            "Preserve legitimate travel across long recording gaps")
        checkKept([sample(0), sample(0, meters: 5), sample(1, meters: 25), sample(1, meters: 29), sample(2, meters: 50)],
            "Rounded equal sample/fix timestamps must not cause division-by-zero jump flags")
        checkKept((0..<15).map { sample(Double($0), fixAge: Double($0)) } +
            [sample(15, meters: 420), sample(16, meters: 448)],
            "Preserve stationary/reused fixes followed by ordinary travel measured over actual fix time")
        checkKept([sample(0), sample(11, fixAge: 11), sample(12, meters: 390, fixAge: -2),
            sample(13, meters: 418, fixAge: -2), sample(14, meters: 446, fixAge: -2)],
            "A 390 m change over 14 captured-fix seconds is legitimate despite a one-second sample gap")
        checkKept((0..<20).map { sample(Double($0), meters: Double($0) * 25, accuracy: nil, fixAge: nil) },
            "Older samples lacking accuracy and capturedAt metadata remain usable")
        print("PASS: legitimate fast travel, real gaps, equal timestamps, stationary duplicates, and cached-fix driving")

        try checkJump([sample(0), sample(1, meters: 20), sample(2, meters: 10_000),
            sample(3, meters: 60), sample(4, meters: 80)], indices: [2], "Remove a clearly bracketed isolated spike")
        var island = [sample(0), sample(1, meters: 20)]
        island += (2...11).map { sample(Double($0), meters: 10_000 + Double($0) * 10) }
        island += [sample(12, meters: 240), sample(13, meters: 260)]
        try checkJump(island, indices: Set(2...11), "Remove a short distinct-fix island that reconnects to a plausible route")
        var reusedIsland = [sample(0), sample(1, meters: 20)]
        reusedIsland += (2...12).map { sample(Double($0), meters: 10_000, fixAge: Double($0) - 2) }
        reusedIsland += [sample(13, meters: 260), sample(14, meters: 280)]
        try checkJump(reusedIsland, indices: Set(2...12), "All sample associations of one reused bad fix must be pruned together")
        var legacyIsland = [sample(0, fixAge: nil), sample(1, meters: 20, fixAge: nil)]
        legacyIsland += (2...7).map { sample(Double($0), meters: 10_000, fixAge: nil) }
        legacyIsland += [sample(8, meters: 160, fixAge: nil), sample(9, meters: 180, fixAge: nil)]
        try checkJump(legacyIsland, indices: Set(2...7), "Repeated legacy coordinates are treated as one short bad-fix run")
        let differingLegacyAccuracy = [sample(0, accuracy: 5, fixAge: nil),
            sample(1, meters: 10_000, accuracy: 5, fixAge: nil), sample(2, accuracy: 500, fixAge: nil),
            sample(3, meters: 800, accuracy: 5, fixAge: nil), sample(4, accuracy: 5, fixAge: nil)]
        try checkJump(differingLegacyAccuracy, indices: [1],
            "Collapsing surviving equal legacy coordinates must not discard their larger uncertainty")
        print("PASS: isolated spikes and short/reused-fix islands; idempotence and sample-data preservation")

        checkKept([sample(0, meters: 10_000), sample(1, meters: 10_000), sample(2), sample(3, meters: 20), sample(4, meters: 40)],
            "Do not guess which unbracketed prefix is wrong")
        checkKept([sample(0), sample(1, meters: 20), sample(2, meters: 40), sample(3, meters: 10_000), sample(4, meters: 10_000)],
            "Do not guess which unbracketed suffix is wrong")
        checkKept([sample(0), sample(1, meters: 20), sample(2, meters: 10_000), sample(3, meters: 10_020), sample(4, meters: 10_040)],
            "A one-way transition without a plausible returning neighbor remains ambiguous")
        checkKept([sample(0), sample(1, meters: 20), sample(2, meters: 260, accuracy: 100),
            sample(3, meters: 60), sample(4, meters: 80)],
            "Small jumps inside the accuracy allowance must not be pruned")
        var longIsland = [sample(0), sample(1, meters: 20)]
        longIsland += (2...25).map { sample(Double($0), meters: 10_000 + Double($0) * 10) }
        longIsland += [sample(26, meters: 520), sample(27, meters: 540)]
        checkKept(longIsland, "The short-run rule must not erase a longer ambiguous track segment")
        print("PASS: ambiguous prefixes/suffixes/transitions, accuracy allowance, and longer segments are preserved")

        if CommandLine.arguments.count > 1 {
            try inspectBackup(URL(fileURLWithPath: CommandLine.arguments[1]))
        }
    }

    static func readExactly(_ length: Int, from handle: FileHandle) throws -> Data {
        var result = Data()
        while result.count < length {
            guard let next = try handle.read(upToCount: length - result.count), !next.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            result.append(next)
        }
        return result
    }

    static func readInteger(from handle: FileHandle) throws -> UInt64 {
        try readExactly(8, from: handle).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    static func inspectBackup(_ url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let magic = Data("NetSpeedtest History Backup\n".utf8)
        check(try readExactly(magic.count, from: handle) == magic, "Read the optional backup format")
        check(try readInteger(from: handle) == 2, "Read the optional backup schema")
        let sessionCount = try readInteger(from: handle)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var sampleCount = 0
        var locationCount = 0
        var affectedSessions = 0
        var invalid = 0, poor = 0, stale = 0, jumps = 0
        for _ in 0..<sessionCount {
            try autoreleasepool {
                let length = try readInteger(from: handle)
                check(length <= 48 * 1_024 * 1_024, "Each optional backup record fits the app's supported session size")
                let data = try readExactly(Int(length), from: handle)
                check(try readExactly(32, from: handle) == Data(SHA256.hash(data: data)), "Verify the optional backup checksum")
                let session = try decoder.decode(MeasurementSession.self, from: data)
                let reasons = GPSQualityCleanup.analyze(samples: session.samples)
                sampleCount += session.samples.count
                locationCount += session.samples.filter { $0.location != nil }.count
                affectedSessions += reasons.isEmpty ? 0 : 1
                for reason in reasons.values {
                    switch reason {
                    case .invalidCoordinate: invalid += 1
                    case .poorAccuracy: poor += 1
                    case .staleTimestamp: stale += 1
                    case .isolatedJump: jumps += 1
                    }
                }
                var cleaned = session.samples
                for index in reasons.keys { cleaned[index].location = nil }
                checkKept(cleaned, "Cleanup proposals for the optional backup must be idempotent")
            }
        }
        check((try handle.read(upToCount: 1) ?? Data()).isEmpty, "The optional backup has no trailing data")
        print("BACKUP: \(sessionCount) tests, \(sampleCount) samples, \(locationCount) locations; \(affectedSessions) affected tests; " +
            "invalid=\(invalid), poorAccuracy=\(poor), staleTimestamp=\(stale), isolatedJump=\(jumps)")
    }
}
