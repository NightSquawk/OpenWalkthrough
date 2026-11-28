import Foundation
import simd

struct LiveCoverageSummary: Equatable {
    var patchCount = 0
    var spacingMeters: Float = 0.09
}

struct LiveCoveragePatch: Sendable {
    let position: SIMD3<Float>
    let normal: SIMD3<Float>
}

struct LiveCoverageRaster: Sendable {
    let width: Int
    let height: Int
    let bytes: Data

    var isValid: Bool {
        (1...8192).contains(width) && (1...8192).contains(height) && bytes.count == width * height
    }

    func sample(x: Int, y: Int, fromWidth: Int, fromHeight: Int) -> UInt8 {
        let column = (2 * x + 1) * width / (2 * fromWidth)
        let row = (2 * y + 1) * height / (2 * fromHeight)
        return bytes[bytes.startIndex + row * width + column]
    }
}

/// Uses the saved depth orientation and native RGB intrinsics, independent of display rotation.
struct LiveCoverageFrame: Sendable {
    let transform: simd_float4x4
    let intrinsics: simd_float3x3
    let imageWidth: Int
    let imageHeight: Int
    let depthWidth: Int
    let depthHeight: Int
    let depth: Data
    let confidence: Data?
    let people: LiveCoverageRaster?
    let requiresPeopleMask: Bool

    func patches(luminance: LiveCoverageRaster?) -> [LiveCoveragePatch] {
        CommittedPhotoView(frame: self, luminance: luminance)?.patches() ?? []
    }
}

/// Photographic evidence from one durably committed RGB-D frame. Retains only the copied sidecar
/// rasters, tiny luminance raster, and calibration. The worker can transfer it without any I/O.
struct CommittedPhotoView: Sendable {
    private let frame: LiveCoverageFrame
    private let luminance: LiveCoverageRaster
    private let confidence: Data
    private let focal: SIMD2<Float>
    private let principal: SIMD2<Float>
    private let rgbSize: SIMD2<Float>
    private let depthSize: SIMD2<Float>
    private let rotation: simd_float3x3
    private let worldToCamera: simd_float3x3
    private let origin: SIMD3<Float>

    init?(frame: LiveCoverageFrame, luminance: LiveCoverageRaster?) {
        let (width, height) = (frame.depthWidth, frame.depthHeight)
        guard (5...2048).contains(width), (5...2048).contains(height),
              (1...8192).contains(frame.imageWidth), (1...8192).contains(frame.imageHeight),
              frame.depth.count == width * height * 2,
              let confidence = frame.confidence, confidence.count == width * height,
              frame.people?.isValid != false, !frame.requiresPeopleMask || frame.people != nil,
              let luminance, luminance.isValid,
              luminance.bytes.contains(where: { (24...235).contains($0) }) else { return nil }

        let k = frame.intrinsics.columns
        let (fx, fy, cx, cy) = (k.0.x, k.1.y, k.2.x, k.2.y)
        let rgbWidth = Float(frame.imageWidth), rgbHeight = Float(frame.imageHeight)
        let t = frame.transform.columns
        let rotation = simd_float3x3(t.0.xyz, t.1.xyz, t.2.xyz)
        let origin = t.3.xyz
        guard fx.isFinite, fy.isFinite, fx >= 1, fy >= 1,
              (0...rgbWidth).contains(cx), (0...rgbHeight).contains(cy),
              simd_length_squared(origin) <= 100_000_000,
              abs(t.0.w) < 0.001, abs(t.1.w) < 0.001, abs(t.2.w) < 0.001, abs(t.3.w - 1) < 0.001,
              abs(simd_length_squared(t.0.xyz) - 1) < 0.005,
              abs(simd_length_squared(t.1.xyz) - 1) < 0.005,
              abs(simd_length_squared(t.2.xyz) - 1) < 0.005,
              abs(simd_dot(t.0.xyz, t.1.xyz)) < 0.005,
              abs(simd_dot(t.0.xyz, t.2.xyz)) < 0.005,
              abs(simd_dot(t.1.xyz, t.2.xyz)) < 0.005,
              simd_determinant(rotation) > 0.995 else { return nil }

        self.frame = frame
        self.luminance = luminance
        self.confidence = confidence
        focal = SIMD2(fx, fy)
        principal = SIMD2(cx, cy)
        rgbSize = SIMD2(rgbWidth, rgbHeight)
        depthSize = SIMD2(Float(width), Float(height))
        self.rotation = rotation
        worldToCamera = simd_inverse(rotation)
        self.origin = origin
    }

