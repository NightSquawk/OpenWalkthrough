import Foundation
import simd

/// All comparisons concern RoomPlan's fitted straight wall, in one capture segment's AR world.
struct DiagnosticWallFit {
    let id: UUID
    let start, end: SIMD2<Double>
    let bottom, top: Double

    var length: Double { simd_distance(start, end) }
    var isValid: Bool {
        start.x.isFinite && start.y.isFinite && end.x.isFinite && end.y.isFinite &&
            bottom.isFinite && top.isFinite && top - bottom >= 0.6 && length.isFinite && length >= 0.75
    }
}

struct DiagnosticWallRevision: Encodable, Sendable {
    let wallID: UUID
    let referenceElapsedSeconds, elapsedSeconds: Double
    let axisChangeDegrees, perpendicularShiftMeters, overlapMeters: Double

    var score: Double {
        max(axisChangeDegrees / DiagnosticWallMonitor.angleThresholdDegrees,
            perpendicularShiftMeters / DiagnosticWallMonitor.shiftThresholdMeters)
    }
}

struct DiagnosticWallMonitor {
    static let wallLimit = 128
    static let eventLimit = 24
    static let angleThresholdDegrees = 3.0
    static let shiftThresholdMeters = 0.06
    struct Summary: Encodable, Sendable {
        var comparableFits = 0
        var revisions = 0
        var eventsOffered = 0
        var strongest: [DiagnosticWallRevision] = []
    }
    private struct Reference {
        let fit: DiagnosticWallFit
        let referenceTime: Double
        var lastSeen: Double
    }
    private var references: [UUID: Reference] = [:]
    private var lastEventTime = -Double.infinity
    private(set) var summary = Summary()
    private(set) var latestRevision: DiagnosticWallRevision?

    /// Called by the live room sampler at most once per second, plus its final room. References are
    /// retained across temporary absences. A disjoint replacement resets that wall's baseline.
    mutating func inspect(_ walls: [DiagnosticWallFit], at time: Double) -> DiagnosticWallRevision? {
        var peak: DiagnosticWallRevision?
        for wall in walls.prefix(Self.wallLimit) where wall.isValid {
            guard let reference = references[wall.id] else {
                if references.count == Self.wallLimit, let oldest = references.min(by: { $0.value.lastSeen < $1.value.lastSeen })?.key {
                    references.removeValue(forKey: oldest)
                }
                references[wall.id] = Reference(fit: wall, referenceTime: time, lastSeen: time)
                continue
            }
            guard let revision = compare(reference, to: wall, at: time) else {
                references[wall.id] = Reference(fit: wall, referenceTime: time, lastSeen: time)
                continue
            }
            summary.comparableFits += 1
            guard revision.score >= 1 else {
                references[wall.id]?.lastSeen = time
                continue
            }
            references[wall.id] = Reference(fit: wall, referenceTime: time, lastSeen: time)
            summary.revisions += 1
            if peak == nil || revision.score > peak!.score { peak = revision }
            if let same = summary.strongest.firstIndex(where: { $0.wallID == wall.id }) {
                if summary.strongest[same].score >= revision.score { continue }
                summary.strongest.remove(at: same)
            }
            summary.strongest.append(revision)
            summary.strongest.sort { $0.score > $1.score }
            if summary.strongest.count > 3 { summary.strongest.removeLast() }
        }
        latestRevision = peak
        guard let peak, summary.eventsOffered < Self.eventLimit, time - lastEventTime >= 5 else { return nil }
        lastEventTime = time
        summary.eventsOffered += 1
        return peak
    }

    private func compare(_ reference: Reference, to wall: DiagnosticWallFit, at time: Double) -> DiagnosticWallRevision? {
        let prior = reference.fit
        guard min(prior.top, wall.top) - max(prior.bottom, wall.bottom) >= 0.6 else { return nil }
        let axis = (prior.end - prior.start) / prior.length
        let a = simd_dot(wall.start - prior.start, axis), b = simd_dot(wall.end - prior.start, axis)
        let lo = max(0, min(a, b)), hi = min(prior.length, max(a, b)), overlap = hi - lo
        guard overlap >= max(0.75, min(prior.length, wall.length) * 0.4) else { return nil }
        // Interpolate both lines at the middle of their common span. Sliding/extending an endpoint
        // along the same line does not change this distance, even if the fitted center moves meters.
        let along = (lo + hi) * 0.5
        let point = wall.start + (wall.end - wall.start) * ((along - a) / (b - a))
        let normal = SIMD2(-axis.y, axis.x)
        let shift = abs(simd_dot(point - prior.start, normal))
        let cosine = min(1, abs(simd_dot(axis, (wall.end - wall.start) / wall.length)))
        let angle = acos(cosine) * 180 / .pi
        return DiagnosticWallRevision(wallID: wall.id, referenceElapsedSeconds: reference.referenceTime, elapsedSeconds: time,
                                      axisChangeDegrees: angle, perpendicularShiftMeters: shift, overlapMeters: overlap)
    }
}
