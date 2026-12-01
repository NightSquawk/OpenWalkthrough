import Foundation
import PDFKit

@main struct RegistrationPipelineRegression {
    struct Failure: Error, CustomStringConvertible { let description: String }
    static func require(_ condition: @autoclosure () throws -> Bool, _ reason: String) throws {
        if try !condition() { throw Failure(description: reason) }
    }
    static func unwrap<T>(_ value: T?, _ reason: String) throws -> T {
        guard let value else { throw Failure(description: reason) }
        return value
    }
    static let files = FileManager.default

    @MainActor static func main() async throws {
        let args = CommandLine.arguments.dropFirst()
        try await run(source: nil, label: "synthetic")
        for (index, arg) in args.enumerated() {
            try await run(source: URL(fileURLWithPath: arg, isDirectory: true), label: "replay-\(index + 1)")
        }
    }

    static func fixture() -> SavedScan {
        let p = [CGPoint(x: -2, y: -2), CGPoint(x: 2, y: -2), CGPoint(x: 2, y: 2), CGPoint(x: -2, y: 2)]
        let wall = p.indices.map { i in
            FloorPlan.Feature(
                outline: [p[i], p[(i + 1) % 4]], label: "Wall", kind: .wall, bottomY: 0, topY: 2.4, identifier: UUID())
        }
        return SavedScan(
            id: UUID(), date: Date(timeIntervalSince1970: 0), triangles: 0, floorPlan: .init(features: wall),
            issue: nil, recordedFrames: 5)
    }

    static func synthesize(_ scan: SavedScan) throws {
        let raw = scan.rawURL
        try files.createDirectory(at: raw, withIntermediateDirectories: false)
        let encoder = JSONEncoder()
        for i in 0..<5 {
            var pose = RegistrationRepair.identity
            pose[12] = Float(i) * 0.01
            let k = RGBDKeyframe(
                id: i, timestamp: Double(i + 1), imageWidth: 640, imageHeight: 480, depthWidth: 160, depthHeight: 120,
                fx: 500, fy: 500, cx: 319.5, cy: 239.5, cameraToWorld: pose, imageFile: "image.jpg", depthFile: "depth",
                confidenceFile: nil)
            try encoder.encode(k).write(to: raw.appending(path: "\(i).json"))
        }
        try Data(repeating: 0, count: 160 * 120 * 2).write(to: raw.appending(path: "depth"))
        try LiveRegistrationBoundary(
            version: 1, lastTrustedFrameID: 2, firstSuspectFrameID: 3, previousTimestamp: 3, currentTimestamp: 4
        ).write(in: scan.directory)
        try encoder.encode(scan).write(to: scan.directory.appending(path: "Scan.json"))
    }

    static func walls(_ plan: FloorPlan) -> [String: [CGPoint]] {
        var result: [String: [CGPoint]] = [:]
        for (f, ref) in zip(plan.features, plan.referenceIDs) where f.kind == .wall {
            if let ref { result[ref] = f.outline }
        }
        return result
    }

