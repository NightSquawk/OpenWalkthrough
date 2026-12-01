import CryptoKit
import Foundation

struct SavedAlignmentPlan: Codable, Sendable {
    let version: Int
    var solverRevision = RegistrationLocation.solverRevision
    let scanID: UUID
    let originalFingerprint: Data?
    let plan: FloorPlan?
    let correctedWalls: [String]
    let uncertainWalls: [String]
    let confirmedJumps: Int
    let correctedFrames: Int
    let excludedFrames: Int
    let conflictingReturns: Int
    var reviewedFrameCount: Int?
    var excludedPassWalls: [String]?
    var insufficientlyObservedWalls: [String]?
    struct HeldReturn: Codable, Sendable {
        let earlierFrame, laterFrame: Int
        let separationSeconds: Double?
        let heldFrames: [Int]
    }
    var heldReturns: [HeldReturn]?

    var exclusionNote: String? {
        guard excludedFrames > 0 else { return nil }
        let held = Set((heldReturns ?? []).flatMap(\.heldFrames)).count
        let total = reviewedFrameCount.map { " of \($0)" } ?? ""
        let base = "Alignment review excluded \(excludedFrames)\(total) camera frames."
        return held > 0 ? "\(base) \(held) came from conflicting return views." : base
    }

    var allFramesExcluded: Bool { reviewedFrameCount.map { $0 > 0 && $0 == excludedFrames } ?? false }

    static func capturedPlan(for scan: SavedScan, in directory: URL) throws -> FloorPlan? {
        if let plan = scan.floorPlan { return plan }
        let recovered = try StairScanSnapshot.load(in: directory, fallbackPlan: nil).plan
        return recovered.features.isEmpty && recovered.floorPolygons.isEmpty ? nil : recovered
    }

    static func fingerprint(_ plan: FloorPlan?) throws -> Data? {
        guard let plan else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Data(SHA256.hash(data: try encoder.encode(FloorPlan(features: plan.features, floorPolygons: plan.floorPolygons,
                                                                   referenceIDs: plan.referenceIDs))))
    }

    static func effectivePlan(for scan: SavedScan, edits: PlanEditSnapshot? = nil) throws -> FloorPlan? {
        if let edits, edits.hasEdits { return edits.effectivePlan }
        if let alignment = try read(for: scan) { return alignment.plan }
        return scan.floorPlan
    }

    static func read(for scan: SavedScan, directory: URL? = nil) throws -> Self? {
        let directory = directory ?? scan.directory
        return try RegistrationLocation.checkedGeneration(in: directory) { active, identity in
            let url = active.appending(path: "FloorAlignment.json")
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
            guard size > 0, size <= 32 * 1024 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
            let result = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
            guard result.version == 1, result.solverRevision == RegistrationLocation.solverRevision, result.scanID == scan.id,
                  try result.originalFingerprint == fingerprint(capturedPlan(for: scan, in: directory)),
                  try RegistrationRepair.source(directory.appending(path: "raw")).identity == identity else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return result
        }
    }
}
