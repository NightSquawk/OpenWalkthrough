import Foundation
import SceneKit
import SwiftUI
import UIKit
import simd

struct SavedMeshView: View {
    let url: URL

    var body: some View {
        SavedMeshContent(url: url)
            .id(url)
    }
}

private struct SavedMeshContent: View {
    let url: URL
    @State private var state = LoadState.loading

    private enum LoadState {
        case loading
        case loaded(OBJMesh)
        case failed(String)
    }

    var body: some View {
        Group {
            switch state {
            case .loading:
                ProgressView("Loading saved mesh…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .loaded(let mesh):
                MeshOrbitPreview(mesh: mesh)
            case .failed(let detail):
                ContentUnavailableView("Mesh unavailable", systemImage: "cube", description: Text(detail))
            }
        }
        .frame(minHeight: 280)
        .task {
            guard case .loading = state else { return }
            let work = Task.detached(priority: .userInitiated) { try OBJMesh(url: url) }
            do {
                let mesh = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                try Task.checkCancellation()
                state = .loaded(mesh)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                state = .failed(error.localizedDescription)
            }
        }
    }
}

private struct OBJMesh: Sendable {
    let positions: Data
    let normals: Data
    let indices: Data
    let vertexCount: Int
    let triangleCount: Int
    let center: SIMD3<Float>
    let radius: Float

    init(url: URL) throws {
        let file = try Data(contentsOf: url, options: .mappedIfSafe)
        var vertices: [SIMD3<Float>] = []
        var triangles: [UInt32] = []
        var lower = SIMD3<Float>(repeating: .infinity)
        var upper = SIMD3<Float>(repeating: -.infinity)

        try file.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var fields = OBJFields(bytes: bytes)
            var line = 0
            while let kind = fields.next() {
                if line.isMultiple(of: 4096) { try Task.checkCancellation() }
                line += 1
                if kind.elementsEqual([118]) { // v
                    guard let x = fields.float(), let y = fields.float(), let z = fields.float(),
                          vertices.count < Int(UInt32.max) else { throw MeshError.malformed }
                    let point = SIMD3(x, y, z)
                    vertices.append(point)
                    lower = simd_min(lower, point)
                    upper = simd_max(upper, point)
                } else if kind.elementsEqual([102]) { // f
                    guard let a = fields.index(vertexCount: vertices.count),
                          let b = fields.index(vertexCount: vertices.count),
                          let c = fields.index(vertexCount: vertices.count),
                          fields.next() == nil else { throw MeshError.malformed }
                    triangles.append(a)
                    triangles.append(b)
                    triangles.append(c)
                }
                fields.advanceLine()
            }
        }

        guard !vertices.isEmpty, !triangles.isEmpty else { throw MeshError.empty }
        let extent = (upper - lower) * 0.5
        let radius = simd_length(extent)
        guard radius.isFinite, radius > 0 else { throw MeshError.malformed }

        var accumulated = [SIMD3<Float>](repeating: .zero, count: vertices.count)
        for offset in stride(from: 0, to: triangles.count, by: 3) {
            if offset.isMultiple(of: 12_288) { try Task.checkCancellation() }
            let a = Int(triangles[offset])
            let b = Int(triangles[offset + 1])
            let c = Int(triangles[offset + 2])
            guard max(a, b, c) < vertices.count else { throw MeshError.malformed }
            let normal = simd_cross(vertices[b] - vertices[a], vertices[c] - vertices[a])
            accumulated[a] += normal
            accumulated[b] += normal
            accumulated[c] += normal
        }
        for index in accumulated.indices {
            if index.isMultiple(of: 4096) { try Task.checkCancellation() }
            let length = simd_length(accumulated[index])
            accumulated[index] = length.isFinite && length > 0 ? accumulated[index] / length : SIMD3(0, 1, 0)
        }

        positions = vertices.withUnsafeBytes { Data($0) }
        normals = accumulated.withUnsafeBytes { Data($0) }
        indices = triangles.withUnsafeBytes { Data($0) }
        vertexCount = vertices.count
        triangleCount = triangles.count / 3
        center = lower + extent
        self.radius = max(radius, 0.01)
    }

    private enum MeshError: LocalizedError {
        case empty
        case malformed

        var errorDescription: String? {
            switch self {
            case .empty: return "The saved OBJ has no mesh triangles."
            case .malformed: return "The saved OBJ contains invalid vertices or faces."
            }
        }
    }
}

private struct OBJFields {
    let bytes: UnsafeRawBufferPointer
    private var offset = 0

    init(bytes: UnsafeRawBufferPointer) {
        self.bytes = bytes
        advancePastBlankLines()
    }

    mutating func next() -> Slice<UnsafeRawBufferPointer>? {
        while offset < bytes.count && (bytes[offset] == 32 || bytes[offset] == 9) { offset += 1 }
        let start = offset
        while offset < bytes.count {
            let byte = bytes[offset]
            if byte == 32 || byte == 9 || byte == 10 || byte == 13 || byte == 35 { break }
            offset += 1
        }
        return start == offset ? nil : bytes[start..<offset]
    }

    mutating func float() -> Float? {
        guard let field = next(), let value = Float(String(decoding: field, as: UTF8.self)),
              value.isFinite else { return nil }
        return value
    }

    mutating func index(vertexCount: Int) -> UInt32? {
        guard let field = next(),
              let number = Int(String(decoding: field.prefix(while: { $0 != 47 }), as: UTF8.self)),
              number != 0 else { return nil }
        let index = number > 0 ? number - 1 : vertexCount + number
        return UInt32(exactly: index)
    }