    static func verifyModel(
        _ scan: SavedScan, generation: URL, poses: SavedRegistrationPoses, expected: Int, previouslyTextured: Bool,
        label: String
    ) throws {
        struct ModelSummary: Decodable {
            let admittedKeyframes, pointCount, meshTriangles, texturedTriangles: Int
            let compilerVersion: Int
            let depthSupportedTriangles, suppressedTriangles: Int?
            let outputs, failures: [String]
            let embeddedFrameIDs: [Int]
            let texturedAreaFraction: Double
        }
        let output = generation.appending(path: "PhotoModel")
        try RoomPhotoCompiler.compile(
            raw: scan.rawURL, mesh: scan.meshURL, output: output, admit: poses.admittedRecord,
            requireDepthSupport: poses.requiresDepthSupport
        ) { _, _ in }
        let summary = try JSONDecoder().decode(
            ModelSummary.self, from: Data(contentsOf: output.appending(path: "summary.json")))
        try require(
            summary.admittedKeyframes == expected && summary.embeddedFrameIDs.allSatisfy(poses.mayAdmit(id:)),
            "photo compiler used an unregistered view")
        try require(
            summary.pointCount > 0 && summary.outputs.contains("Depth.ply")
                && ScanAlignmentProcessing.hasPhotoOutput(in: generation)
                && summary.compilerVersion == RoomPhotoCompiler.version, "point cloud or model version is missing")
        if poses.requiresDepthSupport {
            try require(
                summary.depthSupportedTriangles != nil && summary.suppressedTriangles != nil,
                "missing confirmation of admitted depth support")
        }
        if summary.outputs.contains("Room.glb") {
            try require(summary.texturedTriangles > 0 && !summary.embeddedFrameIDs.isEmpty, "empty textured geometry")
            let glb = try FileHandle(forReadingFrom: scan.photoModelURL)
            defer { try? glb.close() }
            try require(glb.read(upToCount: 4) == Data("glTF".utf8), "viewer did not resolve the new GLB")
        } else {
            try require(
                !previouslyTextured || poses.requiresDepthSupport,
                "previously usable textured mesh lost without a pose correction")
            try require(
                !files.fileExists(atPath: scan.photoModelURL.path) && summary.embeddedFrameIDs.isEmpty,
                "stale model still visible")
        }
        let ply = try FileHandle(forReadingFrom: scan.pointCloudURL)
        defer { try? ply.close() }
        try require(ply.read(upToCount: 4) == Data("ply\n".utf8), "viewer did not resolve the new PLY")
        print(
            "\(label) model admitted=\(summary.admittedKeyframes) photos=\(summary.embeddedFrameIDs.count) points=\(summary.pointCount) triangles=\(summary.texturedTriangles)/\(summary.meshTriangles) textureArea=\(summary.texturedAreaFraction) outputs=\(summary.outputs) meshFailures=\(summary.failures.filter { $0.hasPrefix("Mesh:") })"
        )
    }

