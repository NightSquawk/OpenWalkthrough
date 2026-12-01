import Foundation

@main enum StairCaptureRegression {
    static func main() throws {
        let files = FileManager.default
        let library = files.temporaryDirectory.appending(path: UUID().uuidString)
        let segment = library.appending(path: UUID().uuidString)
        let raw = segment.appending(path: "raw")
        try files.createDirectory(at: raw, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: library) }
        let lowerID = UUID(), upperID = UUID(), stairID = UUID()
        let near = FloorPlan.FloorPolygon(outline: rectangle(-5, -3, 6, 3), elevation: 0)
        let above = FloorPlan.FloorPolygon(outline: rectangle(3, -2, 9, 4), elevation: 2.8)
        let stair = FloorPlan.Feature(outline: rectangle(0, -0.5, 4.8, 0.5), label: "Stairs", kind: .object, bottomY: 0.12, topY: 2.66, identifier: stairID)
        func wall(_ y: Double) -> FloorPlan.Feature {
            .init(outline: [CGPoint.zero, CGPoint(x: 2, y: 0)], label: "Wall", kind: .wall, bottomY: y, topY: y + 2.5, identifier: UUID())
        }
        let downstairs = wall(0), deletedUpstairs = wall(2.8), upstairs = wall(2.8), table = FloorPlan.Feature(
            outline: rectangle(3, 0, 4, 1), label: "Table", kind: .object, bottomY: 2.8, topY: 3.6, identifier: UUID())
        let ground = FloorPlan(features: [downstairs, stair], floorPolygons: [near])
        let top = FloorPlan(features: [table, upstairs], floorPolygons: [above], referenceIDs: ["F9", "W11"])
        var capture = StairScanCapture()
        let path = (0..<40).map { i -> StairEvidence.Pose in
            let t = Double(i) * 0.4, p = min(1, max(0, (t - 3.2) / 8.0))
            return .init(time: t, x: 4.8*p + max(0, t-11.2)*0.3, y: 1.5 + p*2.8, z: 0)
        }
        for p in path { capture.append(p) }
        for _ in 0..<3 {
            capture.observe(plan: ground, floors: [(lowerID, near)])
            capture.observe(plan: FloorPlan(features: [deletedUpstairs]), floors: [])
        }
        precondition(capture.hasLevelEvidence)
        let walked = capture.document(base: ground)
        precondition(StairScanSnapshot(document: walked).evidence.levels.map(\.status) == [.measured, .traversed])
        capture.observe(plan: top, floors: [(upperID, above)])
        try replacementFloor()
        let final = capture.document(base: top)
        let survivingGroundWall = wall(0)
        let mixed = capture.document(base: FloorPlan(features: [upstairs, survivingGroundWall], floorPolygons: [near, above]))
        precondition(mixed.plan.features.contains { $0.identifier == downstairs.identifier })
        var refinement = StairScanCapture()
        let initial = FloorPlan(features: [downstairs, survivingGroundWall, stair], floorPolygons: [near])
        let corrected = FloorPlan(features: [survivingGroundWall, stair], floorPolygons: [near])
        for i in 0..<18 {
            refinement.append(.init(time: Double(i)*0.4, x: 1, y: 1.5, z: 0))
            refinement.observe(plan: i < 3 ? initial : corrected, floors: [(lowerID, near)])
        }
        refinement.append(.init(time: 25, x: 4, y: 4.3, z: 0))
        refinement.observe(plan: top, floors: [(upperID, above)])
        let earlier = refinement.document(base: top).plan
        precondition(!earlier.features.contains { $0.identifier == downstairs.identifier })
        precondition(earlier.features.contains { $0.identifier == survivingGroundWall.identifier })
        try final.save(in: segment)
        let reloaded = try StairScanSnapshot.load(in: segment, fallbackPlan: top)
        precondition(reloaded.evidence.levels.map(\.status) == [.measured, .measured] && reloaded.evidence.links[0].isConfirmed)
        let indices = Dictionary(uniqueKeysWithValues: reloaded.plan.features.enumerated().map { ($1.identifier!, $0) })
        precondition(Set(indices.keys) == Set([table.identifier!, upstairs.identifier!, downstairs.identifier!, stairID]))
        precondition(reloaded.plan.referenceIDs[indices[downstairs.identifier!]!] == "W12")
        precondition(reloaded.plan.referenceIDs[indices[stairID]!] == "F10")
        let edited = FloorPlan(features: [table], floorPolygons: [above], referenceIDs: ["F9"])
        let merged = reloaded.applying(plan: edited, replacing: top)
        precondition(!merged.features.contains { $0.identifier == upstairs.identifier })
        precondition(Set(merged.referenceIDs.compactMap { $0 }) == ["F9", "F10", "W12"])
        let withoutStair = FloorPlan(features: [downstairs, upstairs], floorPolygons: final.plan.floorPolygons, referenceIDs: ["W12", "W11"])
        let hidden = reloaded.applying(plan: withoutStair, replacing: final.plan)
        precondition(!hidden.features.contains { $0.identifier == stairID })
        let recovered = SavedScan.load(from: library)
        precondition(recovered.count == 1 && recovered[0].floorPlan?.features.count == 4 && recovered[0].recordedFrames == 0)
        let checkpointURL = segment.appending(path: StairCaptureDocument.filename)
        try Data("{}".utf8).write(to: checkpointURL)
        do { _ = try StairScanSnapshot.load(in: segment, fallbackPlan: top); preconditionFailure("corrupt checkpoint accepted") }
        catch { /* Local UI can show the original measured plan and a loading issue. */ }
        try files.removeItem(at: checkpointURL)
        try Data().write(to: segment.appending(path: ".discard"))
        try final.save(in: segment)
        precondition(!files.fileExists(atPath: checkpointURL.path) && SavedScan.load(from: library).isEmpty)
        try files.removeItem(at: segment.appending(path: ".discard"))

