import Foundation
import simd

/// Straight-flight dimensions in one gravity-aligned, registered scan part. The staircase box
/// only scopes the search. Every reported elevation and face location is fitted to LiDAR patches.
enum StairStepMeasurements {
    struct Sample: Sendable {
        let point: SIMD3<Float>
        let normal: SIMD3<Float>
    }

    struct View: Sendable {
        let id: Int
        let timestamp: Double
        let eye: SIMD3<Float>
        let samples: [Sample]
    }

    struct Step: Sendable {
        let lowerElevation, upperElevation, riserHeight: Float
        /// Horizontal spacing of this and the following riser face, at the intervening tread.
        let treadRun: Float?
        /// Horizontal spacing of the leading edges, when sightlines bound both edges directly.
        let leadingEdgeGoing: Float?
        let viewCount: Int
    }

    private struct Axis {
        let origin, along, across: SIMD2<Float>
        let length, width: Float

        init?(_ corners: [CGPoint], otherAxis: Bool) {
            guard corners.count == 4 else { return nil }
            let p = corners.map { SIMD2(Float($0.x), Float($0.y)) }
            guard p.allSatisfy({ max(abs($0.x), abs($0.y)) < 10_000 }) else { return nil }
            let a = p[otherAxis ? 3 : 1] - p[0], b = p[otherAxis ? 1 : 3] - p[0]
            let length = simd_length(a), width = simd_length(b)
            guard (0.45...20).contains(length), (0.40...5).contains(width),
                  abs(simd_dot(a / length, b / width)) < 0.08,
                  simd_distance(p[2], p[0] + a + b) < 0.05 else { return nil }
            origin = p[0]
            along = a / length
            let perpendicular = SIMD2(-along.y, along.x)
            across = simd_dot(perpendicular, b) > 0 ? perpendicular : -perpendicular
            self.length = length
            self.width = simd_dot(b, across)
        }

        func coordinates(_ p: SIMD3<Float>) -> SIMD3<Float> {
            let delta = SIMD2(p.x, p.z) - origin
            return SIMD3(simd_dot(delta, along), p.y, simd_dot(delta, across))
        }
    }

    private typealias Point = SIMD3<Float>  // run, elevation, cross-flight position, all metres
    private struct Strip {
        let bounds: ClosedRange<Float>
        var tops: [Point] = []
        var fronts: [Point] = []
    }

    private enum Edge {
        case unobserved, bounded(Float), conflicting

        static func across(_ a: Edge, _ b: Edge) -> Edge {
            switch (a, b) {
            case (.conflicting, _), (_, .conflicting):
                return .conflicting
            case let (.bounded(x), .bounded(y)):
                return abs(x-y) <= 0.022 ? .bounded((x+y)/2) : .conflicting
            default:
                return .unobserved
            }
        }
    }

    // Individual estimates use two separated strips across the flight. This rejects a strip of
    // clutter or a winder with different widths on opposite sides of the stair.
    private struct Face {
        let sign, x, low, high, topEnd: Float  // x, topEnd and edge increase in the uphill direction
        let edge: Edge
    }

    private struct Observation {
        let view: Int
        let face: Face
    }

    private struct Group {
        let observations: [Observation]
        let x, low, high, rise: Float
        let independentCount: Int
    }

    static func solve(stair: StairEvidence.Stair, views: [View]) throws -> [Step] {
        try Task.checkCancellation()
        guard (2...96).contains(views.count), views.allSatisfy({ $0.samples.count <= 40_000 }),
              views.reduce(0, { $0 + $1.samples.count }) <= 1_000_000,
              Set(views.map(\.id)).count == views.count,
              views.allSatisfy({ $0.timestamp.isFinite && $0.eye.x.isFinite && $0.eye.y.isFinite && $0.eye.z.isFinite }),
              abs(stair.bottom) < 10_000, abs(stair.top) < 10_000, (0.10...10).contains(stair.top - stair.bottom)
        else { return [] }
        var result = [Step]()
        for other in [false, true] {
            guard let axis = Axis(stair.outline, otherAxis: other) else { continue }
            var observations = [Observation]()
            for (i, view) in views.enumerated() {
                try Task.checkCancellation()
                let faces = try extract(view: view, stair: stair, axis: axis)
                observations.append(contentsOf: faces.map { Observation(view: i, face: $0) })
            }
            for sign: Float in [1, -1] {
                let rows = try assemble(observations.filter { $0.face.sign == sign }, views: views)
                if !rows.isEmpty {
                    // Two plausible ways up in the selected box cannot identify one straight flight.
                    guard result.isEmpty else { return [] }
                    result = rows
                }
            }
        }
        try Task.checkCancellation()
        return result
    }