    @MainActor static func checkRevisionAndRestores(_ scan: SavedScan, generation: URL) throws {
        let pointer = scan.directory.appending(path: "Registration-current.json")
        let receipt = try Data(contentsOf: pointer)
        let previousView = try RegistrationLocation.Snapshot(in: scan.directory)
        let oldID = try unwrap(UUID(uuidString: String(generation.lastPathComponent.dropFirst("Registration-".count))), "generation UUID")
        // Seed both output paths. A held generation must never fall back to an earlier clickable model.
        for folder in [generation.appending(path: "PhotoModel"), scan.directory.appending(path: "PhotoModel")] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in ["Room.glb", "Depth.ply"] { try Data([0]).write(to: folder.appending(path: name)) }
        }
        func hidden() throws {
            try require(!files.fileExists(atPath: scan.photoModelURL.path) && !files.fileExists(atPath: scan.pointCloudURL.path), "obsolete registered or fallback model visible")
            do { _ = try SavedAlignmentPlan.read(for: scan); throw Failure(description: "obsolete aligned plan visible") }
            catch is Failure { throw Failure(description: "obsolete aligned plan visible") }
            catch { }
        }
        func requiresReload(_ snapshot: RegistrationLocation.Snapshot) throws {
            do {
                try snapshot.requireCurrent()
                throw Failure(description: "an open tour or condition finding can save old coordinates")
            } catch is RegistrationLocation.Snapshot.Changed { }
        }
        try previousView.requireCurrent()
        try JSONEncoder().encode(oldID).write(to: pointer, options: .atomic)
        try hidden()
        try requiresReload(previousView)
        var obsolete = try unwrap(JSONSerialization.jsonObject(with: receipt) as? [String: Any], "invalid receipt")
        obsolete["solverRevision"] = RegistrationLocation.solverRevision - 1
        try JSONSerialization.data(withJSONObject: obsolete).write(to: pointer, options: .atomic)
        try hidden()
        try receipt.write(to: pointer, options: .atomic)
        let boundary = scan.directory.appending(path: LiveRegistrationBoundary.filename)
        let bytes = try Data(contentsOf: boundary)
        try Data("{}".utf8).write(to: boundary, options: .atomic)
        try hidden()
        try requiresReload(previousView)
        try bytes.write(to: boundary, options: .atomic)
        let addition = scan.rawURL.appending(path: "restored-payload")
        try Data([1]).write(to: addition)
        try hidden()
        try files.removeItem(at: addition)
        let next = try ScanAlignmentProcessing.prepare(scan) { _, _ in }
        try require(next.0 != generation, "stale generation reused")
        try requiresReload(previousView)
        let nextView = try RegistrationLocation.Snapshot(in: scan.directory)
        try nextView.requireCurrent()
        let model = next.0.appending(path: "PhotoModel")
        try files.createDirectory(at: model, withIntermediateDirectories: true)
        try Data([0]).write(to: model.appending(path: "Room.glb"))
        try require(files.fileExists(atPath: scan.photoModelURL.path), "new generation hidden")
        // An in-place raw-file write leaves the parent directory mtime unchanged. Reopening the plan
        // validates all committed file metadata off the UI thread and withdraws the old model.
        let depth = try FileHandle(forWritingTo: scan.rawURL.appending(path: "depth"))
        try depth.seekToEnd(); try depth.write(contentsOf: Data([0])); try depth.close()
        do { _ = try SavedAlignmentPlan.read(for: scan); throw Failure(description: "in-place change accepted") }
        catch is Failure { throw Failure(description: "in-place change accepted") }
        catch { }
        try hidden()
        try requiresReload(nextView)
    }

    @MainActor static func run(source: URL?, label: String) async throws {
        let manifest = "Scan.json"
        let base =
            try source.map {
                try JSONDecoder().decode(SavedScan.self, from: Data(contentsOf: $0.appending(path: manifest)))
            } ?? fixture()
        let original = try unwrap(base.floorPlan, "missing floor plan")
        let scan = SavedScan(
            id: UUID(), date: base.date, triangles: base.triangles, floorPlan: original, issue: base.issue,
            recordedFrames: base.recordedFrames)
        try files.createDirectory(at: SavedScan.directory, withIntermediateDirectories: true)
        try files.createDirectory(at: scan.directory, withIntermediateDirectories: false)
        defer {
            try? files.removeItem(at: scan.directory)
            for dir in ["StoreyPlans-v1", "WallRescanPlans", "EditedPlans"] {
                try? files.removeItem(at: URL.cachesDirectory.appending(path: dir).appending(path: scan.id.uuidString))
            }
            try? files.removeItem(
                at: URL.cachesDirectory.appending(path: "WallReviews").appending(path: "\(scan.id.uuidString).json"))
        }
        if let source {
            // Only clone immutable inputs into a fresh package. Never write to the supplied private fixture.
            let inputs = [
                "raw", "Room.obj", "CapturedRoom.json", manifest, StairCaptureDocument.filename,
                LiveRegistrationBoundary.filename, "Room-layout-structure-v2.pdf",
            ]
            for name in inputs {
                let input = source.appending(path: name)
                if files.fileExists(atPath: input.path) {
                    try files.copyItem(at: input, to: scan.directory.appending(path: name))
                }
            }
        } else {
            try synthesize(scan)
        }
        let capture = scan.directory.appending(path: manifest)
        let capturedBytes = try Data(contentsOf: capture)
        let originalSource = try RegistrationRepair.source(scan.rawURL)
        let firstID = try unwrap(originalSource.files.first?.0, "missing raw records")
        let capturedDrawing = try unwrap(
            try await SavedFloorMaps.load(for: scan).drawing(for: scan, edits: nil, captured: true),
            "before capture drawing")
        let capturePDF = try unwrap(try capturedDrawing.pdf(for: scan, furnished: false), "before PDF")
        let capturePDFBytes = try Data(contentsOf: capturePDF)
        let (generation, poses) = try ScanAlignmentProcessing.prepare(scan) { _, _ in }
        let report = try unwrap(poses.report, "no registration report")
        let loaded = try unwrap(try SavedRegistrationPoses.load(raw: scan.rawURL).report, "saved report missing")
        let maps = try await SavedFloorMaps.load(for: scan)
        let summary = try unwrap(maps.alignment, "saved plan alignment missing")
        try require(
            maps.issue == nil && report.sourceIdentity == originalSource.identity
                && report.sourceIdentity == loaded.sourceIdentity, "source binding or read issue")
        try require(
            summary.correctedFrames == report.correctedFrameCount && summary.excludedFrames == report.excludedFrameCount
                && summary.confirmedJumps == report.confirmedJumpCount, "report and viewer disagree")
        var corrected = 0
        var excluded = 0
        for (id, url) in originalSource.files {
            let record = try JSONDecoder().decode(RGBDKeyframe.self, from: Data(contentsOf: url))
            let actual = poses.admittedRecord(record)
            try require(
                actual?.cameraToWorld == loaded.admittedRecord(record)?.cameraToWorld
                    && report.mayAdmit(id: id) == (actual != nil), "saved pose admission inconsistent")
            if let actual { if actual.cameraToWorld != record.cameraToWorld { corrected += 1 } } else { excluded += 1 }
        }
        try require(
            corrected == summary.correctedFrames && excluded == summary.excludedFrames,
            "record-by-record admission counts")
        if source == nil {
            try require(
                summary.confirmedJumps == 0 && corrected == 0 && excluded == 2 && firstID == 0
                    && (0..<5).map(report.mayAdmit(id:)) == [true, true, true, false, false], "sealed synthetic suffix")
        }
        let aligned = try unwrap(maps.drawing(for: scan, edits: nil), "alignment drawing")
        let captureAgain = try unwrap(maps.drawing(for: scan, edits: nil, captured: true), "after capture drawing")
        let alignedWalls = walls(aligned.plan)
        let capturedWalls = walls(captureAgain.plan)
        try require(
            walls(capturedDrawing.plan) == capturedWalls && captureAgain.pdf(for: scan, furnished: false) == capturePDF
                && Data(contentsOf: capturePDF) == capturePDFBytes, "captured plan or PDF changed")
        try require(
            walls(try unwrap(summary.plan, "no alignment plan")) == alignedWalls
                && Set(alignedWalls.keys) == Set(capturedWalls.keys), "wall draws with stable IDs")
        let changed = capturedWalls.keys.filter { capturedWalls[$0] != alignedWalls[$0] }.sorted()
        try require(
            Set(summary.correctedWalls).isSubset(of: changed)
                && Set(summary.uncertainWalls).isSubset(of: aligned.flags.keys), "missing corrected or flagged wall")
        let pdf = try unwrap(try aligned.pdf(for: scan, furnished: false), "aligned PDF")
        let body = try unwrap(PDFDocument(url: pdf)?.string, "invalid aligned PDF").split(
            whereSeparator: \.isWhitespace
        ).joined(separator: " ")
        try require(!body.isEmpty && aligned.pdf(for: scan, furnished: false) == pdf, "align PDF cache or empty export")
        let reportedHolds = Set(report.revisits.flatMap { $0.heldFrameIDs ?? [] })
        try require(Set((summary.heldReturns ?? []).flatMap(\.heldFrames)) == reportedHolds
                    && reportedHolds.allSatisfy { !poses.mayAdmit(id: $0) }, "saved return-view exclusions")
        if let note = summary.exclusionNote {
            try require(body.contains(note), "aligned PDF omits camera exclusions")
            try require(!(PDFDocument(url: capturePDF)?.string ?? "").contains(note), "original PDF has new exclusions")
        }
        for id in summary.uncertainWalls {
            try require(body.contains("\(id) Wall · Rescan"), "PDF omits an unresolved wall: \(id)")
        }
        for id in summary.correctedWalls where aligned.flags[id] == nil {
            let length = RoomGeometry.length(of: try unwrap(alignedWalls[id], "corrected wall missing"))
            try require(
                body.contains("\(id) Wall \(FloorPlan.metric(length))"), "PDF has different dimensions for \(id)")
        }
        let hide = try unwrap(
            original.features.indices.first(where: {
                original.features[$0].kind == .wall && original.referenceIDs[$0] != nil
            }), "no wall to manually review")
        let selected = try unwrap(original.referenceIDs[hide], "wall without id")
        let native = original.features[hide].identifier
        let editKey =
            native.flatMap { id in original.features.filter { $0.identifier == id }.count == 1 ? id.uuidString : nil }
            ?? "feature-\(hide)"
        let edit = try PlanEditStore.save(
            original: original, directory: scan.directory, expectedToken: "original",
            changes: [editKey: PlanFeatureEdit(isHidden: true)])
        let manual = try unwrap(maps.drawing(for: scan, edits: edit), "manual drawing")
        let editedPDF = try unwrap(try manual.pdf(for: scan, furnished: false), "manual PDF")
        try require(
            manual.revision == edit.changeToken && walls(manual.plan)[selected] == nil
                && walls(captureAgain.plan)[selected] != nil && editedPDF != pdf,
            "operator edit did not take precedence")
        let previewOriginal = try unwrap(
            maps.drawing(for: scan, edits: edit, captured: true), "operator selected original")
        try require(
            previewOriginal.revision == nil && walls(previewOriginal.plan) == capturedWalls
                && previewOriginal.pdf(for: scan, furnished: false) == capturePDF,
            "Original must work with an active edit")
        let manualText = try unwrap(PDFDocument(url: editedPDF)?.string, "invalid manual PDF").split(
            whereSeparator: \.isWhitespace
        ).joined(separator: " ")
        try require(
            !manualText.contains("\(selected) Wall ")
                && originalSource.identity == RegistrationRepair.source(scan.rawURL).identity
                && Data(contentsOf: capture) == capturedBytes, "source or edited PDF changed")
        let second = try ScanAlignmentProcessing.prepare(scan) { _, _ in }
        try require(second.0 == generation, "cache generation unexpectedly changed")
        print(
            "\(label) frames=\(originalSource.files.count) jumps=\(summary.confirmedJumps) corrected=\(corrected) excluded=\(excluded) revisits=\(report.revisits.count) disagree=\(summary.conflictingReturns) correctedWalls=\(summary.correctedWalls.sorted()) flaggedWalls=\(summary.uncertainWalls.sorted()) affectedOutlines=\(changed)"
        )
        if let reviewed = summary.reviewedFrameCount {
            try require(reviewed == originalSource.files.count, "saved reviewed frame total")
        }
        if let excludedWalls = summary.excludedPassWalls {
            try require(Set(excludedWalls).isSubset(of: summary.uncertainWalls), "absent excluded-pass warnings")
        }
        print(
            "\(label) wallEvidence excludedPass=\(summary.excludedPassWalls ?? []) insufficientlyObserved=\(summary.insufficientlyObservedWalls?.count ?? 0)/\(capturedWalls.count)"
        )
        for observation in summary.heldReturns ?? [] {
            print("\(label) return \(observation.earlierFrame) -> \(observation.laterFrame) seconds=\(observation.separationSeconds ?? 0) held=\(observation.heldFrames)")
        }
        for e in report.events {
            print(
                "\(label) event \(e.previousFrameID) -> \(e.currentFrameID) \(e.state.rawValue) inliers=\(e.inlierCount)"
            )
        }
        for s in report.segments { print("\(label) frames \(s.firstFrameID)...\(s.lastFrameID) \(s.state.rawValue)") }
        if let source, scan.triangles > 0 {
            try verifyModel(
                scan, generation: generation, poses: poses, expected: originalSource.files.count - excluded,
                previouslyTextured: files.fileExists(atPath: source.appending(path: "PhotoModel/Room.glb").path),
                label: label)
        }
        if source == nil {
            // A partially restored generation must not be used. The archived original and manual edit remain inspectable.
            try Data("{}".utf8).write(to: generation.appending(path: "FloorAlignment.json"), options: .atomic)
            let invalid = try await SavedFloorMaps.load(for: scan)
            try require(
                invalid.drawing(for: scan, edits: nil) == nil
                    && invalid.drawing(for: scan, edits: nil, captured: true) != nil
                    && invalid.drawing(for: scan, edits: edit) != nil,
                "invalid aligned plan fell through to unchecked geometry")
            let replacement = try ScanAlignmentProcessing.prepare(scan) { _, _ in }
            try require(
                replacement.0 != generation && replacement.1.report?.excludedFrameCount == 2,
                "invalid generation was not replaced")
            try checkRevisionAndRestores(scan, generation: replacement.0)
        }
        let evidence = try JSONDecoder().decode(
            [RegistrationWalls.Decision].self, from: Data(contentsOf: generation.appending(path: "WallEvidence.json")))
        for wall in evidence {
            print(
                "\(label) wall \(wall.wallID) \(wall.status.rawValue) \(wall.reason.rawValue) cells=\(wall.independentCells) conflicting=\(wall.conflictingCells) rms=\(wall.beforeRMSMeters ?? -1) -> \(wall.afterRMSMeters ?? -1)"
            )
        }
    }
}