        // Read archived timestamp/transform metadata from ascending numeric IDs across filename widths.
        for (i, p) in path.enumerated() {
            let matrix = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, p.x, p.y, p.z, 1]
            let data = try JSONSerialization.data(withJSONObject: ["id": i, "timestamp": p.time, "cameraToWorld": matrix])
            try data.write(to: raw.appending(path: "\(i).json"))
        }
        try Data("invalid".utf8).write(to: raw.appending(path: "not-a-frame.json"))
        let legacy = try StairScanSnapshot.load(in: segment, fallbackPlan: ground)
        precondition(legacy.evidence.levels.map(\.status) == [.measured, .traversed])
        try files.removeItem(at: raw.appending(path: "19.json"))
        let missing = try StairScanSnapshot.load(in: segment, fallbackPlan: ground)
        precondition(!missing.evidence.links[0].isConfirmed)
        var interrupted = StairScanCapture()
        for (index, p) in path.enumerated() {
            if index == 19 { interrupted.interrupt() }
            interrupted.append(p)
        }
        let interruptedDoc = interrupted.document(base: ground)
        try interruptedDoc.save(in: segment)
        let afterLoss = try StairScanSnapshot.load(in: segment, fallbackPlan: ground)
        precondition(afterLoss.evidence.levels.map(\.status) == [.measured, .suggested])
        precondition(interruptedDoc.path.samples == path && interruptedDoc.path.breaks == [19])
        let boundary = LiveRegistrationBoundary(version: 1, lastTrustedFrameID: 12, firstSuspectFrameID: 13,
                                                previousTimestamp: 4.8, currentTimestamp: 5.2)
        var provisional = boundary
        provisional.pendingVerification = true
        try provisional.write(in: segment)
        let reopened = try StairCaptureDocument.read(in: segment)
        precondition(reopened == nil)
        try boundary.write(in: segment)
        // The untagged stair checkpoint contains later walls; the raw path continues after the cut.
        let guarded = try StairScanSnapshot.load(in: segment, fallbackPlan: ground)
        precondition(guarded.evidence.levels.map(\.status) == [.measured, .suggested])
        let stale = try StairCaptureDocument.read(in: segment)
        precondition(stale == nil)
        try interrupted.document(base: ground, lastTrustedFrameID: 12).save(in: segment)
        let badPath = try StairCaptureDocument.read(in: segment)
        precondition(badPath == nil)
        var safePrefix = StairScanCapture()
        for sample in path where sample.time <= boundary.previousTimestamp { safePrefix.append(sample) }
        try safePrefix.document(base: ground, lastTrustedFrameID: 12).save(in: segment)
        let safeDocument = try StairCaptureDocument.read(in: segment)
        precondition(safeDocument?.lastTrustedFrameID == 12 && safeDocument?.path.samples.isEmpty == false)
        let next = StairScanCapture()
        precondition(!next.hasLevelEvidence && next.path.samples.isEmpty)
        print("PASS stair capture persistence, missing-storey geometry, stable references, edits, interrupted package recovery, legacy transforms and tracking breaks")
    }

    private static func replacementFloor() throws {
        var capture = StairScanCapture()
        let oldID = UUID(), newID = UUID(), neighborID = UUID(), upperID = UUID()
        let old = FloorPlan.FloorPolygon(outline: rectangle(0, 0, 4, 3), elevation: 0)
        let shifted = FloorPlan.FloorPolygon(outline: [.init(x: 4.2,y: 3), .init(x: 4.2,y: 0), .init(x: 2,y: 0),
                                                       .init(x: 0.2,y: 0), .init(x: 0.2,y: 3)], elevation: 0.03)
        let adjacent = FloorPlan.FloorPolygon(outline: rectangle(3.6, 1, 7, 4), elevation: -0.03)
        let stacked = FloorPlan.FloorPolygon(outline: old.outline, elevation: 2.8)
        for _ in 0..<2 { capture.observe(plan: FloorPlan(features: []), floors: [(oldID, old), (neighborID, adjacent), (upperID, stacked)]) }
        let final = FloorPlan(features: [], floorPolygons: [shifted])
        for _ in 0..<2 { capture.observe(plan: final, floors: [(newID, shifted)]) }
        for base in [final, FloorPlan(features: [])] {
            let floors = capture.document(base: base).plan.floorPolygons
            precondition(floors.count == 3 && floors.contains { $0.outline == shifted.outline } && floors.contains { $0.outline == adjacent.outline })
            precondition(floors.filter { $0.outline == old.outline }.map(\.elevation) == [2.8])
        }
    }

    private static func rectangle(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> [CGPoint] {
        [.init(x: a, y: b), .init(x: c, y: b), .init(x: c, y: d), .init(x: a, y: d)]
    }
}
