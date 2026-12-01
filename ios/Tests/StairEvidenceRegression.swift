import Foundation

@main enum StairEvidenceRegression {
    typealias Floor = StairEvidence.Floor
    typealias Pose = StairEvidence.Pose
    typealias Stair = StairEvidence.Stair

    static func main() throws {
        let first = Floor(outline: rect(-5, -3, 6, 3), elevation: 0)
        let upstairs = Floor(outline: rect(3, -2, 9, 4), elevation: 2.8)
        let stair = Stair(id: UUID(), outline: rect(0, -0.5, 4.8, 0.5), bottom: 0.12, top: 2.66)
        let path = ascend()
        let simple = StairEvidence.analyze(floors: [first], stairs: [stair], path: [])
        precondition(simple.levels.map(\.status) == [.measured, .suggested])
        precondition(simple.levels[1].elevation == nil && !simple.links[0].isConfirmed)
        let up = StairEvidence.analyze(floors: [first], stairs: [stair], path: path)
        precondition(up.levels.map(\.status) == [.measured, .traversed])
        precondition(abs(up.levels[1].elevation! - 2.8) < 0.15 && up.links[0].isConfirmed)
        let recorded = try JSONEncoder().encode(up)
        let decoded = try JSONDecoder().decode(StairEvidence.Map.self, from: recorded)
        precondition(decoded == up)
        let descend = path.reversed().enumerated().map { i, p in Pose(time: Double(i) * 0.4, x: p.x, y: p.y, z: p.z) }
        let down = StairEvidence.analyze(floors: [upstairs], stairs: [stair], path: descend)
        precondition(down.levels.map(\.status) == [.traversed, .measured] && down.links[0].lower == 0 && down.links[0].upper == 1)
        precondition(abs(down.levels[0].elevation!) < 0.15)
        let unwalkedDown = StairEvidence.analyze(floors: [upstairs], stairs: [stair], path: [])
        precondition(unwalkedDown.levels.map(\.status) == [.suggested, .measured] && !unwalkedDown.links[0].isConfirmed)
        let both = StairEvidence.analyze(floors: [first, upstairs], stairs: [stair], path: [])
        precondition(both.levels.map(\.status) == [.measured, .measured] && both.links[0].isConfirmed)
        let nextStair = Stair(id: UUID(), outline: rect(5, -0.5, 10, 0.5), bottom: 2.9, top: 5.4)
        let secondRise = path.map { Pose(time: $0.time + path.last!.time + 0.4, x: $0.x + path.last!.x, y: $0.y + 2.8, z: $0.z) }
        let three = StairEvidence.analyze(floors: [first], stairs: [stair, nextStair], path: path + secondRise)
        precondition(three.levels.map(\.status) == [.measured, .traversed, .traversed] && three.links.allSatisfy(\.isConfirmed))
        let unanchored = StairEvidence.analyze(floors: [], stairs: [stair], path: path)
        precondition(unanchored.levels.map(\.status) == [.traversed, .traversed])
        let remoteStair = Stair(id: UUID(), outline: rect(30, 0, 35, 1), bottom: 0.12, top: 2.66)
        let distinct = StairEvidence.analyze(floors: [], stairs: [stair, remoteStair], path: path)
        precondition(distinct.levels.count == 2 && distinct.links.map(\.isConfirmed) == [true, false])
        let noFloor = StairEvidence.analyze(floors: [], stairs: [stair, stair], path: [])
        precondition(noFloor.levels.map(\.status) == [.suggested, .suggested] && noFloor.links.count == 1)
        let adjusted = Floor(outline: first.outline, elevation: 0.09)
        let half = Floor(outline: rect(2, -0.8, 3.5, 1), elevation: 1.35)
        let tiny = Floor(outline: rect(-0.5, -0.5, -0.2, 0), elevation: 5.7)
        let grouped = StairEvidence.analyze(floors: [upstairs, tiny, first, half, adjusted], stairs: [stair], path: [])
        precondition(grouped.levels.count == 2 && grouped.levels[0].floors.count == 2)
        guard let pivot = path.firstIndex(where: { $0.y >= 2.9 }) else { fatalError("Missing mid-flight pose") }
        let partial = Array(path.prefix(pivot)) + (1...9).map { i in
            Pose(time: path[pivot-1].time + Double(i) * 0.4, x: path[pivot].x, y: path[pivot-1].y, z: 0)
        }
        func onlySuggestion(_ path: [Pose]) {
            let check = StairEvidence.analyze(floors: [first], stairs: [stair], path: path)
            precondition(check == simple)
        }
        onlySuggestion(partial) // stopped half-way
        onlySuggestion(path.map { Pose(time: $0.time, x: 0, y: $0.y, z: 0) }) // phone raised in place
        onlySuggestion(path.enumerated().map { i,p in Pose(time: p.time, x: i.isMultiple(of: 2) ? 0.1 : -0.1, y: p.y, z: 0) }) // handset shakes during lift
        onlySuggestion(path.map { Pose(time: $0.time, x: $0.x + 12, y: $0.y, z: 0) }) // elevator or stairs elsewhere
        onlySuggestion(path.enumerated().map { i,p in Pose(time: p.time + (i >= pivot ? 5 : 0), x: p.x, y: p.y, z: p.z) })
        onlySuggestion(path.enumerated().map { i,p in Pose(time: p.time, x: p.x, y: i < pivot ? 1.5 : 4.3, z: p.z) })
        let broken = Array(path.prefix(pivot)) + [Pose(time: .nan, x: 0, y: 0, z: 0)] + path.suffix(from: pivot)
        onlySuggestion(broken)
        let noStair = StairEvidence.analyze(floors: [first], stairs: [], path: path)
        precondition(noStair.levels.count == 1 && noStair.links.isEmpty)
        let distant = StairEvidence.analyze(floors: [first, Floor(outline: rect(20,20,24,24), elevation: 2.8)], stairs: [stair], path: [])
        precondition(!distant.links[0].isConfirmed)
        let empty = StairEvidence.analyze(floors: [Floor(outline: [], elevation: 5)], stairs: [Stair(id: UUID(), outline: [], bottom: 3, top: 0)], path: [])
        precondition(empty == StairEvidence.Map(levels: [], links: []))
        print("PASS stair suggestions, confirmed ascending/descending/three-storey traversals, measured floors, half-landings, relocalization, unsupported motion, adjacent-level links and Codable round-trip")
    }

    static func rect(_ x: Double, _ z: Double, _ x2: Double, _ z2: Double) -> [CGPoint] {
        [CGPoint(x: x, y: z), CGPoint(x: x2, y: z), CGPoint(x: x2, y: z2), CGPoint(x: x, y: z2)]
    }

    static func ascend() -> [Pose] {
        // Dwell on the lower floor, walk the flight and continue across the landing.
        (0..<40).map { i in
            let t = Double(i) * 0.4
            let p = min(1, max(0, (t - 3.2) / 8.0))
            return Pose(time: t, x: 4.8 * p + max(0, t - 11.2) * 0.3, y: 1.5 + p * 2.8, z: 0)
        }
    }
}
