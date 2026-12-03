import ARKit
import Metal
import RealityKit
import SceneKit
import SwiftUI
import UIKit
import simd

private let measuredMeshTint = UIColor(red: 0.03, green: 0.90, blue: 0.76, alpha: 1)
private let livePhotoTint = UIColor(red: 1, green: 0.73, blue: 0.16, alpha: 1)

struct LiveCoverageLegend: View {
    let guidance: ScanController.GapGuidance
    let showSamples: Bool
    let showMesh: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label("Pink crosses · needs a photo", systemImage: "xmark")
                .labelStyle(ShellLegendStyle(color: .pink))
            if showMesh {
                Label("Teal mesh · measured by LiDAR", systemImage: "square.grid.3x3")
                    .labelStyle(ShellLegendStyle(color: Color(uiColor: measuredMeshTint)))
            }
            if showSamples {
                Label("Amber dots · saved photo samples", systemImage: "diamond.fill")
                    .labelStyle(ShellLegendStyle(color: Color(uiColor: livePhotoTint)))
            }
            Text(guidance.rawValue)
                .foregroundStyle(.white.opacity(0.86))
        }
        .font(.caption)
        .foregroundStyle(.white)
        .padding(8)
        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }

}

/// Keeps a small number of world-anchored models for the committed photo depth samples.
@MainActor
final class LiveCoverageRenderer {
    private static let patchesPerModel = 768
    private weak var view: ARView?
    private let root = AnchorEntity(world: SIMD3<Float>.zero)
    private let material = UnlitMaterial(color: livePhotoTint)
    private var rootAdded = false
    private var currentPatches: [LiveCoveragePatch] = []
    private var currentModel: ModelEntity?

    init(view: ARView) { self.view = view }

    func setVisible(_ visible: Bool) { root.isEnabled = visible }

    func append(_ patches: [LiveCoveragePatch]) {
        guard let view else { return }
        if !rootAdded {
            view.scene.addAnchor(root)
            rootAdded = true
        }
        var cursor = 0
        while cursor < patches.count {
            let end = min(cursor + Self.patchesPerModel - currentPatches.count, patches.count)
            currentPatches.append(contentsOf: patches[cursor..<end])
            updateModel()
            if currentPatches.count == Self.patchesPerModel {
                currentPatches.removeAll(keepingCapacity: true)
                currentModel = nil
            }
            cursor = end
        }
    }

    func reset() {
        root.children.removeAll()
        if rootAdded { view?.scene.removeAnchor(root) }
        rootAdded = false
        root.isEnabled = false
        currentPatches.removeAll()
        currentModel = nil
    }

    private func updateModel() {
        var positions: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        positions.reserveCapacity(currentPatches.count * 4)
        indices.reserveCapacity(currentPatches.count * 6)
        for patch in currentPatches {
            let reference: SIMD3<Float> = abs(patch.normal.y) < 0.9 ? SIMD3(0, 1, 0) : SIMD3(1, 0, 0)
            let across = simd_normalize(simd_cross(reference, patch.normal)) * 0.028
            let up = simd_normalize(simd_cross(patch.normal, across)) * 0.028
            // Offset slightly toward the recording camera so the measured mesh stays visible between patches.
            let center = patch.position + patch.normal * 0.018
            let first = UInt32(positions.count)
            positions += [center + across, center + up, center - across, center - up]
            indices += [first, first + 1, first + 2, first, first + 2, first + 3]
        }
        var descriptor = MeshDescriptor(name: "Live recorded photo coverage")
        descriptor.positions = MeshBuffers.Positions(positions)
        descriptor.primitives = .triangles(indices)
        guard let mesh = try? MeshResource.generate(from: [descriptor]) else { return }
        let model = ModelComponent(mesh: mesh, materials: [material])
        if let currentModel {
            currentModel.model = model
        } else {
            let entity = ModelEntity()
            entity.model = model
            root.addChild(entity)
            currentModel = entity
        }
    }
}

struct RoomShellView: View {
    private let shell: RoomShell
    @StateObject private var navigation = ModelNavigation()
    private let expanded: Bool
    private let heights: PlanHeightContext?
    @State private var selection: PlanHeightSelection?

