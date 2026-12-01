import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// All elevations, footprints and camera poses in one analysis must share one uninterrupted AR world origin.
enum StairEvidence {
    struct Floor: Codable, Equatable, Sendable {
        let outline: [CGPoint]
        let elevation: Double
    }

    struct Stair: Codable, Equatable, Sendable {
        let id: UUID
        let outline: [CGPoint]
        let bottom: Double
        let top: Double
    }

    struct Pose: Codable, Equatable, Sendable {
        let time, x, y, z: Double
        var point: CGPoint { CGPoint(x: x, y: z) }
    }

    enum Status: String, Codable, Sendable { case measured, traversed, suggested }

    struct Level: Codable, Equatable, Sendable {
        let index: Int
        let elevation: Double?
        let status: Status
        let floors: [Floor]
    }

    struct Link: Codable, Equatable, Sendable {
        let stair: Stair
        let lower, upper: Int?
        let isConfirmed: Bool
    }

    struct Map: Codable, Equatable, Sendable {
        let levels: [Level]
        let links: [Link]
    }

    // A short flight to a landing is common within a single storey. It can be drawn without
    // declaring the landing a new measured storey. A full change must also be supported by a surface or walk.
    private static let storeyRise = 1.85
    private static let elevationTolerance = 0.45
    private static let maximumRise = 5.50

    private struct Storey {
        var height: Double                 // internal ordering estimate, never shown for a suggested level
        let status: Status
        var floors: [Floor] = []
    }

    private struct Landing {
        let index: Int
        let y: Double
    }

    private struct Transition {
        let stairIndex: Int
        let lowPose: Pose
        let highPose: Pose
        let rise: Double
    }

    private struct Flight {
        let stair: Stair
        let bounds: CGRect
    }

    static func analyze(floors: [Floor], stairs: [Stair], path: [Pose]) -> Map {
        var seen = Set<UUID>()
        let flights = stairs.compactMap { stair -> Flight? in
            guard valid(stair.outline), stair.bottom.isFinite, stair.top.isFinite,
                  stair.top >= stair.bottom, seen.insert(stair.id).inserted else { return nil }
            return Flight(stair: stair, bounds: bounds(stair.outline).insetBy(dx: -1.25, dy: -1.25))
        }
        let surfaces = floors.filter { $0.elevation.isFinite && valid($0.outline) }
        let changes = flights.isEmpty ? [] : transitions(in: path, near: flights)
        var storeys = measuredStoreys(surfaces, path: path)
        var crossings = [Int: (Int, Int)]()

        // A traversal requires a change in held-camera elevation with stable endpoints. Anchor at an
        // observed floor surface, or, when RoomPlan omitted floors, at the base of the detected staircase.
        // Revisit unresolved changes after the adjacent storey is established (e.g. a descending scan).
        var pending = changes
        while !pending.isEmpty {
            let initialCount = pending.count
            pending = pending.filter { change in
                guard crossings[change.stairIndex] == nil else { return false }
                let stair = flights[change.stairIndex].stair
                let lower = observedLevel(at: change.lowPose, in: storeys)
                let upper = observedLevel(at: change.highPose, in: storeys)
                let baseY: Double
                if let lower {
                    baseY = storeys[lower].height
                } else if let upper {
                    baseY = storeys[upper].height - change.rise
                } else if storeys.isEmpty && (0.60...2.45).contains(change.lowPose.y - stair.bottom) {
                    baseY = stair.bottom
                } else { return true }
                let a = lower ?? addTraversed(at: baseY, in: &storeys)
                let b = upper ?? addTraversed(at: baseY + change.rise, in: &storeys)
                guard a != b, abs((storeys[b].height - storeys[a].height) - change.rise) <= elevationTolerance else { return false }
                crossings[change.stairIndex] = (a, b)
                return false
            }
            if pending.count == initialCount { break }
        }

        // Do not use the estimated, unseen side of one stair as a measured starting point for another.
        let established = storeys.indices.filter { storeys[$0].status != .suggested }
        let links = flights.enumerated().map { index, flight in
            if let (lower, upper) = crossings[index] {
                return Link(stair: flight.stair, lower: lower, upper: upper, isConfirmed: true)
            }
            return connect(flight.stair, established: established, in: &storeys)
        }
        let order = storeys.indices.sorted { storeys[$0].height < storeys[$1].height }
        let indices = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        let levels = order.enumerated().map { index, old in
            let level = storeys[old]
            return Level(index: index, elevation: level.status == .suggested ? nil : level.height,
                         status: level.status, floors: level.floors)
        }
        return Map(levels: levels, links: links.map {
            Link(stair: $0.stair, lower: $0.lower.flatMap { indices[$0] }, upper: $0.upper.flatMap { indices[$0] }, isConfirmed: $0.isConfirmed)
        })
    }

