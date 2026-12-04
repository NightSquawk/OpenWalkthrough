import PDFKit
import SwiftUI
import UIKit
import simd

@main
struct StoreyPlanRenderingRegression {
    static func rectangle(_ x: CGFloat, _ z: CGFloat, _ width: CGFloat, _ length: CGFloat) -> [CGPoint] {
        [CGPoint(x: x, y: z), CGPoint(x: x + width, y: z),
         CGPoint(x: x + width, y: z + length), CGPoint(x: x, y: z + length)]
    }

    @MainActor
    static func stairPixels(_ page: StoreyPlanPage) -> Set<Int> {
        let width = 390, height = 360
        let drawing = FloorDrawing(plan: page.plan, showFurniture: false, stairs: page.stairs, mapFrame: page.frame)
            .frame(width: CGFloat(width), height: CGFloat(height))
        let renderer = ImageRenderer(content: drawing)
        renderer.scale = 1
        let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                               space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
        bitmap.draw(renderer.uiImage!.cgImage!, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = bitmap.data!.assumingMemoryBound(to: UInt8.self)
        return Set((0..<width * height).filter { i in
            let p = pixels + i * 4
            return Int(p[1]) > Int(p[0]) + 40 && Int(p[1]) > Int(p[2]) + 8
        })
    }

    @MainActor
    static func main() throws {
        let lower = StairEvidence.Floor(outline: rectangle(0, 0, 7, 4), elevation: -1.4)
        let upper = StairEvidence.Floor(outline: rectangle(0, 0, 7, 4), elevation: 1.6)
        let flight = StairEvidence.Stair(id: UUID(), outline: rectangle(1.5, 0.4, 1.1, 3.2), bottom: -1.4, top: 1.6)
        let wallLine = [CGPoint.zero, CGPoint(x: 7, y: 0)]
        let wall = FloorPlan.Feature(outline: wallLine, label: "Wall", kind: .wall,
                                     bottomY: -1.4, topY: 1.5, identifier: UUID())
        let upperWall = FloorPlan.Feature(outline: wallLine, label: "Wall", kind: .wall,
                                          bottomY: 1.6, topY: 4.4, identifier: UUID())
        let window = FloorPlan.Feature(outline: [CGPoint(x: 4, y: 0), CGPoint(x: 5, y: 0)], label: "Window",
                                       kind: .window, identifier: UUID(), parentIdentifier: upperWall.identifier)
        let stair = FloorPlan.Feature(outline: flight.outline, label: "Stairs", kind: .object, bottomY: flight.bottom,
                                      topY: flight.top, identifier: flight.id)
        let counter = FloorPlan.Feature(outline: rectangle(4, 1, 1, 2), label: "Counter", kind: .object,
                                        bottomY: -1.35, topY: -0.4)
        let legacyWall = FloorPlan.Feature(outline: [CGPoint(x: 2, y: 2), CGPoint(x: 3, y: 2)], label: "Wall", kind: .wall)
        let features = [wall, upperWall, window, stair, counter, legacyWall]
        let plan = FloorPlan(features: features, floorPolygons: [lower, upper].map { .init(outline: $0.outline, elevation: $0.elevation) })
        let map = StairEvidence.analyze(floors: [lower, upper], stairs: [flight], path: [])
        let pages = StoreyPlanPage.pages(plan: plan, map: map)
        precondition(pages.map(\.title) == ["Level 1", "Level 2", "Unassigned"])
        precondition(pages[0].plan.referenceIDs == ["W1", "F2"] && pages[1].plan.referenceIDs == ["W2", "WN1"])
        precondition(pages[0].stairs.map(\.label) == ["Stairs up"] && pages[1].stairs.map(\.label) == ["Stairs down"])
        precondition(pages[0].frame.bounds == pages[1].frame.bounds && pages[0].frame.angle == pages[1].frame.angle)
        precondition(pages[1].plan.floorPolygons.map(\.elevation) == [1.6] && pages[1].detail.contains("3.00 m"))
        precondition(pages[2].plan.referenceIDs == ["W3"] && pages[2].stairs.isEmpty)

        let a = stairPixels(pages[0]), b = stairPixels(pages[1])
        precondition(a.count > 150 && b.count > 150 && a.intersection(b).count > min(a.count, b.count) / 2,
                     "The staircase must appear in the same place with furniture hidden on both floors")
        let possible = StairEvidence.analyze(floors: [lower], stairs: [flight], path: [])
        let pending = StoreyPlanPage.pages(plan: plan, map: possible)
        precondition(pending[1].detail.contains("Scan the landing") && pending[1].plan.features.isEmpty)
        precondition(pending[1].plan.floorPolygons.isEmpty && pending[1].stairs.count == 1 && pending[1].detail.contains("Possible"))
        precondition(!pending[0].stairs[0].label.contains("Stairs up"))
        let shifted = FloorPlan.Feature(outline: flight.outline.map { CGPoint(x: $0.x + 0.5, y: $0.y) },
                                        label: stair.label, kind: .object, bottomY: flight.bottom, topY: flight.top, identifier: flight.id)
        let moved = FloorPlan(features: [wall, shifted])
        precondition(StoreyPlanPage.pages(plan: moved, map: possible)[0].stairs.first?.outline == shifted.outline)
        let hidden = FloorPlan(features: [wall], floorPolygons: plan.floorPolygons)
        precondition(StoreyPlanPage.pages(plan: hidden, map: possible).isEmpty)
        let single = StairEvidence.analyze(floors: [lower], stairs: [], path: [])
        precondition(StoreyPlanPage.pages(plan: plan, map: single).isEmpty)
        let separated = StairEvidence.analyze(floors: [lower, upper], stairs: [], path: [])
        precondition(StoreyPlanPage.pages(plan: hidden, map: separated).map(\.title) == ["Level 1", "Level 2"])
        let third = StairEvidence.Floor(outline: upper.outline, elevation: 4.6)
        let secondFlight = StairEvidence.Stair(id: UUID(), outline: flight.outline, bottom: 1.6, top: 4.6)
        let secondStair = FloorPlan.Feature(outline: flight.outline, label: "Stairs", kind: .object, bottomY: 1.6,
                                            topY: 4.6, identifier: secondFlight.id)
        let stacked = StairEvidence.analyze(floors: [lower, upper, third], stairs: [flight, secondFlight], path: [])
        let allLevels = StoreyPlanPage.pages(plan: .init(features: [stair, secondStair]), map: stacked)
        precondition(allLevels.map { $0.stairs.count } == [1, 2, 1])
        precondition(Set(allLevels[1].stairs.map(\.label)) == ["Stairs up", "Stairs down"])
        precondition(allLevels[0].stairs.map(\.id) == [flight.id] && allLevels[2].stairs.map(\.id) == [secondFlight.id])
        precondition(Set(allLevels[1].stairs.map(\.id)) == [flight.id, secondFlight.id])
        precondition(pages[0].stairs.first?.reference == "F1" && pages[1].stairs.first?.reference == "F1")
        func tappedFlights(_ page: StoreyPlanPage) -> Set<UUID> {
            let renderer = PlanDrawing(plan: page.plan, showFurniture: false, showLowConfidenceFurniture: false,
                                       stairs: page.stairs, mapFrame: page.frame)
            let size = CGSize(width: 390, height: 360)
            var ids = Set<UUID>()
            for y in stride(from: 10, to: 350, by: 10) {
                for x in stride(from: 10, to: 380, by: 10) {
                    if let id = renderer.stair(at: CGPoint(x: x, y: y), size: size) { ids.insert(id) }
                }
            }
            return ids
        }
        precondition(tappedFlights(allLevels[0]) == [flight.id] && tappedFlights(allLevels[2]) == [secondFlight.id])
        precondition(tappedFlights(allLevels[1]).isEmpty, "Stacked footprints require an explicit flight selection")
        let detached = StairEvidence.Link(stair: flight, lower: nil, upper: nil, isConfirmed: false)
        let floating = StoreyPlanPage.pages(plan: .init(features: [wall, stair]),
                                             map: .init(levels: [map.levels[0]], links: [detached]))
        precondition(floating.map { $0.stairs.count } == [0, 1] && floating[1].title == "Unassigned")
        print("PASS storey filtering, stable references, shared stair registration, pending landing, and manual stair edits")

        let snapshot = StairScanSnapshot(document: .init(plan: plan, path: StairCameraPath()))
        let liveLevels = MiniMapDrawing.levels(for: snapshot)
        let mini = WalkthroughMiniMapState()
        let currentRoom = MiniMapDrawing(plan: plan)
        precondition(liveLevels.count == 2 && !currentRoom.stairs.isEmpty && !currentRoom.crossbars.isEmpty)
        mini.setDrawing(currentRoom)
        mini.setLevels(liveLevels)
        func updateCamera(eye: Float, time: Double) {
            var transform = matrix_identity_float4x4
            transform.columns.3 = SIMD4(2, eye, 1.5, 1)
            mini.updateCamera(transform, at: time)
        }
        updateCamera(eye: 0.1, time: 1)
        precondition(mini.status == "Level 1" && !mini.drawing.stairs.isEmpty && mini.drawing.apertures.isEmpty)
        mini.setDrawing(currentRoom)
        precondition(mini.drawing.apertures.isEmpty, "RoomPlan updates must preserve the camera's current level")
        updateCamera(eye: 1.55, time: 2)
        precondition(mini.status == "Finding level" && !mini.drawing.stairs.isEmpty && mini.drawing.walls.isEmpty)
        updateCamera(eye: 3.1, time: 3)
        precondition(mini.status == "Level 2" && !mini.drawing.apertures.isEmpty && !mini.drawing.stairs.isEmpty)
        mini.clearCamera()
        precondition(mini.status == "Finding position")
        mini.reset()
        precondition(mini.drawing.isEmpty && mini.pose == nil)
        mini.setDrawing(currentRoom)
        updateCamera(eye: 0.1, time: 0)
        precondition(mini.status == nil && !mini.drawing.stairs.isEmpty)
        print("PASS live staircase footprint, ascending camera, level-specific apertures, tracking loss and segment reset")

        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let output = temporary.appending(path: "measured.pdf")
        try writeStoreyPDF(pages, to: output, showFurniture: false, edited: true, rescanWallIDs: ["W2"])
        let document = PDFDocument(url: output)!
        func text(_ page: Int) -> String {
            document.page(at: page)!.string!.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        precondition(document.pageCount == 6)
        precondition(text(0).contains("Level 1 · Edited room floor plan") && text(0).contains("Stairs up"))
        precondition(text(1).contains("W1 Wall") && !text(1).contains("Rescan"))
        precondition(text(2).contains("Level 2 · Edited room floor plan") && text(2).contains("Stairs down"))
        precondition(text(3).contains("Level 2 · Edited plan measurements") && text(3).contains("W2 Wall · Rescan"))
        precondition(text(4).contains("Unassigned") && text(5).contains("W3 Wall"))
        let pendingPDF = temporary.appending(path: "possible.pdf")
        try writeStoreyPDF(pending, to: pendingPDF, showFurniture: true)
        precondition(PDFDocument(url: pendingPDF)?.string?.contains("Scan the landing") == true)
        print("PASS searchable storey PDF, map/measurement page order, possible level and rescan labels")
    }
}