    init(plan: FloorPlan, expanded: Bool = false, heights: PlanHeightContext? = nil) {
        shell = RoomShell(plan: plan)
        self.expanded = expanded
        self.heights = heights
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if heights == nil { Text("Simplified room").font(.headline) }
            if shell.points.isEmpty {
                Text("Room geometry will appear here as it is detected.")
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                RoomShellScene(shell: shell, navigation: navigation, selection: selection) { target in
                    if heights != nil { selection = target }
                }
                    .overlay(alignment: .topTrailing) { ModelNavigationControls(navigation: navigation) }
                    .frame(minHeight: expanded ? 200 : 180, maxHeight: expanded ? .infinity : 250)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel("Interactive 3D room model")
                if let heights {
                    PlanHeightInspector(context: heights, selection: $selection)
                } else {
                    Text("Tap a surface to focus. Drag to orbit or use two fingers to pan.")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.75))
                }
                if heights == nil || expanded {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), alignment: .leading)], alignment: .leading) {
                        ForEach(shell.legend) { key in
                            Label(key.rawValue, systemImage: "circle.fill")
                                .font(.caption)
                                .labelStyle(ShellLegendStyle(color: Color(uiColor: key.color)))
                        }
                    }
                }
                if shell.features.contains(where: { $0.height == nil }) {
                    Text("Features without recorded heights appear as flat outlines.")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
        }
        .padding(12)
        .foregroundStyle(.white)
        .background(Color(red: 0.07, green: 0.09, blue: 0.13), in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct ShellLegendStyle: LabelStyle {
    let color: Color

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 8)).foregroundStyle(color)
            configuration.title
        }
    }
}

private enum ShellKey: String, Identifiable {
    case wall = "Walls"
    case door = "Doors"
    case window = "Windows"
    case opening = "Openings"
    case object = "Objects"
    case floor = "Detected floor"
    case inferredFloor = "Inferred floor"
    case ceiling = "Inferred ceiling"

    var id: Self { self }

    var color: UIColor {
        switch self {
        case .wall: return UIColor(red: 0.70, green: 0.77, blue: 0.87, alpha: 1)
        case .door: return .systemOrange
        case .window: return .systemCyan
        case .opening: return .systemYellow
        case .object: return .systemGreen
        case .floor: return UIColor(red: 0.30, green: 0.51, blue: 0.72, alpha: 1)
        case .inferredFloor, .ceiling: return UIColor(red: 0.68, green: 0.46, blue: 0.83, alpha: 1)
        }
    }
}

private struct RoomShell: Equatable {
    struct Feature: Equatable {
        let key: ShellKey
        let outline: [SIMD2<Float>]
        let height: ClosedRange<Float>?
        let identifier: UUID?
        let parentIdentifier: UUID?
        let reference: String?
    }

    struct DetectedFloor: Equatable {
        let index: Int
        let outline: [SIMD2<Float>]
        let elevation: Float
    }

    let features: [Feature]
    let floors: [DetectedFloor]
    let footprint: [SIMD2<Float>]
    let floor: Float?
    let ceiling: Float?
    let floorKey: ShellKey

    init(plan: FloorPlan) {
        features = zip(plan.features, plan.referenceIDs).compactMap { feature, reference in
            let key: ShellKey
            switch feature.kind {
            case .wall: key = .wall
            case .door: key = .door
            case .window: key = .window
            case .opening: key = .opening
            case .object: key = .object
            }
            let outline = Self.finitePoints(feature.outline)
            guard outline.count >= (key == .object ? 3 : 2) else { return nil }
            let height: ClosedRange<Float>?
            if let lower = Self.finiteHeight(feature.bottomY),
               let upper = Self.finiteHeight(feature.topY), upper - lower > 0.001 {
                height = lower...upper
            } else {
                height = nil
            }
            return Feature(key: key, outline: outline, height: height,
                           identifier: feature.identifier, parentIdentifier: feature.parentIdentifier, reference: reference)
        }
        floors = plan.floorPolygons.enumerated().compactMap { index, polygon in
            guard let elevation = Self.finiteHeight(polygon.elevation),
                  let outline = RoomGeometry.floorOutline(polygon.outline) else { return nil }
            let points = Self.finitePoints(outline)
            guard points.count >= 3 else { return nil }
            return DetectedFloor(index: index, outline: points, elevation: elevation)
        }
        let geometry = plan.roomGeometry
        footprint = Self.finitePoints(geometry.footprint)
        floor = footprint.count < 3 ? nil : Self.finiteHeight(geometry.floorY)
        ceiling = footprint.count < 3 ? nil : Self.finiteHeight(geometry.ceilingY)
        floorKey = geometry.floorIsInferred ? .inferredFloor : .floor
    }

