import Foundation
import PDFKit

@main
struct EditedPlanExportRegression {
    @MainActor
    static func main() throws {
        try verifyDimensionReferences()
        try verify(Data("""
        {
          "id": "C2C4C400-0000-4000-8000-000000000000",
          "date": 0,
          "triangles": 10,
          "floorPlan": {
            "features": [
              {"outline": [[0,0],[4,0]], "label": "Wall 4 m", "kind": "wall"},
              {"outline": [[4,0],[4,3]], "label": "Wall 3 m", "kind": "wall",
               "identifier": "C2C4C400-0000-4000-8000-000000000001"},
              {"outline": [[4,3],[0,3]], "label": "Wall 4 m", "kind": "wall"},
              {"outline": [[0,3],[0,0]], "label": "Wall 3 m", "kind": "wall"},
              {"outline": [[1,0],[2,0]], "label": "Door 1 m", "kind": "door"},
              {"outline": [[1,1],[2,1],[2,2],[1,2]], "label": "Table?", "kind": "object"}
            ]
          }
        }
        """.utf8))
        print("PASS edited export, captured export and audit, stable IDs, revision cache, and saved dimension references")

        let arguments = CommandLine.arguments.dropFirst()
        try require(arguments.count <= 1, "Provide at most one path to a private Scan.json copy")
        if let filename = arguments.first {
            let input = URL(fileURLWithPath: filename)
            let bytes = try Data(contentsOf: input)
            try verify(bytes)
            try require(Data(contentsOf: input) == bytes, "Fixture scan changed")
            print("PASS the same regression with a real saved scan")
        }
    }

    private static func verifyDimensionReferences() throws {
        let legacy = try JSONDecoder().decode(DimensionCheck.self, from: Data("""
        {"id":"C2C4C400-0000-4000-8000-000000000001","featureID":"W1","featureName":"Wall W1",
         "scanMeters":3.0,"measuredMeters":3.05,"notes":"Original check"}
        """.utf8))
        let first = DimensionFeature(id: "W1", name: "Wall W1", scanMeters: 3.45, outline: [], isWall: true)
        let second = DimensionFeature(id: "W2", name: "Wall W2", scanMeters: 4.12, outline: [], isWall: true)
        let old = DimensionCheck.baseline(for: first, aligned: true, editing: legacy)
        try require(legacy.reference == nil && old.reference == nil && old.meters == 3,
                    "Editing a legacy check reassigned its saved measurement or plan source")

        let captured = DimensionCheck.baseline(for: first, aligned: false, editing: nil)
        let aligned = DimensionCheck.baseline(for: second, aligned: true, editing: legacy)
        try require(captured.meters == first.scanMeters && captured.reference == .captured &&
                    aligned.meters == second.scanMeters && aligned.reference == .aligned,
                    "New checks and changed features should use the active plan")
        let recorded = [
            legacy,
            DimensionCheck(featureID: first.id, featureName: first.name, scanMeters: captured.meters,
                           measuredMeters: 3.5, notes: "", reference: captured.reference),
            DimensionCheck(featureID: second.id, featureName: second.name, scanMeters: aligned.meters,
                           measuredMeters: 4.2, notes: "", reference: aligned.reference)
        ]
        let edited = DimensionCheck.baseline(for: second, aligned: false, editing: recorded[2])
        try require(edited.reference == .aligned && edited.meters == recorded[2].scanMeters,
                    "Editing the same check from the original plan changed its provenance")
        try require(try JSONDecoder().decode([DimensionCheck].self, from: JSONEncoder().encode(recorded)) == recorded,
                    "Saving checks discarded plan source or lengths")
        let csv = DimensionCheck.csv(recorded).components(separatedBy: "\r\n")
        try require(csv.count == 5 && csv[0].hasSuffix(",reference_plan") && csv[1].hasSuffix(",unrecorded") &&
                    csv[2].hasSuffix(",captured") && csv[3].hasSuffix(",aligned"),
                    "CSV did not preserve the saved plan reference for each row")
    }

