import CryptoKit
import Foundation

struct SavedFloorMaps: Sendable {
    var walls: SavedWallReview = .checking
    var snapshot: StairScanSnapshot?
    var issue: String?

    static func hasStoredPlan(for scan: SavedScan) -> Bool {
        scan.floorPlan != nil || FileManager.default.fileExists(atPath: scan.roomDataURL.path)
            || FileManager.default.fileExists(atPath: scan.directory.appending(path: StairCaptureDocument.filename).path)
    }

    static func load(for scan: SavedScan) async throws -> Self {
        async let walls = SavedWallReview.load(for: scan)
        let directory = scan.directory, original = scan.floorPlan
        let work = Task.detached(priority: .utility) {
            try StairScanSnapshot.load(in: directory, fallbackPlan: original)
        }
        var result = Self()
        do {
            result.snapshot = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        } catch {
            try Task.checkCancellation()
            result.snapshot = original.map { StairScanSnapshot(document: StairCaptureDocument(plan: $0, path: StairCameraPath())) }
            result.issue = "Couldn’t load stair capture history. Only geometry in the saved plan is available."
        }
        result.walls = try await walls
        try Task.checkCancellation()
        return result
    }

    func drawing(for scan: SavedScan, edits: PlanEditSnapshot?) -> SavedPlanDrawing? {
        if case .checking = walls { return nil }
        guard let original = scan.floorPlan ?? snapshot?.plan, !original.features.isEmpty || !original.floorPolygons.isEmpty else { return nil }
        let revision = edits.flatMap { $0.hasEdits ? $0 : nil }
        let plan: FloorPlan
        if let revision {
            plan = snapshot?.applying(plan: revision.effectivePlan, replacing: original) ?? revision.effectivePlan
        } else { plan = snapshot?.plan ?? original }
        let pages = snapshot.map { StoreyPlanPage.pages(plan: plan, map: $0.evidence) } ?? []
        return SavedPlanDrawing(plan: plan, pages: pages, evidence: snapshot?.evidence,
                                flags: walls.flags(in: plan, original: original), revision: revision?.changeToken)
    }
}

struct SavedPlanDrawing {
    let plan: FloorPlan
    let pages: [StoreyPlanPage]
    let evidence: StairEvidence.Map?
    let flags: [String: WallRescanReason]
    let revision: String?

    @MainActor func pdf(for scan: SavedScan, furnished: Bool) throws -> URL? {
        let wallIDs = Set(flags.keys)
        if pages.isEmpty, scan.floorPlan != nil {
            if let revision { return try scan.editedPDF(plan: plan, revision: revision, showFurniture: furnished, rescanWallIDs: wallIDs) }
            return try scan.preparePDF(showFurniture: furnished, rescanWallIDs: wallIDs)
        }
        struct CacheKey: Encodable {
            let plan: FloorPlan, evidence: StairEvidence.Map?, revision: String?, flagged: [String], furnished: Bool
            let featureLabels: [String]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let renderedPlan = FloorPlan(features: plan.features, floorPolygons: plan.floorPolygons, referenceIDs: plan.referenceIDs)
        let key = CacheKey(plan: renderedPlan, evidence: evidence, revision: revision, flagged: wallIDs.sorted(),
                           furnished: furnished, featureLabels: plan.features.map(\.displayLabel))
        let fingerprint = SHA256.hash(data: try encoder.encode(key)).map { String(format: "%02x", $0) }.joined()
        let folder = URL.cachesDirectory.appending(path: "StoreyPlans-v1").appending(path: scan.id.uuidString).appending(path: fingerprint)
        let file = folder.appending(path: revision == nil ? "Floor-plans.pdf" : "Edited-floor-plans.pdf")
        let files = FileManager.default
        if files.fileExists(atPath: file.path) { return file }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appending(path: ".\(UUID().uuidString).pdf")
        defer { try? files.removeItem(at: temporary) }
        if pages.isEmpty {
            try writeFloorPDF(plan, to: temporary, showFurniture: furnished, edited: revision != nil, rescanWallIDs: wallIDs)
        } else { try writeStoreyPDF(pages, to: temporary, showFurniture: furnished, edited: revision != nil, rescanWallIDs: wallIDs) }
        try files.moveItem(at: temporary, to: file)
        return file
    }
}
