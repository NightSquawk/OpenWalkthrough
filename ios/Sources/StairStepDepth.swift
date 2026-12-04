import Foundation
import simd

/// Reads the original millimetre depth maps using the currently admitted poses. A RoomPlan
/// stair box scopes the search in three dimensions; its dimensions never supply step sizes.
enum StairStepDepth {
    private typealias Point = SIMD3<Float>
    private typealias Sample = StairStepMeasurements.Sample

    static func measure(stair: StairEvidence.Stair, stairs: [StairEvidence.Stair], raw: URL) throws -> [StairStepMeasurements.Step] {
        try Task.checkCancellation()
        guard (1...128).contains(stairs.count), stairs.filter({ $0.id == stair.id }) == [stair],
              let box = Box(stair) else { return [] }
        var overlaps = [Box]()
        for other in stairs where other.id != stair.id {
            guard let neighboringBox = Box(other) else { return [] }
            if box.overlaps(neighboringBox) { overlaps.append(neighboringBox) }
        }
        guard let info = try? raw.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              info.isDirectory == true, info.isSymbolicLink == false else { return [] }
        let generation = try RegistrationLocation.Snapshot(in: raw.deletingLastPathComponent())
        let poses = try SavedRegistrationPoses.load(raw: raw)
        let records = try candidates(in: raw, box: box, poses: poses)
        var views = [StairStepMeasurements.View]()
        let chosen = indices(count: records.count, limit: 64)
        let sampleBudget = min(32_768, 786_432 / max(1, chosen.count))
        for i in chosen {
            try Task.checkCancellation()
            let record = records[i]
            guard let frame = try? RoomPhotoCompiler.Frame(record: record, raw: raw, conservativeMask: true) else { continue }
            let observed = try points(in: frame, box: box, overlaps: overlaps)
            if !observed.isEmpty {
                let samples = observed.count <= sampleBudget ? observed
                    : indices(count: observed.count, limit: sampleBudget).map { observed[$0] }
                views.append(.init(id: record.id, timestamp: record.timestamp, eye: frame.camera.origin, samples: samples))
            }
        }
        let steps = try StairStepMeasurements.solve(stair: stair, views: views)
        try Task.checkCancellation()
        try generation.requireCurrent()
        return steps
    }

    private struct Box {
        let center: SIMD2<Float>
        let axis, side: SIMD2<Float>
        let halfLength, halfWidth, bottom, top: Float
        let corners: [Point]

        init?(_ stair: StairEvidence.Stair) {
            guard stair.outline.count == 4, abs(stair.bottom) < 10_000, abs(stair.top) < 10_000,
                  (0.06...12).contains(stair.top - stair.bottom),
                  stair.outline.allSatisfy({ abs($0.x) < 10_000 && abs($0.y) < 10_000 }) else { return nil }
            let p = stair.outline.map { SIMD2(Float($0.x), Float($0.y)) }
            let a = p[1] - p[0], b = p[3] - p[0], length = simd_length(a), width = simd_length(b)
            guard (0.15...30).contains(length), (0.15...30).contains(width),
                  abs(simd_dot(a / length, b / width)) < 0.05,
                  simd_distance(p[2], p[0] + a + b) < 0.03 else { return nil }
            axis = a / length
            side = b / width
            center = (p[0] + p[2]) * 0.5
            halfLength = length * 0.5
            halfWidth = width * 0.5
            bottom = Float(stair.bottom)
            top = Float(stair.top)
            corners = p.flatMap { [Point($0.x, Float(stair.bottom), $0.y), Point($0.x, Float(stair.top), $0.y)] }
        }

        func contains(_ point: Point, margin: Float = 0) -> Bool {
            let delta = SIMD2(point.x, point.z) - center
            return point.y >= bottom - 0.025 && point.y <= top + 0.025
                && abs(simd_dot(delta, axis)) < halfLength + margin && abs(simd_dot(delta, side)) < halfWidth + margin
        }