    private static func finitePoints(_ points: [CGPoint]) -> [SIMD2<Float>] {
        let converted = points.map { SIMD2(Float($0.x), Float($0.y)) }
        return converted.allSatisfy { $0.x.isFinite && $0.y.isFinite } ? converted : []
    }

    private static func finiteHeight(_ height: Double?) -> Float? {
        guard let height else { return nil }
        let value = Float(height)
        return value.isFinite ? value : nil
    }

    var legend: [ShellKey] {
        let featureKeys = Set(features.map(\.key))
        var keys = [ShellKey.wall, .door, .window, .opening, .object].filter { featureKeys.contains($0) }
        if floor != nil { keys.append(floorKey) }
        if ceiling != nil { keys.append(.ceiling) }
        return keys
    }

    var outlineY: Float {
        (floor ?? features.compactMap { $0.height?.lowerBound }.min() ?? 0) + 0.02
    }

    var points: [SIMD3<Float>] {
        let outlineY = outlineY
        var points = features.flatMap { feature in
            feature.outline.flatMap { point in
                let base = SIMD3(point.x, feature.height?.lowerBound ?? outlineY, point.y)
                guard let top = feature.height?.upperBound else { return [base] }
                return [base, SIMD3(point.x, top, point.y)]
            }
        }
        for height in [floor, ceiling].compactMap({ $0 }) {
            points += footprint.map { SIMD3($0.x, height, $0.y) }
        }
        for floor in floors {
            points += floor.outline.map { SIMD3($0.x, floor.elevation, $0.y) }
        }
        return points
    }
}

private struct RoomShellScene: UIViewRepresentable {
    let shell: RoomShell
    let navigation: ModelNavigation
    let selection: PlanHeightSelection?
    let onSelect: (PlanHeightSelection?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PlanSceneView {
        let view = PlanSceneView(navigation: navigation)
        view.backgroundColor = UIColor(red: 0.07, green: 0.09, blue: 0.13, alpha: 1)
        view.autoenablesDefaultLighting = true
        view.antialiasingMode = .multisampling4X
        return view
    }

    func updateUIView(_ view: PlanSceneView, context: Context) {
        view.onSelect = onSelect
        context.coordinator.update(shell: shell, in: view)
        context.coordinator.select(selection, in: shell)
    }

    @MainActor
    final class Coordinator {
        private var previousShell: RoomShell?
        private var content: SCNNode?
        private var selected: PlanHeightSelection?
        private var markedMaterials: [SCNMaterial] = []
        private var floorMarker: SCNNode?

        func update(shell: RoomShell, in view: ModelSceneView) {
            guard previousShell != shell, let root = view.scene?.rootNode else { return }
            previousShell = shell
            let replacement = RoomShellGeometry(shell: shell).makeNode()
            content?.removeFromParentNode()
            root.addChildNode(replacement)
            content = replacement
            selected = nil
            markedMaterials.removeAll()
            floorMarker = nil

            let points = shell.points
            guard let first = points.first else { return }
            var lower = first
            var upper = first
            for point in points.dropFirst() {
                lower = simd_min(lower, point)
                upper = simd_max(upper, point)
            }
            let target = (lower + upper) / 2
            let radius = max(simd_distance(lower, upper) / 2, 0.35)
            view.setRoom(center: target, radius: radius)
        }

        func select(_ target: PlanHeightSelection?, in shell: RoomShell) {
            guard selected != target, let content else { return }
            selected = target
            for material in markedMaterials { material.emission.contents = UIColor.black }
            markedMaterials.removeAll()
            floorMarker?.removeFromParentNode()
            floorMarker = nil
            switch target {
            case .wall(let id):
                // One captured curved wall can consist of several named segment nodes.
                for wall in content.childNodes where wall.name == "wall/\(id)" {
                    wall.enumerateChildNodes { node, _ in
                        for material in node.geometry?.materials ?? [] {
                            material.emission.contents = UIColor.systemYellow
                            self.markedMaterials.append(material)
                        }
                    }
                }
            case let .floor(index, point):
                guard let floor = shell.floors.first(where: { $0.index == index }) else { return }
                let ring = SCNTorus(ringRadius: 0.06, pipeRadius: 0.009)
                ring.firstMaterial?.diffuse.contents = UIColor.systemYellow
                ring.firstMaterial?.lightingModel = .constant
                let node = SCNNode(geometry: ring)
                node.name = "floor/\(index)"
                node.simdPosition = SIMD3(Float(point.x), floor.elevation + 0.012, Float(point.y))
                content.addChildNode(node)
                floorMarker = node
            default: break
            }
        }
    }
}

private final class PlanSceneView: ModelSceneView {
    var onSelect: ((PlanHeightSelection?) -> Void)?

