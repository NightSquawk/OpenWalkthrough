import PDFKit
import SceneKit
import SwiftUI
import UIKit
import simd

@main
struct PlanHeightSelectionRegression {
    @MainActor
    static func main() throws {
        let corners = [CGPoint(x: 0, y: 0), CGPoint(x: 4, y: 0), CGPoint(x: 4, y: 4), CGPoint(x: 0, y: 4)]
        let boundary = corners.indices.map { index in
            FloorPlan.Feature(outline: [corners[index], corners[(index + 1) % 4]], label: "Wall", kind: .wall,
                             bottomY: 1.25, topY: 3.75, wallTopIsLevel: true)
        }
        let legacy = FloorPlan.Feature(outline: [CGPoint(x: 5, y: 1), CGPoint(x: 7, y: 1)], label: "Wall", kind: .wall)
        let slope = FloorPlan.Feature(outline: [CGPoint(x: 5, y: 3), CGPoint(x: 7, y: 3)], label: "Wall", kind: .wall,
                                      bottomY: 1.25, topY: 4.25, wallTopIsLevel: false)
        let references: [String?] = ["W31", "W17", "W24", "W8", "W90", "W52"]
        let invalid = FloorPlan.FloorPolygon(outline: [], elevation: 0)
        let upper = FloorPlan.FloorPolygon(outline: corners, elevation: 4.5)
        let lower = FloorPlan.FloorPolygon(outline: corners, elevation: 1.25)
        let saved = FloorPlan(features: boundary + [legacy, slope], floorPolygons: [invalid, lower, upper], referenceIDs: references)
        let plan = try JSONDecoder().decode(FloorPlan.self, from: JSONEncoder().encode(saved))
        let shell = RoomShell(plan: plan)
        let navigation = ModelNavigation(), view = PlanSceneView(navigation: navigation)
        view.frame = CGRect(x: 0, y: 0, width: 240, height: 240)
        view.layoutIfNeeded()
        let coordinator = RoomShellScene.Coordinator()
        coordinator.update(shell: shell, in: view)
        let root = view.scene!.rootNode
        precondition(root.childNode(withName: "floor/0", recursively: true) == nil)
        let target = CGPoint(x: 2.25, y: 1.75)
        let x = Float(target.x), z = Float(target.y)
        var picked: PlanHeightSelection?
        view.onSelect = { picked = $0 }

        // A screen hit on a wall panel resolves its parent reference, even after a saved edit
        // has filtered or reordered walls. The SceneKit mesh leaf has no wall name itself.
        view.pointOfView!.simdPosition = SIMD3(2, 2.5, 2)
        view.pointOfView!.simdLook(at: SIMD3(2, 2.5, 0))
        SCNTransaction.flush()
        _ = view.snapshot()
        let options: [SCNHitTestOption: Any] = [.searchMode: SCNHitTestSearchMode.closest.rawValue, .backFaceCulling: false]
        let segmentOptions = Dictionary(uniqueKeysWithValues: options.map { ($0.key.rawValue, $0.value) })
        guard let wall = view.hitTest(CGPoint(x: view.bounds.midX, y: view.bounds.midY), options: options).first else {
            fatalError("Recorded wall is missing from the viewport")
        }
        precondition(wall.node.name == nil)
        view.inspectSurface(wall)
        precondition(picked == .wall("W31"))

        // Fire two rays at the same X/Z from different elevations. Floor indices must refer
        // to the original polygons, including the unusable polygon that precedes them.
        for (height, index) in [(Float(6), 2), (Float(3), 1)] {
            let a = SCNVector3(x, height, z), b = SCNVector3(x, height - 3, z)
            let hit = root.hitTestWithSegment(from: a, to: b, options: segmentOptions).first!
            view.inspectSurface(hit)
            guard case let .floor(foundIndex, point) = picked else { fatalError("Tap missed a measured floor") }
            precondition(foundIndex == index && hypot(point.x - target.x, point.y - target.y) < 0.001)
            precondition(abs(Double(hit.worldCoordinates.y) - plan.floorPolygons[index].elevation) < 0.005)
        }
        let line = root.childNode(withName: "wall/W90", recursively: true)!
        let legacyHit = line.hitTestWithSegment(from: SCNVector3(6, 3, 1), to: SCNVector3(6, 0, 1), options: segmentOptions).first!
        view.inspectSurface(legacyHit)
        precondition(picked == .wall("W90") && shell.features.last(where: { $0.reference == "W90" })?.height == nil)

        let inference = FloorPlan(features: boundary)
        coordinator.update(shell: RoomShell(plan: inference), in: view)
        SCNTransaction.flush()
        _ = view.snapshot()
        precondition(root.childNode(withName: "floor/2", recursively: true) == nil)
        let openArea = root.hitTestWithSegment(from: SCNVector3(x, 3, z), to: SCNVector3(x, 0, z), options: segmentOptions).first!
        view.inspectSurface(openArea)
        precondition(picked == .inferredFloor, "Unexpected inferred floor hit \(String(describing: picked))")
        let top = root.childNode(withName: "inferred-ceiling", recursively: true)!
        let marker = top.childNodes.first!.worldPosition
        let ceilingHit = top.hitTestWithSegment(from: SCNVector3(marker.x, marker.y + 0.4, marker.z),
                                                to: SCNVector3(marker.x, marker.y - 0.4, marker.z), options: segmentOptions).first!
        view.inspectSurface(ceilingHit)
        precondition(picked == .inferredCeiling)

        // The inspector is the same code for menu and touch selection. Render it to a PDF
        // to inspect the actual displayed label, distance, units and rescan warning.
        let context = PlanHeightContext(visiblePlan: plan, measuredPlan: nil, raw: nil, uncertainWalls: ["W31"])
        let wallText = inspectorText(context, .wall("W31"))
        precondition(wallText.contains("W31") && wallText.contains("Recorded wall height") && wallText.contains("\(FloorPlan.metric(2.5)) (8 ft 2 in)"), wallText)
        precondition(wallText.contains("flagged for rescan"), wallText)
        let slopeText = inspectorText(context, .wall("W52"))
        precondition(slopeText.contains("Recorded vertical span") && slopeText.contains(FloorPlan.metric(3)), slopeText)
        let missingText = inspectorText(context, .wall("W90"))
        precondition(missingText.contains("Wall height unavailable"), missingText)
        let inferred = PlanHeightContext(visiblePlan: inference, measuredPlan: nil, raw: nil, uncertainWalls: [])
        let unavailable = inspectorText(context, .floor(2, target))
        precondition(unavailable.contains("Clearance unavailable"), unavailable)
        let inferredFloor = inspectorText(inferred, .inferredFloor)
        precondition(inferredFloor.contains("Inferred floor outline") && inferredFloor.contains("recorded floor surface"), inferredFloor)
        let inferredText = inspectorText(inferred, .inferredCeiling)
        precondition(inferredText.contains("Estimated ceiling height") && inferredText.contains("boundary wall tops"), inferredText)
        print("Saved 3D plan SceneKit wall/floor picks, stable references, multilevel hits and rendered height readouts passed.")
    }

    @MainActor
    private static func inspectorText(_ context: PlanHeightContext, _ selection: PlanHeightSelection) -> String {
        let inspector = PlanHeightInspector(context: context, selection: .constant(selection))
            .environment(\.locale, Locale(identifier: "en_US"))
            .frame(width: 540).padding()
        let renderer = ImageRenderer(content: inspector)
        let output = NSMutableData()
        renderer.render { size, render in
            var box = CGRect(origin: .zero, size: size)
            let pdf = CGContext(consumer: CGDataConsumer(data: output)!, mediaBox: &box, nil)!
            pdf.beginPDFPage(nil)
            render(pdf)
            pdf.endPDFPage()
            pdf.closePDF()
        }
        let text = PDFDocument(data: output as Data)?.string ?? ""
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
