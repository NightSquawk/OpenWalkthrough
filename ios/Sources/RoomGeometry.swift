import Foundation

/// Plan coordinates are RoomPlan world X and Z, in meters. World Y is stored separately.
struct RoomGeometry {
    let footprint: [CGPoint]
    let floorY: Double?
    let ceilingY: Double?
    let floorIsInferred: Bool
    let drawingAngle: CGFloat

    // Allow a small scan seam at a corner, but never build a convex hull or bridge a doorway-sized gap.
    private static let seamTolerance: CGFloat = 0.12
    private static let levelTolerance = 0.20

    init(plan: FloorPlan) {
        let walls = plan.features.filter { $0.kind == .wall }
        let enclosure = Self.enclosure(from: walls)
        let floor = plan.floorPolygons.compactMap { floor -> FloorPlan.FloorPolygon? in
            guard floor.elevation.isFinite, let outline = Self.floorOutline(floor.outline) else { return nil }
            return .init(outline: outline, elevation: floor.elevation)
        }.max { abs(Self.signedArea($0.outline)) < abs(Self.signedArea($1.outline)) }

        footprint = floor?.outline ?? enclosure?.outline ?? []
        floorIsInferred = floor == nil && enclosure != nil
        // Measured boundary walls backstop the ceiling estimate. A wall wholly inside the room
        // might be a partition, so its top must not establish the room's ceiling elevation.
        let boundaryWalls: [FloorPlan.Feature]
        if let floor {
            boundaryWalls = walls.filter { wall in
                guard wall.outline.count >= 2, let start = wall.outline.first,
                      let end = wall.outline.last else { return false }
                let samples = [start, Self.midpoint(of: wall.outline), end]
                return samples.allSatisfy { sample in
                    Self.closedEdges(floor.outline).contains {
                        Self.distance(sample, from: $0.0, to: $0.1) <= Self.seamTolerance * 2
                    }
                }
            }
        } else {
            boundaryWalls = enclosure?.walls ?? []
        }
        let bases = boundaryWalls.compactMap(\.bottomY)
        floorY = floor?.elevation ?? Self.commonLevel(bases, count: boundaryWalls.count)
        if let base = floorY, boundaryWalls.count >= 2,
           boundaryWalls.allSatisfy({ $0.wallTopIsLevel != false }),
           bases.count == boundaryWalls.count,
           bases.allSatisfy({ $0.isFinite && abs($0 - base) <= Self.levelTolerance }),
           let top = Self.commonLevel(boundaryWalls.compactMap(\.topY), count: boundaryWalls.count),
           top > base + 0.5 {
            ceilingY = top
        } else {
            ceilingY = nil
        }

        // Rotate the longest straight structural run to horizontal. Keep world coordinates intact.
        let straightWalls = walls.filter { $0.outline.count == 2 }
        let segments = straightWalls.isEmpty ? Self.closedEdges(footprint)
            : straightWalls.map { ($0.outline[0], $0.outline[1]) }
        if let (a, b) = segments.filter({ Self.isFinite($0.0) && Self.isFinite($0.1) })
            .max(by: { Self.distance($0.0, $0.1) < Self.distance($1.0, $1.1) }) {
            let angle = atan2(b.y - a.y, b.x - a.x)
            drawingAngle = angle > .pi / 2 ? angle - .pi : angle < -.pi / 2 ? angle + .pi : angle
        } else {
            drawingAngle = 0
        }
    }

    private static func commonLevel(_ values: [Double], count: Int) -> Double? {
        guard count > 0, values.count == count, values.allSatisfy(\.isFinite),
              let low = values.min(), let high = values.max(), high - low <= levelTolerance else { return nil }
        // The lower bound avoids raising the floor or extending a flat lid beyond an observed wall top.
        return low
    }

    /// Clockwise in X/Z, so a horizontal mesh constructed in this order faces +Y.
    static func floorOutline(_ points: [CGPoint]) -> [CGPoint]? {
        guard points.allSatisfy(isFinite) else { return nil }
        var outline = removeRepeatedNeighbors(points)
        if let first = outline.first, let last = outline.last, distance(first, last) < 0.001 {
            outline.removeLast()
        }
        guard outline.count >= 3 else { return nil }
        let area = signedArea(outline)
        guard abs(area) >= 0.1, isSimple(outline) else { return nil }
        return area < 0 ? outline : Array(outline.reversed())
    }