    override func inspectSurface(_ hit: SCNHitTestResult) {
        var node: SCNNode? = hit.node
        while let current = node {
            if let name = current.name {
                let point = CGPoint(x: CGFloat(hit.worldCoordinates.x), y: CGFloat(hit.worldCoordinates.z))
                if let target = PlanHeightSelection(nodeName: name, point: point) {
                    onSelect?(target)
                    return
                }
            }
            node = current.parent
        }
        onSelect?(nil)
    }
}

@MainActor
private struct RoomShellGeometry {
    private struct Edge {
        let start: SIMD2<Float>
        let axis: SIMD2<Float>
        let length: Float
        let height: ClosedRange<Float>
        let drawsStart: Bool
        let drawsEnd: Bool
        let featureID: UUID?
        let reference: String?

        init?(start: SIMD2<Float>, end: SIMD2<Float>, height: ClosedRange<Float>,
              drawsStart: Bool, drawsEnd: Bool, featureID: UUID?, reference: String?) {
            let delta = end - start
            let length = simd_length(delta)
            guard length > 0.005 else { return nil }
            self.start = start
            axis = delta / length
            self.length = length
            self.height = height
            self.drawsStart = drawsStart
            self.drawsEnd = drawsEnd
            self.featureID = featureID
            self.reference = reference
        }

        static func segments(of feature: RoomShell.Feature) -> [Self] {
            guard let height = feature.height else { return [] }
            let points = feature.outline
            return (0..<(points.count - 1)).compactMap { index in
                Self(start: points[index], end: points[index + 1], height: height,
                     drawsStart: index == 0, drawsEnd: index == points.count - 2, featureID: feature.identifier, reference: feature.reference)
            }
        }

        func point(_ offset: Float, _ y: Float) -> SCNVector3 {
            let location = start + axis * offset
            return SCNVector3(location.x, y, location.y)
        }
    }

    private struct Cutout {
        let span: ClosedRange<Float>
        let height: ClosedRange<Float>
    }

    let shell: RoomShell

    func makeNode() -> SCNNode {
        let root = SCNNode()
        for floor in shell.floors {
            let node = slab(floor.outline, bottom: floor.elevation - 0.025, top: floor.elevation, key: .floor)
            node.name = "floor/\(floor.index)"
            root.addChildNode(node)
        }
        if shell.floors.isEmpty, let floor = shell.floor {
            let node = slab(shell.footprint, bottom: floor - 0.025, top: floor, key: shell.floorKey)
            node.name = "inferred-floor"
            root.addChildNode(node)
        }
        if let ceiling = shell.ceiling {
            let points = shell.footprint.map { SCNVector3($0.x, ceiling, $0.y) }
            let node = trace(points, key: .ceiling, closed: true, dashed: true)
            node.name = "inferred-ceiling"
            root.addChildNode(node)
        }

        let walls = shell.features.filter { $0.key == .wall }.flatMap(Edge.segments)
        var cutouts = [[Cutout]](repeating: [], count: walls.count)
        for feature in shell.features where [.door, .window, .opening].contains(feature.key) {
            let parent = feature.parentIdentifier
            let hasParent = parent != nil && walls.contains { $0.featureID == parent }
            for edge in Edge.segments(of: feature) {
                var nearest: (index: Int, cutout: Cutout, distance: Float)?
                for (index, wall) in walls.enumerated() {
                    guard !hasParent || wall.featureID == parent,
                          let match = overlap(of: edge, on: wall) else { continue }
                    if hasParent {
                        cutouts[index].append(match.cutout)
                    } else if match.distance < (nearest?.distance ?? .infinity) {
                        nearest = (index, match.cutout, match.distance)
                    }
                }
                if let nearest { cutouts[nearest.index].append(nearest.cutout) }
            }
        }
        for (index, wall) in walls.enumerated() {
            let node = SCNNode()
            node.name = wall.reference.map { "wall/\($0)" }
            addWall(wall, cutouts: cutouts[index], to: node)
            root.addChildNode(node)
        }
        for feature in shell.features {
            guard let height = feature.height else {
                let points = feature.outline.map { SCNVector3($0.x, shell.outlineY, $0.y) }
                let node = trace(points, key: feature.key, closed: feature.key == .object)
                if feature.key == .wall { node.name = feature.reference.map { "wall/\($0)" } }
                root.addChildNode(node)
                continue
            }
            if feature.key == .object {
                root.addChildNode(slab(feature.outline, bottom: height.lowerBound, top: height.upperBound, key: .object))
            } else if feature.key != .wall {
                let bottom = feature.outline.map { SCNVector3($0.x, height.lowerBound, $0.y) }
                let top = feature.outline.reversed().map { SCNVector3($0.x, height.upperBound, $0.y) }
                let outline = bottom + top
                root.addChildNode(trace(outline, key: feature.key, closed: true,
                                        dashed: feature.key == .opening))
                if feature.key == .window {
                    for edge in Edge.segments(of: feature) {
                        root.addChildNode(panel(corners(edge, span: 0...edge.length, height: height),
                                                key: .window, opacity: 0.23))
                    }
                }
            }
        }
        return root
    }

