import Foundation
import PDFKit

@main enum SavedFloorMapsRegression {
    @MainActor static func main() async throws {
        let outline = [CGPoint.zero, CGPoint(x: 6, y: 0), CGPoint(x: 6, y: 4), CGPoint(x: 0, y: 4)]
        let floors = [0.0, 2.8].map { FloorPlan.FloorPolygon(outline: outline, elevation: $0) }
        let walls = floors.map { floor in
            FloorPlan.Feature(outline: Array(outline.prefix(2)), label: "Wall", kind: .wall,
                              bottomY: floor.elevation, topY: floor.elevation + 2.45, identifier: UUID())
        }
        let stair = FloorPlan.Feature(outline: [CGPoint.zero, CGPoint(x: 4, y: 0), CGPoint(x: 4, y: 1), CGPoint(x: 0, y: 1)],
                                      label: "Stairs", kind: .object, bottomY: 0.1, topY: 2.75, identifier: UUID())
        let plan = FloorPlan(features: walls + [stair], floorPolygons: floors)
        let scan = SavedScan(id: UUID(), date: .now, triangles: 0, floorPlan: plan, issue: nil)
        let files = FileManager.default
        try files.createDirectory(at: scan.directory, withIntermediateDirectories: true)
        defer {
            try? files.removeItem(at: scan.directory)
            try? files.removeItem(at: URL.cachesDirectory.appending(path: "StoreyPlans-v1").appending(path: scan.id.uuidString))
        }
        let capture = StairCaptureDocument(plan: plan, path: StairCameraPath())
        try capture.save(in: scan.directory)
        let sidecar = scan.directory.appending(path: StairCaptureDocument.filename)
        let bytes = try Data(contentsOf: sidecar)
        let maps = try await SavedFloorMaps.load(for: scan)
        let drawing = try unwrap(maps.drawing(for: scan, edits: nil))
        precondition(maps.issue == nil && drawing.pages.map(\.title) == ["Level 1", "Level 2"])
        let first = try unwrap(drawing.pdf(for: scan, furnished: false))
        let same = try drawing.pdf(for: scan, furnished: false), furnished = try drawing.pdf(for: scan, furnished: true)
        precondition(same == first && furnished != first)
        let text = try unwrap(PDFDocument(url: first)?.string)
        precondition(text.contains("Level 1") && text.contains("Level 2") && text.contains("Stairs up") && text.contains("Stairs down"))
        let edits = try PlanEditStore.save(original: plan, directory: scan.directory, expectedToken: "original",
                                           changes: [walls[1].identifier!.uuidString: PlanFeatureEdit(isHidden: true)])
        let edited = try unwrap(maps.drawing(for: scan, edits: edits))
        precondition(!edited.pages[1].plan.referenceIDs.contains("W2") && drawing.pages[1].plan.referenceIDs.contains("W2"))
        let changed = try edited.pdf(for: scan, furnished: false)
        let after = try Data(contentsOf: sidecar)
        precondition(changed != first && after == bytes)

        var recovered = scan
        recovered.floorPlan = nil
        precondition(SavedFloorMaps.hasStoredPlan(for: recovered))
        let fromCheckpoint = try await SavedFloorMaps.load(for: recovered)
        let fromDisk = try unwrap(fromCheckpoint.drawing(for: recovered, edits: nil))
        precondition(fromDisk.pages.count == 2)
        let recoveredPDF = try fromDisk.pdf(for: recovered, furnished: false)
        precondition(recoveredPDF == first)

        try Data("truncated".utf8).write(to: sidecar)
        let fallback = try await SavedFloorMaps.load(for: scan)
        precondition(fallback.issue != nil && fallback.drawing(for: scan, edits: nil)?.pages.count == 2)
        try files.removeItem(at: sidecar)
        var older = scan
        older.floorPlan = FloorPlan(features: [walls[0]], floorPolygons: [floors[0]])
        let legacy = try await SavedFloorMaps.load(for: older)
        let single = try unwrap(legacy.drawing(for: older, edits: nil))
        let pdf = try single.pdf(for: older, furnished: false), originalPDF = try older.preparePDF(showFurniture: false)
        precondition(legacy.issue == nil && single.pages.isEmpty && pdf != nil && pdf == originalPDF)
        print("PASS saved and recovered level selection, original/edited/furnished exports, searchable stair directions, immutable capture, corrupt-sidecar and single-floor compatibility")
        try await alignedStairs(wall: walls[0], stair: stair, floor: floors[0])
    }

