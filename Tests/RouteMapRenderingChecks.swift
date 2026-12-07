@main
private struct RouteMapRenderingChecks {
    static let size = 256
    static let origin = MKMapPoint(CLLocationCoordinate2D(latitude: 40, longitude: -74))
    static let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    static func check(_ condition: Bool, _ message: String, line: UInt = #line) {
        guard condition else {
            fputs("FAIL at line \(line): \(message)\n", stderr)
            exit(1)
        }
    }

    struct Bitmap {
        let bytes: [UInt8]
        func pixel(_ x: Int, _ y: Int) -> [UInt8] {
            // Quartz bitmap rows run opposite to the renderer coordinate space.
            let offset = ((size - 1 - y) * size + x) * 4
            return Array(bytes[offset..<(offset + 4)])
        }
        var paintedPixelCount: Int {
            stride(from: 3, to: bytes.count, by: 4).filter { bytes[$0] > 0 }.count
        }
    }

    static func viewport(scale: Double) -> MKMapRect {
        MKMapRect(x: origin.x, y: origin.y, width: Double(size) / scale, height: Double(size) / scale)
    }

    static func center(_ x: Double, _ y: Double, scale: Double) -> MKMapPoint {
        MKMapPoint(x: origin.x + x / scale, y: origin.y + y / scale)
    }

    static func geometry(dots: [RouteMapGeometry.Dot] = [], segments: [RouteMapGeometry.Segment] = []) -> RouteMapGeometry {
        let bounds = (dots.map(\.bounds) + segments.map(\.bounds)).reduce(MKMapRect.null) { $0.union($1) }
        return RouteMapGeometry(
            chunks: [.init(dots: dots, segments: segments, bounds: bounds)], bounds: bounds,
            pointCount: dots.count, segmentCount: segments.count, region: MKCoordinateRegion(bounds)
        )
    }