    private static func extract(view: View, stair: StairEvidence.Stair, axis: Axis) throws -> [Face] {
        let w = axis.width, eye = axis.coordinates(view.eye)
        var strips = [Strip(bounds: (0.15*w)...(0.44*w)), Strip(bounds: (0.56*w)...(0.85*w))]
        for (i, sample) in view.samples.enumerated() {
            if i.isMultiple(of: 2048) { try Task.checkCancellation() }
            let p = axis.coordinates(sample.point), n = sample.normal
            guard (-0.03...axis.length + 0.03).contains(p.x), p.y >= Float(stair.bottom) - 0.12,
                  p.y <= Float(stair.top) + 0.12, (0.95...1.05).contains(simd_length_squared(n)),
                  let index = strips.firstIndex(where: { $0.bounds.contains(p.z) }) else { continue }
            let unit = simd_normalize(n)
            if abs(unit.y) >= 0.985 && eye.y > p.y + 0.06 {
                strips[index].tops.append(p)
            } else if abs(unit.y) <= 0.16 && abs(simd_dot(SIMD2(unit.x, unit.z), axis.along)) >= 0.975 {
                strips[index].fronts.append(p)
            }
        }
        let left = stripFaces(strips[0], eye: eye), right = stripFaces(strips[1], eye: eye)
        func agrees(_ a: Face, _ b: Face) -> Bool {
            a.sign == b.sign && abs(a.x - b.x) <= 0.035 && abs(a.low - b.low) <= 0.025
                && abs(a.high - b.high) <= 0.025 && abs((a.high-a.low) - (b.high-b.low)) <= 0.025
        }
        return left.compactMap { a in
            let matches = right.filter { agrees(a, $0) }
            guard matches.count == 1, let b = matches.first, left.filter({ agrees($0, b) }).count == 1 else { return nil }
            return Face(sign: a.sign, x: (a.x+b.x)/2, low: (a.low+b.low)/2, high: (a.high+b.high)/2,
                        topEnd: min(a.topEnd, b.topEnd), edge: Edge.across(a.edge, b.edge))
        }
    }

    /// Separated coordinates form a new cluster. The caller also checks the full spread so a
    /// shallow slope or a chain of noisy pixels cannot stand in for a level surface.
    private static func clusters<T>(_ sorted: [T], gap: Float, key: (T) -> Float) -> [ArraySlice<T>] {
        guard !sorted.isEmpty else { return [] }
        var result = [ArraySlice<T>](), start = 0
        for i in sorted.indices.dropFirst() where key(sorted[i]) - key(sorted[i-1]) > gap {
            result.append(sorted[start..<i]); start = i
        }
        result.append(sorted[start...])
        return result
    }

    private static func median(_ values: [Float]) -> Float {
        let s = values.sorted()
        return (s[(s.count-1)/2] + s[s.count/2])/2
    }

    private static func span(_ values: [Float]) -> Float { (values.max() ?? 0) - (values.min() ?? 0) }

    private static func nearby(_ sorted: [Point], x: Float, radius: Float) -> ArraySlice<Point> {
        func lowerBound(_ value: Float) -> Int {
            var lo = 0, hi = sorted.count
            while lo < hi {
                let mid = (lo+hi)/2
                if sorted[mid].x < value { lo = mid+1 } else { hi = mid }
            }
            return lo
        }
        return sorted[lowerBound(x-radius)..<lowerBound(x+radius)]
    }