    private func overlap(of edge: Edge, on wall: Edge) -> (cutout: Cutout, distance: Float)? {
        guard abs(simd_dot(wall.axis, edge.axis)) > 0.98 else { return nil }
        let a = edge.start - wall.start
        let b = a + edge.axis * edge.length
        let aProjection = simd_dot(a, wall.axis)
        let bProjection = simd_dot(b, wall.axis)
        let distance = max(simd_length(a - wall.axis * aProjection),
                           simd_length(b - wall.axis * bProjection))
        let left = max(0, min(aProjection, bProjection))
        let right = min(wall.length, max(aProjection, bProjection))
        let bottom = max(wall.height.lowerBound, edge.height.lowerBound)
        let top = min(wall.height.upperBound, edge.height.upperBound)
        guard distance <= 0.12, right - left > 0.01, top - bottom > 0.005 else { return nil }
        return (Cutout(span: left...right, height: bottom...top), distance)
    }

    private func addWall(_ wall: Edge, cutouts: [Cutout], to node: SCNNode) {
        let stops = Array(Set([0, wall.length] + cutouts.flatMap { [$0.span.lowerBound, $0.span.upperBound] })).sorted()
        for (left, right) in zip(stops, stops.dropFirst()) where right - left > 0.001 {
            let middle = (left + right) / 2
            let gaps = cutouts.filter { $0.span.contains(middle) }.map(\.height)
                .sorted { $0.lowerBound < $1.lowerBound }
            var bottom = wall.height.lowerBound
            for gap in gaps {
                if gap.lowerBound - bottom > 0.001 {
                    node.addChildNode(panel(corners(wall, span: left...right, height: bottom...gap.lowerBound),
                                            key: .wall, opacity: 0.31))
                }
                bottom = max(bottom, gap.upperBound)
            }
            if wall.height.upperBound - bottom > 0.001 {
                node.addChildNode(panel(corners(wall, span: left...right, height: bottom...wall.height.upperBound),
                                        key: .wall, opacity: 0.31))
            }
        }
        let height = wall.height
        let top = [wall.point(0, height.upperBound), wall.point(wall.length, height.upperBound)]
        node.addChildNode(trace(top, key: .wall, closed: false))
        var bottomStart: Float = 0
        let floorGaps = cutouts.filter { $0.height.lowerBound <= height.lowerBound + 0.025 }
            .map(\.span).sorted { $0.lowerBound < $1.lowerBound }
        for gap in floorGaps {
            if gap.lowerBound > bottomStart {
                node.addChildNode(trace([wall.point(bottomStart, height.lowerBound),
                                         wall.point(gap.lowerBound, height.lowerBound)], key: .wall, closed: false))
            }
            bottomStart = max(bottomStart, gap.upperBound)
        }
        if bottomStart < wall.length {
            node.addChildNode(trace([wall.point(bottomStart, height.lowerBound),
                                     wall.point(wall.length, height.lowerBound)], key: .wall, closed: false))
        }
        for (offset, shouldDraw) in [(Float.zero, wall.drawsStart), (wall.length, wall.drawsEnd)] where shouldDraw {
            node.addChildNode(trace([wall.point(offset, height.lowerBound), wall.point(offset, height.upperBound)],
                                    key: .wall, closed: false))
        }
    }

    private func corners(_ edge: Edge, span: ClosedRange<Float>, height: ClosedRange<Float>) -> [SCNVector3] {
        [edge.point(span.lowerBound, height.lowerBound), edge.point(span.upperBound, height.lowerBound),
         edge.point(span.upperBound, height.upperBound), edge.point(span.lowerBound, height.upperBound)]
    }