    /// Match nearby endpoints, prune open partitions, and accept exactly one simple closed ring.
    private static func enclosure(from allWalls: [FloorPlan.Feature])
        -> (outline: [CGPoint], walls: [FloorPlan.Feature])? {
        let walls = allWalls.filter {
            $0.outline.count >= 2 && $0.outline.allSatisfy(isFinite) && length(of: $0.outline) >= 0.05
        }
        var clusters: [[CGPoint]] = []
        func vertex(for point: CGPoint) -> Int {
            if let index = clusters.firstIndex(where: { cluster in
                cluster.allSatisfy { distance($0, point) <= seamTolerance }
            }) {
                clusters[index].append(point)
                return index
            }
            clusters.append([point])
            return clusters.count - 1
        }

        let edges = walls.map { wall in
            (start: vertex(for: wall.outline[0]), end: vertex(for: wall.outline[wall.outline.count - 1]))
        }
        var incident = Array(repeating: [Int](), count: clusters.count)
        for (index, edge) in edges.enumerated() {
            incident[edge.start].append(index)
            incident[edge.end].append(index)
        }
        var degree = incident.map(\.count)
        var live = Array(repeating: true, count: edges.count)
        var leaves = degree.indices.filter { degree[$0] == 1 }
        while let vertex = leaves.popLast() {
            guard degree[vertex] == 1, let index = incident[vertex].first(where: { live[$0] }) else { continue }
            live[index] = false
            for neighbor in [edges[index].start, edges[index].end] {
                degree[neighbor] -= 1
                if degree[neighbor] == 1 { leaves.append(neighbor) }
            }
        }
        guard let firstEdge = live.firstIndex(of: true), degree.allSatisfy({ $0 == 0 || $0 == 2 }) else { return nil }
        let start = edges[firstEdge].start
        var vertex = start
        var visited = Set<Int>()
        var outline: [CGPoint] = []
        repeat {
            guard let next = incident[vertex].first(where: { live[$0] && !visited.contains($0) }) else { return nil }
            visited.insert(next)
            let edge = edges[next]
            let points = edge.start == vertex ? walls[next].outline : Array(walls[next].outline.reversed())
            // Stitch the surviving walls at their observed midpoint, excluding any pruned endpoints.
            let endpoints = incident[vertex].filter { live[$0] }.enumerated().map { ordinal, index in
                let segment = walls[index].outline
                let edge = edges[index]
                if edge.start == vertex && edge.end == vertex { return ordinal == 0 ? segment[0] : segment[segment.count - 1] }
                return edge.start == vertex ? segment[0] : segment[segment.count - 1]
            }
            outline.append(CGPoint(x: (endpoints[0].x + endpoints[1].x) / 2,
                                   y: (endpoints[0].y + endpoints[1].y) / 2))
            outline.append(contentsOf: points.dropFirst().dropLast())
            vertex = edge.start == vertex ? edge.end : edge.start
        } while vertex != start

        guard visited.count == live.filter({ $0 }).count, let polygon = floorOutline(outline) else { return nil }
        return (polygon, visited.sorted().map { walls[$0] })
    }

    static func isFinite(_ point: CGPoint) -> Bool { point.x.isFinite && point.y.isFinite }

    static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(b.x - a.x, b.y - a.y) }

    static func distance(_ point: CGPoint, from a: CGPoint, to b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let denominator = dx * dx + dy * dy
        guard denominator > 0 else { return distance(point, a) }
        let t = min(1, max(0, ((point.x - a.x) * dx + (point.y - a.y) * dy) / denominator))
        return distance(point, CGPoint(x: a.x + dx * t, y: a.y + dy * t))
    }

    static func length(of points: [CGPoint]) -> CGFloat {
        zip(points, points.dropFirst()).reduce(0) { $0 + distance($1.0, $1.1) }
    }

    static func midpoint(of points: [CGPoint]) -> CGPoint {
        var remaining = length(of: points) / 2
        for (a, b) in zip(points, points.dropFirst()) {
            let segment = distance(a, b)
            if segment > 0, remaining <= segment {
                let fraction = remaining / segment
                return CGPoint(x: a.x + (b.x - a.x) * fraction, y: a.y + (b.y - a.y) * fraction)
            }
            remaining -= segment
        }
        return points.last ?? .zero
    }

    private static func closedEdges(_ points: [CGPoint]) -> [(CGPoint, CGPoint)] {
        guard let first = points.first, let last = points.last else { return [] }
        return Array(zip(points, points.dropFirst())) + [(last, first)]
    }

    private static func removeRepeatedNeighbors(_ points: [CGPoint]) -> [CGPoint] {
        var unique: [CGPoint] = []
        for point in points {
            if let last = unique.last, distance(point, last) < 0.001 { continue }
            unique.append(point)
        }
        return unique
    }

    private static func signedArea(_ points: [CGPoint]) -> CGFloat {
        guard let origin = points.first else { return 0 }
        return closedEdges(points).reduce(0) { sum, edge in
            sum + (edge.0.x - origin.x) * (edge.1.y - origin.y) - (edge.1.x - origin.x) * (edge.0.y - origin.y)
        } / 2
    }

    private static func isSimple(_ points: [CGPoint]) -> Bool {
        let edges = closedEdges(points)
        for i in edges.indices {
            for j in edges.indices.dropFirst(i + 2) where i != 0 || j != edges.count - 1 {
                if intersects(edges[i], edges[j]) { return false }
            }
        }
        return true
    }

    private static func intersects(_ lhs: (CGPoint, CGPoint), _ rhs: (CGPoint, CGPoint)) -> Bool {
        func cross(_ a: CGPoint, _ b: CGPoint, _ p: CGPoint) -> CGFloat {
            (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
        }
        func touches(_ p: CGPoint, _ edge: (CGPoint, CGPoint), _ cross: CGFloat) -> Bool {
            abs(cross) < 0.000001 && distance(p, from: edge.0, to: edge.1) < 0.000001
        }
        let a = cross(lhs.0, lhs.1, rhs.0)
        let b = cross(lhs.0, lhs.1, rhs.1)
        let c = cross(rhs.0, rhs.1, lhs.0)
        let d = cross(rhs.0, rhs.1, lhs.1)
        return ((a > 0 && b < 0 || a < 0 && b > 0) && (c > 0 && d < 0 || c < 0 && d > 0))
            || touches(rhs.0, lhs, a) || touches(rhs.1, lhs, b)
            || touches(lhs.0, rhs, c) || touches(lhs.1, rhs, d)
    }
}