    private static func stripFaces(_ strip: Strip, eye: Point) -> [Face] {
        let tops = strip.tops.sorted { $0.x < $1.x }
        let vertical = strip.fronts.sorted { $0.x < $1.x }
        let planes = clusters(vertical, gap: 0.032, key: \.x)
        guard planes.count <= 180 else { return [] }
        var faces = [Face]()
        for plane in planes {
            guard plane.count >= 5, span(plane.map(\.x)) <= 0.042 else { continue }
            let roughX = median(plane.map(\.x))
            let local = nearby(tops, x: roughX, radius: 0.70)
            let minWidth = min(0.075, (strip.bounds.upperBound - strip.bounds.lowerBound) * 0.42)
            guard span(plane.map(\.z)) >= minWidth else { continue }
            func plateaus(on side: Float) -> [Float] {
                let patch = local.filter { (0.045...0.195).contains(side * ($0.x - roughX)) }.sorted { $0.y < $1.y }
                return clusters(patch, gap: 0.023, key: \.y).compactMap { band in
                    guard band.count >= 5, span(band.map(\.y)) <= 0.025, span(band.map(\.x)) >= 0.052,
                          span(band.map(\.z)) >= minWidth else { return nil }
                    return median(band.map(\.y))
                }
            }
            // A front must be visible from the downhill side. Top patches on both sides identify the
            // actual lower and upper treads, including their height difference on this particular step.
            let sign: Float = eye.x < roughX ? 1 : -1
            guard sign * (roughX - eye.x) > 0.08 else { continue }
            let lowBands = plateaus(on: -sign), highBands = plateaus(on: sign)
            guard lowBands.count == 1, highBands.count == 1 else { continue }
            let low = lowBands[0], high = highBands[0], rise = high - low
            guard (0.065...0.36).contains(rise), eye.y > high + 0.06 else { continue }
            // Measure the riser body below a nosing. Repeated points on a projecting board
            // must not bias the face-to-face spacing, even when it is close to the body.
            let middle = plane.filter { (0.20...0.62).contains(($0.y-low)/rise) }
            guard middle.count >= 3, span(middle.map(\.z)) >= minWidth, span(middle.map(\.x)) <= 0.028 else { continue }
            let x = median(middle.map(\.x))
            let ys = plane.filter { abs($0.x-x) <= 0.022 }.map(\.y).sorted()
            guard !ys.isEmpty else { continue }
            let nearEnd = min(0.055, rise * 0.34)
            let nearbyFronts = nearby(vertical, x: x, radius: 0.15).filter { $0.y >= low - 0.015 && $0.y < high }
            // An observed projecting lip can physically hide the top of the recessed riser.
            // Require a broad, near-top front on the lip itself before allowing that gap.
            let lip = nearbyFronts.filter { (0.026...0.115).contains(sign * (x - $0.x)) && high - $0.y < 0.032 }
            let topGap = span(lip.map(\.z)) >= minWidth ? min(0.082, rise * 0.48) : nearEnd
            guard ys[0] >= low - 0.028, ys.last! <= high + 0.028,
                  ys[0] <= low + nearEnd, ys.last! >= high - topGap,
                  zip(ys, ys.dropFirst()).allSatisfy({ $1 - $0 <= min(0.075, rise * 0.5) }) else { continue }
            let upper = local.filter { abs($0.y - high) <= 0.014 }
            // The upper tread must be continuously sampled up to the following front in each strip.
            let start = sign*x
            var end = start
            for position in upper.map({ sign*$0.x }).sorted() where position > end {
                guard position - end <= 0.075 else { break }
                end = position
            }
            let edge = leadingEdge(upper: upper, lower: local.filter { abs($0.y-low) <= 0.014 },
                                   fronts: nearbyFronts, sign: sign, x: start, y: high, eye: eye, strip: strip.bounds)
            faces.append(Face(sign: sign, x: start, low: low, high: high, topEnd: end, edge: edge))
        }
        return faces
    }

    /// Looking uphill from above, a measured top is the occupied side of the leading edge. A ray
    /// that reached the lower tread or riser *through this upper tread's elevation* proves free
    /// space on its other side. A cropped/occluded top by itself cannot furnish a leading edge.
    private static func leadingEdge(upper: [Point], lower: [Point], fronts: [Point],
                                    sign: Float, x: Float, y: Float, eye: Point, strip: ClosedRange<Float>) -> Edge {
        guard eye.y > y + 0.15 else { return .unobserved }
        let midZ = (strip.upperBound + strip.lowerBound) / 2
        let half = min(0.060, (strip.upperBound-strip.lowerBound) / 2)
        let occupied = upper.filter { abs($0.z - midZ) <= half && (-0.12...0.13).contains(sign*$0.x-x) }
            .map { sign*$0.x }.sorted()
        guard occupied.count >= 3 else { return .unobserved }
        var free = [Float]()
        for p in lower + fronts {
            guard p.y < y - 0.007, sign*(p.x-eye.x) > 0.08 else { continue }
            // Move the crossing uphill/downhill conservatively for several mm of vertical noise.
            let t = (y + 0.006 - p.y) / (eye.y - p.y)
            let cross = p + t * (eye - p)
            let s = sign*cross.x
            if abs(cross.z - midZ) <= half && (-0.15...0.10).contains(s-x) { free.append(s) }
        }
        guard free.count >= 3 else { return .unobserved }
        free.sort()
        let lo = free[free.count-3], hi = occupied[2] + 0.003
        if hi < lo - 0.003 { return .conflicting }
        guard hi - lo <= 0.036 else { return .unobserved }
        return .bounded((lo+hi)/2)
    }