    private func panel(_ points: [SCNVector3], key: ShellKey, opacity: CGFloat) -> SCNNode {
        let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: points)],
                                   elements: [SCNGeometryElement(indices: [UInt16(0), 1, 2, 0, 2, 3], primitiveType: .triangles)])
        geometry.firstMaterial = material(key, opacity: opacity, flat: true)
        return SCNNode(geometry: geometry)
    }

    private func trace(_ points: [SCNVector3], key: ShellKey, closed: Bool, dashed: Bool = false) -> SCNNode {
        let root = SCNNode()
        let ends = closed ? Array(points.dropFirst()) + points.prefix(1) : Array(points.dropFirst())
        let ink = material(key, flat: true)
        for (start, end) in zip(points, ends) {
            let a = SIMD3(start.x, start.y, start.z)
            let b = SIMD3(end.x, end.y, end.z)
            let length = simd_distance(a, b)
            guard length > 0.001 else { continue }
            let direction = (b - a) / length
            let pieces = dashed ? min(80, max(1, Int(ceil(length / 0.18)))) : 1
            let period = length / Float(pieces)
            let visibleLength = dashed ? period * 0.58 : period
            for index in 0..<pieces {
                let beam = SCNBox(width: CGFloat(visibleLength), height: 0.013, length: 0.013, chamferRadius: 0)
                beam.firstMaterial = ink
                let node = SCNNode(geometry: beam)
                node.simdPosition = a + direction * (Float(index) * period + visibleLength / 2)
                node.simdOrientation = simd_quatf(from: SIMD3<Float>(1, 0, 0), to: direction)
                root.addChildNode(node)
            }
        }
        return root
    }

    private func slab(_ outline: [SIMD2<Float>], bottom: Float, top: Float, key: ShellKey) -> SCNNode {
        let path = UIBezierPath()
        path.move(to: CGPoint(x: CGFloat(outline[0].x), y: CGFloat(-outline[0].y)))
        for point in outline.dropFirst() {
            path.addLine(to: CGPoint(x: CGFloat(point.x), y: CGFloat(-point.y)))
        }
        path.close()
        let shape = SCNShape(path: path, extrusionDepth: CGFloat(top - bottom))
        shape.firstMaterial = material(key, opacity: key == .inferredFloor ? 0.58 : 1)
        let node = SCNNode(geometry: shape)
        node.eulerAngles.x = -.pi / 2
        node.position.y = (top + bottom) / 2
        return node
    }

    private func material(_ key: ShellKey, opacity: CGFloat = 1, flat: Bool = false) -> SCNMaterial {
        let material = SCNMaterial()
        material.diffuse.contents = key.color
        material.lightingModel = flat ? .constant : .lambert
        material.transparency = opacity
        material.isDoubleSided = true
        material.writesToDepthBuffer = opacity == 1
        return material
    }
}

/// Reads the capture session's frames and overlays measured world-space triangles on the camera.
@MainActor
final class LiveMeshRenderer {
    private struct Entry {
        let lifetime = UUID()
        var transform: simd_float4x4
        var model: ModelEntity?
        var signature: Int?
        var sampledVertices = -1
        var sampledFaces = -1
    }

    private weak var view: ARView?
    private let root = AnchorEntity(world: SIMD3<Float>.zero)
    private let material: UnlitMaterial
    private var rootAdded = false
    private var entries: [UUID: Entry] = [:]
    private var order: [UUID] = []
    private var cursor = 0
    private var generation = 0
    private var batch: Task<Void, Never>?
    private var prioritizeChanges = true
    private(set) var batchesStarted = 0
    private(set) var revisionsApplied = 0

    init(view: ARView) {
        self.view = view
        // Keep RealityKit's implicit reconstruction depth from hiding these same surfaces.
        view.environment.sceneUnderstanding.options = []
        var material = UnlitMaterial(color: measuredMeshTint)
        material.blending = .transparent(opacity: .init(floatLiteral: 0.40))
        material.faceCulling = .none
        self.material = material
    }

