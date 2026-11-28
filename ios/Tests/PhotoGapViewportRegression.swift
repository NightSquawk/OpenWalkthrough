// From the project root on macOS:
// xcrun swiftc -O -warnings-as-errors Sources/LiveCoverage.swift Sources/PhotoGapEvidence.swift Sources/CommittedPhotoView.swift Sources/PhotoGapOverlay.swift Tests/PhotoGapViewportRegression.swift -o "$TMPDIR/photo-gap-viewport-regression"
// "$TMPDIR/photo-gap-viewport-regression"
import CoreGraphics
import CoreVideo
import Foundation
import simd

@main
struct PhotoGapViewportRegression {
    private static let width = 144
    private static let height = 88
    private static let intrinsics = simd_float3x3(SIMD3(400, 0, 0), SIMD3(0, 320, 0), SIMD3(297.5, 169.5, 1))
    private static let cameraOrigin = SIMD3<Float>(3, 1, 5)
    private static let camera = simd_float4x4(SIMD4(0, 0, -1, 0), SIMD4(0, 1, 0, 0),
                                             SIMD4(1, 0, 0, 0), SIMD4(cameraOrigin, 1))
    // After rotating the 144×88 sensor into portrait, aspect fill doubles the horizontal scale
    // and crops a quarter of the rotated image from each side.
    private static let portrait = CGSize(width: 110, height: 360)
    private static let display = CGAffineTransform(a: 0, b: 1, c: -2, d: 0, tx: 1.5, ty: 0)

    static func main() throws {
        try projectionAndPhotoEvidence()
        try zoomedViewport()
        try rejectsUnreliableSurfaceSamples()
        print("Photo gap viewport regression passed")
    }

    private static func zoomedViewport() throws {
        // The center half of the 1× view has reliable depth; the outer area does not.
        let depth = try depthBuffer { _, _ in 2 }
        let confidence = try confidenceBuffer { x, y in (34...110).contains(x) && (30...58).contains(y) ? 2 : 0 }
        var evidence = PhotoGapEvidence()
        let recent = CommittedPhotoViews()
        var missing: [LiveCoveragePatch] = []
        let wideCount = sample(depth, confidence, evidence: &evidence, recent: recent, missing: &missing)
        let zoomCount = sample(depth, confidence, previewZoom: 2, evidence: &evidence, recent: recent, missing: &missing)
        try check((wideCount ?? 0) < 234 && zoomCount == 234 && missing.count == 234,
                  "Zoomed guidance tests the visible central surface")
        for (index, x, y) in [(0, 38, 54), (12, 38, 33), (233, 106, 33)] {
            try check(simd_distance(missing[index].position, worldPoint(x: x, y: y)) < 0.0001,
                      "Centered 2× viewport sample \(index) maps to the correct world point")
        }
        let invalid = sample(depth, confidence, previewZoom: .nan, evidence: &evidence, recent: recent, missing: &missing)
        try check(invalid == nil && missing.isEmpty, "Invalid zoom clears guidance")
    }

    private static func projectionAndPhotoEvidence() throws {
        let depth = try depthBuffer { _, _ in 2 }
        let confidence = try confidenceBuffer { x, _ in x < width / 2 ? 1 : 2 }
        var evidence = PhotoGapEvidence()
        var recent = CommittedPhotoViews()
        var missing: [LiveCoveragePatch] = []
        let checked = sample(depth, confidence, evidence: &evidence, recent: recent, missing: &missing)
        try check(checked == 234 && missing.count == 234, "Every visible point starts missing")
        for (index, x, y) in [(0, 4, 64), (12, 4, 23), (110, 68, 44), (123, 76, 44),
                              (221, 140, 64), (233, 140, 23)] {
            let patch = missing[index]
            try check(simd_distance(patch.position, worldPoint(x: x, y: y)) < 0.0001,
                      "Portrait sample \(index) uses depth pixel (\(x), \(y))")
            try check(simd_distance(patch.normal, SIMD3(1, 0, 0)) < 0.0001 &&
                      simd_dot(patch.normal, cameraOrigin - patch.position) > 0,
                      "Sample \(index) has a camera-facing world-space normal")
        }
        try check(evidence.count == 0, "Current depth alone does not create photo evidence")

        recent.insert(try photo(millimeters: 1750))
        let occluded = sample(depth, confidence, evidence: &evidence, recent: recent, missing: &missing)
        try check(occluded == checked && missing.count == 234 && evidence.count == 0,
                  "A foreground photo leaves the farther plane missing")

        recent.insert(try photo(millimeters: 2000))
        let photographed = sample(depth, confidence, evidence: &evidence, recent: recent, missing: &missing)
        try check(photographed == checked && missing.isEmpty && evidence.count > 0,
                  "A committed photo of the visible plane clears its gaps and records confirmations")

        for _ in 0..<CommittedPhotoViews.capacity { recent.insert(try photo(millimeters: 1750)) }
        let revisited = sample(depth, confidence, evidence: &evidence, recent: recent, missing: &missing)
        try check(revisited == checked && missing.isEmpty,
                  "Confirmed coverage persists after the photo leaves the recent views")
    }