    private static func independent(_ ids: [Int], _ views: [View]) -> Int {
        // Start with the widest available baseline: the viewpoint halfway between a good pair
        // may itself be too close to either. Repeated frames at one camera position count once.
        var best: (Int, Int)?, maxDistance: Float = 0
        for (i, a) in ids.enumerated() {
            for b in ids.dropFirst(i+1) where abs(views[a].timestamp - views[b].timestamp) >= 0.25 {
                let d = simd_distance_squared(views[a].eye, views[b].eye)
                if d > maxDistance { maxDistance = d; best = (a,b) }
            }
        }
        guard let best, maxDistance >= 0.18 * 0.18 else { return min(1, ids.count) }
        var distinct = [best.0, best.1]
        for id in ids where distinct.allSatisfy({ abs(views[$0].timestamp-views[id].timestamp) >= 0.25 &&
            simd_distance_squared(views[$0].eye, views[id].eye) >= 0.18 * 0.18 }) { distinct.append(id) }
        return distinct.count
    }

    private static func assemble(_ observations: [Observation], views: [View]) throws -> [Step] {
        let sorted = observations.sorted { $0.face.low < $1.face.low }
        let byLevel = clusters(sorted, gap: 0.055, key: { $0.face.low })
        let groups: [Group] = byLevel.compactMap { level in
            let xs = level.map(\.face.x), low = level.map(\.face.low), high = level.map(\.face.high)
            let ids = level.map(\.view), rises = level.map { $0.face.high - $0.face.low }
            guard Set(ids).count == ids.count, span(xs) <= 0.045, span(low) <= 0.030, span(high) <= 0.030,
                  span(rises) <= 0.030 else { return nil }
            let count = independent(ids, views)
            guard count >= 2 else { return nil }
            return Group(observations: Array(level), x: median(xs), low: median(low), high: median(high),
                         rise: median(rises), independentCount: count)
        }
        guard groups.count >= 2 else { return [] }
        var rows = [Int: Step]()
        for i in groups.indices.dropLast() {
            try Task.checkCancellation()
            let a = groups[i], b = groups[i+1]
            guard abs(a.high - b.low) <= 0.025, (0.115...0.66).contains(b.x - a.x),
                  // An alternate, unresolved face at the same location invalidates the association.
                  !observations.contains(where: { (abs($0.face.x - a.x) < 0.07 && abs($0.face.low-a.low) > 0.045) ||
                      (abs($0.face.x - b.x) < 0.07 && abs($0.face.low-b.low) > 0.045) }) else { continue }
            let next = Dictionary(uniqueKeysWithValues: b.observations.map { ($0.view, $0.face) })
            var ids = [Int](), runs = [Float](), edgeIDs = [Int](), starts = [Float](), ends = [Float]()
            let conflicts = (a.observations + b.observations).contains { ob in
                if case .conflicting = ob.face.edge { return true }
                return false
            }
            for ob in a.observations {
                guard let after = next[ob.view], abs(ob.face.high - after.low) <= 0.025,
                      after.x - ob.face.topEnd <= 0.073 else { continue }
                ids.append(ob.view)
                runs.append(after.x-ob.face.x)
                if case let .bounded(start) = ob.face.edge, case let .bounded(end) = after.edge, end > start {
                    edgeIDs.append(ob.view)
                    starts.append(start)
                    ends.append(end)
                }
            }
            let count = independent(ids, views)
            guard count >= 2, span(runs) <= 0.035 else { continue }
            let edgeCount = independent(edgeIDs, views)
            let goings = zip(ends, starts).map { $0 - $1 }
            let going = !conflicts && edgeCount >= 2 && max(span(starts), span(ends), span(goings)) <= 0.030 ? median(goings) : nil
            rows[i] = Step(lowerElevation: a.low, upperElevation: a.high, riserHeight: a.rise,
                           treadRun: median(runs), leadingEdgeGoing: going, viewCount: going == nil ? count : edgeCount)
            rows[i+1] = Step(lowerElevation: b.low, upperElevation: b.high, riserHeight: b.rise,
                             treadRun: nil, leadingEdgeGoing: nil, viewCount: b.independentCount)
        }
        return rows.keys.sorted().compactMap { rows[$0] }
    }
}