    func update(frame: ARFrame) {
        guard let view else { return }
        var anchors: [UUID: ARMeshAnchor] = [:]
        for case let anchor as ARMeshAnchor in frame.anchors {
            let id = anchor.identifier
            anchors[id] = anchor
            let transform = anchor.transform
            if var entry = entries[id] {
                let old = entry.transform.columns
                let new = transform.columns
                if old.0 != new.0 || old.1 != new.1 || old.2 != new.2 || old.3 != new.3 {
                    entry.transform = transform
                    entry.model?.transform = Transform(matrix: transform)
                    entries[id] = entry
                }
            } else {
                entries[id] = Entry(transform: transform)
                order.append(id)
            }
        }
        removeMissingAnchors(anchors)
        guard !order.isEmpty, batch == nil else { return }
        if !rootAdded {
            view.scene.addAnchor(root)
            rootAdded = true
        }

        // Copy only a bounded round of buffers. Never retain a camera frame across an update.
        var samples: [MeshSample] = []
        var bytes = 0
        var changed: [UUID] = []
        if prioritizeChanges {
            let camera = frame.camera.transform.columns.3
            changed = order.filter { id in
                guard let geometry = anchors[id]?.geometry, let entry = entries[id] else { return false }
                return geometry.vertices.count != entry.sampledVertices || geometry.faces.count != entry.sampledFaces
            }.sorted { a, b in
                let da = (anchors[a]?.transform.columns.3 ?? camera) - camera
                let db = (anchors[b]?.transform.columns.3 ?? camera) - camera
                return simd_length_squared(da) < simd_length_squared(db)
            }
        }
        prioritizeChanges.toggle()
        let candidates = changed.isEmpty ? (0..<min(order.count, 12)).map { order[(cursor + $0) % order.count] }
                                         : Array(changed.prefix(12))
        for id in candidates {
            guard let anchor = anchors[id], var entry = entries[id],
                  let geometry = MeshBufferLayout(anchor.geometry) else {
                if changed.isEmpty { cursor = (cursor + 1) % order.count }
                continue
            }
            if !samples.isEmpty, bytes + geometry.byteCount > 2_000_000 { break }
            if changed.isEmpty { cursor = (cursor + 1) % order.count }
            entry.sampledVertices = anchor.geometry.vertices.count
            entry.sampledFaces = anchor.geometry.faces.count
            entries[id] = entry
            bytes += geometry.byteCount
            samples.append(geometry.snapshot(id: id, lifetime: entry.lifetime, signature: entry.signature))
        }
        guard !samples.isEmpty else { return }
        batchesStarted += 1
        let generation = generation
        batch = Task.detached(priority: .utility) { [weak self, samples] in
            for sample in samples {
                if Task.isCancelled { break }
                if let revision = sample.revision(), !Task.isCancelled {
                    await self?.apply(revision, generation: generation)
                }
            }
            await self?.batchFinished()
        }
    }

    func reset() {
        generation += 1
        batch?.cancel()
        for entry in entries.values { entry.model?.removeFromParent() }
        entries.removeAll()
        order.removeAll()
        cursor = 0
        prioritizeChanges = true
        batchesStarted = 0
        revisionsApplied = 0
        if rootAdded { view?.scene.removeAnchor(root) }
        rootAdded = false
    }

    private func removeMissingAnchors(_ active: [UUID: ARMeshAnchor]) {
        guard active.count != order.count else { return }
        var surviving: [UUID] = []
        surviving.reserveCapacity(active.count)
        var next = 0
        for (index, id) in order.enumerated() {
            if active[id] != nil {
                surviving.append(id)
                if index < cursor { next += 1 }
            } else {
                entries.removeValue(forKey: id)?.model?.removeFromParent()
            }
        }
        order = surviving
        cursor = next < order.count ? next : 0
    }

    private func apply(_ revision: MeshRevision, generation: Int) {
        guard self.generation == generation, var entry = entries[revision.id],
              entry.lifetime == revision.lifetime else { return }
        if revision.indices.isEmpty {
            entry.model?.removeFromParent()
            entry.model = nil
        } else {
            var descriptor = MeshDescriptor(name: "Measured room mesh")
            descriptor.positions = MeshBuffers.Positions(revision.positions)
            descriptor.primitives = .triangles(revision.indices)
            guard let mesh = try? MeshResource.generate(from: [descriptor]) else { return }
            let model = ModelComponent(mesh: mesh, materials: [material])
            if let entity = entry.model {
                entity.model = model
            } else {
                let entity = ModelEntity()
                entity.model = model
                entity.transform = Transform(matrix: entry.transform)
                root.addChild(entity)
                entry.model = entity
            }
        }
        entry.signature = revision.signature
        entries[revision.id] = entry
        revisionsApplied += 1
    }

    private func batchFinished() { batch = nil }
}

private struct MeshBufferLayout {
    let vertices: ARGeometrySource
    let faces: ARGeometryElement
    let vertexBytes: Int
    let indexBytes: Int

