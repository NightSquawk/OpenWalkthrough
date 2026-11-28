import CoreGraphics
import CoreVideo
import simd

#if os(iOS)
import ARKit
import Metal
import RealityKit
import UIKit

struct PhotoGapCounts: Equatable {
    let checked: Int
    let missing: Int
    let drawn: Int
    let usableDepth: Bool
}

/// Replaces the warnings with samples from the current camera view.
@MainActor
final class PhotoGapOverlay {
    private static let unavailable = PhotoGapCounts(checked: 0, missing: 0, drawn: 0, usableDepth: false)
    private static let verticesPerX = 8
    private static let indicesPerX = 12

    private weak var view: ARView?
    private let root = AnchorEntity(world: SIMD3<Float>.zero)
    private let entity = ModelEntity()
    private var mesh: LowLevelMesh?
    private var attached = false
    private var missingSamples: [LiveCoveragePatch] = []

    init(view: ARView) {
        self.view = view
        entity.isEnabled = false
        root.addChild(entity)
        missingSamples.reserveCapacity(PhotoGapViewportSampler.capacity)
    }

    func reset() {
        entity.isEnabled = false
        if attached { view?.scene.removeAnchor(root) }
        attached = false
        missingSamples.removeAll(keepingCapacity: true)
    }

    func update(frame: ARFrame, previewZoom: CGFloat, evidence: inout PhotoGapEvidence, recent: CommittedPhotoViews) -> PhotoGapCounts {
        let camera = frame.camera
        guard let view, let scene = view.window?.windowScene,
              let semantics = view.session.configuration?.frameSemantics,
              case .normal = camera.trackingState,
              let sceneDepth = frame.sceneDepth else {
            entity.isEnabled = false
            return Self.unavailable
        }
        let orientation = scene.effectiveGeometry.interfaceOrientation
        let viewport = view.bounds.size
        guard orientation.isPortrait || orientation.isLandscape,
              viewport.width.isFinite, viewport.height.isFinite,
              viewport.width > 0, viewport.height > 0 else {
            entity.isEnabled = false
            return Self.unavailable
        }
        let requiresPeopleMask = !semantics.intersection([.personSegmentation, .personSegmentationWithDepth]).isEmpty
        let checked = PhotoGapViewportSampler.sample(
            imageSize: camera.imageResolution, intrinsics: camera.intrinsics,
            displayTransform: frame.displayTransform(for: orientation, viewportSize: viewport),
            cameraTransform: camera.transform, viewport: viewport, previewZoom: previewZoom, depthMap: sceneDepth.depthMap,
            confidenceMap: sceneDepth.confidenceMap, peopleMask: frame.segmentationBuffer,
            requiresPeopleMask: requiresPeopleMask, evidence: &evidence, recent: recent,
            missingSamples: &missingSamples
        )
        guard let checked, checked > 0 else {
            entity.isEnabled = false
            return Self.unavailable
        }
        render(in: view, camera: camera.transform.columns.3.xyz)
        return PhotoGapCounts(checked: checked, missing: missingSamples.count,
                              drawn: entity.isEnabled ? missingSamples.count : 0, usableDepth: true)
    }

    private func render(in view: ARView, camera: SIMD3<Float>) {
        guard !missingSamples.isEmpty, let mesh = mesh ?? makeMesh() else {
            entity.isEnabled = false
            return
        }
        var bounds = BoundingBox()
        mesh.withUnsafeMutableBytes(bufferIndex: 0) { bytes in
            let vertices = bytes.bindMemory(to: SIMD3<Float>.self)
            for (index, patch) in missingSamples.enumerated() {
                let reference: SIMD3<Float> = abs(patch.normal.y) < 0.9 ? SIMD3(0, 1, 0) : SIMD3(1, 0, 0)
                let horizontal = simd_normalize(simd_cross(reference, patch.normal))
                let vertical = simd_cross(patch.normal, horizontal)
                let distance = simd_distance(camera, patch.position)
                let halfSize = min(0.046, max(0.008, distance * 0.018))
                let center = patch.position + patch.normal * 0.018
                let across = horizontal * halfSize
                let up = vertical * halfSize
                let margin = SIMD3<Float>(repeating: halfSize * 2)
                bounds.formUnion(BoundingBox(min: center - margin, max: center + margin))
                for stroke in 0..<2 {
                    let diagonal = stroke == 0 ? across + up : across - up
                    let edge = (stroke == 0 ? across - up : across + up) * 0.14
                    let first = index * Self.verticesPerX + stroke * 4
                    vertices[first] = center - diagonal - edge
                    vertices[first + 1] = center + diagonal - edge
                    vertices[first + 2] = center + diagonal + edge
                    vertices[first + 3] = center - diagonal + edge
                }
            }
        }
        mesh.parts.replaceAll([.init(indexCount: missingSamples.count * Self.indicesPerX, bounds: bounds)])
        if entity.model == nil {
            guard let resource = try? MeshResource(from: mesh) else { return }
            var material = UnlitMaterial(color: UIColor(red: 1, green: 0.12, blue: 0.56, alpha: 1))
            material.faceCulling = .none
            material.readsDepth = true
            material.writesDepth = false
            entity.model = ModelComponent(mesh: resource, materials: [material])
        }
        if !attached {
            view.scene.addAnchor(root)
            attached = true
        }
        entity.isEnabled = true
    }

