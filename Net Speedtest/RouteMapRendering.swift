import Foundation
import MapKit

/// A fixed scale keeps new and historical recordings directly comparable.
/// The anchors occupy equal space in the legend, preserving useful detail at
/// lower speeds while still covering multi-gigabit results.
enum RouteThroughputScale {
    static let paletteSize = 256
    static let anchors: [(bps: Double, red: Double, green: Double, blue: Double)] = [
        (0, 1, 0.231, 0.188),
        (50_000_000, 1, 0.584, 0),
        (150_000_000, 1, 0.8, 0),
        (500_000_000, 0.204, 0.78, 0.349),
        (1_000_000_000, 0.188, 0.69, 0.78),
        (2_000_000_000, 0, 0.478, 1)
    ]

    static func colorIndex(for bps: Double) -> Int {
        // NaN, negative values and negative infinity use the bottom of the
        // scale; positive infinity and speeds over 2 Gbps use the top.
        guard bps > 0 else { return 0 }
        guard bps < anchors[anchors.count - 1].bps else { return paletteSize - 1 }
        for index in 0..<(anchors.count - 1) {
            let lower = anchors[index].bps
            let upper = anchors[index + 1].bps
            if bps <= upper {
                let fraction = (bps - lower) / (upper - lower)
                let position = (Double(index) + fraction) / Double(anchors.count - 1)
                return Int((position * Double(paletteSize - 1)).rounded())
            }
        }
        return paletteSize - 1
    }

    static let colors: [CGColor] = (0..<paletteSize).map { index in
        let position = Double(index) * Double(anchors.count - 1) / Double(paletteSize - 1)
        let lowerIndex = min(Int(position), anchors.count - 2)
        let fraction = position - Double(lowerIndex)
        let lower = anchors[lowerIndex]
        let upper = anchors[lowerIndex + 1]
        return CGColor(
            srgbRed: lower.red + (upper.red - lower.red) * fraction,
            green: lower.green + (upper.green - lower.green) * fraction,
            blue: lower.blue + (upper.blue - lower.blue) * fraction,
            alpha: 1
        )
    }
}

enum RouteHeatmapData {
    static func route(for samples: [MeasurementSample]) -> [RouteHeatmapPoint] {
        samples.enumerated().compactMap { index, sample -> RouteHeatmapPoint? in
            guard let location = sample.location, GPSQualityCleanup.isValidCoordinate(location) else { return nil }
            return RouteHeatmapPoint(
                id: sample.id,
                sampleIndex: index,
                timestamp: sample.timestamp,
                capturedAt: location.capturedAt,
                coordinate: CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude),
                throughputBps: sample.throughputBps,
                horizontalAccuracyMeters: location.horizontalAccuracyMeters,
                measurementSegment: sample.measurementSegment
            )
        }
    }

    static func routes(for sessions: [MeasurementSession]) -> [[RouteHeatmapPoint]] {
        sessions.map { route(for: $0.samples) }
            .filter { !$0.isEmpty }
    }


}

struct RouteHeatmapPoint: Identifiable, Sendable {
    let id: UUID
    let sampleIndex: Int
    let timestamp: Date
    let capturedAt: Date?
    let coordinate: CLLocationCoordinate2D
    let throughputBps: Double
    let horizontalAccuracyMeters: Double?
    var measurementSegment: Int? = nil

    static func band(for bps: Double) -> Int {
        RouteThroughputScale.colorIndex(for: bps)
    }
}

/// Value-only geometry shared by MapKit's concurrent tile drawing calls.
/// All recorded points remain here; only indistinguishable screen marks coalesce.
struct RouteMapGeometry: Sendable {
    struct Dot: Sendable {
        let center: MKMapPoint
        let band: Int

        var bounds: MKMapRect {
            MKMapRect(x: center.x - 1, y: center.y - 1, width: 2, height: 2)
        }
    }

    struct Segment: Sendable {
        let start: MKMapPoint
        let end: MKMapPoint
        // "band" now refers to a palette index rather than one of four buckets.
        let band: Int
        let endBand: Int

        init(start: MKMapPoint, end: MKMapPoint, band: Int, endBand: Int? = nil) {
            self.start = start
            self.end = end
            self.band = band
            self.endBand = endBand ?? band
        }

        func paletteIndex(at fraction: Double) -> Int {
            let fraction = fraction.isNaN ? 0 : min(1, max(0, fraction))
            return min(RouteThroughputScale.paletteSize - 1,
                       max(0, Int((Double(band) + Double(endBand - band) * fraction).rounded())))
        }