    private static func connect(_ stair: Stair, established: [Int], in storeys: inout [Storey]) -> Link {
        let nearby = established.filter { index in
            storeys[index].floors.isEmpty || storeys[index].floors.contains {
                outlinesAreNear(stair.outline, $0.outline, within: 1.25)
            }
        }
        let low = nearest(to: stair.bottom, candidates: nearby, storeys: storeys, within: 0.85)
        let high = nearest(to: stair.top, candidates: nearby, storeys: storeys, within: 0.85)
        if let low, let high, storeys[high].height - storeys[low].height >= storeyRise {
            // A traversal at a different staircase can establish these storey elevations, but cannot
            // corroborate the endpoints of this flight without local measured floor footprints.
            let bothFloorsMeasured = storeys[low].status == .measured && storeys[high].status == .measured
            return Link(stair: stair, lower: low, upper: high, isConfirmed: bothFloorsMeasured)
        }
        let base: Int
        let down: Bool
        if let high, low == nil || (stair.top - stair.bottom > 0.5 &&
            abs(stair.top - storeys[high].height) + 0.15 < abs(stair.bottom - storeys[high].height)) {
            base = high
            down = true
        } else if let low {
            base = low
            down = false
        } else if established.isEmpty {
            base = suggested(at: stair.bottom, in: &storeys)
            down = false
        } else if let closest = nearest(to: (stair.bottom + stair.top) / 2, candidates: nearby, storeys: storeys, within: 2.2) {
            // A partially observed flight may start some way from its landing.
            base = closest
            down = stair.top < storeys[closest].height + 0.35
        } else {
            return Link(stair: stair, lower: nil, upper: nil, isConfirmed: false)
        }
        let rise = min(maximumRise, max(2.5, stair.top - stair.bottom))
        let estimate = storeys[base].height + (down ? -rise : rise)
        let next = adjacent(to: base, direction: down ? -1 : 1, estimate: estimate, in: &storeys)
        return Link(stair: stair, lower: down ? next : base, upper: down ? base : next, isConfirmed: false)
    }

    private static func measuredStoreys(_ floors: [Floor], path: [Pose]) -> [Storey] {
        var groups = [Storey]()
        for floor in floors.sorted(by: { $0.elevation < $1.elevation }) {
            if let last = groups.indices.last, abs(groups[last].height - floor.elevation) <= 0.40 {
                groups[last].floors.append(floor)
            } else { groups.append(Storey(height: floor.elevation, status: .measured, floors: [floor])) }
        }
        for i in groups.indices { groups[i].height = median(groups[i].floors.map(\.elevation)) }
        // Keep bona fide small rooms if the operator walked on them. Otherwise a small elevated
        // floor-like patch by itself (often a step or platform) is insufficient evidence of a storey.
        groups = groups.filter { level in
            level.floors.contains { polygonArea($0.outline) >= 2 } || level.floors.contains { floor in
                path.contains { pose in (0.65...2.40).contains(pose.y - floor.elevation) && distance(pose.point, to: floor.outline) < 0.3 }
            }
        }
        // Larger floor plates win over small half-landings when adjacent candidates are too close.
        // Rank using maximum area, avoiding dependence on repeated reports of the same footprint.
        var chosen = [Storey]()
        for group in groups.sorted(by: { largestArea($0) > largestArea($1) || largestArea($0) == largestArea($1) && $0.height < $1.height }) {
            if chosen.allSatisfy({ abs($0.height - group.height) >= storeyRise }) { chosen.append(group) }
        }
        return chosen.sorted { $0.height < $1.height }
    }

