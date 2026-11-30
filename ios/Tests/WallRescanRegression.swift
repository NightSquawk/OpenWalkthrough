import Foundation

@main struct WallRescanRegression {
    static func main() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mesh = dir.appending(path: "Room.obj")
        typealias Point = SIMD2<Double>
        func wall(_ a: Point, _ b: Point, id: UUID? = nil) -> FloorPlan.Feature {
            .init(outline: [CGPoint(x: a.x, y: a.y), CGPoint(x: b.x, y: b.y)], label: "Wall", kind: .wall,
                  bottomY: 0, topY: 2.5, identifier: id, wallTopIsLevel: true)
        }
        let identity = UUID()
        let left = Point(-4, 0), joint = Point.zero, lip = Point(0, 0.18)
        let start = Point(0.6, 0.144), far = Point(4.8, -0.108)
        let baseline = [wall(left, joint), wall(joint, lip), wall(lip, start), wall(start, far, id: identity)]
        func flags(_ plan: FloorPlan) throws -> [String: WallRescanReason] { try WallRescanAnalysis.flags(for: plan, meshURL: mesh) }
        let plan = FloorPlan(features: baseline)
        let absent = try flags(plan)
        precondition(absent.isEmpty)
        var obj = "", vertices = 0
        func surface(_ a: Point, _ b: Point, height: Double = 0.6) {
            // Tessellated upper-wall strip mimics triangles emitted by MeshExport.
            let count = max(1, Int(ceil(hypot(b.x-a.x, b.y-a.y) / 0.09)))
            for i in 0..<count {
                let a0 = a + (b-a) * Double(i) / Double(count)
                let a1 = a + (b-a) * Double(i + 1) / Double(count)
                for (p,h) in [(a0, 1.8), (a1, 1.8), (a1, 1.8 + height), (a0, 1.8 + height)] { obj += "v \(p.x) \(h) \(p.y)\n" }
                obj += "f \(vertices + 1) \(vertices + 2) \(vertices + 3)\nf \(vertices + 3) \(vertices + 4) \(vertices + 1)\n"
                vertices += 4
            }
        }
        func save() throws { try Data(obj.utf8).write(to: mesh) }
        surface(left, joint)
        surface(Point(start.x,0), Point(far.x,0))
        try save()
        let inferred = try flags(plan)
        precondition(inferred == ["W4": .alignmentDisagreement, "W2": .limitedReturnEvidence, "W3": .limitedReturnEvidence])
        // Near shafts on another floor, furniture, and detached returns are not part of this junction.
        let detached = FloorPlan(features: baseline + [wall(Point(1.5,0.55), Point(1.5,0.65))])
        let detachedFlags = try flags(detached)
        precondition(detachedFlags == inferred)
        let upstairs = FloorPlan.Feature(outline: baseline[1].outline, label: "Wall", kind: .wall, bottomY: 3.0, topY: 5.5)
        let upstairsFlags = try flags(FloorPlan(features: [baseline[0], upstairs, baseline[2], baseline[3]]))
        precondition(upstairsFlags == ["W4": .alignmentDisagreement])
        // A measured full-width opening must not turn surfaces behind it into wall evidence.
        let opening = FloorPlan.Feature(outline: baseline[3].outline, label: "Opening", kind: .opening,
                                        bottomY: 0, topY: 2.5, parentIdentifier: identity)
        let opened = try flags(FloorPlan(features: baseline + [opening]))
        precondition(opened.isEmpty)
        surface(joint, lip)
        try save()
        let supported = try flags(plan)
        precondition(supported == ["W4": .alignmentDisagreement])
        // Even if an alternate face wins some strips, strong surface evidence along
        // the original plan (e.g. behind a cabinet) should suppress this warning.
        surface(start, far, height: 0.4)
        try save()
        let competing = try flags(plan)
        precondition(competing.isEmpty)
        obj = ""; vertices = 0
        surface(left, joint); surface(joint, lip); surface(lip, start); surface(start, far)
        try save()
        let realAngle = try flags(plan)
        precondition(realAngle.isEmpty)
        obj = ""; vertices = 0
        surface(left, joint); surface(Point(1,0), Point(1.7,0))
        try save()
        let sparse = try flags(plan)
        precondition(sparse.isEmpty)
        try Data("v 0 0 0\nf 1 1 10\n".utf8).write(to: mesh)
        do { _ = try flags(plan); fatalError("Invalid face was accepted") } catch { }
        print("Wall rescan regression passed")
        if CommandLine.arguments.count > 1 {
            let scanDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            struct Manifest: Decodable { let floorPlan: FloorPlan }
            let original = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: scanDir.appending(path: "Scan.json")))
            let actual = try WallRescanAnalysis.flags(for: original.floorPlan, meshURL: scanDir.appending(path: "Room.obj"))
            for id in actual.keys.sorted() { print("\(id) \(actual[id]!.rawValue)") }
            if CommandLine.arguments.count > 2 {
                let expected = Set(CommandLine.arguments[2].split(separator: ",").map(String.init))
                precondition(Set(actual.keys) == expected, "Unexpected flagged references")
            }
        }
    }
}