    @MainActor
    private static func verify(_ originalBytes: Data) throws {
        let capturedScan = try JSONDecoder().decode(SavedScan.self, from: originalBytes)
        guard let original = capturedScan.floorPlan else { throw Failure("Fixture has no floor plan") }
        let originalIDs = original.referenceIDs
        let wallIndices = original.features.indices.filter {
            original.features[$0].kind == .wall && originalIDs[$0] != nil
        }
        guard let hidden = wallIndices.first,
              let revised = wallIndices.dropFirst().first(where: { original.features[$0].outline.count == 2 }),
              let hiddenID = originalIDs[hidden], let revisedID = originalIDs[revised] else {
            throw Failure("Fixture needs an earlier wall to hide and a later straight wall to resize")
        }

        // Use a fresh UUID for all test outputs so the capture's app package and cache stay untouched.
        let scan = SavedScan(id: UUID(), date: capturedScan.date, triangles: capturedScan.triangles,
                             floorPlan: original, issue: capturedScan.issue, recordedFrames: capturedScan.recordedFrames)
        let files = FileManager.default
        let cacheRoot = URL.cachesDirectory.appending(path: "EditedPlans").appending(path: scan.id.uuidString)
        _ = try SavedScan.beginRecording(id: scan.id)
        defer {
            try? files.removeItem(at: scan.directory)
            try? files.removeItem(at: cacheRoot)
            try? files.removeItem(at: URL.cachesDirectory.appending(path: "WallRescanPlans").appending(path: scan.id.uuidString))
        }
        let source = scan.directory.appending(path: "Scan.json")
        try originalBytes.write(to: source)
        let capturedAudit = DimensionFeature.choices(in: scan.floorPlan)
        let originalURL = try requireValue(scan.preparePDF(showFurniture: false), "Captured plan PDF is missing")
        let originalPDFBytes = try Data(contentsOf: originalURL)
        let reviewedPDF = try requireValue(scan.preparePDF(showFurniture: false, rescanWallIDs: [hiddenID, revisedID]),
                                           "Missing reviewed PDF")
        let reviewedText = try pdfText(at: reviewedPDF)
        try require(reviewedPDF != originalURL && reviewedText.table.contains("\(hiddenID) Wall · Rescan") &&
                    reviewedText.table.contains("\(revisedID) Wall · Rescan"), "Reopened captured PDF lost the rescan flags")
        try require(scan.preparePDF(showFurniture: false, rescanWallIDs: [revisedID, hiddenID]) == reviewedPDF &&
                    scan.preparePDF(showFurniture: false, rescanWallIDs: [hiddenID]) != reviewedPDF,
                    "Cached review PDF does not match the visible flag set")

        let baseline = PlanEditStore.load(original: original, directory: scan.directory)
        try require(!baseline.hasEdits && baseline.problem == nil, "Fresh package should open in the captured state")
        let wall = original.features[revised]
        let dx = wall.outline[1].x - wall.outline[0].x
        let dy = wall.outline[1].y - wall.outline[0].y
        let measured = RoomGeometry.length(of: wall.outline)
        let newLength = measured + 1.25
        func key(at index: Int) -> String {
            if let identifier = original.features[index].identifier,
               original.features.filter({ $0.identifier == identifier }).count == 1 {
                return identifier.uuidString
            }
            return "feature-\(index)"
        }
        var changes = [
            key(at: hidden): PlanFeatureEdit(isHidden: true),
            key(at: revised): PlanFeatureEdit(endOffset: CGPoint(x: dx / measured * 1.25, y: dy / measured * 1.25))
        ]
        let saved = try PlanEditStore.save(original: original, directory: scan.directory,
                                          expectedToken: baseline.changeToken, changes: changes)
        let edits = PlanEditStore.load(original: original, directory: scan.directory)
        try require(edits.hasEdits && edits.problem == nil && edits.changeToken == saved.changeToken,
                    "Export should load the saved revision")
        var expectedIDs = originalIDs
        expectedIDs.remove(at: hidden)
        try require(edits.effectivePlan.referenceIDs == expectedIDs, "Hiding one wall must preserve every surviving reference ID")
        guard let untouched = wallIndices.dropFirst().first(where: { $0 != revised }), let untouchedID = originalIDs[untouched] else {
            throw Failure("Fixture needs an untouched wall for rescan review")
        }
        let review = SavedWallReview.reviewed([hiddenID: .limitedReturnEvidence, revisedID: .alignmentDisagreement,
                                              untouchedID: .alignmentDisagreement])
        let editedFlags = review.flags(in: edits.effectivePlan, original: original)
        try require(Set(editedFlags.keys) == [untouchedID], "Moved or hidden walls inherited warnings about their captured positions")
        let editedReviewPDF = try scan.editedPDF(plan: edits.effectivePlan, revision: edits.changeToken, showFurniture: false,
                                                 rescanWallIDs: Set(editedFlags.keys))
        let reviewedRows = try pdfText(at: editedReviewPDF).table
        try require(reviewedRows.contains("\(untouchedID) Wall · Rescan") && !reviewedRows.contains("\(revisedID) Wall · Rescan"),
                    "Edited review PDF carried over stale wall flags")
        let effectiveAudit = DimensionFeature.choices(in: edits.effectivePlan)
        let editedWall = try requireValue(effectiveAudit.first { $0.id == revisedID }, "Revised wall ID is missing")
        try require(abs(editedWall.scanMeters - Double(newLength)) < 1e-9, "Effective wall length did not reflect its endpoint")

        let editedURL = try scan.editedPDF(plan: edits.effectivePlan, revision: edits.changeToken, showFurniture: false)
        let furnishedURL = try scan.editedPDF(plan: edits.effectivePlan, revision: edits.changeToken, showFurniture: true)
        let expectedFolder = cacheRoot.appending(path: edits.changeToken).standardizedFileURL.path
        try require(editedURL.deletingLastPathComponent().standardizedFileURL.path == expectedFolder &&
                    furnishedURL.deletingLastPathComponent().standardizedFileURL.path == expectedFolder &&
                    editedURL != furnishedURL, "Edited PDF cache should separate revisions and furniture variants")
        let capturedPDF = try pdfText(at: originalURL)
        let editedPDF = try pdfText(at: editedURL)
        let furnishedPDF = try pdfText(at: furnishedURL)
        try require(capturedPDF.cover.contains("Room floor plan") && capturedPDF.cover.contains("Scan estimates in meters")
                    && capturedPDF.table.contains("Scan measurements"), "Captured PDF lost its source labels")
        try require(editedPDF.cover.contains("Edited room floor plan")
                    && editedPDF.cover.contains("Plan includes manual corrections in meters")
                    && editedPDF.table.contains("Edited plan measurements"), "Edited PDF needs searchable correction labels")
        try require(!editedPDF.cover.contains("Dashed furniture outlines") &&
                    furnishedPDF.cover.contains("Dashed furniture outlines"), "Furniture variants should render distinct legends")
        try require(capturedPDF.table.contains("\(hiddenID) Wall") && !editedPDF.table.contains("\(hiddenID) Wall"),
                    "Only the captured PDF should list the hidden wall")
        try require(capturedPDF.table.contains("\(revisedID) Wall \(FloorPlan.metric(measured))")
                    && editedPDF.table.contains("\(revisedID) Wall \(FloorPlan.metric(newLength))"),
                    "Searchable measurement rows should retain the wall ID and report the corresponding length")

        let sentinel = Date(timeIntervalSince1970: 1_000_000_000)
        try files.setAttributes([.modificationDate: sentinel], ofItemAtPath: editedURL.path)
        let cached = try scan.editedPDF(plan: edits.effectivePlan, revision: edits.changeToken, showFurniture: false)
        try require(cached == editedURL && cached.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == sentinel,
                    "Repeated export of a revision should reuse its PDF")
        changes[key(at: revised)] = PlanFeatureEdit(endOffset: CGPoint(x: dx / measured * 2.5, y: dy / measured * 2.5))
        let next = try PlanEditStore.save(original: original, directory: scan.directory, expectedToken: edits.changeToken, changes: changes)
        let nextURL = try scan.editedPDF(plan: next.effectivePlan, revision: next.changeToken, showFurniture: false)
        try require(nextURL != editedURL && pdfText(at: nextURL).table.contains("\(revisedID) Wall \(FloorPlan.metric(measured + 2.5))"),
                    "A new revision should produce a new PDF with its own measurement")

        let reloadedBytes = try Data(contentsOf: source)
        let reloadedOriginal = try JSONDecoder().decode(SavedScan.self, from: reloadedBytes)
        let audited = DimensionFeature.choices(in: reloadedOriginal.floorPlan)
        try require(audited.map(\.id) == capturedAudit.map(\.id) &&
                    audited.map(\.scanMeters) == capturedAudit.map(\.scanMeters) &&
                    audited.map(\.outline) == capturedAudit.map(\.outline), "Audit should keep captured IDs, lengths and outlines")
        try require(audited.contains { $0.id == hiddenID } &&
                    audited.first { $0.id == revisedID }?.scanMeters == Double(measured), "Audit should use captured measurements")
        try require(scan.preparePDF(showFurniture: false) == originalURL &&
                    reloadedBytes == originalBytes && Data(contentsOf: originalURL) == originalPDFBytes,
                    "Edits and edited exports must preserve captured scan and PDF bytes")
    }

    private static func pdfText(at url: URL) throws -> (cover: String, table: String) {
        let document = try requireValue(PDFDocument(url: url), "PDFKit could not open the export")
        let cover = try requireValue(document.page(at: 0)?.string, "PDF cover has no searchable text")
        try require(document.pageCount > 1, "PDF is missing measurement pages")
        let table = (1..<document.pageCount).compactMap { document.page(at: $0)?.string }.joined(separator: "\n")
        func normalized(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        return (normalized(cover), normalized(table))
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    private static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw Failure(message) }
    }

    private static func requireValue<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw Failure(message) }
        return value
    }
}