    private static func observedLevel(at pose: Pose, in storeys: [Storey]) -> Int? {
        let matching = storeys.indices.filter { i in
            let height = pose.y - storeys[i].height
            return storeys[i].status != .suggested && (0.60...2.45).contains(height) &&
                (storeys[i].floors.isEmpty || storeys[i].floors.contains { distance(pose.point, to: $0.outline) <= 2.0 })
        }
        return matching.min { abs(pose.y - storeys[$0].height - 1.5) < abs(pose.y - storeys[$1].height - 1.5) }
    }

    private static func nearest(to height: Double, candidates: [Int], storeys: [Storey], within limit: Double) -> Int? {
        candidates.filter { abs(storeys[$0].height - height) <= limit }.min { abs(storeys[$0].height - height) < abs(storeys[$1].height - height) }
    }

    private static func addTraversed(at height: Double, in storeys: inout [Storey]) -> Int {
        if let match = nearest(to: height, candidates: Array(storeys.indices), storeys: storeys, within: elevationTolerance) { return match }
        storeys.append(Storey(height: height, status: .traversed))
        return storeys.count - 1
    }

    private static func suggested(at height: Double, in storeys: inout [Storey]) -> Int {
        if let index = nearest(to: height, candidates: Array(storeys.indices), storeys: storeys, within: 0.85) { return index }
        storeys.append(Storey(height: height, status: .suggested))
        return storeys.count - 1
    }

    private static func adjacent(to base: Int, direction: Double, estimate: Double, in storeys: inout [Storey]) -> Int {
        let baseHeight = storeys[base].height
        let possible = storeys.indices.filter { (storeys[$0].height - baseHeight) * direction >= storeyRise &&
            abs(storeys[$0].height - baseHeight) <= maximumRise }
        if let next = possible.min(by: { abs(storeys[$0].height - baseHeight) < abs(storeys[$1].height - baseHeight) }) { return next }
        return suggested(at: estimate, in: &storeys)
    }

    private static func transitions(in path: [Pose], near flights: [Flight]) -> [Transition] {
        var result = [Transition](), leg = [Pose]()
        func finishLeg() {
            guard leg.count >= 8 else { leg.removeAll(keepingCapacity: true); return }
            var anchors = [Landing](), start = 0
            for end in leg.indices {
                while start < end && leg[end].time - leg[start + 1].time >= 1.4 { start += 1 }
                guard end - start >= 2, leg[end].time - leg[start].time >= 1.4 else { continue }
                let ys = leg[start...end].map(\.y)
                guard let low = ys.min(), let high = ys.max(), high - low <= 0.22 else { continue }
                let anchor = Landing(index: (start + end) / 2, y: median(ys))
                // Compare each distinct recent plateau. A staged half-landing must not erase the anchor below it.
                for previous in anchors.reversed() {
                    let rise = abs(anchor.y - previous.y)
                    guard (storeyRise...maximumRise).contains(rise), leg[anchor.index].time - leg[previous.index].time >= 3 else { continue }
                    if let index = traversedFlight(in: leg, from: previous, to: anchor, near: flights) {
                        let up = anchor.y > previous.y
                        result.append(Transition(stairIndex: index, lowPose: leg[up ? previous.index : anchor.index],
                                                 highPose: leg[up ? anchor.index : previous.index], rise: rise))
                        // A landing may be the starting point for the next floor, but a later across-floor
                        // walk should not repeatedly rematch the same flight to other stairs or skip a floor.
                        anchors.removeAll(); break
                    }
                }
                anchors.removeAll { leg[anchor.index].time - leg[$0.index].time > 100 || abs($0.y - anchor.y) <= 0.35 }
                anchors.append(anchor)
            }
            leg.removeAll(keepingCapacity: true)
        }
        for pose in path {
            guard pose.time.isFinite, pose.x.isFinite, pose.y.isFinite, pose.z.isFinite else { finishLeg(); continue }
            if let prev = leg.last {
                let dt = pose.time - prev.time
                guard dt > 0, dt <= 2.0, abs(pose.y - prev.y) <= min(0.9, dt * 1.6 + 0.12),
                      hypot(pose.x - prev.x, pose.z - prev.z) <= dt * 3.8 + 0.16 else {
                    finishLeg(); leg.append(pose); continue
                }
            }
            leg.append(pose)
        }
        finishLeg()
        return result
    }