    static func render(_ geometry: RouteMapGeometry, scale: Double) -> Bitmap {
        let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let renderer = RouteHeatmapRenderer(overlay: RouteHeatmapOverlay(geometry: geometry))
        let mapRect = viewport(scale: scale)
        let localRect = renderer.rect(for: mapRect)
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -localRect.minX, y: -localRect.minY)
        renderer.draw(mapRect, zoomScale: scale, in: context)
        let bytes = context.data!.bindMemory(to: UInt8.self, capacity: size * size * 4)
        return Bitmap(bytes: Array(UnsafeBufferPointer(start: bytes, count: size * size * 4)))
    }

    static func point(_ index: Int, x: Double, y: Double = 128, scale: Double = 0.01) -> RouteHeatmapPoint {
        RouteHeatmapPoint(
            id: UUID(), sampleIndex: index, timestamp: epoch.addingTimeInterval(Double(index * 10)),
            capturedAt: epoch.addingTimeInterval(Double(index * 10)), coordinate: center(x, y, scale: scale).coordinate,
            throughputBps: 250_000_000, horizontalAccuracyMeters: 5
        )
    }

    @MainActor
    static func main() async throws {
        let anchors = RouteThroughputScale.anchors
        check(anchors.map(\.bps) == [0, 50_000_000, 150_000_000, 500_000_000, 1_000_000_000, 2_000_000_000],
              "The map and reference scale must use the same fixed throughput anchors")
        check(RouteThroughputScale.paletteSize == 256 && RouteThroughputScale.colors.count == 256,
              "The gradient must retain substantially more detail than four throughput bands")
        check(RouteThroughputScale.colorIndex(for: -1) == 0 &&
              RouteThroughputScale.colorIndex(for: -.infinity) == 0 &&
              RouteThroughputScale.colorIndex(for: .nan) == 0,
              "Negative and invalid throughput must safely use the bottom of the scale")
        check(RouteThroughputScale.colorIndex(for: 2_000_000_000) == 255 &&
              RouteThroughputScale.colorIndex(for: .greatestFiniteMagnitude) == 255 &&
              RouteThroughputScale.colorIndex(for: .infinity) == 255,
              "Values at or above the upper reference must safely use the top of the scale")
        let indices = (0...8_000).map { RouteThroughputScale.colorIndex(for: Double($0) * 250_000) }
        check(zip(indices, indices.dropFirst()).allSatisfy { pair in pair.0 <= pair.1 },
              "Increasing throughput must never move backward through the palette")
        check(Set(indices).count == 256, "The measured scale must reach every gradient color")
        print("PASS: fixed gradient anchors, all 256 colors, monotonicity, clamping and invalid values")

        // Exercise the actual custom renderer at two radically different zooms.
        let anchorIndices = anchors.map { RouteThroughputScale.colorIndex(for: $0.bps) }
        for scale in [0.002, 0.2] {
            let segments = anchors.indices.map { anchor in
                RouteMapGeometry.Segment(
                    start: center(32, Double(24 + anchor * 40), scale: scale),
                    end: center(224, Double(24 + anchor * 40), scale: scale), band: anchorIndices[anchor]
                )
            }
            let bitmap = render(geometry(segments: segments), scale: scale)
            for anchor in anchors.indices {
                let rgba = bitmap.pixel(128, 24 + anchor * 40)
                let expected = [anchors[anchor].red, anchors[anchor].green, anchors[anchor].blue]
                check(rgba[3] == 255, "Every throughput anchor must render a solid line at zoom \(scale)")
                check((0..<3).allSatisfy { abs(Double(rgba[$0]) - expected[$0] * 255) <= 2 },
                      "Throughput anchor \(anchor) must match the reference scale RGB at zoom \(scale)")
            }

            let lower = RouteThroughputScale.colorIndex(for: 200_000_000)
            let upper = RouteThroughputScale.colorIndex(for: 250_000_000)
            let nearby = render(geometry(segments: [
                .init(start: center(32, 80, scale: scale), end: center(224, 80, scale: scale), band: lower),
                .init(start: center(32, 176, scale: scale), end: center(224, 176, scale: scale), band: upper)
            ]), scale: scale)
            check(nearby.pixel(128, 80) != nearby.pixel(128, 176),
                  "200 and 250 Mbps must have visibly distinct pixels within the former 150-500 Mbps bucket")

            let gradient = render(geometry(segments: [
                .init(start: center(32, 128, scale: scale), end: center(224, 128, scale: scale),
                      band: lower, endBand: upper)
            ]), scale: scale)
            let start = gradient.pixel(40, 128)
            let middle = gradient.pixel(128, 128)
            let end = gradient.pixel(216, 128)
            check(start[3] == 255 && middle[3] == 255 && end[3] == 255,
                  "A varying-throughput line must remain continuous at zoom \(scale)")
            check(start != middle && middle != end && start != end,
                  "A segment must interpolate endpoint throughput instead of painting one average color")
        }
        print("PASS: actual bitmap rendering matches the scale and distinguishes nearby throughput at near and far zooms")

        let scale = 0.01
        let red = RouteMapGeometry.Dot(center: center(80.05, 80.05, scale: scale), band: 0)
        let sameCellRed = RouteMapGeometry.Dot(center: center(80.1, 80.1, scale: scale), band: 0)
        let teal = RouteMapGeometry.Dot(center: red.center, band: RouteThroughputScale.colorIndex(for: 500_000_000))
        let oneRed = render(geometry(dots: [red]), scale: scale)
        let twoReds = render(geometry(dots: [red, sameCellRed]), scale: scale)
        check(oneRed.bytes == twoReds.bytes, "Marks in the same two-pixel cell and palette color should not accumulate opacity")
        let bothBands = render(geometry(dots: [red, teal]), scale: scale)
        let onlyTeal = render(geometry(dots: [teal]), scale: scale)
        check(bothBands.pixel(80, 80)[0] > onlyTeal.pixel(80, 80)[0] + 20,
              "Coalescing must retain coincident marks from different throughput colors")
        print("PASS: same-color two-pixel duplicates coalesce while coincident different-color marks remain")

        let offscreen = RouteMapGeometry.Dot(center: center(-100, -100, scale: scale), band: 0)
        let offscreenLine = RouteMapGeometry.Segment(
            start: center(300, 20, scale: scale), end: center(300, 200, scale: scale), band: 1
        )
        check(render(geometry(dots: [offscreen], segments: [offscreenLine]), scale: scale).paintedPixelCount == 0,
              "Offscreen chunks must not paint the viewport")
        let boundaryLine = RouteMapGeometry.Segment(
            start: center(-2, 32, scale: scale), end: center(-2, 224, scale: scale), band: 0
        )
        let boundary = render(geometry(segments: [boundaryLine]), scale: scale)
        check(boundary.pixel(0, 128)[3] > 0, "Line centers outside a tile must still paint their overlapping stroke")
        check(boundary.pixel(8, 128)[3] == 0, "Boundary stroke should preserve its screen width")
        let boundaryDot = RouteMapGeometry.Dot(center: center(-1, 128, scale: scale), band: 2)
        check(render(geometry(dots: [boundaryDot]), scale: scale).pixel(0, 128)[3] > 0,
              "Small point near a tile edge must retain its screen-sized mark")
        print("PASS: offscreen marks do not paint and padded queries retain boundary strokes and dots")

        let gapRoute = [point(0, x: 30), point(1, x: 60), point(3, x: 160), point(4, x: 190)]
        let gap = try RouteMapGeometry.prepare(routes: [gapRoute])
        check(gap.pointCount == 4 && gap.segmentCount == 2, "A removed sample must leave two separate route segments")
        check(gap.chunks.flatMap(\.dots).allSatisfy { $0.band == RouteThroughputScale.colorIndex(for: 250_000_000) },
              "Prepared geometry must derive gradient colors from the existing raw throughput values")
        let gapBitmap = render(gap, scale: scale)
        check(gapBitmap.pixel(45, 128)[3] > 0 && gapBitmap.pixel(175, 128)[3] > 0, "Both sides of a route gap must render")
        check(gapBitmap.pixel(110, 128)[3] == 0, "Renderer must not bridge the missing recording")
        let separated = try RouteMapGeometry.prepare(routes: [Array(gapRoute.prefix(2)), Array(gapRoute.suffix(2))])
        check(separated.segmentCount == 2, "Separate drive sessions must not connect")
        check(render(separated, scale: scale).pixel(110, 128)[3] == 0, "Separated sessions leave a visible gap")
        let longRoute = (0..<600).map { point($0, x: Double($0) / 4) }
        let chunked = try RouteMapGeometry.prepare(routes: [longRoute])
        check(chunked.chunks.count == 3 && chunked.pointCount == 600 && chunked.segmentCount == 599,
              "Chunking must retain every point and segment")
        let boundaryStart = MKMapPoint(longRoute[255].coordinate)
        let boundaryEnd = MKMapPoint(longRoute[256].coordinate)
        check(chunked.chunks[1].segments.contains {
            $0.start.x == boundaryStart.x && $0.start.y == boundaryStart.y &&
            $0.end.x == boundaryEnd.x && $0.end.y == boundaryEnd.y
        }, "Segment crossing the 256-point chunk boundary must be retained")
        print("PASS: rendered gaps and separate sessions stay disconnected; chunk boundaries retain their segment")

        let cancelled = Task.detached {
            while !Task.isCancelled { await Task.yield() }
            var builder = RouteMapGeometry.Builder()
            try builder.append(longRoute)
        }
        cancelled.cancel()
        do {
            try await cancelled.value
            check(false, "Cancelled geometry preparation must throw")
        } catch is CancellationError {
            print("PASS: cancelled geometry preparation stops before processing another chunk")
        }

        let map = MKMapView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        let coordinator = RouteHeatmapCoordinator()
        coordinator.install(on: map, geometry: gap)
        let initialOverlay = map.overlays[0] as! RouteHeatmapOverlay
        map.setRegion(MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 39, longitude: -73),
            span: MKCoordinateSpan(latitudeDelta: 0.25, longitudeDelta: 0.4)
        ), animated: false)
        let chosenRegion = map.region
        coordinator.install(on: map, geometry: gap)
        check(map.overlays.count == 1 && (map.overlays[0] as! RouteHeatmapOverlay) === initialOverlay,
              "Repeated SwiftUI updates must retain the existing overlay")
        check(map.region.center.latitude == chosenRegion.center.latitude &&
              map.region.center.longitude == chosenRegion.center.longitude &&
              map.region.span.latitudeDelta == chosenRegion.span.latitudeDelta &&
              map.region.span.longitudeDelta == chosenRegion.span.longitudeDelta,
              "Repeated installation of the same geometry must preserve the user's camera")
        coordinator.install(on: map, geometry: chunked)
        check(map.overlays.count == 1 && (map.overlays[0] as! RouteHeatmapOverlay) !== initialOverlay &&
              (map.overlays[0] as! RouteHeatmapOverlay).geometry.id == chunked.id,
              "New geometry must replace the old overlay")
        print("PASS: unchanged geometry preserves overlay and camera; changed geometry replaces the overlay")
    }
}
