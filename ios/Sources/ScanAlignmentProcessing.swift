import Foundation

enum ScanAlignmentProcessing {
    static func hasPhotoOutput(in generation: URL) -> Bool {
        struct Summary: Decodable { let compilerVersion: Int }
        let model = generation.appending(path: "PhotoModel")
        guard let data = try? Data(contentsOf: model.appending(path: "summary.json")),
              let summary = try? JSONDecoder().decode(Summary.self, from: data), summary.compilerVersion == RoomPhotoCompiler.version else { return false }
        return ["Room.glb", "Depth.ply"].contains { name in
            let info = try? model.appending(path: name).resourceValues(forKeys: [.fileSizeKey])
            return (info?.fileSize ?? 0) > 0
        }
    }

    /// The caller serializes processing per package. The old generation remains readable while its replacement is built.
    static func prepare(_ scan: SavedScan, directory override: URL? = nil, progress: @escaping @Sendable (Double, String) -> Void) throws -> (URL, SavedRegistrationPoses) {
        let directory = override ?? scan.directory
        let raw = directory.appending(path: "raw"), mesh = directory.appending(path: "Room.obj")
        if let active = try? RegistrationLocation.current(in: directory),
           (!FileManager.default.fileExists(atPath: active.appending(path: "PhotoModel").path) || hasPhotoOutput(in: active)),
           (try? SavedAlignmentPlan.read(for: scan, directory: directory)) != nil,
           let poses = try? SavedRegistrationPoses.load(raw: raw) {
            return (active, poses)
        }
        progress(0, "Checking camera motion against photos and depth")
        let report = try RegistrationRepair.analyze(raw: raw) { progress(0.23 * $0, "Checking camera motion against photos and depth") }
        let poses = SavedRegistrationPoses(report: report, boundary: try LiveRegistrationBoundary.read(in: directory))
        try Task.checkCancellation()
        progress(0.24, "Checking wall alignment across passes")
        let capturedPlan = try SavedAlignmentPlan.capturedPlan(for: scan, in: directory)
        let result = try capturedPlan.map { original in
            try RegistrationWalls.repair(original: original, raw: raw, meshURL: FileManager.default.fileExists(atPath: mesh.path) ? mesh : nil,
                                         correctedPose: { poses.admittedRecord($0)?.cameraToWorld })
        }
        let heldReturns: [SavedAlignmentPlan.HeldReturn] = report.revisits.compactMap { revisit in
            guard let frames = revisit.heldFrameIDs, !frames.isEmpty else { return nil }
            return .init(earlierFrame: revisit.previousFrameID, laterFrame: revisit.currentFrameID,
                         separationSeconds: revisit.separationSeconds, heldFrames: frames)
        }
        let summary = SavedAlignmentPlan(version: 1, scanID: scan.id, originalFingerprint: try SavedAlignmentPlan.fingerprint(capturedPlan),
                                         plan: result?.plan, correctedWalls: result?.correctedWallIDs ?? [],
                                         uncertainWalls: result?.rescanWallIDs ?? [], confirmedJumps: report.confirmedJumpCount,
                                         correctedFrames: report.correctedFrameCount, excludedFrames: report.excludedFrameCount,
                                         conflictingReturns: report.revisits.filter(\.disagrees).count,
                                         reviewedFrameCount: report.segments.reduce(0) { $0 + $1.lastFrameID - $1.firstFrameID + 1 },
                                         excludedPassWalls: result?.decisions.filter { $0.reason == .excludedPassOverlap }.map(\.wallID),
                                         insufficientlyObservedWalls: result?.coverage.insufficientlyObservedWallIDs,
                                         heldReturns: heldReturns)
        let id = UUID(), folder = RegistrationLocation.generation(id, in: directory)
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            try report.save(to: folder.appending(path: "RegistrationRepair.json"))
            try JSONEncoder().encode(summary).write(to: folder.appending(path: "FloorAlignment.json"), options: .atomic)
            if let result {
                try JSONEncoder().encode(result.decisions).write(to: folder.appending(path: "WallEvidence.json"), options: .atomic)
            }
            try Task.checkCancellation()
            guard try RegistrationRepair.source(raw).identity == report.sourceIdentity else { throw RegistrationRepair.Failure.invalidSource }
            try RegistrationLocation.publish(id, in: directory, sourceIdentity: report.sourceIdentity)
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
        return (folder, poses)
    }
}
