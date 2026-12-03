import CoreGraphics
import Foundation
import simd

@main
struct PlanCeilingMeasurementsRegression {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let raw = root.appending(path: "raw")
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let floor = FloorPlan.FloorPolygon(outline: [
            CGPoint(x: -2, y: -2), CGPoint(x: -2, y: 2), CGPoint(x: 2, y: 2), CGPoint(x: 2, y: -2)
        ], elevation: 0)
        let wall = FloorPlan.Feature(outline: Array(floor.outline.prefix(2)), label: "Wall", kind: .wall,
                                     bottomY: 0, topY: 2.4, wallTopIsLevel: true)
        let plan = FloorPlan(features: [wall], floorPolygons: [floor])
        let point = CGPoint(x: 0.15, y: -0.15)
        func read(_ at: CGPoint = point, _ selected: FloorPlan.FloorPolygon = floor,
                  _ measured: FloorPlan = plan) throws -> PlanCeilingMeasurements.Reading? {
            try PlanCeilingMeasurements.clearance(at: at, floor: selected, plan: measured, raw: raw)
        }
        func check(_ ok: Bool, _ message: String) { precondition(ok, message) }
        check(try read() == nil, "Wall geometry alone must not yield a measured ceiling")
        try frame(0, x: -0.35, overhead: false, raw: raw)
        try frame(1, x: 0.35, overhead: false, raw: raw)
        try frame(2, x: -0.35, overhead: true, raw: raw)
        check(try read() == nil, "One overhead view")
        try frame(3, x: -0.35, overhead: true, raw: raw)
        check(try read() == nil, "Repeated stationary viewpoint")
        try frame(3, x: 0.35, overhead: true, raw: raw)
        let result = try read()
        check(result?.supportingViews == 2 && result?.isClassifiedCeiling == false
                && abs((result?.heightMeters ?? 0) - (2.62 + 0.3 * point.x)) < 0.003, "Local sloped overhead height")
        var classified = ClassifiedCeilingSurfaces.Writer(scanID: UUID(uuidString: root.lastPathComponent)!)
        func vertex(_ x: Float, _ z: Float) -> SIMD3<Float> { .init(x, 2.62 + 0.3 * x, z) }
        classified.add(vertex(-1,-1), vertex(1,-1), vertex(1,1))
        classified.add(vertex(-1,-1), vertex(1,1), vertex(-1,1))
        try classified.save(in: root)
        check(try read()?.isClassifiedCeiling == true, "Measured height corroborated by a classified ceiling")
        let other = try read(CGPoint(x: -0.35, y: 0))
        check(abs((other?.heightMeters ?? 0) - (2.62 - 0.3 * 0.35)) < 0.003, "Slope should change clearance across the floor")
        check(try read(CGPoint(x: 1.99, y: -0.15)) == nil && read(CGPoint(x: 3, y: 0)) == nil, "Floor boundary")

        let upper = FloorPlan.FloorPolygon(outline: floor.outline, elevation: 2.45)
        let stacked = FloorPlan(features: [wall], floorPolygons: [floor, upper])
        check(try read(point, floor, stacked) == nil && read(point, upper, stacked) == nil, "Cross-storey overhead")
        check(try read(point, upper, plan) == nil, "Foreign floor")
        let split = FloorPlan.FloorPolygon(outline: floor.outline, elevation: 0.13)
        check(try read(point, floor, .init(features: [], floorPolygons: [floor,split])) == nil, "Ambiguous overlapping floor")

