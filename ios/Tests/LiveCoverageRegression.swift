import Foundation
import simd

// Run from the project root on macOS with Xcode selected:
// xcrun swiftc -O Sources/LiveCoverage.swift Tests/LiveCoverageRegression.swift -o "$TMPDIR/live-coverage-regression"
// "$TMPDIR/live-coverage-regression"
@main
struct LiveCoverageRegression {
    static func main() throws {
        let light = LiveCoverageRaster(width: 1, height: 1, bytes: Data([120]))
        let clean = fixture()
        let patches = clean.patches(luminance: light)
        try check(patches.count == 1, "A valid synthetic plane yields one patch")
        let patch = patches[0]
        try check(simd_distance(patch.position, SIMD3(2, 1, 3)) < 0.001, "Unprojection uses native image and the saved world pose")
        try check(simd_distance(patch.normal, SIMD3(1, 0, 0)) < 0.001, "Patch faces the recorded camera")

        try check(clean.patches(luminance: nil).isEmpty, "Missing image samples yield no coverage")
        for intensity: UInt8 in [0, 255] {
            let extremes = LiveCoverageRaster(width: 1, height: 1, bytes: Data([intensity]))
            try check(clean.patches(luminance: extremes).isEmpty, "Clipped exposures yield no coverage")
        }
        try check(fixture(confidence: nil).patches(luminance: light).isEmpty, "Missing confidence yields no coverage")
        for value: UInt8 in [0, 3] {
            var confidence = Data(repeating: 2, count: 25)
            confidence[10] = value
            try check(fixture(confidence: confidence).patches(luminance: light).isEmpty,
                      "Low or invalid neighbor confidence yields no coverage")
        }
        try check(fixture(requiresPeopleMask: true).patches(luminance: light).isEmpty,
                  "A missing expected people mask yields no coverage")
        var mask = Data(repeating: 0, count: 100)
        for index in [55, 51] {
            mask[index] = 255
            let people = LiveCoverageRaster(width: 10, height: 10, bytes: mask)
            try check(fixture(people: people).patches(luminance: light).isEmpty,
                      "A differently sized mask rejects the center or its neighbor")
            mask[index] = 0
        }
        let emptyMask = LiveCoverageRaster(width: 10, height: 10, bytes: mask)
        try check(fixture(people: emptyMask, requiresPeopleMask: true).patches(luminance: light).count == 1,
                  "A valid clear mask allows coverage")

        for invalidDepth: UInt16 in [0, 4100, 1700] {
            var depths = [UInt16](repeating: 2000, count: 25)
            depths[10] = invalidDepth
            try check(fixture(depths: depths).patches(luminance: light).isEmpty,
                      "Missing, out-of-range, or discontinuous depth yields no coverage")
        }
        try check(fixture(focalLength: .nan).patches(luminance: light).isEmpty, "Invalid camera calibration yields no coverage")
        var invalidTransform = matrix_identity_float4x4
        invalidTransform.columns.3.x = .infinity
        try check(fixture(transform: invalidTransform).patches(luminance: light).isEmpty, "Invalid poses yield no coverage")

        var coverage = LiveCoverageMap()
        try check(coverage.add(patches + patches).count == 1, "Repeated photos deduplicate sampled cells")
        try check(coverage.add(patches).isEmpty, "Count is stable across repeated photos")
        let sweep = (0..<(LiveCoverageMap.capacity + 1)).map {
            LiveCoveragePatch(position: SIMD3(Float($0), 0, 0), normal: patch.normal)
        }
        let replacement = coverage.add(sweep)
        try check(coverage.summary.spacingMeters > LiveCoverageSummary().spacingMeters,
                  "Full marker grids widen their spacing")
        try check(replacement.count == coverage.summary.patchCount && replacement.count <= LiveCoverageMap.capacity,
                  "The compacted set replaces all displayed markers within budget")
        try check(coverage.add(sweep).isEmpty, "Revisiting a compacted room deduplicates its observations")
        let laterWall = LiveCoveragePatch(position: SIMD3(-32, 2, -19), normal: patch.normal)
        try check(coverage.add([laterWall]).last?.position == laterWall.position,
                  "A new surface after the first full grid still acquires a marker")
        coverage = LiveCoverageMap()
        try check(coverage.summary == LiveCoverageSummary() && coverage.add(patches).count == 1,
                  "A new scan has an empty coverage map")

        let worker = LiveCoverageWorker()
        try check(worker.takeReady() == nil, "No patches exist before a committed frame is submitted")
        worker.submitCommitted(clean) { light }
        var duplicateWasAccepted = false
        worker.submitCommitted(clean) { duplicateWasAccepted = true; return light }
        try check(!duplicateWasAccepted, "The queue sheds work while a result is pending")
        let deadline = Date().addingTimeInterval(3)
        var received: [LiveCoveragePatch]?
        while received == nil, Date() < deadline {
            received = worker.takeReady()
            if received == nil { Thread.sleep(forTimeInterval: 0.005) }
        }
        try check(received?.count == 1 && worker.takeReady() == nil, "A committed result is delivered once")
        worker.submitCommitted(clean) { light }
        worker.stop()
        try check(worker.takeReady() == nil, "Ending a scan clears pending coverage")
        worker.submitCommitted(clean) { throwawayLuminance() }
        print("Live coverage regression passed")
    }

    private static func throwawayLuminance() -> LiveCoverageRaster? {
        fatalError("A stopped scan must reject late committed frames")
    }

    private static func fixture(
        depths: [UInt16] = Array(repeating: 2000, count: 25),
        confidence: Data? = Data(repeating: 2, count: 25),
        people: LiveCoverageRaster? = nil,
        requiresPeopleMask: Bool = false,
        focalLength: Float = 50,
        transform: simd_float4x4 = simd_float4x4(SIMD4(0, 0, -1, 0), SIMD4(0, 1, 0, 0),
                                                SIMD4(1, 0, 0, 0), SIMD4(4, 1, 3, 1))
    ) -> LiveCoverageFrame {
        let depth = Data(depths.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] })
        let calibration = simd_float3x3(SIMD3(focalLength, 0, 0), SIMD3(0, 40, 0), SIMD3(49.5, 39.5, 1))
        return LiveCoverageFrame(transform: transform, intrinsics: calibration, imageWidth: 100, imageHeight: 80,
                                 depthWidth: 5, depthHeight: 5, depth: depth, confidence: confidence,
                                 people: people, requiresPeopleMask: requiresPeopleMask)
    }

    private static func check(_ condition: @autoclosure () -> Bool, _ reason: String) throws {
        guard condition() else { throw Failure(reason: reason) }
    }

    private struct Failure: Error { let reason: String }
}