    private func makeMesh() -> LowLevelMesh? {
        let descriptor = LowLevelMesh.Descriptor(
            vertexCapacity: PhotoGapViewportSampler.capacity * Self.verticesPerX,
            vertexAttributes: [.init(semantic: .position, format: .float3, offset: 0)],
            vertexLayouts: [.init(bufferIndex: 0, bufferStride: MemoryLayout<SIMD3<Float>>.stride)],
            indexCapacity: PhotoGapViewportSampler.capacity * Self.indicesPerX,
            indexType: .uint16
        )
        guard let mesh = try? LowLevelMesh(descriptor: descriptor) else { return nil }
        mesh.withUnsafeMutableIndices { bytes in
            let indices = bytes.bindMemory(to: UInt16.self)
            for quad in 0..<(PhotoGapViewportSampler.capacity * 2) {
                let vertex = UInt16(quad * 4)
                let index = quad * 6
                indices[index] = vertex
                indices[index + 1] = vertex + 1
                indices[index + 2] = vertex + 2
                indices[index + 3] = vertex
                indices[index + 4] = vertex + 2
                indices[index + 5] = vertex + 3
            }
        }
        self.mesh = mesh
        return mesh
    }
}

#endif

/// Classifies the current viewport in camera image coordinates before updating world-space evidence.
enum PhotoGapViewportSampler {
    private static let longAxisSamples = 18
    private static let shortAxisSamples = 13
    static let capacity = longAxisSamples * shortAxisSamples