        func overlaps(_ other: Self) -> Bool {
            guard min(top, other.top) - max(bottom, other.bottom) > -0.05 else { return false }
            // Two disjoint flights can have overlapping axis-aligned bounding rectangles.
            // Include touching edges here so shared landings cannot corroborate two flights.
            for d in [axis, side, other.axis, other.side] {
                let extents = halfLength * abs(simd_dot(axis, d)) + halfWidth * abs(simd_dot(side, d))
                    + other.halfLength * abs(simd_dot(other.axis, d)) + other.halfWidth * abs(simd_dot(other.side, d))
                if abs(simd_dot(center - other.center, d)) >= extents + 0.025 { return false }
            }
            return true
        }

        func mayBeSeen(by camera: RoomPhotoCompiler.Camera) -> Bool {
            // Conservatively intersect the camera frustum against all eight vertices. A close
            // view looking into the middle of a long flight may contain none of its corners.
            var left = false, right = false, above = false, below = false, near = false, far = false
            for p in corners {
                let d = p - camera.origin, depth = -simd_dot(d, camera.z)
                let x = camera.fx * simd_dot(d, camera.x) + (camera.cx + 0.5) * depth
                let y = (camera.cy + 0.5) * depth - camera.fy * simd_dot(d, camera.y)
                left = left || x >= 0
                right = right || x <= camera.imageWidth * depth
                above = above || y >= 0
                below = below || y <= camera.imageHeight * depth
                near = near || depth >= 0.18
                far = far || depth <= 4.5
            }
            return left && right && above && below && near && far
        }
    }

    private static func indices(count: Int, limit: Int) -> [Int] {
        let size = min(count, limit)
        return (0..<size).map { $0 * (count - 1) / max(1, size - 1) }
    }

    private static func candidates(in raw: URL, box: Box, poses: SavedRegistrationPoses) throws -> [RGBDKeyframe] {
        let names = try FileManager.default.contentsOfDirectory(atPath: raw.path)
        guard names.count <= 600_000 else { return [] }
        var commits = [Int: String]()
        for (i, name) in names.enumerated() {
            if i.isMultiple(of: 256) { try Task.checkCancellation() }
            guard name.hasSuffix(".json") else { continue }
            let idString = name.dropLast(5)
            guard !idString.isEmpty, idString.utf8.allSatisfy({ (48...57).contains($0) }), let id = Int(idString),
                  (0..<10_000_000).contains(id), poses.mayAdmit(id: id) else { continue }
            guard commits.updateValue(name, forKey: id) == nil, commits.count <= 100_000 else { return [] }
        }
        let ids = commits.keys.sorted(), decoder = JSONDecoder()
        var selected = [RGBDKeyframe](), depthFiles = Set<String>()
        var previous: RoomPhotoCompiler.Camera?
        for i in indices(count: ids.count, limit: 2_048) {
            try Task.checkCancellation()
            let id = ids[i]
            guard let name = commits[id], let data = try? RoomPhotoCompiler.read(raw.appendingPathComponent(name), limit: 32_768),
                  let source = try? decoder.decode(RGBDKeyframe.self, from: data), source.id == id,
                  let record = poses.admittedRecord(source), let camera = try? RoomPhotoCompiler.Camera(record),
                  record.confidenceFile != nil, record.peopleMaskFile != nil || (record.peopleMaskWidth == nil && record.peopleMaskHeight == nil),
                  abs(Double(record.imageWidth * record.depthHeight) / Double(record.depthWidth * record.imageHeight) - 1) < 0.01,
                  box.mayBeSeen(by: camera), depthFiles.insert(record.depthFile).inserted else { continue }
            // Keep long stationary stops from consuming the bounded sample of the traversal.
            if let previous, simd_distance(previous.origin, camera.origin) < 0.07,
               simd_dot(previous.z, camera.z) > 0.995 { continue }
            selected.append(record)
            previous = camera
        }
        return selected
    }

