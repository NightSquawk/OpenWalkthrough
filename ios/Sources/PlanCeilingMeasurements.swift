import CoreGraphics
import Foundation
import simd

/// Measures the two surfaces on one vertical line in the saved scan's gravity-aligned coordinates.
/// A downward-facing depth patch can belong to a soffit or shelf. Naming it a ceiling also
/// requires the independent ARKit classification where the two measurements intersect.
enum PlanCeilingMeasurements {
    struct Reading: Sendable {
        let floorY, overheadY: Double
        let supportingViews: Int
        let isClassifiedCeiling: Bool
        var heightMeters: Double { overheadY - floorY }
    }

    private struct Footprint {
        let path: CGPath
        let elevation: Float

        init?(_ floor: FloorPlan.FloorPolygon) {
            guard abs(floor.elevation) < 10_000, (3...256).contains(floor.outline.count),
                  let points = RoomGeometry.floorOutline(floor.outline) else { return nil }
            let path = CGMutablePath()
            path.addLines(between: points)
            path.closeSubpath()
            self.path = path
            elevation = Float(floor.elevation)
        }
    }

    private struct Observation {
        let height: Float
        let timestamp: Double
        let eye: SIMD3<Float>
    }

    static func clearance(at point: CGPoint, floor: FloorPlan.FloorPolygon, plan: FloorPlan, raw: URL) throws -> Reading? {
        try Task.checkCancellation()
        guard abs(point.x) < 10_000, abs(point.y) < 10_000,
              (1...128).contains(plan.floorPolygons.count),
              plan.floorPolygons.contains(where: { $0.elevation == floor.elevation && $0.outline == floor.outline }),
              let selected = Footprint(floor), selected.path.contains(point),
              floor.outline.indices.allSatisfy({
                  RoomGeometry.distance(point, from: floor.outline[$0], to: floor.outline[($0 + 1) % floor.outline.count]) >= 0.04
              }) else { return nil }
        let footprints = plan.floorPolygons.compactMap(Footprint.init)
        guard footprints.count == plan.floorPolygons.count else { return nil }
        let base = selected.elevation
        let offsets = footprints.filter { $0.path.contains(point) }.map { $0.elevation - base }
        // Overlapping floor estimates at slightly different heights leave the selected floor ambiguous.
        guard !offsets.contains(where: { abs($0) > 0.04 && abs($0) < 0.6 }) else { return nil }
        let limit = base + min(8, offsets.filter { $0 >= 0.6 }.min() ?? 8)
        guard let info = try? raw.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              info.isDirectory == true, info.isSymbolicLink == false else { return nil }
        let directory = raw.deletingLastPathComponent()
        let registration = try RegistrationLocation.Snapshot(in: directory)
        let poses = try SavedRegistrationPoses.load(raw: raw)
        let names = try FileManager.default.contentsOfDirectory(atPath: raw.path)
        guard names.count <= 600_000 else { return nil }
        var files = [Int: String]()
        for (i, name) in names.enumerated() {
            if i.isMultiple(of: 256) { try Task.checkCancellation() }
            guard name.hasSuffix(".json") else { continue }
            let stem = name.dropLast(5)
            guard stem.utf8.allSatisfy({ (48...57).contains($0) }), let id = Int(stem),
                  (0..<10_000_000).contains(id), poses.mayAdmit(id: id) else { continue }
            guard files.updateValue(name, forKey: id) == nil, files.count <= 100_000 else { return nil }
        }
        let ids = files.keys.sorted(), decoder = JSONDecoder()
        let x = Float(point.x), z = Float(point.y)
        var candidates = [RGBDKeyframe]()
        for index in samples(count: ids.count, limit: 1_024) {
            try Task.checkCancellation()
            let id = ids[index]
            guard let name = files[id], let data = try? RoomPhotoCompiler.read(raw.appendingPathComponent(name), limit: 32_768),
                  let original = try? decoder.decode(RGBDKeyframe.self, from: data), original.id == id,
                  let record = poses.admittedRecord(original), let camera = try? RoomPhotoCompiler.Camera(record),
                  record.confidenceFile != nil, record.peopleMaskFile != nil || (record.peopleMaskWidth == nil && record.peopleMaskHeight == nil),
                  abs(Double(record.imageWidth * record.depthHeight) / Double(record.depthWidth * record.imageHeight) - 1) < 0.01
            else { continue }
            let eye = camera.origin, eyeXZ = CGPoint(x: CGFloat(eye.x), y: CGFloat(eye.z))
            guard selected.path.contains(eyeXZ), (0.12...3).contains(eye.y - base), eye.y < limit - 0.12,
                  !footprints.contains(where: { $0.elevation > base + 0.12 && $0.elevation <= eye.y && $0.path.contains(eyeXZ) }),
                  simd_distance(SIMD2(x, z), SIMD2(eye.x, eye.z)) < 8 else { continue }
            if visible(camera.project(SIMD3(x, base, z))) || stride(from: eye.y + 0.15, to: limit, by: 0.15)
                .contains(where: { visible(camera.project(SIMD3(x, $0, z))) }) {
                candidates.append(record)
            }
        }
        var floorViews = [Observation](), overheadViews = [Observation]()
        for index in samples(count: candidates.count, limit: 192) {
            try Task.checkCancellation()
            let record = candidates[index]
            guard let frame = try? RoomPhotoCompiler.Frame(record: record, raw: raw, conservativeMask: true) else { continue }
            let eye = frame.camera.origin
            if let y = patch(near: SIMD3(x, base, z), frame: frame, minVerticalNormal: 0.96),
               abs(y - base) <= 0.065 {
                floorViews.append(Observation(height: y, timestamp: record.timestamp, eye: eye))
            }
            // Each probe only proposes a depth pixel. Fit its local surface, then reproject the
            // exact vertical-line intersection and verify it is inside the observed patch.
            var hits = [Float]()
            for guess in stride(from: eye.y + 0.12, through: limit + 0.06, by: 0.10) {
                if let y = patch(near: SIMD3(x, guess, z), frame: frame, minVerticalNormal: 0.64),
                   y >= eye.y + 0.12, y < limit - 0.01 { hits.append(y) }
            }
            if let lo = hits.min(), let hi = hits.max() {
                guard hi - lo <= 0.06 else { return nil }
                overheadViews.append(Observation(height: median(hits), timestamp: record.timestamp, eye: eye))
            }
        }
        guard let bottom = consensus(floorViews), let top = consensus(overheadViews),
              top.height > bottom.height else { return nil }
        try Task.checkCancellation()
        let overhead = SIMD3(x, top.height, z)
        let classified = !poses.requiresDepthSupport
            && (try? ClassifiedCeilingSurfaces.matches(overhead: overhead, floorY: Double(bottom.height), directory: directory)) == true
        try Task.checkCancellation()
        try registration.requireCurrent()
        return Reading(floorY: Double(bottom.height), overheadY: Double(top.height),
                       supportingViews: top.views, isClassifiedCeiling: classified)
    }