        /// Screen-space subdivisions keep short segments cheap and long
        /// transitions smooth, without expanding stored route geometry.
        func pieceCount(screenLength: Double) -> Int {
            guard screenLength.isFinite, screenLength > 0, band != endBand else { return 1 }
            return min(32, abs(endBand - band) + 1, max(1, Int(min(32, ceil(screenLength / 4)))))
        }

        var bounds: MKMapRect {
            MKMapRect(x: min(start.x, end.x), y: min(start.y, end.y),
                      width: max(1, abs(end.x - start.x)), height: max(1, abs(end.y - start.y)))
        }
    }

    struct Chunk: Sendable {
        let dots: [Dot]
        let segments: [Segment]
        let bounds: MKMapRect
    }

    let id = UUID()
    let chunks: [Chunk]
    let bounds: MKMapRect
    let pointCount: Int
    let segmentCount: Int
    let region: MKCoordinateRegion

    struct Builder {
        private var chunks: [Chunk] = []
        private var bounds = MKMapRect.null
        private var pointCount = 0
        private var segmentCount = 0

        mutating func append(_ route: [RouteHeatmapPoint]) throws {
            var dots: [Dot] = []
            var segments: [Segment] = []
            var chunkBounds = MKMapRect.null
            var previous: (RouteHeatmapPoint, MKMapPoint)?
            for (index, point) in route.enumerated() {
                if index.isMultiple(of: 256) { try Task.checkCancellation() }
                // Mercator maps cannot project the poles.
                let latitude = min(85.05112878, max(-85.05112878, point.coordinate.latitude))
                let center = MKMapPoint(CLLocationCoordinate2D(latitude: latitude, longitude: point.coordinate.longitude))
                let dot = Dot(center: center, band: RouteHeatmapPoint.band(for: point.throughputBps))
                dots.append(dot)
                chunkBounds = chunkBounds.union(dot.bounds)
                if let (prior, priorCenter) = previous, prior.connects(to: point),
                   abs(center.x - priorCenter.x) < MKMapRect.world.size.width / 2 {
                    let segment = Segment(start: priorCenter, end: center,
                        band: RouteHeatmapPoint.band(for: prior.throughputBps), endBand: dot.band)
                    segments.append(segment)
                    chunkBounds = chunkBounds.union(segment.bounds)
                }
                previous = (point, center)
                if dots.count == 256 || index == route.count - 1 {
                    chunks.append(Chunk(dots: dots, segments: segments, bounds: chunkBounds))
                    bounds = bounds.union(chunkBounds)
                    pointCount += dots.count
                    segmentCount += segments.count
                    dots = []
                    segments = []
                    chunkBounds = .null
                }
            }
        }

        func finish() -> RouteMapGeometry {
            let visibleBounds = bounds.isNull ? MKMapRect.world : bounds
            let width = max(1_000, visibleBounds.size.width * 1.35)
            let height = max(1_000, visibleBounds.size.height * 1.35)
            let padded = MKMapRect(x: visibleBounds.midX - width / 2, y: visibleBounds.midY - height / 2,
                                   width: width, height: height).intersection(.world)
            return RouteMapGeometry(chunks: chunks, bounds: visibleBounds, pointCount: pointCount,
                                    segmentCount: segmentCount, region: MKCoordinateRegion(padded))
        }
    }

    static func prepare(routes: [[RouteHeatmapPoint]]) throws -> RouteMapGeometry {
        var builder = Builder()
        for route in routes { try builder.append(route) }
        return builder.finish()
    }
}

final class RouteHeatmapOverlay: NSObject, MKOverlay {
    let geometry: RouteMapGeometry
    var boundingMapRect: MKMapRect { geometry.bounds }
    var coordinate: CLLocationCoordinate2D { MKMapPoint(x: geometry.bounds.midX, y: geometry.bounds.midY).coordinate }

    init(geometry: RouteMapGeometry) { self.geometry = geometry }
}

final class RouteHeatmapRenderer: MKOverlayRenderer {
    private struct DotKey: Hashable {
        let x: Int64
        let y: Int64
    }
    private struct SegmentKey: Hashable {
        let x1: Int64
        let y1: Int64
        let x2: Int64
        let y2: Int64
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard zoomScale.isFinite, zoomScale > 0,
              let routeOverlay = overlay as? RouteHeatmapOverlay else { return }
        // Screen-space detail changes with zoom, never the stored route. Each
        // color keeps its own marks, including short low-throughput sections.
        let quantum = 2 / zoomScale
        let query = mapRect.insetBy(dx: -4 / zoomScale, dy: -4 / zoomScale)
        // Allocate paths only for colors actually visible in this tile.
        let colorCount = RouteThroughputScale.paletteSize
        var dots = [CGMutablePath?](repeating: nil, count: colorCount)
        var lines = [CGMutablePath?](repeating: nil, count: colorCount)
        var seenDots = [Set<DotKey>](repeating: [], count: colorCount)
        var seenLines = [Set<SegmentKey>](repeating: [], count: colorCount)

