import Foundation

@main struct PlanEditorRegression {
    @MainActor static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let wallID = UUID()
        let doorID = UUID()
        let floor = FloorPlan.FloorPolygon(outline: [.zero, CGPoint(x: 2, y: 0), CGPoint(x: 2, y: 2)], elevation: 0)
        let original = FloorPlan(features: [
            .init(outline: [.zero, CGPoint(x: 1, y: 0), CGPoint(x: 2, y: 0)], label: "Wall", kind: .wall,
                  bottomY: 0, topY: 2.5, identifier: wallID, wallTopIsLevel: true),
            .init(outline: [.zero, CGPoint(x: 0, y: 2)], label: "Wall", kind: .wall),
            .init(outline: [.zero, CGPoint(x: 0.8, y: 0)], label: "Door", kind: .door,
                  identifier: doorID, parentIdentifier: wallID),
            .init(outline: [.zero, CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1)], label: "Chair?", kind: .object)
        ], floorPolygons: [floor])
        let scan = directory.appending(path: "Scan.json")
        let capturedBytes = try JSONEncoder().encode(original)
        try capturedBytes.write(to: scan)

        let storeURL = PlanEditStore.sidecarURL(in: directory)
        func load(_ plan: FloorPlan = original) -> PlanEditSnapshot {
            PlanEditStore.load(original: plan, directory: directory)
        }
        let baseline = load()
        check(baseline.changeToken == "original" && !baseline.hasEdits && baseline.problem == nil, "Original opens without a sidecar")

        let changes: [String: PlanFeatureEdit] = [
            wallID.uuidString: PlanFeatureEdit(endOffset: CGPoint(x: 0, y: 0.5)),
            "feature-1": PlanFeatureEdit(isHidden: true),
            doorID.uuidString: PlanFeatureEdit(translation: CGPoint(x: 0.25, y: 0)),
            "feature-3": PlanFeatureEdit(translation: CGPoint(x: 0, y: 0.75))
        ]
        let edited = try PlanEditStore.save(original: original, directory: directory,
                                            expectedToken: baseline.changeToken, changes: changes)
        let loaded = load()
        check(loaded.problem == nil && loaded.hasEdits && loaded.changeToken == edited.changeToken, "Save survives reload")
        check(loaded.effectivePlan.referenceIDs == ["W1", "D1", "F1"], "Hidden wall leaves other reference IDs intact")
        check(loaded.effectivePlan.features[0].outline == [.zero, CGPoint(x: 1, y: 0.25), CGPoint(x: 2, y: 0.5)],
              "End correction moves the end and distributes through intermediate points")
        check(loaded.effectivePlan.features[0].topY == 2.5 && loaded.effectivePlan.features[0].wallTopIsLevel == true,
              "Wall height metadata stays in captured coordinates")
        check(loaded.effectivePlan.features[1].outline.first == CGPoint(x: 0.25, y: 0) &&
              loaded.effectivePlan.features[1].parentIdentifier == wallID, "Door moves with its own ID and parent link intact")
        check(loaded.effectivePlan.features[2].outline.first == CGPoint(x: 0, y: 0.75), "Legacy object moves by stable original ordinal")
        check(loaded.effectivePlan.floorPolygons.first?.outline == floor.outline, "Measured floor is preserved")
        let savedBytes = try Data(contentsOf: storeURL)
        expectFailure("Stale writer") {
            _ = try PlanEditStore.save(original: original, directory: directory, expectedToken: baseline.changeToken, changes: [:])
        }
        expectFailure("Door endpoint edits are invalid") {
            _ = try PlanEditStore.save(original: original, directory: directory, expectedToken: edited.changeToken,
                                       changes: [doorID.uuidString: PlanFeatureEdit(startOffset: CGPoint(x: 1, y: 0))])
        }
        expectFailure("Collapsed wall is invalid") {
            _ = try PlanEditStore.save(original: original, directory: directory, expectedToken: edited.changeToken,
                                       changes: [wallID.uuidString: PlanFeatureEdit(endOffset: CGPoint(x: -2, y: 0))])
        }
        let afterFailures = try Data(contentsOf: storeURL)
        check(afterFailures == savedBytes, "Failed saves preserve the previous sidecar")

        var restored = changes
        restored.removeValue(forKey: "feature-1")
        let visible = try PlanEditStore.save(original: original, directory: directory,
                                             expectedToken: edited.changeToken, changes: restored)
        check(visible.effectivePlan.referenceIDs == original.referenceIDs, "Restoring a hidden feature returns its original ID")
        let reset = try PlanEditStore.save(original: original, directory: directory,
                                           expectedToken: visible.changeToken, changes: [:])
        check(!reset.hasEdits && reset.changeToken != baseline.changeToken && !load().hasEdits,
              "Reset persists and advances the revision")
        let reapplied = try PlanEditStore.save(original: original, directory: directory,
                                               expectedToken: reset.changeToken, changes: changes)
        check(reapplied.changeToken != edited.changeToken, "Reapplying identical corrections advances the revision")
        let current = load()
        let foreign = FloorPlan(features: Array(original.features.reversed()), floorPolygons: [floor])
        check(load(foreign).problem != nil, "Edits cannot attach to a reordered original")
        let unknownVersion = Data(#"{"version":99}"#.utf8)
        for bad in [unknownVersion, Data("broken".utf8)] {
            try bad.write(to: storeURL, options: .atomic)
            let blocked = load()
            check(blocked.problem != nil && !blocked.hasEdits && blocked.effectivePlan.referenceIDs == original.referenceIDs,
                  "Unreadable and unsupported documents fall back to captured plan")
            expectFailure("Bad sidecar without overwrite") {
                _ = try PlanEditStore.save(original: original, directory: directory, expectedToken: blocked.changeToken, changes: changes)
            }
            let afterBlocked = try Data(contentsOf: storeURL)
            check(afterBlocked == bad, "Bad sidecar remains intact for recovery")
        }
        check(current.changeToken == reapplied.changeToken, "Load returns the committed change token")
        expectFailure("Missing scan directory fails to write") {
            _ = try PlanEditStore.save(original: original, directory: directory.appending(path: "missing"),
                                       expectedToken: baseline.changeToken, changes: changes)
        }
        let originalAfterEdits = try Data(contentsOf: scan)
        check(originalAfterEdits == capturedBytes, "Captured scan bytes are unchanged")
        print("Plan editor regression passed")
    }

    private static func check(_ result: Bool, _ message: String) {
        precondition(result, message)
    }

    private static func expectFailure(_ message: String, operation: () throws -> Void) {
        do {
            try operation()
            preconditionFailure(message)
        } catch {
            // A failed save must throw for the editor to retain its draft and show an error.
        }
    }
}
