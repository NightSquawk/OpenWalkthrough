// From the project root on macOS:
// xcrun swiftc -O Sources/LiveCoverage.swift Sources/PhotoGapEvidence.swift Tests/PhotoGapRegression.swift -o "$TMPDIR/photo-gap-regression"
// "$TMPDIR/photo-gap-regression"
@main
struct PhotoGapRegression {
    static func main() throws {
        try sparseEvidence()
        try separatesSurfaces()
        try crossesGridBoundaries()
        try evictsOldEvidence()
        try boundsDenseCells()
        try rejectsInvalidEvidence()
        print("Photo gap regression passed")
    }

    private static func sparseEvidence() throws {
        let measured = point(0.005)
        var evidence = PhotoGapEvidence()
        try check(!evidence.hasPhoto(measured), "An empty scan has no photo evidence")
        evidence.record([measured])
        try check(evidence.hasPhoto(measured), "A committed photo covers its actual sample")
        try check(evidence.hasPhoto(point(0.040, 0.01, 0.005, normal: SIMD3(0.1, 0, 2))),
                  "A nearby same-side revisit tolerates slight changes in position and normal")
        try check(!evidence.hasPhoto(point(0.080)), "An unsampled part of the coarse marker cell stays a gap")
        try check(!evidence.hasPhoto(point(0.052, 0.045)), "A diagonal outside the radius stays a gap")
        for _ in 0..<100 { evidence.record([point(0.015), measured]) }
        try check(evidence.count == 1, "Near-identical committed patches collapse to one representative")
        try check(!evidence.hasPhoto(point(0.065)), "Refreshes retain the original measured representative")
    }

    private static func separatesSurfaces() throws {
        let front = point(0)
        let back = point(0, 0, 0.01, normal: SIMD3(0, 0, -1))
        let perpendicular = point(0, normal: SIMD3(1, 0, 0))
        let nextPlane = point(0, 0, 0.035)
        var evidence = PhotoGapEvidence()
        evidence.record([front])
        try check(!evidence.hasPhoto(back), "Nearby back-facing evidence needs its own photo")
        try check(!evidence.hasPhoto(perpendicular), "Perpendicular surfaces cannot share evidence")
        try check(!evidence.hasPhoto(nextPlane), "A parallel plane beyond the tolerance stays a gap")
        let tilted = point(0.040, 0, 0.017, normal: SIMD3(0.4, 0, 0.9165))
        try check(!evidence.hasPhoto(tilted), "Distance to the query plane must also be within tolerance")
        evidence.record([back, perpendicular, nextPlane])
        try check(evidence.count == 4 && [front, back, perpendicular, nextPlane].allSatisfy(evidence.hasPhoto),
                  "Separately photographed surfaces retain independent evidence in the same fine grid cell")
    }

    private static func crossesGridBoundaries() throws {
        var evidence = PhotoGapEvidence()
        evidence.record([point(0.059, 0.059), point(-0.059, -0.001)])
        try check(evidence.hasPhoto(point(0.061, 0.061)), "Matches cross positive cell boundaries on both axes")
        try check(evidence.hasPhoto(point(-0.061, 0.001)), "Matches cross negative cell boundaries and the origin")
        evidence.record([point(0.061, 0.061)])
        try check(evidence.count == 2, "Revisits deduplicate across bucket boundaries")
        try check(!evidence.hasPhoto(point(0.119, 0.059)), "Proximity to an adjacent bucket alone is insufficient")
    }

    private static func evictsOldEvidence() throws {
        var evidence = PhotoGapEvidence(capacity: 3)
        let first = point(0)
        let second = point(1)
        let third = point(2)
        evidence.record([first, second, third, second, first])
        evidence.record([point(3)])
        try check(evidence.count == 3 && evidence.hasPhoto(first) && evidence.hasPhoto(second),
                  "Committing a revisit protects both old and middle slots from eviction")
        try check(!evidence.hasPhoto(third) && evidence.hasPhoto(point(3)), "Eviction reuses the least recent slot")
        for index in 4...2000 { evidence.record([point(Float(index))]) }
        try check(evidence.count == 3 && (1998...2000).allSatisfy { evidence.hasPhoto(point(Float($0))) },
                  "Repeated slot reuse retains the latest surfaces at capacity")
        try check(!evidence.hasPhoto(point(1997)) && !evidence.hasPhoto(first), "Evicted positions leave no stale evidence")

        var single = PhotoGapEvidence(capacity: 1)
        single.record([first, second, third, first])
        try check(single.count == 1 && single.hasPhoto(first) && !single.hasPhoto(second) && !single.hasPhoto(third),
                  "The oldest and newest can be the same slot")
    }

    private static func boundsDenseCells() throws {
        var evidence = PhotoGapEvidence()
        let front = point(0.008, 0.008, 0.008, normal: SIMD3(0, 0, -1))
        evidence.record([front])
        var samples: [LiveCoveragePatch] = []
        for x: Float in [0.008, 0.028, 0.048] {
            for y: Float in [0.008, 0.028, 0.048] {
                for z: Float in [0.008, 0.028, 0.048] {
                    samples.append(point(x, y, z))
                }
            }
        }
        evidence.record(Array(samples.prefix(10)))
        evidence.record([front])
        evidence.record(Array(samples.dropFirst(10).prefix(2)))
        try check(evidence.count == 12 && evidence.hasPhoto(front), "A dense cell evicts its oldest unrefreshed sample")
        evidence.record(Array(samples.dropFirst(12)))
        try check(evidence.count == 12 && !evidence.hasPhoto(front) && evidence.hasPhoto(samples.last!),
                  "A dense cell stays bounded and retains newly committed samples")
    }

    private static func rejectsInvalidEvidence() throws {
        let bad = [point(.nan), point(.infinity), point(.greatestFiniteMagnitude),
                   point(0, normal: .zero), point(0, normal: SIMD3(0, .nan, 1))]
        var evidence = PhotoGapEvidence()
        evidence.record(bad)
        try check(evidence.count == 0, "Invalid coordinates and normals cannot create entries")
        evidence.record([point(0)])
        try check(!bad.contains(where: evidence.hasPhoto), "Invalid queries cannot match real entries")
        var disabled = PhotoGapEvidence(capacity: -1)
        disabled.record([point(0)])
        try check(disabled.capacity == 0 && disabled.count == 0 && !disabled.hasPhoto(point(0)),
                  "A zero-capacity map drops all evidence")
        try check(PhotoGapEvidence(capacity: .max).capacity == PhotoGapEvidence.defaultCapacity,
                  "Capacity cannot exceed the supported maximum")
    }

    private static func point(
        _ x: Float, _ y: Float = 0, _ z: Float = 0, normal: SIMD3<Float> = SIMD3(0, 0, 1)
    ) -> LiveCoveragePatch {
        LiveCoveragePatch(position: SIMD3(x, y, z), normal: normal)
    }

    private static func check(_ condition: @autoclosure () -> Bool, _ reason: String) throws {
        guard condition() else { throw Failure(reason: reason) }
    }

    private struct Failure: Error, CustomStringConvertible {
        let reason: String
        var description: String { reason }
    }
}
