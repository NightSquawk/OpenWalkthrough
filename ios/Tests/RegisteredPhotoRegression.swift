import Foundation
import UIKit

@main
struct RegisteredPhotoRegression {
    @MainActor static func main() async throws {
        let wall = FloorPlan.Feature(outline: [CGPoint(x: -1, y: -1), CGPoint(x: 1, y: -1)],
                                     label: "Wall", kind: .wall, bottomY: -1, topY: 1)
        let door = FloorPlan.Feature(outline: wall.outline, label: "Door", kind: .door, bottomY: -1, topY: 1)
        let outline = [CGPoint(x: -2, y: -2), CGPoint(x: 2, y: -2), CGPoint(x: 2, y: 1), CGPoint(x: -2, y: 1)]
        let plan = FloorPlan(features: [wall, door], floorPolygons: [.init(outline: outline, elevation: -1)], referenceIDs: ["W1", "D1"])
        let captured = FloorPlan(features: [wall, door, wall], floorPolygons: plan.floorPolygons, referenceIDs: ["W1", "D1", "W2"])
        let scan = SavedScan(id: UUID(), date: Date(), triangles: 0, floorPlan: captured, issue: nil, recordedFrames: 2)
        let directory = scan.directory, raw = scan.rawURL
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let originalFiles = try writeFrames(raw)
        let wallPlan = FloorPlan(features: [wall], referenceIDs: ["W1"])
        let region = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let target = SIMD3<Float>(0, 0, -1)
        let archive = #"{"sections":[{"center":[0,0,0],"story":0,"label":"kitchen"}],"story":0}"#
        try Data(archive.utf8).write(to: directory.appendingPathComponent("CapturedRoom.json"))

        let before = try SurfacePhotoAngles.find(in: raw, world: target)
        precondition(before.map(\.file.lastPathComponent) == ["2.json"])
        let oldTour = try PropertyTour(raw: raw, plan: plan)
        precondition(oldTour.viewpoints.map(\.x) == [-4, 0])
        precondition(PhotoSpatialEvidence.locatedFixture(frameID: 1, raw: raw, region: region, plan: plan) == nil)
        let identity = RegistrationRepair.identity
        let correction: [Float] = [0,0,1,0, 0,1,0,0, -1,0,0,0, 0,0,4,1]
        let report = RegistrationRepair.Report(version: 1, sourceIdentity: try RegistrationRepair.source(raw).identity,
            events: [], segments: [
                .init(firstFrameID: 1, lastFrameID: 1, firstTimestamp: 1, lastTimestamp: 1, state: .corrected, worldCorrection: correction),
                .init(firstFrameID: 2, lastFrameID: 2, firstTimestamp: 2, lastTimestamp: 2, state: .quarantined, worldCorrection: identity)
            ], revisits: [])
        let id = UUID(), generation = RegistrationLocation.generation(id, in: directory)
        try FileManager.default.createDirectory(at: generation, withIntermediateDirectories: false)
        try report.save(to: generation.appendingPathComponent("RegistrationRepair.json"))
        let alignment = SavedAlignmentPlan(version: 1, scanID: scan.id, originalFingerprint: try SavedAlignmentPlan.fingerprint(captured),
            plan: plan, correctedWalls: [], uncertainWalls: ["W2"], confirmedJumps: 0, correctedFrames: 1,
            excludedFrames: 1, conflictingReturns: 0)
        try JSONEncoder().encode(alignment).write(to: generation.appendingPathComponent("FloorAlignment.json"))
        try RegistrationLocation.publish(id, in: directory, sourceIdentity: report.sourceIdentity)

        let stops = try RoomCameraStop.load(raw: raw)
        precondition(stops.map(\.eye) == [.zero] && stops[0].forward == SIMD3(0, 0, -1))
        let angles = try SurfacePhotoAngles.find(in: raw, world: target)
        precondition(angles.map(\.file.lastPathComponent) == ["1.json"] && angles[0].nativePoint == CGPoint(x: 0.5, y: 0.5))
        let tour = try PropertyTour(raw: raw, plan: plan, retaining: [2])
        precondition(tour.viewpoints.map(\.id) == [1] && tour.viewpoints[0].x == 0 && tour.viewpoints[0].z == 0)
        precondition(tour.map.nodes.count == 1 && tour.map.nodes[0].dy == -1)
        let currentTour = try PropertyTour.load(scan: scan, layout: nil, displayedPlan: captured)
        precondition(currentTour.map.outlines == tour.map.outlines, "stale drawing overrode the repaired walls")
        let export = try await PropertyTourExport.makeHTML(for: scan)
        guard let exportRegistration = export.registration else { preconditionFailure("unversioned tour export") }
        try exportRegistration.requireCurrent()
        let conditions = try ConditionPhotoReview.analyze(raw: raw, plan: wallPlan)
        precondition(conditions.selected == 1 && conditions.readable == 1 && conditions.eligible > 0)
        precondition(!conditions.candidates.isEmpty && conditions.candidates.allSatisfy {
            $0.frame.id == 1 && $0.pin.title.hasPrefix("W1") && abs($0.world.x) < 0.5 && abs($0.world.z + 1) < 0.001
        })

        let fixture = PhotoSpatialEvidence.Fixture(label: "Door", reference: "D1")
        precondition(PhotoSpatialEvidence.locatedFixture(frameID: 1, raw: raw, region: region, plan: plan) == fixture)
        precondition(PhotoSpatialEvidence.locatedFixture(frameID: 2, raw: raw, region: region, plan: plan) == nil)
        let selection = try AIPhotoSelection.prepare(for: scan, mode: .coverageTest)
        precondition(selection.plan?.referenceIDs == ["W1", "D1"])
        precondition(selection.recordedCount == 2 && selection.tiles.count == 2)
        let contexts = Dictionary(uniqueKeysWithValues: selection.tiles.map { ($0.frame.id, $0.context) })
        precondition(contexts[1]?.fixtures == [fixture] && contexts[1]?.roomHint == "kitchen")
        precondition(contexts[2]?.fixtures == [] && contexts[2]?.roomHint == nil)

        let hints = PhotoRoomHint(directory: directory, plan: plan), poses = try SavedRegistrationPoses.load(raw: raw)
        let stale = AIReviewSuggestion(id: "original", frameNumber: 2, sourceFile: "2.jpg", region: region, rotatedClockwise: false,
                                      pin: .init(id: "original-0", title: "W1 · Wall"), category: "Mark", observation: "A mark",
                                      area: .init(structure: "West"), roomHint: "kitchen", fixture: fixture,
                                      mappedRoom: AIReviewMappedRoom(finding: .init(label: "kitchen", floorOutline: outline), in: plan))
        let drawer = AIReviewRoomPlan(scan: scan, suggestion: stale)
        precondition(stale.mappedRoom?.resolve(in: plan) != nil && drawer != nil && drawer?.room == nil && drawer?.roomHint == nil)
        let rechecked = try AIReviewCurrentContext.load(for: stale, reviewVersion: 3, directory: directory,
                                                       raw: raw, plan: plan, roomHints: hints, poses: poses)?.applying(to: stale)
        precondition(rechecked?.area?.structure == "West" && rechecked?.frameNumber == 2)
        precondition(rechecked?.pin == nil && rechecked?.roomHint == nil && rechecked?.fixture == nil && rechecked?.mappedRoom == nil)
        let catalog = try RecordedPhotoCatalog(raw: raw)
        precondition(catalog.files.map(\.lastPathComponent) == ["1.json", "2.json"])
        let original = try RecordedPhoto(file: catalog.files[1], maxPixels: 64)
        precondition(original.frame.id == 2)
        try await verifyRebuildDuringReview(selection, directory: directory, report: report, plan: plan, region: region)
        do {
            try exportRegistration.requireCurrent()
            preconditionFailure("a prepared HTML tour can export old coordinates after alignment changed")
        } catch is RegistrationLocation.Snapshot.Changed { }
        for (file, bytes) in originalFiles {
            let unchanged = try Data(contentsOf: file)
            precondition(unchanged == bytes)
        }
        let boundaryScan = directory.appendingPathComponent("interrupted", isDirectory: true)
        let boundaryRaw = boundaryScan.appendingPathComponent("raw", isDirectory: true)
        try FileManager.default.createDirectory(at: boundaryRaw, withIntermediateDirectories: true)
        _ = try writeFrames(boundaryRaw)
        let openReview = try RegistrationLocation.Snapshot(in: boundaryScan)
        try LiveRegistrationBoundary(version: 1, lastTrustedFrameID: 1, firstSuspectFrameID: 2,
                                     previousTimestamp: 1, currentTimestamp: 2).write(in: boundaryScan)
        do {
            try openReview.requireCurrent()
            preconditionFailure("a finding can save a stale pin after a live boundary")
        } catch is RegistrationLocation.Snapshot.Changed { }
        let interruptedStops = try RoomCameraStop.load(raw: boundaryRaw)
        let interruptedAngles = try SurfacePhotoAngles.find(in: boundaryRaw, world: target)
        let interruptedCatalog = try RecordedPhotoCatalog(raw: boundaryRaw)
        precondition(interruptedStops.map(\.eye.x) == [-4] && interruptedAngles.isEmpty && interruptedCatalog.files.count == 2)
        print("PASS registered camera stops, tap projection, tour, condition review, AI hints, saved finding and original photos")
    }