        try frame(1, x: 0.35, overhead: false, level: 0.14, raw: raw)
        check(try read() == nil, "Second viewpoint misses measured floor")
        try frame(1, x: 0.35, overhead: false, raw: raw)
        try frame(3, x: 0.35, overhead: true, level: 2.88, raw: raw)
        check(try read() == nil, "Conflicting overhead surfaces")
        try frame(3, x: 0.35, overhead: true, confidence: 1, raw: raw)
        check(try read() == nil, "Low confidence")
        try frame(3, x: 0.35, overhead: true, masked: true, raw: raw)
        check(try read() == nil, "Fine-resolution person mask")
        try frame(3, x: 0.35, overhead: true, raw: raw)
        try Data(contentsOf: raw.appending(path: "3.json")).write(to: raw.appending(path: "0003.json"))
        check(try read() == nil, "Ambiguous commit")
        try FileManager.default.removeItem(at: raw.appending(path: "0003.json"))
        try LiveRegistrationBoundary(version: 1, lastTrustedFrameID: 2, firstSuspectFrameID: 3,
                                     previousTimestamp: 3, currentTimestamp: 4).write(in: root)
        check(try read() == nil, "Quarantined camera")
        try LiveRegistrationBoundary(version: 1, lastTrustedFrameID: 3, firstSuspectFrameID: 4,
                                     previousTimestamp: 4, currentTimestamp: 5).write(in: root)
        check(try read()?.isClassifiedCeiling == false, "Unregistered final face classifications cannot cross a live boundary")
        try FileManager.default.removeItem(at: root.appending(path: LiveRegistrationBoundary.filename))
        try Data("invalid".utf8).write(to: root.appending(path: "Registration-current.json"))
        do { _ = try read(); preconditionFailure("Invalid published registration") } catch {}
        try FileManager.default.removeItem(at: root.appending(path: "Registration-current.json"))
        // Move the recorded cameras upward. Only applying the registered absolute poses
        // restores both the independently measured floor and the corresponding overhead.
        var correction = RegistrationRepair.identity
        correction[13] = -0.4
        for id in 0...3 {
            let url = raw.appending(path: "\(id).json")
            var record = try JSONDecoder().decode(RGBDKeyframe.self, from: Data(contentsOf: url))
            record.cameraToWorld[13] += 0.4
            try JSONEncoder().encode(record).write(to: url)
        }
        check(try read() == nil, "Capturing pose disagrees with the selected floor")
        let identity = try RegistrationRepair.source(raw).identity
        let registration = RegistrationRepair.Report(version: 1, sourceIdentity: identity, events: [], segments: [
            .init(firstFrameID: 0, lastFrameID: 3, firstTimestamp: 1, lastTimestamp: 4, state: .corrected,
                  worldCorrection: correction)
        ], revisits: [])
        let id = UUID(), generation = RegistrationLocation.generation(id, in: root)
        try FileManager.default.createDirectory(at: generation, withIntermediateDirectories: false)
        try JSONEncoder().encode(registration).write(to: generation.appending(path: "RegistrationRepair.json"))
        try RegistrationLocation.publish(id, in: root, sourceIdentity: identity)
        let corrected = try read()
        check(corrected?.isClassifiedCeiling == false && abs((corrected?.heightMeters ?? 0) - (2.62 + 0.3 * point.x)) < 0.003,
              "Corrected pose recovers a measurement while the unregistered final mesh cannot classify it")
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try read()
        }
        do { _ = try await cancelled.value; preconditionFailure("Cancelled measurement") } catch is CancellationError {}
        print("PASS measured floor and sloped overhead, independent viewpoints, storeys, conflicting surfaces, masks, registration and cancellation")
        for arg in CommandLine.arguments.dropFirst() { try replay(URL(fileURLWithPath: arg, isDirectory: true)) }
    }

    static func frame(_ id: Int, x: Float, overhead: Bool, level: Float? = nil, confidence: UInt8 = 2,
                      masked: Bool = false, raw: URL) throws {
        let w = 96, h = 72, sign: Float = overhead ? 1 : -1
        let pose: [Float] = [1,0,0,0, 0,0,sign,0, 0,-sign,0,0, x,1.2,0,1]
        let record = RGBDKeyframe(id: id, timestamp: Double(id + 1), imageWidth: w, imageHeight: h,
                                  depthWidth: w, depthHeight: h, fx: 56, fy: 56, cx: 47.5, cy: 35.5,
                                  cameraToWorld: pose, imageFile: "unused.jpg", depthFile: "\(id).depth",
                                  confidenceFile: "\(id).confidence", peopleMaskFile: masked ? "mask" : nil,
                                  peopleMaskWidth: masked ? w * 2 : nil, peopleMaskHeight: masked ? h * 2 : nil)
        let camera = try RoomPhotoCompiler.Camera(record), slope: Float = overhead ? 0.3 : 0
        var bytes = Data()
        for row in 0..<h {
            for col in 0..<w {
                let dir = camera.unproject(u: (Float(col) + 0.5)/Float(w), v: (Float(row) + 0.5)/Float(h), depth: 1) - camera.origin
                let y = level ?? (overhead ? 2.62 : 0)
                let depth = (y + slope * x - camera.origin.y) / (dir.y - slope * dir.x)
                let mm = UInt16((depth * 1000).rounded())
                bytes.append(UInt8(mm & 255)); bytes.append(UInt8(mm >> 8))
            }
        }
        try bytes.write(to: raw.appending(path: record.depthFile))
        try Data(repeating: confidence, count: w*h).write(to: raw.appending(path: "\(id).confidence"))
        if masked {
            var mask = Data(repeating: 0, count: w*h*4)
            for row in 0..<h { for col in 0..<w { mask[2 * row * w * 2 + 2 * col] = 255 } }
            try mask.write(to: raw.appending(path: "mask"))
        }
        try JSONEncoder().encode(record).write(to: raw.appending(path: "\(id).json"))
    }

    /// Read a few local points on an archived plan. Print coverage counts only.
    static func replay(_ part: URL) throws {
        struct Saved: Decodable { let floorPlan: FloorPlan? }
        struct Aligned: Decodable { let plan: FloorPlan? }
        let plan: FloorPlan?
        if let generation = try RegistrationLocation.current(in: part) {
            plan = try JSONDecoder().decode(Aligned.self, from: Data(contentsOf: generation.appending(path: "FloorAlignment.json"))).plan
        } else {
            plan = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: part.appending(path: "Scan.json"))).floorPlan
        }
        guard let plan else { print("Replay has no admitted floor plan"); return }
        var attempts = 0, confirmed = 0
        for floor in plan.floorPolygons.prefix(3) where !floor.outline.isEmpty {
            let center = CGPoint(x: floor.outline.map(\.x).reduce(0, +)/CGFloat(floor.outline.count),
                                 y: floor.outline.map(\.y).reduce(0, +)/CGFloat(floor.outline.count))
            for corner in floor.outline.prefix(3) {
                let p = CGPoint(x: 0.75 * center.x + 0.25 * corner.x, y: 0.75 * center.y + 0.25 * corner.y)
                attempts += 1
                if let reading = try PlanCeilingMeasurements.clearance(at: p, floor: floor, plan: plan, raw: part.appending(path: "raw")) {
                    confirmed += 1
                    print(String(format: "  Probe %d: %.2f m, %d overhead views, classified ceiling: %@",
                                 attempts, reading.heightMeters, reading.supportingViews, reading.isClassifiedCeiling.description))
                }
            }
        }
        print("Archived scan: \(confirmed) supported clearances across \(attempts) probe points")
    }
}