    /// Returns the number of valid surfaces checked, or nil when the viewport inputs are unusable.
    static func sample(imageSize: CGSize, intrinsics: simd_float3x3, displayTransform: CGAffineTransform,
                       cameraTransform: simd_float4x4, viewport: CGSize, previewZoom: CGFloat = 1, depthMap: CVPixelBuffer,
                       confidenceMap: CVPixelBuffer?, peopleMask: CVPixelBuffer?, requiresPeopleMask: Bool,
                       evidence: inout PhotoGapEvidence, recent: CommittedPhotoViews,
                       missingSamples: inout [LiveCoveragePatch]) -> Int? {
        missingSamples.removeAll(keepingCapacity: true)
        guard viewport.width.isFinite, viewport.height.isFinite,
              viewport.width > 0, viewport.height > 0, previewZoom.isFinite, previewZoom >= 1 else { return nil }
        guard let depth = PhotoGapRaster(depthMap, format: kCVPixelFormatType_DepthFloat32) else { return nil }
        defer { depth.unlock() }
        guard depth.width >= 32, depth.height >= 32 else { return nil }

        guard let confidenceMap,
              let confidence = PhotoGapRaster(confidenceMap, format: kCVPixelFormatType_OneComponent8) else { return nil }
        defer { confidence.unlock() }
        let people = peopleMask.flatMap { PhotoGapRaster($0, format: kCVPixelFormatType_OneComponent8) }
        defer { people?.unlock() }
        // Reject an update if a supplied mask cannot be read.
        guard confidence.width == depth.width && confidence.height == depth.height,
              people != nil || (peopleMask == nil && !requiresPeopleMask) else { return nil }

        let k = intrinsics.columns
        let rgbWidth = Float(imageSize.width), rgbHeight = Float(imageSize.height)
        let fx = k.0.x, fy = k.1.y, cx = k.2.x, cy = k.2.y
        guard rgbWidth.isFinite, rgbHeight.isFinite, rgbWidth > 0, rgbHeight > 0,
              fx.isFinite, fy.isFinite, fx > 0, fy > 0,
              (0...rgbWidth).contains(cx), (0...rgbHeight).contains(cy) else { return nil }

        let transform = cameraTransform.columns
        let rotation = simd_float3x3(transform.0.xyz, transform.1.xyz, transform.2.xyz)
        let origin = transform.3.xyz
        guard simd_length_squared(origin) <= 100_000_000,
              abs(simd_determinant(rotation) - 1) < 0.005 else { return nil }
        let determinant = displayTransform.a * displayTransform.d - displayTransform.b * displayTransform.c
        guard determinant.isFinite, abs(determinant) > 0.0001 else { return nil }
        let imageFromDisplay = displayTransform.inverted()

        func readDepth(x: Int, y: Int) -> Float? {
            // ARKit stores medium and high confidence as 1 and 2.
            guard (1...2).contains(confidence.readByte(x: x, y: y)) else { return nil }
            if let people {
                let maskX = (2 * x + 1) * people.width / (2 * depth.width)
                let maskY = (2 * y + 1) * people.height / (2 * depth.height)
                if people.readByte(x: maskX, y: maskY) != 0 { return nil }
            }
            let meters = depth.readDepth(x: x, y: y)
            return (0.30...4.0).contains(meters) ? meters : nil
        }

        func unproject(x: Int, y: Int, meters: Float) -> SIMD3<Float> {
            let rgbX = (Float(x) + 0.5) * rgbWidth / Float(depth.width) - 0.5
            let rgbY = (Float(y) + 0.5) * rgbHeight / Float(depth.height) - 0.5
            // Depth is measured along the optical axis. ARKit's camera looks along local -Z.
            return SIMD3((rgbX - cx) * meters / fx, (cy - rgbY) * meters / fy, -meters)
        }

        let columns = viewport.width > viewport.height ? Self.longAxisSamples : Self.shortAxisSamples
        let rows = viewport.width > viewport.height ? Self.shortAxisSamples : Self.longAxisSamples
        let visibleFraction = 1 / previewZoom
        let visibleStart = (1 - visibleFraction) / 2
        let radius = 3
        let offsets = [
            SIMD2(-radius, 0), SIMD2(radius, 0), SIMD2(0, -radius), SIMD2(0, radius),
            SIMD2(-radius, -radius), SIMD2(radius, -radius), SIMD2(-radius, radius), SIMD2(radius, radius)
        ]
        var neighbors = [SIMD3<Float>](repeating: .zero, count: offsets.count)
        var visited = Set<SIMD2<Int>>()
        var confirmed: [LiveCoveragePatch] = []
        var checked = 0
        for row in 0..<rows {
            for column in 0..<columns {
                let displayPoint = CGPoint(x: visibleStart + visibleFraction * (CGFloat(column) + 0.5) / CGFloat(columns),
                                           y: visibleStart + visibleFraction * (CGFloat(row) + 0.5) / CGFloat(rows))
                let source = displayPoint.applying(imageFromDisplay)
                guard (0..<1).contains(source.x), (0..<1).contains(source.y) else { continue }
                let x = Int(source.x * CGFloat(depth.width)), y = Int(source.y * CGFloat(depth.height))
                guard (radius..<(depth.width - radius)).contains(x),
                      (radius..<(depth.height - radius)).contains(y),
                      visited.insert(SIMD2(x, y)).inserted,
                      let center = readDepth(x: x, y: y) else { continue }
                let local = unproject(x: x, y: y, meters: center)
                let range = simd_length(local)
                guard range <= 4 else { continue }

                let depthTolerance = max(0.035, center * 0.045)
                var validNeighborhood = true
                for (i, offset) in offsets.enumerated() {
                    let sx = x + offset.x, sy = y + offset.y
                    guard let meters = readDepth(x: sx, y: sy), abs(meters - center) <= depthTolerance else {
                        validNeighborhood = false
                        break
                    }
                    neighbors[i] = unproject(x: sx, y: sy, meters: meters)
                }
                guard validNeighborhood else { continue }
                let normal = simd_normalize(simd_cross(neighbors[1] - neighbors[0], neighbors[2] - neighbors[3]))
                guard simd_dot(normal, -local / range) >= 0.5 else { continue }
                // A foreground edge can satisfy the depth tolerance yet fail to lie on this local plane.
                let planeTolerance = max(0.012, center * 0.008)
                guard neighbors.allSatisfy({ abs(simd_dot(normal, $0 - local)) <= planeTolerance }) else { continue }
                let patch = LiveCoveragePatch(position: origin + rotation * local, normal: rotation * normal)
                checked += 1
                if evidence.hasPhoto(patch) { continue }
                if recent.hasPhoto(patch) {
                    confirmed.append(patch)
                } else {
                    missingSamples.append(patch)
                }
            }
        }
        // Persist direct photographic checks for when the user returns after the recent views rotate out.
        evidence.record(confirmed)
        return checked
    }
}

/// The caller holds the pixel buffer lock for the duration of one synchronous sample pass.
private struct PhotoGapRaster {
    let width: Int
    let height: Int
    private let rowBytes: Int
    private let buffer: CVPixelBuffer
    private let base: UnsafeRawPointer

    init?(_ buffer: CVPixelBuffer, format: OSType) {
        guard CVPixelBufferGetPixelFormatType(buffer) == format, !CVPixelBufferIsPlanar(buffer),
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        width = CVPixelBufferGetWidth(buffer)
        height = CVPixelBufferGetHeight(buffer)
        rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let bytesPerPixel = format == kCVPixelFormatType_DepthFloat32 ? MemoryLayout<Float>.stride : 1
        guard (1...8192).contains(width), (1...8192).contains(height),
              rowBytes >= width * bytesPerPixel, let address = CVPixelBufferGetBaseAddress(buffer) else {
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
            return nil
        }
        self.buffer = buffer
        base = UnsafeRawPointer(address)
    }

    func unlock() { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

    func readByte(x: Int, y: Int) -> UInt8 {
        base.load(fromByteOffset: y * rowBytes + x, as: UInt8.self)
    }

    func readDepth(x: Int, y: Int) -> Float {
        base.load(fromByteOffset: y * rowBytes + x * MemoryLayout<Float>.stride, as: Float.self)
    }
}

private extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { SIMD3(x, y, z) }
}