    @MainActor private static func verifyRebuildDuringReview(_ selection: AIPhotoSelection, directory: URL,
        report: RegistrationRepair.Report, plan: FloorPlan, region: CGRect) async throws {
        let store = AIReviewStore(mode: .coverageTest)
        let scanID = UUID()
        let receipt = try await store.submit(scanID: scanID, directory: directory, recordedCount: selection.recordedCount,
            tiles: selection.tiles, model: "local-test", replacingAttempt: nil, plan: plan, registration: selection.registration) { images in
            let next = UUID(), generation = RegistrationLocation.generation(next, in: directory)
            try FileManager.default.createDirectory(at: generation, withIntermediateDirectories: false)
            let quarantined = RegistrationRepair.Report(version: 1, sourceIdentity: report.sourceIdentity, events: [],
                segments: [.init(firstFrameID: 1, lastFrameID: 2, firstTimestamp: 1, lastTimestamp: 2,
                                 state: .quarantined, worldCorrection: RegistrationRepair.identity)], revisits: [])
            try quarantined.save(to: generation.appendingPathComponent("RegistrationRepair.json"))
            try RegistrationLocation.publish(next, in: directory, sourceIdentity: quarantined.sourceIdentity)
            return [.init(tileID: images[0].id, region: region, category: "Mark", observation: "A mark"),
                    .init(tileID: images[0].id, region: region, category: "Mark", observation: "Door mark", fixtureReference: "D1")]
        }
        precondition(receipt.suggestions?.count == 1 && receipt.suggestions?.first?.roomHint == nil &&
                     receipt.suggestions?.first?.fixture == nil && receipt.suggestions?.first?.pin == nil)
        do {
            _ = try await store.submit(scanID: scanID, directory: directory, recordedCount: selection.recordedCount,
                tiles: selection.tiles, model: "local-test", replacingAttempt: receipt.latestAttempt,
                replaceCompleted: true, plan: plan, registration: selection.registration) { _ in
                    preconditionFailure("A stale preview reached the review request")
                }
            preconditionFailure("A stale preview was accepted")
        } catch is AIPhotoSelection.Registration.Changed {}
    }