    private static func points(in frame: RoomPhotoCompiler.Frame, box: Box, overlaps: [Box]) throws -> [Sample] {
        let w = frame.record.depthWidth, h = frame.record.depthHeight
        guard w >= 3, h >= 3, let confidence = frame.confidence else { return [] }
        let camera = frame.camera
        var points = [Point](repeating: Point(repeating: .nan), count: w * h)
        for y in 0..<h {
            try Task.checkCancellation()
            for x in 0..<w {
                let i = y * w + x
                guard confidence[i] == 2 else { continue }
                let z = frame.measuredDepth(at: i)
                guard (0.18...4.5).contains(z) else { continue }
                points[i] = camera.unproject(u: (Float(x) + 0.5) / Float(w), v: (Float(y) + 0.5) / Float(h), depth: z)
            }
        }
        func inFlight(_ p: Point) -> Bool {
            p.x.isFinite && box.contains(p) && !overlaps.contains(where: { $0.contains(p, margin: 0.025) })
        }
        // A zero marks a rejected patch. A NaN means we haven't tested its five pixels yet.
        var normals = [Point](repeating: Point(repeating: .nan), count: points.count)
        func normal(_ i: Int) -> Point {
            if normals[i].x.isFinite { return normals[i] }
            normals[i] = .zero
            let p = points[i], l = points[i-1], r = points[i+1], u = points[i-w], d = points[i+w]
            guard inFlight(p), l.x.isFinite, r.x.isFinite, u.x.isFinite, d.x.isFinite else { return .zero }
            let a = r - p, b = p - l, c = d - p, e = p - u
            let maxSpan = max(simd_length_squared(a), simd_length_squared(b), simd_length_squared(c), simd_length_squared(e))
            guard maxSpan <= 0.065 * 0.065 else { return .zero }
            var n = simd_normalize(simd_cross(r - l, d - u))
            guard abs(n.y) >= 0.93 || abs(n.y) <= 0.30,
                  simd_dot(n, simd_normalize(simd_cross(a, c))) > 0.94,
                  simd_dot(n, simd_normalize(simd_cross(b, e))) > 0.94,
                  simd_dot(n, simd_normalize(simd_cross(a, e))) > 0.94,
                  simd_dot(n, simd_normalize(simd_cross(b, c))) > 0.94 else { return .zero }
            let facing = simd_dot(n, simd_normalize(camera.origin - p))
            guard abs(facing) >= 0.20 else { return .zero }
            if facing < 0 { n = -n }
            normals[i] = n
            return n
        }
        // At a nosing the centre's own cross can straddle two different surfaces. Its
        // actual range return can still belong to a surface seen just to one side. Require
        // two smooth, agreeing patches and millimetre agreement with both planes, without
        // filling missing pixels or moving any measured point onto an estimated edge.
        func boundaryNormal(_ i: Int) -> Point {
            let p = points[i]
            var first: (point: Point, normal: Point)?
            var supported = false
            for offset in [-w-1, -w, -w+1, -1, 1, w-1, w, w+1] {
                let j = i + offset, n = normal(j), anchor = points[j]
                guard n != .zero, simd_distance_squared(anchor, p) < 0.045 * 0.045,
                      abs(simd_dot(n, p - anchor)) <= 0.0035 else { continue }
                if let first {
                    // If the point could belong to two planes at this corner, withhold it.
                    guard simd_dot(first.normal, n) >= 0.96 else { return .zero }
                    if simd_distance_squared(first.point, anchor) >= 0.004 * 0.004 { supported = true }
                } else { first = (anchor, n) }
            }
            if supported, let first { return first.normal }
            return .zero
        }
        guard w >= 5, h >= 5 else { return [] }
        let spacing = max(1, Int(ceil(sqrt(Double((w - 4) * (h - 4)) / 49_152))))
        var results = [Sample]()
        for y in stride(from: 2, to: h - 2, by: spacing) {
            try Task.checkCancellation()
            for x in stride(from: 2, to: w - 2, by: spacing) {
                let i = y * w + x, p = points[i]
                guard inFlight(p) else { continue }
                var n = normal(i)
                if n == .zero { n = boundaryNormal(i) }
                if n != .zero { results.append(.init(point: p, normal: n)) }
            }
        }
        return results
    }
}
