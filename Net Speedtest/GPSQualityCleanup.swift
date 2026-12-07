import Foundation

enum GPSCleanupReason: String, Codable, CaseIterable {
    case invalidCoordinate
    case poorAccuracy
    case staleTimestamp
    case isolatedJump

    var displayName: String {
        switch self {
        case .invalidCoordinate: return "Invalid coordinates"
        case .poorAccuracy: return "Poor accuracy"
        case .staleTimestamp: return "Stale timestamps"
        case .isolatedJump: return "Isolated jumps"
        }
    }
}

/// Conservative route cleanup. Missing legacy metadata and long recording gaps
/// are not evidence of a bad fix. Only locations are selected for removal.
enum GPSQualityCleanup {
    static let maximumAccuracyMeters = 500.0
    private static let maximumSpeedMetersPerSecond = 100.0
    private static let maximumExcursionSeconds = 20.0
    private static let maximumContextSeconds = 120.0

    private struct Fix {
        var sampleIndices: [Int]
        let location: MeasurementLocation
        let firstSampleAt: Date
        var lastSampleAt: Date

        var arrival: Date { location.capturedAt ?? firstSampleAt }
        var departure: Date { location.capturedAt ?? lastSampleAt }
    }

    static func analyze(samples: [MeasurementSample]) -> [Int: GPSCleanupReason] {
        var rejected: [Int: GPSCleanupReason] = [:]
        var fixes: [Fix] = []
        for (index, sample) in samples.enumerated() {
            guard let location = sample.location else { continue }
            if !isValidCoordinate(location) {
                rejected[index] = .invalidCoordinate
                continue
            }
            if let accuracy = location.horizontalAccuracyMeters {
                if !accuracy.isFinite || accuracy < 0 {
                    rejected[index] = .invalidCoordinate
                    continue
                }
                if accuracy > maximumAccuracyMeters {
                    rejected[index] = .poorAccuracy
                    continue
                }
            }
            if let capturedAt = location.capturedAt {
                let age = sample.timestamp.timeIntervalSince(capturedAt)
                // Backfill can legitimately use a fix just after a sample;
                // ISO8601 persistence also rounds away fractional seconds.
                if !age.isFinite || age < -3 || age > 30 {
                    rejected[index] = .staleTimestamp
                    continue
                }
            }
            if let last = fixes.last,
               last.location.latitude == location.latitude,
               last.location.longitude == location.longitude,
               last.location.capturedAt == location.capturedAt,
               last.location.horizontalAccuracyMeters == location.horizontalAccuracyMeters,
               (0...30).contains(sample.timestamp.timeIntervalSince(last.lastSampleAt)) {
                fixes[fixes.count - 1].sampleIndices.append(index)
                fixes[fixes.count - 1].lastSampleAt = sample.timestamp
            } else {
                fixes.append(Fix(sampleIndices: [index], location: location,
                                 firstSampleAt: sample.timestamp, lastSampleAt: sample.timestamp))
            }
        }

        // Require an impossible departure AND return, with sensible anchors on
        // both sides. A single discontinuity does not identify the wrong side.
        // Reused fixes count once, so a cached fix cannot corroborate itself.
        guard fixes.count >= 3 else { return rejected }
        var first = 1
        while first < fixes.count - 1 {
            let before = fixes[first - 1]
            guard isImpossible(from: before, to: fixes[first]) else {
                first += 1
                continue
            }
            var removedThrough: Int?
            for last in first..<min(fixes.count - 1, first + 32) {
                let duration = fixes[last].lastSampleAt.timeIntervalSince(fixes[first].firstSampleAt)
                guard (0...maximumExcursionSeconds).contains(duration) else { break }
                let after = fixes[last + 1]
                let context = after.arrival.timeIntervalSince(before.departure)
                guard context > 0, context <= maximumContextSeconds,
                      isImpossible(from: fixes[last], to: after),
                      !isImpossible(from: before, to: after) else { continue }
                for fix in fixes[first...last] {
                    for index in fix.sampleIndices { rejected[index] = .isolatedJump }
                }
                removedThrough = last
                break
            }
            // Do not cascade decisions by letting a rejected fix become an
            // anchor. Overlapping ambiguous excursions are left unchanged.
            first = (removedThrough.map { $0 + 2 }) ?? (first + 1)
        }
        return rejected
    }

    static func isValidCoordinate(_ location: MeasurementLocation) -> Bool {
        location.latitude.isFinite && location.longitude.isFinite &&
            (-90...90).contains(location.latitude) && (-180...180).contains(location.longitude)
    }

    private static func isImpossible(from first: Fix, to second: Fix) -> Bool {
        let elapsed = second.arrival.timeIntervalSince(first.departure)
        // Subsecond timestamps were not retained in older files. Equal-time
        // positions and long gaps cannot establish impossible motion here.
        guard elapsed > 0, elapsed <= maximumContextSeconds else { return false }
        let distance = distanceMeters(from: first.location, to: second.location)
        let uncertainty = 100 + 3 * ((first.location.horizontalAccuracyMeters ?? 50) +
                                    (second.location.horizontalAccuracyMeters ?? 50))
        return distance > 250 && distance - uncertainty > maximumSpeedMetersPerSecond * elapsed
    }

    static func distanceMeters(from first: MeasurementLocation, to second: MeasurementLocation) -> Double {
        let radians = Double.pi / 180
        let lat1 = first.latitude * radians
        let lat2 = second.latitude * radians
        let dlat = (second.latitude - first.latitude) * radians
        let dlon = (second.longitude - first.longitude) * radians
        let a = pow(sin(dlat / 2), 2) + cos(lat1) * cos(lat2) * pow(sin(dlon / 2), 2)
        return 6_371_000 * 2 * atan2(sqrt(max(0, min(1, a))), sqrt(max(0, 1 - a)))
    }
}