    @MainActor private static func writeFrames(_ raw: URL) throws -> [URL: Data] {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let jpeg = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format).jpegData(withCompressionQuality: 0.8) {
            UIColor.gray.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            UIColor.darkGray.setFill()
            $0.fill(CGRect(x: 29, y: 29, width: 7, height: 7))
        }
        let depth = Data((0..<512).map { $0.isMultiple(of: 2) ? 232 : 3 } as [UInt8])
        var files = [raw.appendingPathComponent("depth.bin"): depth,
                     raw.appendingPathComponent("confidence.bin"): Data(repeating: 2, count: 256)]
        for id in 1...2 {
            let pose: [Float] = id == 1 ? [0,0,-1,0, 0,1,0,0, 1,0,0,0, -4,0,0,1] : RegistrationRepair.identity
            let frame = RGBDKeyframe(id: id, timestamp: Double(id), imageWidth: 64, imageHeight: 64,
                depthWidth: 16, depthHeight: 16, fx: 64, fy: 64, cx: 31.5, cy: 31.5, cameraToWorld: pose,
                imageFile: "\(id).jpg", depthFile: "depth.bin", confidenceFile: "confidence.bin")
            files[raw.appendingPathComponent("\(id).json")] = try JSONEncoder().encode(frame)
            files[raw.appendingPathComponent(frame.imageFile)] = jpeg
        }
        for (url, data) in files { try data.write(to: url) }
        return files
    }
}
