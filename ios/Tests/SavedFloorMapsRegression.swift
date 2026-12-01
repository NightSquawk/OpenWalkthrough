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
    }

    static func unwrap<T>(_ item: T?) throws -> T {
        guard let item else { throw CocoaError(.fileReadCorruptFile) }
        return item
    }
}