    mutating func advanceLine() {
        while offset < bytes.count && bytes[offset] != 10 && bytes[offset] != 13 { offset += 1 }
        advancePastBlankLines()
    }

    private mutating func advancePastBlankLines() {
        while offset < bytes.count {
            switch bytes[offset] {
            case 9, 10, 13, 32: offset += 1
            case 35:
                while offset < bytes.count && bytes[offset] != 10 && bytes[offset] != 13 { offset += 1 }
            default: return
            }
        }
    }
}

private struct MeshOrbitPreview: UIViewRepresentable {
    let mesh: OBJMesh

    func makeUIView(context: Context) -> MeshOrbitView {
        MeshOrbitView(mesh: mesh)
    }

    func updateUIView(_ view: MeshOrbitView, context: Context) {}
}

private final class MeshOrbitView: SCNView {
    private let cameraNode = SCNNode()
    private let orbitCenter: SIMD3<Float>
    private let radius: Float
    private let fieldOfView = 48.0
    private var fittedSize = CGSize.zero
    private var yaw: Float = .pi / 4
    private var pitch: Float = .pi / 8
    private var distance: Float = 0

    init(mesh: OBJMesh) {
        orbitCenter = mesh.center
        radius = mesh.radius
        super.init(frame: .zero, options: nil)
        accessibilityLabel = "Saved room mesh"
        accessibilityHint = "Drag to orbit, pinch to zoom, or double-tap to reset."

        let sources = [
            SCNGeometrySource(data: mesh.positions, semantic: .vertex, vectorCount: mesh.vertexCount,
                              usesFloatComponents: true, componentsPerVector: 3,
                              bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                              dataStride: MemoryLayout<SIMD3<Float>>.stride),
            SCNGeometrySource(data: mesh.normals, semantic: .normal, vectorCount: mesh.vertexCount,
                              usesFloatComponents: true, componentsPerVector: 3,
                              bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                              dataStride: MemoryLayout<SIMD3<Float>>.stride)
        ]
        let faces = SCNGeometryElement(data: mesh.indices, primitiveType: .triangles,
                                       primitiveCount: mesh.triangleCount, bytesPerIndex: MemoryLayout<UInt32>.size)
        let geometry = SCNGeometry(sources: sources, elements: [faces])
        let material = SCNMaterial()
        material.lightingModel = .lambert
        material.diffuse.contents = UIColor(red: 0.60, green: 0.72, blue: 0.82, alpha: 1)
        material.isDoubleSided = true
        geometry.materials = [material]

        let scene = SCNScene()
        scene.background.contents = UIColor(white: 0.10, alpha: 1)
        scene.rootNode.addChildNode(SCNNode(geometry: geometry))
        let camera = SCNCamera()
        camera.projectionDirection = .vertical
        camera.fieldOfView = CGFloat(fieldOfView)
        camera.zNear = Double(radius) * 0.005
        camera.zFar = Double(radius) * 128
        cameraNode.camera = camera
        let key = SCNLight()
        key.type = .directional
        key.intensity = 850
        let keyNode = SCNNode()
        keyNode.light = key
        keyNode.eulerAngles = SCNVector3(-0.45, 0.55, 0)
        cameraNode.addChildNode(keyNode)
        scene.rootNode.addChildNode(cameraNode)

        let ambient = SCNLight()
        ambient.type = .ambient
        ambient.intensity = 450
        let ambientNode = SCNNode()
        ambientNode.light = ambient
        scene.rootNode.addChildNode(ambientNode)
        self.scene = scene
        pointOfView = cameraNode

        let orbit = UIPanGestureRecognizer(target: self, action: #selector(orbit(_:)))
        orbit.maximumNumberOfTouches = 1
        addGestureRecognizer(orbit)
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(zoom(_:))))
        let reset = UITapGestureRecognizer(target: self, action: #selector(resetCamera))
        reset.numberOfTapsRequired = 2
        addGestureRecognizer(reset)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(mesh:)") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0, fittedSize != bounds.size else { return }
        let previousFit = fittedSize == .zero ? nil : fitDistance(for: fittedSize)
        fittedSize = bounds.size
        if let previousFit {
            distance = fitDistance(for: fittedSize) * (distance / previousFit)
            updateCamera()
        } else {
            resetCamera()
        }
    }

    private func fitDistance(for size: CGSize) -> Float {
        let vertical = fieldOfView * .pi / 360
        let horizontal = atan(tan(vertical) * Double(size.width / size.height))
        return radius * 1.08 / Float(sin(min(vertical, horizontal)))
    }

    @objc private func orbit(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        yaw -= Float(translation.x) * 0.008
        pitch = min(1.5, max(-1.5, pitch + Float(translation.y) * 0.008))
        gesture.setTranslation(.zero, in: self)
        updateCamera()
    }

    @objc private func zoom(_ gesture: UIPinchGestureRecognizer) {
        guard fittedSize != .zero, gesture.scale > 0 else { return }
        distance = min(fitDistance(for: fittedSize) * 4, max(radius * 0.08, distance / Float(gesture.scale)))
        gesture.scale = 1
        updateCamera()
    }

    @objc private func resetCamera() {
        guard fittedSize != .zero else { return }
        yaw = .pi / 4
        pitch = .pi / 8
        distance = fitDistance(for: fittedSize)
        updateCamera()
    }

    private func updateCamera() {
        let horizontal = cos(pitch) * distance
        cameraNode.simdPosition = orbitCenter + SIMD3(sin(yaw) * horizontal, sin(pitch) * distance, cos(yaw) * horizontal)
        cameraNode.look(at: SCNVector3(orbitCenter.x, orbitCenter.y, orbitCenter.z))
    }
}