    @MainActor private static func alignedStairs(wall: FloorPlan.Feature, stair: FloorPlan.Feature, floor: FloorPlan.FloorPolygon) async throws {
        let original = FloorPlan(features: [wall, stair], floorPolygons: [floor])
        let scan = SavedScan(id: UUID(), date: .now, triangles: 0, floorPlan: original, issue: nil)
        let files = FileManager.default
        try files.createDirectory(at: scan.directory, withIntermediateDirectories: true)
        defer {
            try? files.removeItem(at: scan.directory)
            try? files.removeItem(at: URL.cachesDirectory.appending(path: "StoreyPlans-v1").appending(path: scan.id.uuidString))
        }
        var path = StairCameraPath()
        for index in 0..<40 {
            let time = Double(index) * 0.4
            let progress = min(1, max(0, (time - 3.2) / 8))
            path.append(.init(time: time, x: 4 * progress + max(0, time - 11.2) * 0.3, y: 1.5 + 2.8 * progress, z: 0.5))
        }
        try StairCaptureDocument(plan: original, path: path).save(in: scan.directory)
        let outline = floor.outline.map { CGPoint(x: $0.x > 0 ? $0.x + 0.2 : $0.x, y: $0.y) }
        let adjusted = FloorPlan(features: original.features, floorPolygons: [.init(outline: outline, elevation: floor.elevation)])
        func publish(excluded: Int, corrected: Int) throws {
            let id = UUID(), folder = RegistrationLocation.generation(id, in: scan.directory)
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            let alignment = SavedAlignmentPlan(version: 1, scanID: scan.id, originalFingerprint: try SavedAlignmentPlan.fingerprint(original),
                                              plan: adjusted, correctedWalls: ["W1"], uncertainWalls: [], confirmedJumps: 0,
                                              correctedFrames: corrected, excludedFrames: excluded, conflictingReturns: 0, reviewedFrameCount: 40)
            try JSONEncoder().encode(alignment).write(to: folder.appending(path: "FloorAlignment.json"))
            try files.createDirectory(at: scan.rawURL, withIntermediateDirectories: true)
            try RegistrationLocation.publish(id, in: scan.directory, sourceIdentity: RegistrationRepair.source(scan.rawURL).identity)
        }
        try publish(excluded: 0, corrected: 0)
        let stable = try await SavedFloorMaps.load(for: scan)
        let selectionRegistration = try unwrap(stable.registrationSnapshot)
        try selectionRegistration.requireCurrent()
        let known = try unwrap(stable.drawing(for: scan, edits: nil))
        precondition(known.pages[0].plan.floorPolygons.map(\.outline) == [outline])
        precondition(known.evidence?.levels.map(\.status) == [.measured, .traversed])
        let knownPDF = try unwrap(known.pdf(for: scan, furnished: false))
        let edits = try PlanEditStore.save(original: original, directory: scan.directory, expectedToken: "original",
                                          changes: [wall.identifier!.uuidString: PlanFeatureEdit(isHidden: true)])
        for (excluded, corrected) in [(8, 0), (0, 8)] {
            try publish(excluded: excluded, corrected: corrected)
            precondition((try? selectionRegistration.requireCurrent()) == nil, "An open stair selection must reject a replaced registration")
            let maps = try await SavedFloorMaps.load(for: scan)
            try unwrap(maps.registrationSnapshot).requireCurrent()
            let aligned = try unwrap(maps.drawing(for: scan, edits: nil))
            precondition(aligned.pages[0].plan.floorPolygons.map(\.outline) == [outline])
            precondition(aligned.evidence?.levels.map(\.status) == [.measured, .suggested] && aligned.evidence?.links.first?.isConfirmed == false)
            let alignedPDF = try unwrap(aligned.pdf(for: scan, furnished: false))
            precondition(alignedPDF != knownPDF && PDFDocument(url: alignedPDF)?.string?.contains("Possible level") == true)
            let captured = try unwrap(maps.drawing(for: scan, edits: edits, captured: true))
            precondition(captured.pages[0].plan.floorPolygons.map(\.outline) == [floor.outline] && captured.evidence?.levels.last?.status == .traversed)
            let manual = try unwrap(maps.drawing(for: scan, edits: edits))
            precondition(manual.pages[0].plan.floorPolygons.map(\.outline) == [floor.outline] && !manual.plan.referenceIDs.contains("W1"))
            precondition(manual.evidence?.levels.last?.status == .suggested && manual.evidence?.links.first?.isConfirmed == false)
        }
        print("PASS adjusted floor polygons, unchanged trajectory, quarantined and corrected stair evidence, original/manual selection and aligned PDF cache")
    }

    static func unwrap<T>(_ item: T?) throws -> T {
        guard let item else { throw CocoaError(.fileReadCorruptFile) }
        return item
    }
}