    private static func rejectsUnreliableSurfaceSamples() throws {
        let depth = try depthBuffer { x, y in
            switch (x, y) {
            case (20, 44): .nan
            case (28, 44): .infinity
            case (36, 44): 0.25
            case (44, 44): 4.5
            case (63, 47): 2.04 // Off-plane diagonal neighbor of (60, 44).
            default: 2
            }
        }
        let confidence = try confidenceBuffer { x, y in
            switch (x, y) {
            case (15, 47): 0 // Diagonal neighbor of (12, 44).
            case (52, 44): 3 // Unknown confidence value.
            default: 2
            }
        }
        let mask = try buffer(width: width / 2, height: height / 2, format: kCVPixelFormatType_OneComponent8) {
            (x, y) -> UInt8 in x == 2 && y == 32 ? 255 : 0
        }
        var evidence = PhotoGapEvidence()
        let recent = CommittedPhotoViews()
        var missing: [LiveCoveragePatch] = []
        let checked = sample(depth, confidence, mask: mask, requiresMask: true,
                             evidence: &evidence, recent: recent, missing: &missing)
        try check(checked == missing.count && missing.contains(where: {
            simd_distance($0.position, worldPoint(x: 140, y: 23)) < 0.0001
        }), "An unmasked, high-confidence plane remains visible")
        for (x, y) in [(4, 64), (12, 44), (20, 44), (28, 44), (36, 44), (44, 44), (52, 44), (60, 44)] {
            let ray = simd_normalize(worldPoint(x: x, y: y) - cameraOrigin)
            let hasMark = missing.contains {
                let offset = $0.position - cameraOrigin
                return simd_distance(simd_normalize(offset), ray) < 0.0001
            }
            try check(!hasMark, "Rejected depth pixel (\(x), \(y)) must not produce a mark")
        }
        for (candidateConfidence, candidateMask) in [(confidence, nil), (confidence, depth), (nil, mask), (mask, mask)] {
            let unavailable = sample(depth, candidateConfidence, mask: candidateMask, requiresMask: true,
                                     evidence: &evidence, recent: recent, missing: &missing)
            try check(unavailable == nil && missing.isEmpty, "Unavailable or incompatible rasters clear the samples")
        }
    }

    private static func sample(_ depth: CVPixelBuffer, _ confidence: CVPixelBuffer?, mask: CVPixelBuffer? = nil,
                               requiresMask: Bool = false, previewZoom: CGFloat = 1, evidence: inout PhotoGapEvidence,
                               recent: CommittedPhotoViews, missing: inout [LiveCoveragePatch]) -> Int? {
        PhotoGapViewportSampler.sample(
            imageSize: CGSize(width: width * 4, height: height * 4), intrinsics: intrinsics,
            displayTransform: display, cameraTransform: camera, viewport: portrait, previewZoom: previewZoom, depthMap: depth,
            confidenceMap: confidence, peopleMask: mask, requiresPeopleMask: requiresMask,
            evidence: &evidence, recent: recent, missingSamples: &missing
        )
    }

    private static func worldPoint(x: Int, y: Int) -> SIMD3<Float> {
        SIMD3(1, 1 + Float(42 - y) * 0.025, 5 - Float(x - 74) * 0.02)
    }

    private static func photo(millimeters: UInt16) throws -> CommittedPhotoView {
        let depths = [UInt16](repeating: millimeters.littleEndian, count: width * height)
        let frame = LiveCoverageFrame(transform: camera, intrinsics: intrinsics, imageWidth: width * 4,
                                      imageHeight: height * 4, depthWidth: width, depthHeight: height,
                                      depth: depths.withUnsafeBytes { Data($0) },
                                      confidence: Data(repeating: 2, count: width * height),
                                      people: nil, requiresPeopleMask: false)
        let luminance = LiveCoverageRaster(width: 8, height: 6, bytes: Data(repeating: 128, count: 48))
        guard let view = CommittedPhotoView(frame: frame, luminance: luminance) else {
            throw Failure("Could not construct a committed photo fixture")
        }
        return view
    }

    private static func depthBuffer(_ value: (Int, Int) -> Float) throws -> CVPixelBuffer {
        try buffer(width: width, height: height, format: kCVPixelFormatType_DepthFloat32, value: value)
    }

    private static func confidenceBuffer(_ value: (Int, Int) -> UInt8) throws -> CVPixelBuffer {
        try buffer(width: width, height: height, format: kCVPixelFormatType_OneComponent8, value: value)
    }

    private static func buffer<Pixel>(width: Int, height: Int, format: OSType,
                                      value: (Int, Int) -> Pixel) throws -> CVPixelBuffer {
        let stride = MemoryLayout<Pixel>.stride
        let rowBytes = width * stride + 64
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: rowBytes * height, alignment: 64)
        bytes.initializeMemory(as: UInt8.self, repeating: 255, count: rowBytes * height)
        for y in 0..<height {
            for x in 0..<width {
                bytes.storeBytes(of: value(x, y), toByteOffset: y * rowBytes + x * stride, as: Pixel.self)
            }
        }
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreateWithBytes(kCFAllocatorDefault, width, height, format, bytes, rowBytes, {
            _, address in
            if let address { UnsafeMutableRawPointer(mutating: address).deallocate() }
        }, nil, nil, &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            bytes.deallocate()
            throw Failure("Could not create padded pixel buffer: \(status)")
        }
        try check(CVPixelBufferGetBytesPerRow(buffer) == rowBytes, "Pixel buffer must retain its padded row stride")
        return buffer
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message) }
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}
