import Foundation

@main struct RegistrationWallsRegression {
    static func main() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let mesh = dir.appending(path: "Room.obj"), id = UUID()
        typealias P = CGPoint
        let a = P(x: 0, y: 0), b = P(x: 4, y: 0), c = P(x: 4, y: 3), d = P(x: 0, y: 3)
        func wall(_ p: P, _ q: P, _ id: UUID = UUID(), base: Double = 0) -> FloorPlan.Feature {
            .init(outline: [p,q], label: "Wall", kind: .wall, bottomY: base, topY: base+2.5, identifier: id, wallTopIsLevel: true)
        }
        var door = FloorPlan.Feature(outline: [P(x: 0.75,y: 0), P(x: 1.55,y: 0)], label: "Door", kind: .door,
                                     bottomY: 0, topY: 2, identifier: UUID(), parentIdentifier: id)
        door.doorSwing = .aClockwise; door.verifiedFixture = .closet
        let window = FloorPlan.Feature(outline: [P(x: 2.1,y: 0), P(x: 2.75,y: 0)], label: "Window", kind: .window,
                                       bottomY: 1.2, topY: 2.12, identifier: UUID(), parentIdentifier: id)
        let floor = FloorPlan.FloorPolygon(outline: [a,d,c,b], elevation: 0)
        let original = FloorPlan(features: [wall(a,b,id), wall(b,c), wall(c,d), wall(d,a), door, window, wall(a,b,base:3)],
                                 floorPolygons: [floor], referenceIDs: ["W41","W2","W3","W4","D2","WN21","W17"])
        func surface(_ x: Double) -> Double { 0.13 - 0.065*x }
        var obj = "", vertices = 0
        for i in 0..<80 {
            let x = Double(i)/20, u = Double(i+1)/20
            for j in 0..<16 {
                let y = Double(j)*0.15 + 0.05, v = y+0.15
                for (along,height) in [(x,y),(u,y),(u,v),(x,v)] { obj += "v \(along) \(height) \(surface(along))\n" }
                obj += "f \(vertices+1) \(vertices+2) \(vertices+3)\nf \(vertices+1) \(vertices+3) \(vertices+4)\n"
                vertices += 4
            }
        }
        try Data(obj.utf8).write(to: mesh)
        // Two entire traversals, known calibrated depth to the slanted wall. The second
        // traversal has a spurious recorded translation that only the admission closure removes.
        let w = 96, h = 72, focal: Float = 76, cx = Float(w-1)/2, cy = Float(h-1)/2
        let common = Data(repeating: 2, count: w*h)
        try common.write(to: dir.appending(path: "confidence.bin"))
        for i in 0..<30 {
            let pass = i/15, x = Float(0.25 + 3.5*Double(i%15)/14), z: Float = pass == 0 ? 2.15 : 2.4
            let pose: [Float] = [1,0,0,0, 0,1,0,0, 0,0,1,0, x,1.3,z+(pass == 0 ? 0 : 0.17),1]
            let f = RGBDKeyframe(id: i, timestamp: Double(i), imageWidth: w, imageHeight: h, depthWidth: w, depthHeight: h,
                                 fx: focal, fy: focal, cx: cx, cy: cy, cameraToWorld: pose, imageFile: "\(i).jpg",
                                 depthFile: "\(i).depth", confidenceFile: "confidence.bin")
            var depth = Data()
            for _ in 0..<h {
                for col in 0..<w {
                    let dx = (Float(col)-cx)/focal
                    let distance = (z-Float(surface(Double(x)))) / (1 - 0.065*dx)
                    let mm = UInt16((distance*1000).rounded()); depth.append(UInt8(mm & 255)); depth.append(UInt8(mm >> 8))
                }
            }
            try depth.write(to: dir.appending(path: f.depthFile))
            try JSONEncoder().encode(f).write(to: dir.appending(path: "\(i).json"))
        }
        func admitted(_ k: RGBDKeyframe) -> [Float]? {
            var pose = k.cameraToWorld
            if k.id >= 15 { pose[14] -= 0.17 }
            return pose
        }
        let verified = try RegistrationWalls.repair(original: original, raw: dir, meshURL: mesh, correctedPose: admitted)
        precondition(verified.correctedWallIDs == ["W41"] && verified.rescanWallIDs.isEmpty)
        let decision = verified.decisions[0]
        precondition(decision.beforeRMSMeters! > 0.06 && decision.afterRMSMeters! < 0.012)
        let plan = verified.plan, wall = plan.features[0].outline
        precondition(plan.referenceIDs == original.referenceIDs && plan.features.map(\.identifier) == original.features.map(\.identifier))
        precondition(abs(wall[0].y - surface(wall[0].x)) < 0.012 && abs(wall[1].y - surface(wall[1].x)) < 0.012)
        precondition(plan.features[1].outline[0] == wall[1] && plan.features[3].outline[1] == wall[0])
        precondition(plan.floorPolygons[0].outline == [wall[0],d,c,wall[1]] && plan.floorPolygons[0].elevation == 0)
        precondition(plan.features[6].outline == [a,b] && original.features[0].outline == [a,b])
        for index in [4,5] {
            let f = plan.features[index]
            precondition(f.parentIdentifier == id && abs(f.drawableLength! - original.features[index].drawableLength!) < 1e-6)
            for p in f.outline { precondition(abs(p.y - surface(p.x)) < 0.012) }
        }
        precondition(plan.features[4].doorSwing == .aClockwise && plan.features[4].verifiedFixture == .closet)
        let unregistered = try RegistrationWalls.repair(original: original, raw: dir, meshURL: nil) { $0.cameraToWorld }
        precondition(unregistered.rescanWallIDs.contains("W41") && unregistered.correctedWallIDs.isEmpty)
        let branch = FloorPlan.Feature(outline: [P(x: 0.4, y: 0), P(x: 0.4, y: 1)], label: "Branch", kind: .wall, bottomY: 0, topY: 2.5)
        let crossing = FloorPlan.Feature(outline: [P(x: 0.27, y: 0.035), P(x: 0.27, y: 0.18)], label: "Detached", kind: .wall, bottomY: 0, topY: 2.5)
        for adjacent in [branch,crossing] {
            let junction = FloorPlan(features: original.features+[adjacent], floorPolygons: [floor], referenceIDs: original.referenceIDs+["W22"])
            let isolated = try RegistrationWalls.repair(original: junction, raw: dir, meshURL: mesh, correctedPose: admitted)
            precondition(isolated.correctedWallIDs.isEmpty && isolated.rescanWallIDs.contains("W41"))
        }
        let quarantined = try RegistrationWalls.repair(original: original, raw: dir, meshURL: mesh) { record in
            record.id < 15 ? record.cameraToWorld : nil
        }
        let uncertain = quarantined.decisions.first { $0.wallID == "W41" }
        precondition(uncertain?.reason == .excludedPassOverlap && (uncertain?.excludedConflictCells ?? 0) >= 4)
        precondition(uncertain?.conflictingCells == 0 && uncertain?.afterRMSMeters == nil && quarantined.correctedWallIDs.isEmpty)
        precondition(quarantined.coverage.admittedDepthFrames == 15 && quarantined.coverage.excludedDepthFrames == 15)
        let allExcluded = try RegistrationWalls.repair(original: original, raw: dir, meshURL: nil) { _ in nil }
        precondition(allExcluded.decisions.isEmpty && allExcluded.coverage.excludedDepthFrames == 30)
        let subdivided = FloorPlan(features: original.features, floorPolygons: [.init(outline: [a,d,c,b,P(x: 1,y: 0)], elevation: 0)],
                                  referenceIDs: original.referenceIDs)
        let split = try RegistrationWalls.repair(original: subdivided, raw: dir, meshURL: mesh, correctedPose: admitted)
        let middle = split.plan.floorPolygons[0].outline[4]
        precondition(split.correctedWallIDs == ["W41"] && abs(middle.y-surface(middle.x)) < 0.012)
        // A short return with a nearly collinear continuation constrains its shared corner.
        let stub = FloorPlan.Feature(outline: [P(x: 0,y: 0.12),a], label: "Return", kind: .wall, bottomY: 0, topY: 2.5)
        let extensionWall = FloorPlan.Feature(outline: [P(x: -2,y: -0.04),a], label: "Continuation", kind: .wall, bottomY: 0, topY: 2.5)
        let complex = FloorPlan(features: original.features+[stub,extensionWall], floorPolygons: [floor], referenceIDs: original.referenceIDs+["W7","W8"])
        let limited = try RegistrationWalls.repair(original: complex, raw: dir, meshURL: mesh, correctedPose: admitted)
        precondition(limited.correctedWallIDs == ["W41"] && abs(limited.decisions[0].startNormalAdjustmentMeters!) <= 0.0181)
        let limitedCorner = limited.plan.features[0].outline[0]
        precondition(limited.plan.features[7].outline[1] == limitedCorner && limited.plan.features[8].outline[1] == limitedCorner)
        precondition(limited.plan.features[7].drawableLength! >= 0.10 && !limited.decisions[0].changedNeighborDimensions.isEmpty)
        let withheld = try RegistrationWalls.repair(original: original, raw: dir, meshURL: mesh) { $0.id == 0 ? admitted($0) : nil }
        precondition(withheld.correctedWallIDs.isEmpty && withheld.rescanWallIDs == ["W41"])
        let nearby = try RegistrationWalls.repair(original: original, raw: dir, meshURL: mesh) { record in
            [0,15].contains(record.id) ? admitted(record) : nil
        }
        precondition(nearby.correctedWallIDs.isEmpty && nearby.decisions.first?.independentCells == 0)
        let absent = try RegistrationWalls.repair(original: original, raw: dir, meshURL: nil, correctedPose: admitted)
        precondition(absent.correctedWallIDs.isEmpty && absent.rescanWallIDs.isEmpty)
        // A tall fixture obscures most of the run. The upper mesh alone cannot identify it as the wall.
        let shelf = FloorPlan.Feature(outline: [P(x: 0,y: -0.1),P(x: 4,y: -0.1),P(x: 4,y: 0.3),P(x: 0,y: 0.3)],
                                      label: "Shelving", kind: .object, bottomY: 0, topY: 2.0)
        let furnished = FloorPlan(features: original.features+[shelf], floorPolygons: [floor], referenceIDs: original.referenceIDs+["F1"])
        let obscured = try RegistrationWalls.repair(original: furnished, raw: dir, meshURL: mesh, correctedPose: admitted)
        precondition(obscured.rescanWallIDs == ["W41"] && obscured.correctedWallIDs.isEmpty)
        // A single noncentral person-mask pixel in each 2×2 footprint invalidates that depth
        // sample. Center-only mask downsampling would incorrectly accept the whole wall.
        let maskWidth = 2*w, maskHeight = 2*h
        var mask = Data(repeating: 0, count: maskWidth*maskHeight)
        for row in 0..<h {
            for col in 0..<w { mask[2*row*maskWidth + 2*col] = 255 }
        }
        try mask.write(to: dir.appending(path: "person.bin"))
        for i in 0..<30 {
            let file = dir.appending(path: "\(i).json")
            var record = try JSONDecoder().decode(RGBDKeyframe.self, from: Data(contentsOf: file))
            record.peopleMaskFile = "person.bin"
            record.peopleMaskWidth = maskWidth
            record.peopleMaskHeight = maskHeight
            try JSONEncoder().encode(record).write(to: file)
        }
        let masked = try RegistrationWalls.repair(original: original, raw: dir, meshURL: mesh, correctedPose: admitted)
        precondition(masked.correctedWallIDs.isEmpty && masked.decisions.first?.independentCells == 0)
        try Data(repeating: 0, count: mask.count).write(to: dir.appending(path: "person.bin"))
        // Low-confidence depths from all views cannot verify a mesh proposal.
        try Data(repeating: 0, count: w*h).write(to: dir.appending(path: "confidence.bin"))
        let invalid = try RegistrationWalls.repair(original: original, raw: dir, meshURL: mesh, correctedPose: admitted)
        precondition(invalid.correctedWallIDs.isEmpty && invalid.decisions.first?.independentCells == 0)
        print(String(format: "Wall registration synthetic passed, %.3f → %.3f m RMS across %d independent patches", decision.beforeRMSMeters!, decision.afterRMSMeters!,decision.independentCells))
        for path in CommandLine.arguments.dropFirst() {
            struct Manifest: Decodable { let floorPlan: FloorPlan }
            let dir = URL(fileURLWithPath: path), raw = dir.appending(path: "raw")
            let p = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: dir.appending(path: "Scan.json"))).floorPlan
            let poses = try RegistrationRepair.analyze(raw: raw)
            let result = try RegistrationWalls.repair(original: p, raw: raw, meshURL: dir.appending(path: "Room.obj")) {
                poses.admittedPose(id: $0.id, timestamp: $0.timestamp, cameraToWorld: $0.cameraToWorld)
            }
            print("\(dir.deletingLastPathComponent().lastPathComponent) excluded \(poses.segments.filter { $0.state == .quarantined }.reduce(0) { $0 + $1.lastFrameID - $1.firstFrameID + 1 }) frames")
            print("\(dir.deletingLastPathComponent().lastPathComponent) corrected \(result.correctedWallIDs.joined(separator: ",")); rescan \(result.rescanWallIDs.joined(separator: ",")); sampled admitted/excluded \(result.coverage.admittedDepthFrames)/\(result.coverage.excludedDepthFrames)")
            for item in result.decisions {
                let metric = item.beforeRMSMeters.map { String(format: " %.3f", $0) } ?? ""
                let after = item.afterRMSMeters.map { String(format: " → %.3f m", $0) } ?? ""
                let disagreement = item.repeatDisagreementMeters.map { String(format: " gap %.3f m", $0) } ?? ""
                let excluded = item.excludedDisagreementMeters.map { String(format: " %d tentative patches %.3f m",item.excludedConflictCells,$0) } ?? ""
                print("\(dir.deletingLastPathComponent().lastPathComponent) \(item.wallID) \(item.reason.rawValue) \(item.independentCells) patches \(item.conflictingCells) conflicts\(metric)\(after)\(disagreement)\(excluded) rescan \(item.needsRescan)")
            }
        }
    }
}