    var byteCount: Int { vertexBytes + indexBytes }

    init?(_ geometry: ARMeshGeometry) {
        vertices = geometry.vertices
        faces = geometry.faces
        if vertices.count == 0 || faces.count == 0 {
            vertexBytes = 0
            indexBytes = 0
            return
        }
        guard vertices.format == .float3, vertices.stride >= 12,
              faces.indexCountPerPrimitive == 3, [2, 4].contains(faces.bytesPerIndex) else { return nil }
        let vertexBytes = (vertices.count - 1) * vertices.stride + 12
        let indexBytes = faces.count * 3 * faces.bytesPerIndex
        guard vertices.offset >= 0, vertices.offset + vertexBytes <= vertices.buffer.length,
              indexBytes <= faces.buffer.length else { return nil }
        self.vertexBytes = vertexBytes
        self.indexBytes = indexBytes
    }

    func snapshot(id: UUID, lifetime: UUID, signature: Int?) -> MeshSample {
        MeshSample(id: id, lifetime: lifetime, previousSignature: signature,
                   vertices: vertexBytes == 0 ? Data() : Data(bytes: vertices.buffer.contents().advanced(by: vertices.offset), count: vertexBytes),
                   vertexStride: vertices.stride,
                   indices: indexBytes == 0 ? Data() : Data(bytes: faces.buffer.contents(), count: indexBytes),
                   bytesPerIndex: faces.bytesPerIndex)
    }
}

private struct MeshRevision: Sendable {
    let id: UUID
    let lifetime: UUID
    let signature: Int
    let positions: [SIMD3<Float>]
    let indices: [UInt32]
}

private struct MeshSample: Sendable {
    let id: UUID
    let lifetime: UUID
    let previousSignature: Int?
    let vertices: Data
    let vertexStride: Int
    let indices: Data
    let bytesPerIndex: Int

    func revision() -> MeshRevision? {
        let signature = fingerprint()
        guard signature != previousSignature else { return nil }
        guard !vertices.isEmpty, !indices.isEmpty else {
            return MeshRevision(id: id, lifetime: lifetime, signature: signature, positions: [], indices: [])
        }
        let count = (vertices.count - 12) / vertexStride + 1
        let positions = vertices.withUnsafeBytes { buffer in
            (0..<count).map { index in
                let offset = index * vertexStride
                return SIMD3(buffer.loadUnaligned(fromByteOffset: offset, as: Float.self),
                             buffer.loadUnaligned(fromByteOffset: offset + 4, as: Float.self),
                             buffer.loadUnaligned(fromByteOffset: offset + 8, as: Float.self))
            }
        }
        let valid = positions.map { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }
        let triangles = indices.withUnsafeBytes { buffer in
            func index(_ offset: Int) -> UInt32 {
                bytesPerIndex == 2 ? UInt32(buffer.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                    : buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
            }
            var triangles: [UInt32] = []
            triangles.reserveCapacity(buffer.count / bytesPerIndex)
            for offset in stride(from: 0, to: buffer.count, by: bytesPerIndex * 3) {
                let a = index(offset)
                let b = index(offset + bytesPerIndex)
                let c = index(offset + bytesPerIndex * 2)
                guard a != b, b != c, c != a, Int(max(a, max(b, c))) < count,
                      valid[Int(a)], valid[Int(b)], valid[Int(c)] else { continue }
                triangles.append(a)
                triangles.append(b)
                triangles.append(c)
            }
            return triangles
        }
        let finitePositions = valid.contains(false) ? zip(positions, valid).map { $0.1 ? $0.0 : .zero } : positions
        return MeshRevision(id: id, lifetime: lifetime, signature: signature, positions: finitePositions, indices: triangles)
    }

    private func fingerprint() -> Int {
        var hash = Hasher()
        hash.combine(vertices.count)
        hash.combine(vertexStride)
        vertices.withUnsafeBytes { buffer in
            if vertexStride == 12 {
                hash.combine(bytes: buffer)
            } else if !buffer.isEmpty {
                // Ignore padding so changes to the buffer layout don't flicker the overlay.
                for offset in stride(from: 0, to: buffer.count, by: vertexStride) {
                    hash.combine(bytes: UnsafeRawBufferPointer(rebasing: buffer[offset..<(offset + 12)]))
                }
            }
        }
        hash.combine(indices.count)
        hash.combine(bytesPerIndex)
        indices.withUnsafeBytes { hash.combine(bytes: $0) }
        return hash.finalize()
    }
}
