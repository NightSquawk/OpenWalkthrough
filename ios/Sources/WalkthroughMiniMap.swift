import SwiftUI
import simd

/// All map positions use the active segment's AR world X/Z plane, in meters.
struct MiniMapPose: Equatable {
    let position: CGPoint
    let heading: CGFloat?

    init?(_ camera: simd_float4x4) {
        let eye = camera.columns.3
        let forward = -camera.columns.2
        guard eye.x.isFinite, eye.z.isFinite, forward.x.isFinite, forward.z.isFinite else { return nil }
        position = CGPoint(x: CGFloat(eye.x), y: CGFloat(eye.z))
        // A camera pointed straight up or down has no reliable horizontal bearing.
        heading = hypot(forward.x, forward.z) > 0.15 ? atan2(CGFloat(forward.z), CGFloat(forward.x)) : nil
    }
}

struct MiniMapDrawing {
    var floors = Path()
    var walls = Path()
    var apertures = Path()
    var bounds: CGRect { floors.boundingRect.union(walls.boundingRect).union(apertures.boundingRect) }
    var isEmpty: Bool { floors.isEmpty && walls.isEmpty && apertures.isEmpty }

    #if os(iOS)
    init(plan: FloorPlan) {
        for floor in plan.floorPolygons where floor.outline.count >= 3 {
            floors.addLines(floor.outline)
            floors.closeSubpath()
        }
        for feature in plan.features where feature.outline.count >= 2 {
            switch feature.kind {
            case .wall: walls.addLines(feature.outline)
            case .window, .door, .opening: apertures.addLines(feature.outline)
            case .object: break
            }
        }
    }
    #endif

    init() {}

    func transform(to size: CGSize, camera: CGPoint?) -> CGAffineTransform {
        var extent = bounds
        if let camera { extent = extent.union(CGRect(origin: camera, size: .zero)) }
        guard !extent.isNull else { return .identity }
        // Leave room for the direction wedge when the camera is outside the measured walls.
        let scale = max(1, min(size.width - 32, size.height - 32)) / max(2, extent.width, extent.height)
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                 tx: size.width / 2 - extent.midX * scale,
                                 ty: size.height / 2 - extent.midY * scale)
    }
}

@MainActor
final class WalkthroughMiniMapState: ObservableObject {
    @Published private(set) var drawing = MiniMapDrawing()
    @Published private(set) var pose: MiniMapPose?
    private var nextPoseTime = -Double.infinity

    func setDrawing(_ drawing: MiniMapDrawing) { self.drawing = drawing }

    func updateCamera(_ camera: simd_float4x4, at time: TimeInterval) {
        guard time >= nextPoseTime else { return }
        nextPoseTime = time + 0.15
        let updated = MiniMapPose(camera)
        if pose != updated { pose = updated }
    }

    func clearCamera() {
        if pose != nil { pose = nil }
        nextPoseTime = -.infinity
    }

    func reset() {
        clearCamera()
        if !drawing.isEmpty { drawing = MiniMapDrawing() }
    }

    var status: String? {
        guard let pose else { return "Finding position" }
        if pose.heading == nil { return "Aim forward" }
        return drawing.isEmpty ? "Finding walls" : nil
    }

    var spokenDirection: String {
        guard let heading = pose?.heading else { return status ?? "" }
        let directions = ["right", "bottom right", "bottom", "bottom left", "left", "top left", "top", "top right"]
        let sector = (Int((heading / (.pi / 4)).rounded()) + 8) % 8
        return [status, "Camera faces the \(directions[sector]) of the map"].compactMap { $0 }.joined(separator: ". ")
    }
}

struct WalkthroughMiniMap: View {
    @ObservedObject var map: WalkthroughMiniMapState
    private let ink = Color(red: 0.07, green: 0.17, blue: 0.30)
    private let blue = Color(red: 0.04, green: 0.25, blue: 0.77)

    var body: some View {
        VStack(spacing: 0) {
            Canvas { context, size in
                let drawing = map.drawing
                let transform = drawing.transform(to: size, camera: map.pose?.position)
                context.fill(drawing.floors.applying(transform), with: .color(.cyan.opacity(0.10)))
                context.stroke(drawing.walls.applying(transform), with: .color(ink),
                               style: StrokeStyle(lineWidth: 2.5, lineCap: .square, lineJoin: .round))
                let openings = drawing.apertures.applying(transform)
                context.stroke(openings, with: .color(.white), lineWidth: 3.5)
                context.stroke(openings, with: .color(ink.opacity(0.5)), lineWidth: 0.9)
                guard let pose = map.pose else { return }
                let position = pose.position.applying(transform)
                if let heading = pose.heading {
                    var wedge = Path()
                    wedge.move(to: position)
                    wedge.addArc(center: position, radius: 15,
                                 startAngle: .radians(heading - 0.54),
                                 endAngle: .radians(heading + 0.54), clockwise: false)
                    wedge.closeSubpath()
                    context.fill(wedge, with: .color(blue.opacity(0.32)))
                    context.stroke(wedge, with: .color(blue), lineWidth: 1.15)
                }
                let dot = Path(ellipseIn: CGRect(x: position.x - 3.2, y: position.y - 3.2, width: 6.4, height: 6.4))
                context.fill(dot, with: .color(blue))
                context.stroke(dot, with: .color(.white), lineWidth: 1)
            }
            .overlay {
                if map.pose == nil && map.drawing.isEmpty {
                    Image(systemName: "viewfinder").foregroundStyle(ink.opacity(0.5))
                }
            }
            if let status = map.status {
                Text(status).font(.caption2.weight(.medium)).foregroundStyle(ink)
                    .multilineTextAlignment(.center).padding(.horizontal, 2).padding(.bottom, 4)
            }
        }
        .frame(width: 100, height: 100)
        .background(.white, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(ink.opacity(0.35), lineWidth: 1) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Walkthrough mini-map")
        .accessibilityValue(map.spokenDirection)
        .allowsHitTesting(false)
    }
}
