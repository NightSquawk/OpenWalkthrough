import Foundation
import simd

enum WallRescanReason: String, Codable, Sendable {
    case alignmentDisagreement, limitedReturnEvidence, passDisagreement

    var explanation: String {
        switch self {
        case .passDisagreement: "The recorded views and available surface measurements could not confirm a common wall position."
        case .alignmentDisagreement: "The upper wall in the LiDAR mesh follows a different angle from the saved plan."
        case .limitedReturnEvidence: "Little measured mesh follows this short wall at the disputed junction."
        }
    }

    var guidance: String {
        switch self {
        case .passDisagreement: "Capture the wall and both corners again from separated positions, overlapping the adjoining walls."
        case .alignmentDisagreement: "Rescan the length of this wall from both directions, with overlapping views of the adjoining wall."
        case .limitedReturnEvidence: "Capture the corner and both adjoining walls together from several heights."
        }
    }
}

/// Compares original RoomPlan segments with the local, world-space LiDAR mesh. A flag
/// identifies a place to revisit. Fitted lines never replace a captured wall or dimension.
enum WallRescanAnalysis {
    static func flags(for plan: FloorPlan, meshURL: URL) throws -> [String: WallRescanReason] {
        let walls = try measuredWalls(for: plan, meshURL: meshURL)
        var flags = [String: WallRescanReason]()
        for wall in walls where wall.meshLine?.angularConflict == true {
            flags[wall.id] = .alignmentDisagreement
            // A scant mesh alone is common behind furniture. Flag a return only if it
            // bridges this disputed run to another measured, nearly parallel long wall.
            for point in [wall.start, wall.end] {
                flagReturn(at: point, from: wall, walls: walls, flags: &flags)
            }
        }
        return flags
    }

    /// Straight upper surface supported across the run by measured triangle area.
    /// The original plan defines local (along, normal) axes. A separate set of
    /// calibrated depth views and the adjoining geometry must validate any edit.
    struct MeshLine {
        let intercept, slope, rms: Double
        let angularConflict: Bool
        func offset(at u: Double) -> Double { intercept + slope * u }
    }

    static func meshReferences(for plan: FloorPlan, meshURL: URL) throws -> [String: MeshLine] {
        var result = [String: MeshLine]()
        for wall in try measuredWalls(for: plan, meshURL: meshURL, faceLimit: 3_000_000) { result[wall.id] = wall.meshLine }
        return result
    }

