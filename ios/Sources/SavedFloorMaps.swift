import CryptoKit
import Foundation

private extension SavedAlignmentPlan {
    // The continuously sampled stair path has no RGB-D frame IDs to bind to repaired epochs.
    var retainsStairCameraPath: Bool { correctedFrames == 0 && excludedFrames == 0 && confirmedJumps == 0 }
}

struct SavedFloorMaps: Sendable {
    var walls: SavedWallReview = .checking
    var snapshot: StairScanSnapshot?
    var alignment: SavedAlignmentPlan?
    private(set) var registrationSnapshot: RegistrationLocation.Snapshot?
    private var alignedStairEvidence: StairEvidence.Map?
    var alignmentUnavailable = false
    var issue: String?

    static func hasStoredPlan(for scan: SavedScan) -> Bool {
        scan.floorPlan != nil || FileManager.default.fileExists(atPath: scan.roomDataURL.path)
            || FileManager.default.fileExists(atPath: scan.directory.appending(path: StairCaptureDocument.filename).path)
    }

    static func load(for scan: SavedScan) async throws -> Self {
        async let walls = SavedWallReview.load(for: scan)
        let directory = scan.directory, original = scan.floorPlan
        let work = Task.detached(priority: .utility) {
            let document = try StairScanSnapshot.loadDocument(in: directory, fallbackPlan: original)
            return (StairScanSnapshot(document: document), document.path)
        }
        var result = Self()
        let path: StairCameraPath
        do {
            (result.snapshot, path) = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        } catch {
            try Task.checkCancellation()
            path = StairCameraPath()
            result.snapshot = original.map { StairScanSnapshot(document: StairCaptureDocument(plan: $0, path: path)) }
            result.issue = "Couldn’t load stair capture history. Only geometry in the saved plan is available."
        }
        do {
            (result.alignment, result.alignedStairEvidence, result.registrationSnapshot) = try await Task.detached(priority: .utility) {
                let snapshot = try RegistrationLocation.Snapshot(in: directory)
                let alignment = try SavedAlignmentPlan.read(for: scan)
                let evidence = alignment?.plan.map { plan in
                    StairScanSnapshot.evidence(for: plan, path: alignment?.retainsStairCameraPath == true ? path : StairCameraPath())
                }
                try snapshot.requireCurrent()
                return (alignment, evidence, snapshot)
            }.value
        } catch {
            result.alignmentUnavailable = true
            result.issue = "Alignment results could not be verified. Run the alignment check again or open Original scan."
        }
        result.walls = try await walls
        try Task.checkCancellation()
        return result
    }

    func drawing(for scan: SavedScan, edits: PlanEditSnapshot?, captured: Bool = false) -> SavedPlanDrawing? {
        if case .checking = walls { return nil }
        guard let original = scan.floorPlan ?? snapshot?.plan, !original.features.isEmpty || !original.floorPolygons.isEmpty else { return nil }
        let revision = (captured ? nil : edits).flatMap { $0.hasEdits ? $0 : nil }
        let registration = captured ? nil : alignment
        let plan: FloorPlan
        let evidence: StairEvidence.Map?
        if alignmentUnavailable && !captured && revision == nil { return nil }
        if let revision {
            plan = snapshot?.applying(plan: revision.effectivePlan, replacing: original) ?? revision.effectivePlan
            evidence = alignmentUnavailable || registration?.retainsStairCameraPath == false
                ? StairScanSnapshot.evidence(for: plan, path: StairCameraPath()) : snapshot?.evidence
        } else if let registration {
            guard let adjusted = registration.plan else { return nil }
            plan = adjusted.enrichingStorage(from: scan.roomDataURL)
            evidence = alignedStairEvidence
        } else {
            plan = snapshot?.plan ?? original
            evidence = snapshot?.evidence
        }
        let pages = evidence.map { StoreyPlanPage.pages(plan: plan, map: $0) } ?? []
        var flags = walls.flags(in: plan, original: original)
        if let registration {
            let candidates = SavedWallReview.reviewed(Dictionary(uniqueKeysWithValues: Set(registration.uncertainWalls).map { ($0, WallRescanReason.passDisagreement) }))
            // A manual drawing is based on the captured plan. An untouched wall keeps its
            // rescan flag even if the automatic repair adjusted that wall in the other version.
            let reference = revision == nil ? registration.plan ?? original : original
            flags.merge(candidates.flags(in: plan, original: reference)) { _, new in new }
        }
        return SavedPlanDrawing(plan: plan, pages: pages, evidence: evidence,
                                flags: flags, revision: revision?.changeToken, aligned: registration != nil && revision == nil,
                                exclusionNote: registration?.exclusionNote)
    }
}

struct SavedPlanDrawing {
    let plan: FloorPlan
    let pages: [StoreyPlanPage]
    let evidence: StairEvidence.Map?
    let flags: [String: WallRescanReason]
    let revision: String?
    var aligned = false
    var exclusionNote: String?

    @MainActor func pdf(for scan: SavedScan, furnished: Bool) throws -> URL? {
        let wallIDs = Set(flags.keys)
        if pages.isEmpty, !aligned, exclusionNote == nil, scan.floorPlan != nil {
            if let revision { return try scan.editedPDF(plan: plan, revision: revision, showFurniture: furnished, rescanWallIDs: wallIDs) }
            return try scan.preparePDF(showFurniture: furnished, rescanWallIDs: wallIDs)
        }
        struct CacheKey: Encodable {
            let plan: FloorPlan, evidence: StairEvidence.Map?, revision: String?, flagged: [String], furnished: Bool
            let featureLabels: [String]
            let exclusionNote: String?
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let renderedPlan = FloorPlan(features: plan.features, floorPolygons: plan.floorPolygons, referenceIDs: plan.referenceIDs)
        let key = CacheKey(plan: renderedPlan, evidence: evidence, revision: revision, flagged: wallIDs.sorted(),
                           furnished: furnished, featureLabels: plan.features.map(\.displayLabel), exclusionNote: exclusionNote)
        let fingerprint = SHA256.hash(data: try Data([2]) + encoder.encode(key)).map { String(format: "%02x", $0) }.joined()
        let folder = URL.cachesDirectory.appending(path: "StoreyPlans-v1").appending(path: scan.id.uuidString).appending(path: fingerprint)
        let file = folder.appending(path: revision == nil ? "Floor-plans.pdf" : "Edited-floor-plans.pdf")
        let files = FileManager.default
        if files.fileExists(atPath: file.path) { return file }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appending(path: ".\(UUID().uuidString).pdf")
        defer { try? files.removeItem(at: temporary) }
        if pages.isEmpty {
            try writeFloorPDF(plan, to: temporary, showFurniture: furnished, edited: revision != nil, rescanWallIDs: wallIDs, alignmentNote: exclusionNote)
        } else { try writeStoreyPDF(pages, to: temporary, showFurniture: furnished, edited: revision != nil, rescanWallIDs: wallIDs, alignmentNote: exclusionNote) }
        try files.moveItem(at: temporary, to: file)
        return file
    }
}