        for chunk in routeOverlay.geometry.chunks where chunk.bounds.intersects(query) {
            for dot in chunk.dots where dot.bounds.intersects(query) {
                let radius = 2 / zoomScale
                let key = DotKey(x: Int64((dot.center.x / quantum).rounded()),
                                 y: Int64((dot.center.y / quantum).rounded()))
                guard seenDots[dot.band].insert(key).inserted else { continue }
                let center = point(for: dot.center)
                if dots[dot.band] == nil { dots[dot.band] = CGMutablePath() }
                dots[dot.band]?.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                                                     width: radius * 2, height: radius * 2))
            }
            for segment in chunk.segments where segment.bounds.intersects(query) {
                let dx = segment.end.x - segment.start.x
                let dy = segment.end.y - segment.start.y
                let count = segment.pieceCount(screenLength: hypot(dx, dy) * zoomScale)
                for piece in 0..<count {
                    let startFraction = Double(piece) / Double(count)
                    let endFraction = Double(piece + 1) / Double(count)
                    let start = MKMapPoint(x: segment.start.x + dx * startFraction,
                                           y: segment.start.y + dy * startFraction)
                    let end = MKMapPoint(x: segment.start.x + dx * endFraction,
                                         y: segment.start.y + dy * endFraction)
                    guard MKMapRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                    width: max(1, abs(end.x - start.x)),
                                    height: max(1, abs(end.y - start.y))).intersects(query) else { continue }
                    var x1 = Int64((start.x / quantum).rounded())
                    var y1 = Int64((start.y / quantum).rounded())
                    var x2 = Int64((end.x / quantum).rounded())
                    var y2 = Int64((end.y / quantum).rounded())
                    guard x1 != x2 || y1 != y2 else { continue }
                    if x1 > x2 || (x1 == x2 && y1 > y2) { swap(&x1, &x2); swap(&y1, &y2) }
                    let band = segment.paletteIndex(at: (startFraction + endFraction) / 2)
                    guard seenLines[band].insert(SegmentKey(x1: x1, y1: y1, x2: x2, y2: y2)).inserted else { continue }
                    if lines[band] == nil { lines[band] = CGMutablePath() }
                    lines[band]?.move(to: point(for: start))
                    lines[band]?.addLine(to: point(for: end))
                }
            }
        }

        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect(for: mapRect))
        for (band, path) in dots.enumerated() {
            guard let path else { continue }
            context.addPath(path)
            // Huge overlapping outlined paths are very expensive for Core
            // Graphics to rasterize. Small filled markers remain legible.
            context.setFillColor(RouteThroughputScale.colors[band].copy(alpha: 0.8)!)
            context.fillPath()
        }
        context.setLineWidth(7 / zoomScale)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for (band, path) in lines.enumerated() {
            guard let path else { continue }
            context.addPath(path)
            context.setStrokeColor(RouteThroughputScale.colors[band])
            context.strokePath()
        }
    }
}

final class RouteHeatmapCoordinator: NSObject, MKMapViewDelegate {
    private var installedGeometryID: UUID?

    func install(on mapView: MKMapView, geometry: RouteMapGeometry) {
        guard installedGeometryID != geometry.id else { return }
        installedGeometryID = geometry.id
        mapView.removeOverlays(mapView.overlays)
        mapView.removeAnnotations(mapView.annotations)
        mapView.setRegion(geometry.region, animated: false)
        if geometry.pointCount > 0 { mapView.addOverlay(RouteHeatmapOverlay(geometry: geometry)) }
    }

    func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        overlay is RouteHeatmapOverlay ? RouteHeatmapRenderer(overlay: overlay) : MKOverlayRenderer(overlay: overlay)
    }
}

extension RouteHeatmapPoint {
    func connects(to next: RouteHeatmapPoint) -> Bool {
        let sampleGap = next.timestamp.timeIntervalSince(timestamp)
        guard next.sampleIndex == sampleIndex + 1, measurementSegment == next.measurementSegment,
              (0...30).contains(sampleGap) else { return false }
        let fixGap = (next.capturedAt ?? next.timestamp).timeIntervalSince(capturedAt ?? timestamp)
        let distance = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            .distance(from: CLLocation(latitude: next.coordinate.latitude, longitude: next.coordinate.longitude))
        let uncertainty = 100 + 3 * (max(0, horizontalAccuracyMeters ?? 50) + max(0, next.horizontalAccuracyMeters ?? 50))
        return distance <= max(250, uncertainty + 100 * max(0, fixGap))
    }


}