    private static func measuredWalls(for plan: FloorPlan, meshURL: URL, faceLimit: Int = 2_500_000) throws -> [Wall] {
        try Task.checkCancellation()
        let referenceIDs = plan.referenceIDs
        var walls = [Wall]()
        for (feature, id) in zip(plan.features, referenceIDs) where feature.kind == .wall {
            if let id, let wall = Wall(feature, id: id) { walls.append(wall) }
        }
        guard !walls.isEmpty else { return [] }
        guard walls.count <= 512 else { throw AnalysisError.limit }
        for feature in plan.features where [.door, .opening, .window].contains(feature.kind) {
            guard let parent = feature.parentIdentifier, let index = walls.firstIndex(where: { $0.identifier == parent }),
                  let base = feature.bottomY, let top = feature.topY, base.isFinite, top.isFinite,
                  let first = feature.outline.first, let last = feature.outline.last else { continue }
            let wall = walls[index]
            let u = wall.along(first), v = wall.along(last)
            guard u.isFinite && v.isFinite else { continue }
            walls[index].openings.append(Aperture(along: min(u, v)...max(u, v), height: min(base, top)...max(base, top)))
        }
        do {
            try measure(meshURL, walls: &walls, faceLimit: faceLimit)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
        return walls
    }

    private enum AnalysisError: LocalizedError {
        case limit, malformed
        var errorDescription: String? {
            switch self {
            case .limit: "The saved mesh or floor plan exceeds the wall review limits."
            case .malformed: "The saved mesh could not be read for wall review."
            }
        }
    }

    private static func flagReturn(at point: SIMD2<Double>, from source: Wall, walls: [Wall],
                                   flags: inout [String: WallRescanReason]) {
        let bridges = walls.filter { wall in
            wall.length <= 1.25 && wall.hasLittleSupport && simd_dot(wall.axis, source.axis).magnitude > 0.98 &&
                wall.otherEnd(from: point, sameLevelAs: source) != nil
        }
        // Some plans split the long run just before the small perpendicular face.
        for bridge in [nil] + bridges.map(Optional.some) {
            let joint = bridge?.otherEnd(from: point, sameLevelAs: source) ?? point
            for turn in walls where turn.length <= 0.40 && turn.hasLittleSupport && abs(simd_dot(turn.axis, source.axis)) < 0.30 {
                guard let far = turn.otherEnd(from: joint, sameLevelAs: source), walls.contains(where: { neighbor in
                    neighbor.id != source.id && neighbor.length >= 1.8 && neighbor.directArea > 0.20 &&
                    abs(simd_dot(neighbor.axis, source.axis)) > 0.98 && neighbor.otherEnd(from: far, sameLevelAs: source) != nil
                }) else { continue }
                flags[turn.id] = .limitedReturnEvidence
                if let bridge { flags[bridge.id] = .limitedReturnEvidence }
            }
        }
    }

    private struct Aperture {
        let along: ClosedRange<Double>
        let height: ClosedRange<Double>
    }

    private struct Wall {
        let id: String
        let identifier: UUID?
        let start, end, axis, normal: SIMD2<Double>
        let length, bottom, top: Double
        var openings: [Aperture] = []
        var directArea = 0.0
        // 25 cm longitudinal strips, each with 31 area-weighted, 1.5 cm depth bins.
        var areas: [Double]

        init?(_ feature: FloorPlan.Feature, id: String) {
            guard feature.outline.count == 2, let bottom = feature.bottomY, let top = feature.topY,
                  bottom.isFinite, top.isFinite, top - bottom >= 1.2, feature.wallTopIsLevel != false else { return nil }
            self.start = Self.xz(feature.outline[0])
            self.end = Self.xz(feature.outline[1])
            guard (abs(start.x) < 10_000 && abs(start.y) < 10_000 && abs(end.x) < 10_000 && abs(end.y) < 10_000) else { return nil }
            let delta = end - start, length = simd_length(delta)
            guard (0.06...60).contains(length) else { return nil }
            self.id = id
            self.identifier = feature.identifier
            self.length = length
            self.bottom = bottom
            self.top = top
            self.axis = delta / length
            self.normal = SIMD2(-axis.y, axis.x)
            self.areas = Array(repeating: 0, count: Int(ceil(length / 0.25)) * 31)
        }

        static func xz(_ point: CGPoint) -> SIMD2<Double> { SIMD2(Double(point.x), Double(point.y)) }
        func along(_ point: CGPoint) -> Double { simd_dot(Self.xz(point) - start, axis) }

        func otherEnd(from point: SIMD2<Double>, sameLevelAs other: Wall) -> SIMD2<Double>? {
            guard abs(bottom - other.bottom) <= 0.15 else { return nil }
            if simd_distance(point, start) <= 0.035 { return end }
            if simd_distance(point, end) <= 0.035 { return start }
            return nil
        }

        var hasLittleSupport: Bool { directArea < 0.025 * length * (top - bottom) }

        mutating func observe(point: SIMD2<Double>, y: Double, direction: SIMD2<Double>, area: Double) {
            guard y > bottom + 0.15, y < top - 0.10, abs(simd_dot(normal, direction)) > 0.94 else { return }
            let delta = point - start
            let u = simd_dot(delta, axis), d = simd_dot(delta, normal)
            guard u >= 0.025, u < length - 0.025, abs(d) <= 0.22,
                  !openings.contains(where: { $0.along.contains(u) && $0.height.contains(y) }) else { return }
            if abs(d) < 0.065 { directArea += area }
            guard length >= 2.0, y > top - 0.74, y < top - 0.12 else { return }
            areas[Int(u / 0.25) * 31 + Int((d / 0.015).rounded()) + 15] += area
        }

        var meshLine: MeshLine? {
            guard length >= 2.0 else { return nil }
            var points = [SIMD2<Double>]()
            for offset in stride(from: 0, to: areas.count, by: 31) {
                // Take the dominant local surface in each strip. Mesh area weighting
                // prevents a handful of densely triangulated edges dominating the fit.
                var bestArea = 0.0, bestOffset = 0.0
                for bin in 0..<31 {
                    let left = bin == 0 ? 0 : areas[offset + bin - 1]
                    let middle = areas[offset + bin]
                    let right = bin == 30 ? 0 : areas[offset + bin + 1]
                    let mass = left + middle + right
                    if mass > bestArea {
                        bestArea = mass
                        bestOffset = (Double(bin - 15) + (right - left) / mass) * 0.015
                    }
                }
                if bestArea >= 0.028 { points.append(SIMD2((Double(offset / 31) + 0.5) * 0.25, bestOffset)) }
            }
            guard points.count >= 8, Double(points.count) >= Double(areas.count / 31) * 0.65,
                  let first = points.first, let last = points.last else { return nil }
            let span = last.x - first.x
            guard span >= max(1.75, length * 0.70) else { return nil }
            let mean = points.reduce(SIMD2<Double>.zero, +) / Double(points.count)
            let xx = points.reduce(0) { $0 + pow($1.x - mean.x, 2) }
            let xy = points.reduce(0) { $0 + ($1.x - mean.x) * ($1.y - mean.y) }
            let slope = xy / xx
            let rms = sqrt(points.reduce(0) { $0 + pow($1.y - mean.y - slope * ($1.x - mean.x), 2) } / Double(points.count))
            // Angular flags require >14 cm divergence and an angle over 3°. Keep a coherent
            // parallel face as review evidence only: its distance may just be wall thickness.
            let angular = abs(slope) >= 0.0524 && abs(slope) * span >= 0.14
            guard rms <= 0.03, angular || abs(mean.y) >= 0.075 else { return nil }
            // Two real surfaces can appear side by side (e.g. a cabinet in front of a
            // measured wall). The fitted line must dominate away from their intersection.
            var deviatingStrips = 0, observedArea = 0.0, planArea = 0.0
            for point in points where abs(point.y) >= 0.08 {
                let strip = Int(point.x / 0.25) * 31
                let bucket = Int((point.y / 0.015).rounded()) + 15
                observedArea += areas[(strip + max(0, bucket - 2))...(strip + min(30, bucket + 2))].reduce(0, +)
                planArea += areas[(strip + 13)...(strip + 17)].reduce(0, +)
                deviatingStrips += 1
            }
            guard deviatingStrips >= 3, observedArea > 2.5 * planArea else { return nil }
            return MeshLine(intercept: mean.y - slope * mean.x, slope: slope, rms: rms, angularConflict: angular)
        }
    }

    /// Bounded, streaming face processing. Only the vertex buffer and strip accumulators
    /// survive between faces. The spatial index avoids comparing every face to every wall.
    private static func measure(_ url: URL, walls: inout [Wall], faceLimit: Int) throws {
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { throw AnalysisError.malformed }
        guard let size = info.fileSize, size <= 128 * 1024 * 1024 else { throw AnalysisError.limit }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count <= 128 * 1024 * 1024 else { throw AnalysisError.limit }
        var cells = [SIMD2<Int>: [Int]]()
        for (index, wall) in walls.enumerated() {
            // Walk the segment at half-cell intervals, indexing a margin for off-plane
            // evidence. This bounds work even for a long diagonal wall's bounding box.
            var keys = Set<SIMD2<Int>>()
            for sample in 0...Int(ceil(wall.length / 0.5)) {
                let p = wall.start + wall.axis * min(wall.length, Double(sample) * 0.5)
                let tile = SIMD2(Int(floor(p.x)), Int(floor(p.y)))
                for x in -1...1 {
                    for z in -1...1 { keys.insert(tile &+ SIMD2(x, z)) }
                }
            }
            for cell in keys { cells[cell, default: []].append(index) }
        }
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var fields = OBJFields(bytes: bytes), vertices = [SIMD3<Float>]()
            var lines = 0, faces = 0
            while let kind = fields.next() {
                if lines.isMultiple(of: 4096) { try Task.checkCancellation() }
                lines += 1
                if kind.elementsEqual([118]) {
                    guard vertices.count < 1_500_000 else { throw AnalysisError.limit }
                    guard let x = fields.float(), let y = fields.float(), let z = fields.float() else { throw AnalysisError.malformed }
                    vertices.append(SIMD3(x, y, z))
                } else if kind.elementsEqual([102]) {
                    guard faces < faceLimit else { throw AnalysisError.limit }
                    guard let a = fields.index(vertexCount: vertices.count), let b = fields.index(vertexCount: vertices.count),
                          let c = fields.index(vertexCount: vertices.count), fields.next() == nil,
                          max(a, b, c) < vertices.count else { throw AnalysisError.malformed }
                    faces += 1
                    let va = vertices[Int(a)], vb = vertices[Int(b)], vc = vertices[Int(c)]
                    let center = (va + vb + vc) / 3
                    let normal = simd_cross(vb - va, vc - va), twiceArea = simd_length(normal)
                    if abs(center.x) < 10_000, abs(center.z) < 10_000, center.y.isFinite,
                       twiceArea.isFinite, twiceArea > 1e-8, abs(normal.y) < twiceArea * 0.35,
                       let candidates = cells[SIMD2(Int(floor(center.x)), Int(floor(center.z)))] {
                        let point = SIMD2<Double>(Double(center.x), Double(center.z))
                        let direction = SIMD2<Double>(Double(normal.x / twiceArea), Double(normal.z / twiceArea))
                        for index in candidates {
                            walls[index].observe(point: point, y: Double(center.y), direction: direction, area: Double(twiceArea) * 0.5)
                        }
                    }
                }
                fields.advanceLine()
            }
            guard faces > 0 else { throw AnalysisError.malformed }
        }
        try Task.checkCancellation()
    }
}