    fileprivate func patches() -> [LiveCoveragePatch] {
        var patches: [LiveCoveragePatch] = []
        // At most 24 by 18 samples, each checked against its immediate LiDAR neighborhood.
        let stepX = (frame.depthWidth + 23) / 24
        let stepY = (frame.depthHeight + 17) / 18
        for y in stride(from: max(2, stepY / 2), to: frame.depthHeight - 2, by: stepY) {
            for x in stride(from: max(2, stepX / 2), to: frame.depthWidth - 2, by: stepX) {
                guard let surface = surface(x: x, y: y) else { continue }
                patches.append(LiveCoveragePatch(position: origin + rotation * surface.point,
                                                 normal: rotation * surface.normal))
            }
        }
        return patches
    }

    func hasPhoto(_ patch: LiveCoveragePatch) -> Bool {
        let local = worldToCamera * (patch.position - origin)
        let meters = -local.z
        guard (0.25...4).contains(meters) else { return false }
        let ray = local / meters
        let rgb = SIMD2(ray.x, -ray.y) * focal + principal
        let pixel = (rgb + 0.5) * depthSize / rgbSize - 0.5
        guard (1.5..<(depthSize.x - 2.5)).contains(pixel.x),
              (1.5..<(depthSize.y - 2.5)).contains(pixel.y) else { return false }
        let x = Int(pixel.x.rounded()), y = Int(pixel.y.rounded())
        guard let surface = surface(x: x, y: y) else { return false }

        let normalLengthSquared = simd_length_squared(patch.normal)
        guard normalLengthSquared.isFinite, normalLengthSquared > 0.001,
              simd_dot(simd_normalize(rotation * surface.normal), patch.normal) >=
                0.90 * normalLengthSquared.squareRoot() else { return false }

        // Use the observed tangent plane at the actual subpixel ray. The tight axial limit keeps
        // evidence on the visible surface, even when a second parallel wall has the same normal.
        let facing = -simd_dot(surface.normal, ray)
        guard facing >= 0.5 else { return false }
        let planeError = abs(simd_dot(surface.normal, local - surface.point))
        guard planeError <= 0.015, planeError <= 0.020 * facing else { return false }

        // The projected ray falls between sensor samples. Require each contributing depth pixel
        // to belong to the same continuous, unmasked surface before granting photo coverage.
        let lumaX = Int((pixel.x + 0.5) * Float(luminance.width) / depthSize.x)
        let lumaY = Int((pixel.y + 0.5) * Float(luminance.height) / depthSize.y)
        let light = luminance.bytes[luminance.bytes.startIndex + lumaY * luminance.width + lumaX]
        guard (24...235).contains(light) else { return false }
        let centerDepth = -surface.point.z
        let tolerance = depthTolerance(centerDepth)
        for row in footprint(pixel.y, centeredAt: y) {
            for column in footprint(pixel.x, centeredAt: x) where column != x || row != y {
                guard let neighbor = readDepth(column, row), abs(neighbor - centerDepth) <= tolerance,
                      abs(simd_dot(surface.normal, unproject(column, row, neighbor) - surface.point)) <= 0.015 else {
                    return false
                }
            }
        }
        return true
    }

    private func footprint(_ coordinate: Float, centeredAt center: Int) -> ClosedRange<Int> {
        let fraction = coordinate - Float(center)
        // A recorded depth sample may round-trip a fraction of a pixel off its integer center.
        if fraction < -0.001 { return (center - 1)...center }
        if fraction > 0.001 { return center...(center + 1) }
        return center...center
    }

    private func depthTolerance(_ center: Float) -> Float { max(0.025, center * 0.025) }

    private func readDepth(_ x: Int, _ y: Int) -> Float? {
        let index = y * frame.depthWidth + x
        guard (1...2).contains(confidence[confidence.startIndex + index]),
              frame.people?.sample(x: x, y: y, fromWidth: frame.depthWidth, fromHeight: frame.depthHeight) ?? 0 == 0
        else { return nil }
        let offset = frame.depth.startIndex + index * 2
        let mm = UInt16(frame.depth[offset]) | UInt16(frame.depth[offset + 1]) << 8
        return (250...4000).contains(mm) ? Float(mm) * 0.001 : nil
    }

