import SceneKit
import SwiftUI
import UIKit
import simd

struct RoomCameraStop: Sendable {
    let eye: SIMD3<Float>
    let forward: SIMD3<Float>

    init?(pose: [Float]) {
        guard pose.count == 16, pose.allSatisfy(\.isFinite) else { return nil }
        let axis = SIMD3(-pose[8], -pose[9], -pose[10])
        guard (0.95...1.05).contains(simd_length(axis)), abs(pose[15] - 1) < 0.001 else { return nil }
        eye = SIMD3(pose[12], pose[13], pose[14])
        forward = simd_normalize(axis)
    }

    static func load(raw: URL?) throws -> [Self] {
        guard let raw, let contents = try? FileManager.default.contentsOfDirectory(at: raw, includingPropertiesForKeys: nil) else { return [] }
        guard let poses = try? SavedRegistrationPoses.load(raw: raw) else { return [] }
        let files = contents.compactMap { url -> (Int, URL)? in
            guard url.pathExtension == "json", let index = Int(url.deletingPathExtension().lastPathComponent),
                  index >= 0, poses.mayAdmit(id: index) else { return nil }
            return (index, url)
        }.sorted { $0.0 < $1.0 }
        var stops: [Self] = []
        let count = min(24, files.count)
        for ordinal in 0..<count {
            try Task.checkCancellation()
            let (id, file) = files[ordinal * (files.count - 1) / max(1, count - 1)]
            guard let original = try? RecordedPhotoCatalog.metadata(file), original.id == id,
                  let frame = poses.admittedRecord(original),
                  let stop = Self(pose: frame.cameraToWorld) else { continue }
            if let last = stops.last, simd_distance(last.eye, stop.eye) < 0.25,
               simd_dot(last.forward, stop.forward) > 0.94 { continue }
            stops.append(stop)
        }
        return stops
    }
}

@MainActor
final class ModelNavigation: ObservableObject {
    weak var viewport: ModelSceneView?
}

struct ModelNavigationControls: View {
    let navigation: ModelNavigation
    var hasStops = false
    var body: some View {
        HStack(spacing: 2) {
            Menu {
                Button("Fit room", systemImage: "viewfinder") { navigation.viewport?.fitRoom() }
                Button("Top view", systemImage: "square.3.layers.3d.top.filled") { navigation.viewport?.topView() }
                if hasStops {
                    Button("Previous recorded position", systemImage: "arrow.backward") { navigation.viewport?.visitStop(-1) }
                    Button("Next recorded position", systemImage: "arrow.forward") { navigation.viewport?.visitStop(1) }
                }
            } label: { Label("Views", systemImage: "move.3d").padding(.horizontal, 8).frame(minHeight: 44) }
            Button { navigation.viewport?.zoom(by: 1.35) } label: {
                Image(systemName: "plus.magnifyingglass").frame(minWidth: 44, minHeight: 44)
            }.accessibilityLabel("Zoom in")
            Button { navigation.viewport?.zoom(by: 1 / 1.35) } label: {
                Image(systemName: "minus.magnifyingglass").frame(minWidth: 44, minHeight: 44)
            }.accessibilityLabel("Zoom out")
        }.font(.callout.weight(.semibold)).foregroundStyle(.white)
            .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 12))
            .padding(6)
    }
}

/// Shared navigation for the measured photo model and the editable room shell.
@MainActor
class ModelSceneView: SCNView, UIGestureRecognizerDelegate {
    private let cameraNode = SCNNode()
    private var roomCenter = SIMD3<Float>.zero
    private var radius: Float = 1
    private var target = SIMD3<Float>.zero
    private var distance: Float = 2
    private var yaw = Float.pi / 4
    private var pitch: Float = 0.55
    private var eye: SIMD3<Float>?
    private var stops: [RoomCameraStop] = []
    private var stopIndex: Int?
    private var started = false
    private var moved = false
    private var lastSize = CGSize.zero

