import Foundation
import simd

// xcrun swiftc -O Sources/LiveCoverage.swift Sources/CommittedPhotoView.swift \
//   Tests/CommittedPhotoViewRegression.swift -o "$TMPDIR/committed-photo-regression"
@main
struct CommittedPhotoViewRegression {
    static func main() throws {
        let clear = fixture()
        let point = patch(x: 98.25, y: 76.25)
        let view = try requireView(clear)
        try check(clear.patches(luminance: light).allSatisfy { simd_distance($0.position, point.position) > 0.055 },
                  "The probe lies outside the old sparse match radius")
        try check(view.hasPhoto(point), "A valid subpixel ray between sparse samples has photographic evidence")
        try check(!view.hasPhoto(patch(x: -10, y: 76)), "Outside-frustum patches are rejected")
        try check(!view.hasPhoto(patch(x: 98.25, y: 76.25, depth: -2)), "Behind-camera patches are rejected")
        try check(!view.hasPhoto(patch(x: 98.25, y: 76.25, depth: 2.03)), "A nearby parallel wall is rejected")
        try check(!view.hasPhoto(patch(x: 98.25, y: 76.25, depth: 1.95)), "A surface in front of the measurement is rejected")
        try check(!view.hasPhoto(patch(x: 98.25, y: 76.25, normal: SIMD3(-1, 0, 0))),
                  "Flipped normals are rejected")
        try check(!view.hasPhoto(patch(x: 98.25, y: 76.25, normal: SIMD3(0, 0, 1))),
                  "Orthogonal surfaces are rejected")
        try check(!view.hasPhoto(patch(x: 98.25, y: 76.25, normal: .zero)), "Invalid normals are rejected")

        var depths = [UInt16](repeating: 2000, count: width * height)
        depths[76 * width + 100] = 1700
        let edge = try requireView(fixture(depths: depths))
        try check(!edge.hasPhoto(point), "The depth-neighborhood gate rejects an occlusion edge")
        depths[76 * width + 100] = 2000
        depths[77 * width + 99] = 1970
        let diagonal = try requireView(fixture(depths: depths))
        try check(!diagonal.hasPhoto(point), "The projected footprint rejects a foreground diagonal pixel")
        let foreground = try requireView(fixture(depths: .init(repeating: 1700, count: width * height)))
        try check(!foreground.hasPhoto(point), "A foreground surface occludes the wall behind it")

        var confidence = Data(repeating: 2, count: width * height)
        confidence[77 * width + 99] = 0
        let unconfident = try requireView(fixture(confidence: confidence))
        try check(!unconfident.hasPhoto(point), "Low confidence within the projected footprint is rejected")
        var mask = Data(repeating: 0, count: width * height)
        mask[77 * width + 99] = 255
        let masked = try requireView(fixture(mask: mask))
        try check(!masked.hasPhoto(point), "A masked person within the projected footprint is rejected")
        try check(CommittedPhotoView(frame: fixture(requiresMask: true), luminance: light) == nil,
                  "A required people mask must be present")
        try check(CommittedPhotoView(frame: clear, luminance: nil) == nil, "Missing luminance cannot create evidence")
        for clipped: UInt8 in [23, 236] {
            var bytes = light.bytes
            bytes[9 * light.width + 12] = clipped
            let raster = LiveCoverageRaster(width: light.width, height: light.height, bytes: bytes)
            let clippedView = try requireView(clear, luminance: raster)
            try check(!clippedView.hasPhoto(point), "Dark or bright projected image regions are rejected")
        }

        var cache = CommittedPhotoViews()
        try check(!cache.hasPhoto(point), "An empty scan has no photographic evidence")
        cache.insert(view)
        for offset in 1..<CommittedPhotoViews.capacity {
            cache.insert(try requireView(fixture(shift: 10 * Float(offset))))
        }
        try check(cache.hasPhoto(point), "The oldest of six views can still provide evidence")
        cache.insert(try requireView(fixture(shift: 60)))
        try check(!cache.hasPhoto(point), "The seventh view evicts the oldest view")
        try check(cache.hasPhoto(patch(x: 98.25, y: 76.25, shift: 10)), "The next-oldest view is retained")
        try check(cache.hasPhoto(patch(x: 98.25, y: 76.25, shift: 60)), "The most recent view is retained")

        let worker = LiveCoverageWorker()
        try check(worker.takeReadyView() == nil, "No evidence is delivered before a committed submission")
        var latticeMask = Data(repeating: 0, count: width * height)
        for y in stride(from: 5, to: height - 2, by: 11) {
            for x in stride(from: 5, to: width - 2, by: 11) { latticeMask[y * width + x] = 255 }
        }
        worker.submitCommitted(fixture(mask: latticeMask)) { light }
        let deadline = Date().addingTimeInterval(3)
        var received: (patches: [LiveCoveragePatch], view: CommittedPhotoView?)?
        while received == nil, Date() < deadline {
            received = worker.takeReadyView()
            if received == nil { Thread.sleep(forTimeInterval: 0.005) }
        }
        try check(received?.patches.isEmpty == true && received?.view?.hasPhoto(point) == true,
                  "A view with off-grid evidence is delivered even when no sparse probe passes")
        try check(worker.takeReadyView() == nil, "The single-slot result is consumed once")
        worker.stop()
        print("Committed photo view regression passed")
    }

    private static let width = 256
    private static let height = 192
    private static let light = LiveCoverageRaster(width: 32, height: 24, bytes: Data(repeating: 120, count: 32 * 24))

    private static func fixture(
        depths: [UInt16] = .init(repeating: 2000, count: width * height),
        confidence: Data = .init(repeating: 2, count: width * height),
        mask: Data? = nil,
        requiresMask: Bool = false,
        shift: Float = 0
    ) -> LiveCoverageFrame {
        let transform = simd_float4x4(SIMD4(0, 0, -1, 0), SIMD4(0, 1, 0, 0),
                                      SIMD4(1, 0, 0, 0), SIMD4(4, 1, 3 + shift, 1))
        let calibration = simd_float3x3(SIMD3(900, 0, 0), SIMD3(0, 860, 0), SIMD3(634, 475, 1))
        let depth = Data(depths.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] })
        let people = mask.map { LiveCoverageRaster(width: width, height: height, bytes: $0) }
        return LiveCoverageFrame(transform: transform, intrinsics: calibration, imageWidth: 1280, imageHeight: 960,
                                 depthWidth: width, depthHeight: height, depth: depth, confidence: confidence,
                                 people: people, requiresPeopleMask: requiresMask)
    }

    // The independent fixture camera maps local -Z to world -X, +Y to +Y, and +X to -Z.
    private static func patch(x: Float, y: Float, depth: Float = 2, shift: Float = 0,
                              normal: SIMD3<Float> = SIMD3(1, 0, 0)) -> LiveCoveragePatch {
        let rgbX = 5 * x + 2, rgbY = 5 * y + 2
        return LiveCoveragePatch(position: SIMD3(4 - depth, 1 + (475 - rgbY) * depth / 860,
                                                3 + shift - (rgbX - 634) * depth / 900), normal: normal)
    }

    private static func requireView(_ frame: LiveCoverageFrame,
                                    luminance: LiveCoverageRaster = light) throws -> CommittedPhotoView {
        guard let view = CommittedPhotoView(frame: frame, luminance: luminance) else {
            throw Failure(reason: "A usable calibrated frame should produce a view")
        }
        return view
    }

    private static func check(_ condition: @autoclosure () -> Bool, _ reason: String) throws {
        guard condition() else { throw Failure(reason: reason) }
    }

    private struct Failure: Error { let reason: String }
}