    private static func traversedFlight(in leg: [Pose], from start: Landing, to end: Landing, near flights: [Flight]) -> Int? {
        let a = leg[start.index], b = leg[end.index], rise = abs(end.y - start.y)
        guard b.time - a.time <= 100 else { return nil }
        var totalHorizontal = 0.0, upward = 0.0, downward = 0.0
        var corridor = CGRect.null
        var counts = Array(repeating: 0, count: flights.count)
        var proximity = Array(repeating: 0.0, count: flights.count)
        var bands = Array(repeating: 0, count: flights.count)
        let lowEndpoint = min(start.y, end.y)
        for i in (start.index+1)...end.index {
            let p = leg[i], prev = leg[i-1], dy = p.y - prev.y
            upward += max(0, dy); downward += max(0, -dy)
            let progress = (p.y - lowEndpoint) / rise
            guard progress >= 0.1, progress <= 0.9 else { continue }
            totalHorizontal += hypot(p.x - prev.x, p.z - prev.z)
            corridor = corridor.union(CGRect(origin: p.point, size: .zero))
            for (f, flight) in flights.enumerated() where flight.bounds.contains(p.point) {
                let d = distance(p.point, to: flight.stair.outline)
                if d <= 1.25 {
                    counts[f] += 1
                    proximity[f] += d
                    bands[f] |= 1 << min(3, Int(progress * 4))
                }
            }
        }
        guard totalHorizontal >= max(1.4, rise * 0.65), !corridor.isNull,
              hypot(corridor.width, corridor.height) >= max(1.1, rise * 0.45),
              min(upward, downward) <= rise * 0.45 else { return nil }
        let candidates = flights.indices.filter { counts[$0] >= 3 && bands[$0].nonzeroBitCount >= 3 &&
            // The classified box must be near the walked vertical span too (stairs may stack above one another).
            max(start.y, end.y) - flights[$0].stair.bottom >= 0.65 &&
            lowEndpoint - flights[$0].stair.top <= 2.30 &&
            abs((lowEndpoint - 1.5) - flights[$0].stair.bottom) <= 1.75
        }
        return candidates.max { lhs, rhs in
            if counts[lhs] != counts[rhs] { return counts[lhs] < counts[rhs] }
            return proximity[lhs] / Double(counts[lhs]) > proximity[rhs] / Double(counts[rhs])
        }
    }

    private static func median(_ values: [Double]) -> Double {
        let s = values.sorted(), mid = s.count / 2
        return s.count.isMultiple(of: 2) ? (s[mid - 1] + s[mid]) / 2 : s[mid]
    }
    private static func valid(_ outline: [CGPoint]) -> Bool {
        outline.count >= 3 && outline.allSatisfy { $0.x.isFinite && $0.y.isFinite } && polygonArea(outline) > 0.05
    }
    private static func polygonArea(_ outline: [CGPoint]) -> Double {
        var twice = 0.0
        var previous = outline.last!
        for point in outline { twice += previous.x * point.y - previous.y * point.x; previous = point }
        return abs(twice) / 2
    }
    private static func largestArea(_ level: Storey) -> Double {
        level.floors.map { polygonArea($0.outline) }.max() ?? 0
    }

    private static func bounds(_ outline: [CGPoint]) -> CGRect {
        outline.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
    }
    private static func distance(_ point: CGPoint, to polygon: [CGPoint]) -> Double {
        var inside = false, distance = Double.infinity, a = polygon.last!
        for b in polygon {
            if (a.y > point.y) != (b.y > point.y) && point.x < (b.x - a.x) * (point.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
            let dx = b.x - a.x, dz = b.y - a.y, lengthSquared = dx * dx + dz * dz
            let t: Double = lengthSquared > 0 ? min(1, max(0, ((point.x - a.x) * dx + (point.y - a.y) * dz) / lengthSquared)) : 0
            distance = min(distance, hypot(point.x - (a.x + t * dx), point.y - (a.y + t * dz)))
            a = b
        }
        return inside ? 0 : distance
    }
    private static func outlinesAreNear(_ a: [CGPoint], _ b: [CGPoint], within threshold: Double) -> Bool {
        a.contains { distance($0, to: b) <= threshold } || b.contains { distance($0, to: a) <= threshold }
    }
}