    private static func samples(count: Int, limit: Int) -> [Int] {
        let size = min(count, limit)
        return (0..<size).map { $0 * (count - 1) / max(1, size - 1) }
    }

    private static func visible(_ projection: SIMD3<Float>) -> Bool {
        projection.z > 0 && (0..<1).contains(projection.x) && (0..<1).contains(projection.y)
    }

    private static func patch(near probe: SIMD3<Float>, frame: RoomPhotoCompiler.Frame, minVerticalNormal: Float) -> Float? {
        let camera = frame.camera, width = frame.record.depthWidth, height = frame.record.depthHeight
        func sample(_ col: Int, _ row: Int) -> SIMD3<Float>? {
            let index = row * width + col
            guard frame.confidence?[index] == 2 else { return nil }
            let depth = frame.measuredDepth(at: index)
            guard depth > 0 else { return nil }
            return camera.unproject(u: (Float(col) + 0.5) / Float(width), v: (Float(row) + 0.5) / Float(height), depth: depth)
        }
        let first = camera.project(probe)
        guard visible(first), let rough = sample(Int(first.x * Float(width)), Int(first.y * Float(height))),
              abs(rough.y - probe.y) < 0.22 else { return nil }
        let candidate = camera.project(SIMD3(probe.x, rough.y, probe.z))
        guard visible(candidate) else { return nil }
        let col = Int(candidate.x * Float(width)), row = Int(candidate.y * Float(height))
        guard col >= 1, row >= 1, col + 1 < width, row + 1 < height,
              let middle = sample(col, row), let left = sample(col - 1, row), let right = sample(col + 1, row),
              let up = sample(col, row - 1), let down = sample(col, row + 1) else { return nil }
        let normal = simd_normalize(simd_cross(right - left, down - up))
        guard abs(normal.y) >= minVerticalNormal,
              abs(simd_dot(normal, simd_normalize(middle - camera.origin))) >= 0.22 else { return nil }
        for r in (row - 1)...(row + 1) {
            for c in (col - 1)...(col + 1) {
                guard let p = sample(c, r), abs(simd_dot(p - middle, normal)) <= 0.018,
                      simd_distance_squared(p, middle) < 0.20 * 0.20 else { return nil }
            }
        }
        let y = middle.y - (normal.x * (probe.x - middle.x) + normal.z * (probe.z - middle.z)) / normal.y
        let hit = camera.project(SIMD3(probe.x, y, probe.z))
        guard visible(hit), abs(hit.x * Float(width) - Float(col) - 0.5) <= 0.98,
              abs(hit.y * Float(height) - Float(row) - 0.5) <= 0.98 else { return nil }
        return y
    }

    private static func median(_ values: [Float]) -> Float {
        let sorted = values.sorted(), mid = sorted.count / 2
        return (sorted[mid] + sorted[(sorted.count - 1) / 2]) / 2
    }

    private static func consensus(_ observations: [Observation]) -> (height: Float, views: Int)? {
        let heights = observations.map(\.height)
        guard let lo = heights.min(), let hi = heights.max(), hi - lo <= 0.06 else { return nil }
        func baseline(_ a: Observation, _ b: Observation) -> Float {
            guard abs(a.timestamp - b.timestamp) >= 0.25 else { return 0 }
            return hypot(a.eye.x - b.eye.x, a.eye.z - b.eye.z)
        }
        // Start with the widest baseline. An initial observation halfway between two good
        // views can be too close to each even though that pair supplies separate sight lines.
        var widest: Float = 0
        var independent: [Observation] = []
        for i in observations.indices {
            for other in observations.dropFirst(i + 1) {
                let distance = baseline(observations[i], other)
                if distance >= 0.18, distance > widest {
                    widest = distance
                    independent = [observations[i], other]
                }
            }
        }
        guard independent.count == 2 else { return nil }
        for candidate in observations {
            if independent.allSatisfy({ baseline(candidate, $0) >= 0.18 }) { independent.append(candidate) }
        }
        return (median(independent.map(\.height)), independent.count)
    }
}
