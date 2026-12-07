
@main
private struct RouteRecordingChecks {
    static let epoch = Date(timeIntervalSince1970: 1_000_000)

    static func fix(_ second: Double) -> MeasurementLocation {
        MeasurementLocation(latitude: 40 + second / 1_000_000, longitude: -74,
                            speedMetersPerSecond: 15, courseDegrees: 0,
                            horizontalAccuracyMeters: 5, capturedAt: epoch.addingTimeInterval(second))
    }

    static func measurement() -> ActiveMeasurement {
        ActiveMeasurement(sourceURL: "https://example.invalid/test", configuredDurationMinutes: 1_440,
                          profileName: nil, networkSlice: "Default", multipathMode: "None",
                          parallelDownloads: 1, backgroundDownloaderEnabled: true, routeRecordingEnabled: true)
    }

    static func append(_ measurement: ActiveMeasurement, at second: Double, location: MeasurementLocation? = nil) {
        measurement.appendSample(timestamp: epoch.addingTimeInterval(second),
                                 throughputBps: 100_000_000, totalBytes: Int64(second * 12_500_000),
                                 observedInterface: "Cellular", location: location)
    }

    @MainActor
    static func main() throws {
        var cadence = MeasurementSampleCadence()
        let tickTimes = (0..<2_401).map { Double($0) * 0.25 + Double($0 % 3) * 0.001 }
        let recorded = tickTimes.filter { cadence.shouldRecord(at: epoch.addingTimeInterval($0)) }
        precondition(recorded.count == 601, "Timer jitter must not turn 600 seconds into a 1.25-second cadence")
        precondition(cadence.shouldRecord(at: epoch.addingTimeInterval(630)), "Record once when execution resumes")
        precondition(!cadence.shouldRecord(at: epoch.addingTimeInterval(630.1)), "Do not invent catch-up samples")
        precondition(cadence.shouldRecord(at: epoch.addingTimeInterval(630.1), force: true))
        print("PASS: one-second schedule survives jitter and suspension")

        let delayed = measurement()
        for second in 0..<40 { append(delayed, at: Double(second)) }
        delayed.applyRouteLocations((0..<20).map { fix(Double($0)) })
        for second in 0..<20 {
            precondition(delayed.samples[second].location?.capturedAt == epoch.addingTimeInterval(Double(second)))
        }
        precondition(delayed.samples[22...].allSatisfy { $0.location == nil }, "A GPS outage must remain unlocated")
        precondition(delayed.samples[10].throughputBps == 100_000_000, "Backfill must not rewrite throughput")
        delayed.applyRouteLocations([fix(5), fix(4)])
        precondition(delayed.samples[5].location == fix(5), "Late/out-of-order delivery must not replace a closer fix")
        print("PASS: delayed batches preserve capture times, throughput and genuine gaps")

        let stale = measurement()
        append(stale, at: 10, location: fix(0))
        stale.applyRouteLocations([fix(10)])
        precondition(stale.samples[0].location == fix(10), "Delayed GPS must correct a reused stale coordinate")
        let legacyJSON = "{\"latitude\":40,\"longitude\":-74,\"horizontalAccuracyMeters\":5}"
        let legacy = try JSONDecoder().decode(MeasurementLocation.self, from: Data(legacyJSON.utf8))
        precondition(legacy.capturedAt == nil)
        print("PASS: stale coordinates are corrected and legacy location JSON still decodes")

        // A literal pre-gradient history record: only raw bps and coordinates,
        // without stored colors, GPS capture times, or newer history summaries.
        let legacySessionJSON = """
        {
          "id": "00000000-0000-0000-0000-000000000001",
          "startedAt": "2025-06-01T12:00:00Z", "endedAt": "2025-06-01T12:00:03Z",
          "sourceURL": "https://example.invalid/legacy", "configuredDurationMinutes": 1,
          "networkSlice": "Default", "multipathMode": "None", "parallelDownloads": 1,
          "backgroundDownloaderEnabled": true, "routeRecordingEnabled": true,
          "totalTransferredBytes": 100000000, "peakThroughputBps": 600000000,
          "medianThroughputBps": 225000000, "p95ThroughputBps": 600000000,
          "timeBelowThresholdSeconds": 0, "observedInterface": "Cellular",
          "quality": {"probeCount": 0, "failedProbeCount": 0},
          "samples": [
            {"id": "00000000-0000-0000-0000-000000000011", "timestamp": "2025-06-01T12:00:00Z",
             "throughputBps": 200000000, "totalBytes": 0, "observedInterface": "Cellular",
             "location": {"latitude": 40, "longitude": -74, "horizontalAccuracyMeters": 5}},
            {"id": "00000000-0000-0000-0000-000000000012", "timestamp": "2025-06-01T12:00:01Z",
             "throughputBps": 250000000, "totalBytes": 25000000, "observedInterface": "Cellular",
             "location": {"latitude": 40.0001, "longitude": -74, "horizontalAccuracyMeters": 5}},
            {"id": "00000000-0000-0000-0000-000000000013", "timestamp": "2025-06-01T12:00:02Z",
             "throughputBps": 225000000, "totalBytes": 50000000, "observedInterface": "Cellular"},
            {"id": "00000000-0000-0000-0000-000000000014", "timestamp": "2025-06-01T12:00:03Z",
             "throughputBps": 600000000, "totalBytes": 100000000, "observedInterface": "Cellular",
             "location": {"latitude": 40.0003, "longitude": -74, "horizontalAccuracyMeters": 5}}
          ],
          "connectionTelemetry": [], "failures": []
        }
        """
        let legacyDecoder = JSONDecoder()
        legacyDecoder.dateDecodingStrategy = .iso8601
        let legacySession = try legacyDecoder.decode(MeasurementSession.self, from: Data(legacySessionJSON.utf8))
        let legacyRoute = RouteHeatmapData.route(for: legacySession.samples)
        precondition(legacyRoute.map(\.sampleIndex) == [0, 1, 3], "Old history must retain its missing GPS sample")
        precondition(legacyRoute.map(\.throughputBps) == [200_000_000, 250_000_000, 600_000_000],
                     "Old raw throughput must reach the gradient without rescaling or rewriting")
        precondition(legacyRoute.allSatisfy { $0.capturedAt == nil }, "Legacy recording timestamps must remain optional")
        let legacyGeometry = try RouteMapGeometry.prepare(routes: [legacyRoute])
        let legacyDots = legacyGeometry.chunks.flatMap(\.dots)
        precondition(legacyGeometry.pointCount == 3 && legacyGeometry.segmentCount == 1,
                     "Legacy history must display all usable locations while preserving its GPS gap")
        precondition(legacyDots.map(\.band) == legacyRoute.map { RouteThroughputScale.colorIndex(for: $0.throughputBps) })
        precondition(legacyDots[0].band != legacyDots[1].band,
                     "Old tests must gain gradient detail within the former 150-500 Mbps bucket")
        let legacySegment = legacyGeometry.chunks.flatMap(\.segments)[0]
        precondition(legacySegment.band == legacyDots[0].band && legacySegment.endBand == legacyDots[1].band,
                     "Legacy route lines must retain their distinct endpoint throughput colors")
        print("PASS: literal legacy saved results show gradient detail and retain GPS gaps without migration")

        var summary = RouteLocationSummary()
        [0.0, 1, 2, 2, 1, 12].forEach { summary.recordFix(at: epoch.addingTimeInterval($0)) }
        precondition(summary.fixCount == 4 && summary.longestFixIntervalSeconds == 10)
        precondition(summary.averageFixIntervalSeconds == 4)
        print("PASS: GPS diagnostics count distinct fixes and reveal delivery-independent gaps")

        let day = measurement()
        for second in 0...86_400 { append(day, at: Double(second), location: fix(Double(second))) }
        precondition(day.samples.count == 86_401, "A day-long recording must retain one-second samples")
        precondition(day.samples[3_600].timestamp == epoch.addingTimeInterval(3_600))
        let session = day.completed(at: epoch.addingTimeInterval(86_400), totalTransferredBytes: 1, completionReason: .completed)
        let encoded = try JSONEncoder().encode(session)
        precondition(encoded.count < 48 * 1_024 * 1_024, "A full day must fit the per-store safety bound by itself")
        let decoded = try JSONDecoder().decode(MeasurementSession.self, from: encoded)
        precondition(decoded.samples.count == 86_401)
        let storeEncoder = JSONEncoder()
        storeEncoder.dateEncodingStrategy = .iso8601
        storeEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let storedData = try storeEncoder.encode([session])
        precondition(storedData.count < 48 * 1_024 * 1_024, "A full day must fit the actual history encoding")
        var oldSession = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        oldSession.removeValue(forKey: "routeLocationSummary")
        let oldDecoded = try JSONDecoder().decode(MeasurementSession.self, from: JSONSerialization.data(withJSONObject: oldSession))
        precondition(oldDecoded.routeLocationSummary == nil)
        print("PASS: 24-hour retention and backward-compatible history (\(storedData.count) bytes on disk)")

        let route = RouteHeatmapData.route(for: Array(day.samples.prefix(3_600)))
        precondition(route.count == 3_600, "Single-route map must not discard 3,300 points")
        let combined = RouteHeatmapData.routes(for: [session, session])
        precondition(combined.count == 2 && combined.allSatisfy { $0.count == 86_401 })
        let map = MKMapView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        let coordinator = RouteHeatmapCoordinator()
        let routes = [route, route]
        let prepared = try RouteMapGeometry.prepare(routes: routes)
        coordinator.install(on: map, geometry: prepared)
        precondition(map.overlays.count == 1)
        let polygonCount = prepared.pointCount
        let segmentCount = prepared.segmentCount
        precondition(polygonCount == 7_200 && segmentCount == 7_198, "All points retained; separate drives never joined")
        for overlay in map.overlays {
            _ = coordinator.mapView(map, rendererFor: overlay)
        }
        print("PASS: all map points retained with \(map.overlays.count) lightweight overlay and separate routes")

        var gapSamples = Array(day.samples.prefix(6))
        gapSamples[2].location = nil
        let withPrunedPoint = RouteHeatmapData.route(for: gapSamples)
        let prunedGeometry = try RouteMapGeometry.prepare(routes: [withPrunedPoint])
        coordinator.install(on: map, geometry: prunedGeometry)
        let gapSegmentCount = (map.overlays.first as! RouteHeatmapOverlay).geometry.segmentCount
        precondition(gapSegmentCount == 3, "Never bridge a removed location, and refresh existing map overlays")
        coordinator.install(on: map, geometry: try RouteMapGeometry.prepare(routes: [route]))
        let restoredSegments = (map.overlays.first as! RouteHeatmapOverlay).geometry.segmentCount
        precondition(restoredSegments == 3599, "Undo must restore map connections")
        let gap = measurement()
        append(gap, at: 0, location: fix(0))
        append(gap, at: 60, location: fix(60))
        let gapRoute = RouteHeatmapData.route(for: gap.samples)
        precondition(gapRoute.count == 2 && !gapRoute[0].connects(to: gapRoute[1]), "Keep both locations across a long gap without inventing a connecting line")
        let shortGap = measurement()
        for second in [0.0, 1, 11, 12] { append(shortGap, at: second, location: fix(second)) }
        shortGap.markThroughputGap()
        shortGap.appendSample(timestamp: epoch.addingTimeInterval(13), throughputBps: 0, totalBytes: 150_000_000,
                              observedInterface: "Cellular", location: fix(13))
        append(shortGap, at: 14, location: fix(14))
        let savedShortGap = shortGap.completed(at: epoch.addingTimeInterval(14), totalTransferredBytes: 175_000_000,
                                               completionReason: .completed)
        precondition(shortGap.timeBelowThresholdSeconds == 0 && savedShortGap.timeBelowThresholdSeconds == 0,
                     "Time below threshold must exclude the explicitly interrupted interval")
        let restoredShortGap = try legacyDecoder.decode(MeasurementSession.self, from: storeEncoder.encode(savedShortGap))
        let shortGapGeometry = try RouteMapGeometry.prepare(routes: [RouteHeatmapData.route(for: restoredShortGap.samples)])
        precondition(shortGapGeometry.pointCount == 6 && shortGapGeometry.segmentCount == 3,
                     "Elapsed and explicit gaps must survive when both bordering locations are present")
        var invalidMapSamples = Array(day.samples.prefix(2))
        invalidMapSamples[0].location = MeasurementLocation(latitude: 1000, longitude: 0, speedMetersPerSecond: nil, courseDegrees: nil, horizontalAccuracyMeters: nil)
        precondition(RouteHeatmapData.route(for: invalidMapSamples).count == 1)
        print("PASS: maps preserve gaps, exclude invalid coordinates, and refresh after cleanup/undo")

    }
}