    init(navigation: ModelNavigation) {
        super.init(frame: .zero, options: nil)
        navigation.viewport = self
        scene = SCNScene()
        cameraNode.camera = SCNCamera()
        cameraNode.camera?.projectionDirection = .vertical
        scene?.rootNode.addChildNode(cameraNode)
        pointOfView = cameraNode
        accessibilityHint = "Drag to rotate, use two fingers to pan, or tap a surface to focus."
        let drag = UIPanGestureRecognizer(target: self, action: #selector(rotate(_:)))
        drag.maximumNumberOfTouches = 1
        let pan = UIPanGestureRecognizer(target: self, action: #selector(translateCamera(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:)))
        pan.delegate = self
        pinch.delegate = self
        let focus = UITapGestureRecognizer(target: self, action: #selector(focus(_:)))
        let reset = UITapGestureRecognizer(target: self, action: #selector(fitRoom))
        reset.numberOfTapsRequired = 2
        focus.require(toFail: reset)
        [drag, pan, pinch, focus, reset].forEach(addGestureRecognizer)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("Use init(navigation:)") }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        let pair = [gestureRecognizer, otherGestureRecognizer]
        return pair.contains { $0 is UIPinchGestureRecognizer } && pair.contains { ($0 as? UIPanGestureRecognizer)?.minimumNumberOfTouches == 2 }
    }

    func setRoom(center: SIMD3<Float>, radius: Float, stops: [RoomCameraStop] = []) {
        let first = !started
        self.roomCenter = center
        self.radius = max(0.25, radius)
        self.stops = stops
        started = true
        cameraNode.camera?.zNear = 0.015
        cameraNode.camera?.zFar = Double(self.radius) * 100 + 10
        if first, !stops.isEmpty { visitStop(1) }
        else if !moved { fitRoom() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0, bounds.size != lastSize else { return }
        let old = lastSize
        lastSize = bounds.size
        if started, eye == nil {
            distance = old == .zero ? fitDistance(lastSize) : distance * fitDistance(lastSize) / fitDistance(old)
            redrawCamera()
        }
    }

    private func fitDistance(_ size: CGSize) -> Float {
        let half = 48.0 * .pi / 360
        let aspect = size.width > 0 && size.height > 0 ? Double(size.width / size.height) : 1
        return radius * 1.08 / Float(sin(min(half, atan(tan(half) * aspect))))
    }

    @objc func fitRoom() {
        moved = false
        eye = nil
        stopIndex = nil
        target = roomCenter
        yaw = .pi / 4
        pitch = 0.55
        distance = fitDistance(lastSize)
        cameraNode.camera?.fieldOfView = 48
        redrawCamera()
    }

    func topView() {
        fitRoom()
        moved = true
        yaw = 0
        pitch = .pi / 2 - 0.001
        redrawCamera()
    }

    func visitStop(_ step: Int) {
        guard !stops.isEmpty else { return }
        let index = ((stopIndex ?? (step > 0 ? -1 : 0)) + step + stops.count) % stops.count
        let stop = stops[index]
        stopIndex = index
        moved = true
        eye = stop.eye
        yaw = atan2(-stop.forward.x, -stop.forward.z)
        pitch = asin(min(0.999, max(-0.999, -stop.forward.y)))
        cameraNode.camera?.fieldOfView = 66
        redrawCamera()
    }

    private var backward: SIMD3<Float> { SIMD3(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch)) }

    private func redrawCamera() {
        let position = eye ?? (target + backward * distance)
        cameraNode.simdPosition = position
        cameraNode.simdLook(at: position - backward)
        setNeedsDisplay()
    }

    @objc private func rotate(_ gesture: UIPanGestureRecognizer) {
        moved = true
        let delta = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        let sign: Float = eye == nil ? 1 : -1
        yaw -= sign * Float(delta.x) * 0.007
        pitch = min(1.565, max(-1.565, pitch + sign * Float(delta.y) * 0.007))
        redrawCamera()
    }

    @objc private func translateCamera(_ gesture: UIPanGestureRecognizer) {
        guard bounds.height > 0 else { return }
        let delta = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        let x = cameraNode.simdTransform.columns.0, y = cameraNode.simdTransform.columns.1
        let depth = eye == nil ? distance : 1.5
        let scale = depth * 2 * tan(Float(cameraNode.camera?.fieldOfView ?? 48) * .pi / 360) / Float(bounds.height)
        let offset = (SIMD3(y.x, y.y, y.z) * Float(delta.y) - SIMD3(x.x, x.y, x.z) * Float(delta.x)) * scale
        moved = true
        if let eye { self.eye = eye + offset } else { target += offset }
        redrawCamera()
    }

    @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
        zoom(by: Float(gesture.scale))
        gesture.scale = 1
    }

    func zoom(by factor: Float) {
        guard factor > 0, factor.isFinite else { return }
        moved = true
        if eye != nil {
            if let camera = cameraNode.camera { camera.fieldOfView = min(95, max(23, camera.fieldOfView / CGFloat(factor))) }
        } else { distance = min(fitDistance(lastSize) * 5, max(0.06, distance / factor)) }
        redrawCamera()
    }

    func inspectSurface(_ node: SCNNode) {}

    func inspectSurface(_ hit: SCNHitTestResult) { inspectSurface(hit.node) }

    @objc private func focus(_ gesture: UITapGestureRecognizer) {
        guard let hit = hitTest(gesture.location(in: self), options: [.searchMode: SCNHitTestSearchMode.closest.rawValue, .backFaceCulling: false]).first else { return }
        let point = SIMD3<Float>(hit.worldCoordinates.x, hit.worldCoordinates.y, hit.worldCoordinates.z)
        let delta = cameraNode.simdPosition - point, length = simd_length(delta)
        guard length.isFinite, length > 0.06 else { return }
        moved = true
        eye = nil
        target = point
        distance = length
        yaw = atan2(delta.x, delta.z)
        pitch = asin(min(0.99999, max(-0.99999, delta.y / length)))
        redrawCamera()
        inspectSurface(hit)
    }
}