    private func unproject(_ x: Int, _ y: Int, _ meters: Float) -> SIMD3<Float> {
        let rgb = (SIMD2(Float(x), Float(y)) + 0.5) * rgbSize / depthSize - 0.5
        let offset = (rgb - principal) * meters / focal
        return SIMD3(offset.x, -offset.y, -meters)
    }

    private func surface(x: Int, y: Int) -> (point: SIMD3<Float>, normal: SIMD3<Float>)? {
        let light = luminance.sample(x: x, y: y, fromWidth: frame.depthWidth, fromHeight: frame.depthHeight)
        guard (24...235).contains(light), let center = readDepth(x, y),
              let left = readDepth(x - 2, y), let right = readDepth(x + 2, y),
              let up = readDepth(x, y - 2), let down = readDepth(x, y + 2) else { return nil }
        let tolerance = depthTolerance(center)
        let minimum = min(min(left, right), min(up, down))
        let maximum = max(max(left, right), max(up, down))
        guard center - minimum <= tolerance, maximum - center <= tolerance else { return nil }
        let point = unproject(x, y, center)
        let across = unproject(x + 2, y, right) - unproject(x - 2, y, left)
        let vertical = unproject(x, y - 2, up) - unproject(x, y + 2, down)
        let normal = simd_normalize(simd_cross(across, vertical))
        guard simd_dot(normal, simd_normalize(-point)) >= 0.5 else { return nil }
        return (point, normal)
    }
}

private extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { SIMD3(x, y, z) }
}

struct LiveCoverageMap {
    static let capacity = 6144
    private var cellSize = LiveCoverageSummary().spacingMeters
    private var occupied: Set<SIMD3<Int32>> = []
    private(set) var representatives: [LiveCoveragePatch] = []

    var summary: LiveCoverageSummary { .init(patchCount: representatives.count, spacingMeters: cellSize) }

    // When the spacing changes the renderer replaces its old markers with the returned set.
    // Each marker stays at an actual observed location, even after several reductions.
    mutating func add(_ patches: [LiveCoveragePatch]) -> [LiveCoveragePatch] {
        let previousSpacing = cellSize
        let previousCount = representatives.count
        for patch in patches {
            guard simd_length_squared(patch.position) <= 110_000_000 else { continue }
            guard !occupied.contains(cell(for: patch.position)) else { continue }
            while representatives.count >= Self.capacity {
                cellSize *= 2
                occupied.removeAll(keepingCapacity: true)
                let previous = representatives
                representatives = []
                for point in previous { insert(point) }
            }
            insert(patch)
        }
        if cellSize != previousSpacing { return representatives }
        return Array(representatives.dropFirst(previousCount))
    }

    private func cell(for point: SIMD3<Float>) -> SIMD3<Int32> {
        let coordinates = point / cellSize
        return SIMD3(Int32(floor(coordinates.x)), Int32(floor(coordinates.y)), Int32(floor(coordinates.z)))
    }

    private mutating func insert(_ patch: LiveCoveragePatch) {
        if occupied.insert(cell(for: patch.position)).inserted { representatives.append(patch) }
    }
}

/// A single-slot handoff from the recorder. It holds only copied raster data and can shed work
/// whenever sampling or the main-thread renderer falls behind the camera writer.
final class LiveCoverageWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "OpenWalkthrough.live-coverage", qos: .utility)
    private let lock = NSLock()
    private var busy = false
    private var stopped = false
    private var ready: (patches: [LiveCoveragePatch], view: CommittedPhotoView?)?

    func submitCommitted(_ frame: LiveCoverageFrame, luminance: () -> LiveCoverageRaster?) {
        let accepted = lock.withLock {
            guard !stopped, !busy, ready == nil else { return false }
            busy = true
            return true
        }
        guard accepted else { return }
        let raster = luminance()
        queue.async { [self] in
            let view = CommittedPhotoView(frame: frame, luminance: raster)
            let patches = view?.patches() ?? []
            lock.withLock {
                busy = false
                if !stopped, let view { ready = (patches, view) }
            }
        }
    }

    func takeReadyView() -> (patches: [LiveCoveragePatch], view: CommittedPhotoView?)? {
        lock.withLock {
            let result = ready
            ready = nil
            return result
        }
    }

    func takeReady() -> [LiveCoveragePatch]? {
        takeReadyView()?.patches
    }

    func stop() {
        lock.withLock {
            stopped = true
            ready = nil
        }
    }
}
