import Foundation
import PDFKit
import RoomPlan

@main struct FloorFixtureRegression {
    @MainActor static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        check(FloorPlan.objectLabel(.storage, attributes: []) == "Storage")
        check(FloorPlan.objectLabel(.storage, attributes: [StorageType.cabinet, StorageType.shelf]) == "Storage")
        check(FloorPlan.objectLabel(.storage, attributes: [StorageType.cabinet]) == "Cupboard")
        check(FloorPlan.objectLabel(.storage, attributes: [StorageType.shelf]) == "Shelving")
        for (category, label): (CapturedRoom.Object.Category, String) in [
            (.refrigerator, "Refrigerator"), (.stove, "Stove"), (.oven, "Oven"), (.sink, "Sink"), (.dishwasher, "Dishwasher")
        ] { check(FloorPlan.objectLabel(category, attributes: [StorageType.cabinet]) == label) }

        let door = FloorPlan.Feature(outline: [.zero, CGPoint(x: 2, y: 0)], label: "Door", kind: .door)
        let wall = FloorPlan.Feature(outline: [CGPoint(x: 3, y: 0), .zero], label: "Wall", kind: .wall)
        var fixture = FloorPlan.Feature(outline: [.zero, CGPoint(x: 2, y: 0), CGPoint(x: 2, y: 1), CGPoint(x: 0, y: 1)],
                                        label: "Storage?", kind: .object, bottomY: 0, topY: 0.9)
        let original = FloorPlan(features: [door, wall, fixture])
        let oldEdits = try PlanEditStore.save(original: original, directory: directory, expectedToken: "original",
                                              changes: ["feature-2": PlanFeatureEdit(translation: CGPoint(x: 0.1, y: 0))])
        fixture.recoveredStorage = .shelf
        let enriched = FloorPlan(features: [door, wall, fixture])
        let migrated = PlanEditStore.load(original: enriched, directory: directory)
        check(migrated.problem == nil && migrated.changeToken == oldEdits.changeToken)
        check(migrated.effectivePlan.features[2].displayLabel == "Shelving?")
        check(migrated.effectivePlan.features[0].doorSwing == nil)
        check(migrated.effectivePlan.features[2].isLowConfidenceObject)

        let edits = [
            "feature-0": PlanFeatureEdit(verifiedFixture: .closet, doorSwing: .aClockwise),
            "feature-2": PlanFeatureEdit(verifiedFixture: .cupboard)
        ]
        _ = try PlanEditStore.save(original: enriched, directory: directory, expectedToken: migrated.changeToken, changes: edits)
        let saved = PlanEditStore.load(original: enriched, directory: directory)
        check(saved.hasEdits && saved.problem == nil && saved.effectivePlan.referenceIDs == original.referenceIDs)
        check(saved.effectivePlan.features[0].displayLabel == "Closet entrance")
        check(saved.effectivePlan.features[2].displayLabel == "Cupboard")
        check(saved.effectivePlan.features[2].fixtureSource == "Site verified")
        let destinations: [FloorPlan.DoorSwing: CGPoint] = [
            .aClockwise: CGPoint(x: 0, y: 2), .aCounterclockwise: CGPoint(x: 0, y: -2),
            .bClockwise: CGPoint(x: 2, y: -2), .bCounterclockwise: CGPoint(x: 2, y: 2)
        ]
        for (swing, expected) in destinations {
            guard let sector = swing.sector(door.outline), let last = sector.arc.last else { fatalError("Missing swing") }
            check(RoomGeometry.distance(last, expected) < 0.0001)
            check(sector.arc.allSatisfy { abs(RoomGeometry.distance(sector.hinge, $0) - 2) < 0.0001 })
        }
        let pdf = directory.appending(path: "edited.pdf")
        try writeFloorPDF(saved.effectivePlan, to: pdf, showFurniture: true, edited: true)
        let text = PDFDocument(url: pdf)?.string ?? ""
        for label in ["Closet entrance", "Cupboard", "Site verified", "Hinge A", "2.00 m"] { check(text.contains(label)) }
        let structure = directory.appending(path: "structure.pdf")
        try writeFloorPDF(saved.effectivePlan, to: structure, showFurniture: false, edited: true)
        let structuralText = PDFDocument(url: structure)?.string ?? ""
        check(!structuralText.contains("Cupboard") && structuralText.contains("Closet entrance"))

        for invalid in [PlanFeatureEdit(doorSwing: .bClockwise), PlanFeatureEdit(verifiedFixture: .shelf)] {
            do {
                _ = try PlanEditStore.save(original: enriched, directory: directory, expectedToken: saved.changeToken,
                                           changes: ["feature-1": invalid])
                fatalError("Fixture metadata applied to a wall")
            } catch {}
        }
        if let path = CommandLine.arguments.dropFirst().first {
            try replay(URL(fileURLWithPath: path), working: directory)
        }
        print("PASS RoomPlan fixture labels, storage confidence, legacy edit fingerprint, hinge directions and PDF inventory")
    }

    @MainActor private static func replay(_ directory: URL, working: URL) throws {
        let scan = try JSONDecoder().decode(SavedScan.self, from: Data(contentsOf: directory.appending(path: "Scan.json")))
        guard let plan = scan.floorPlan else { fatalError("No plan") }
        let archive = directory.appending(path: "CapturedRoom.json")
        let enriched = plan.enrichingStorage(from: archive)
        let recovered = enriched.features.filter { $0.recoveredStorage != nil }
        check(!recovered.isEmpty)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let before = try encoder.encode(plan), after = try encoder.encode(enriched)
        check(before == after && plan.referenceIDs == enriched.referenceIDs)
        let duplicates = FloorPlan(features: Array(repeating: recovered[0], count: 2).map { feature in
            var copy = feature
            copy.recoveredStorage = nil
            return copy
        })
        check(duplicates.enrichingStorage(from: archive).features.allSatisfy { $0.recoveredStorage == nil })
        let malformed = working.appending(path: "malformed.json")
        try Data("{}".utf8).write(to: malformed)
        check(plan.enrichingStorage(from: malformed).features.allSatisfy { $0.recoveredStorage == nil })
        let oversized = working.appending(path: "oversized.json")
        var padded = try Data(contentsOf: archive)
        padded.append(Data(repeating: 0x20, count: max(0, 16 * 1024 * 1024 + 1 - padded.count)))
        try padded.write(to: oversized)
        let link = working.appending(path: "linked.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: archive)
        for skipped in [working, oversized, link] {
            check(plan.enrichingStorage(from: skipped).features.allSatisfy { $0.recoveredStorage == nil })
        }
        let pdf = working.appending(path: "replayed-floor-plan.pdf")
        try writeFloorPDF(enriched, to: pdf, showFurniture: true)
        guard let document = PDFDocument(url: pdf), let text = document.string else {
            fatalError("Unreadable furnished floor plan")
        }
        check(text.contains("Fixtures and furnishings"))
        for feature in recovered {
            check(text.contains(feature.displayLabel.trimmingCharacters(in: CharacterSet(charactersIn: "?"))))
            check(text.contains(feature.fixtureSource))
        }
        for group in Dictionary(grouping: recovered, by: \.displayLabel).sorted(by: { $0.key < $1.key }) {
            print("Recovered \(group.key): \(group.value.count)")
        }
        print("Recovered \(recovered.count) storage labels; furnished PDF \(document.pageCount) pages and \(try Data(contentsOf: pdf).count) bytes")
    }

    private static func check(_ passed: Bool, file: StaticString = #file, line: UInt = #line) {
        precondition(passed, "Fixture regression failed", file: file, line: line)
    }
}
