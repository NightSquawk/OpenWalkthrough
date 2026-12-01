import Foundation
import simd

/// Only a trackable pose step nominates a pair. Only an independent RGB-D fit can cut a segment.
final class LiveRegistrationGuard: @unchecked Sendable {
    enum Verdict: Sendable { case jump, consistent, inconclusive, checkpointUnavailable }
    enum Event: Sendable {
        case checking(LiveRegistrationBoundary)
        case checked(LiveRegistrationBoundary, Verdict)
        case overloaded
        case gap(Double)
    }
    typealias Verify = @Sendable (RGBDKeyframe, RGBDKeyframe) -> (Verdict, LiveRegistrationBoundary.Evidence?)
    private let queue = DispatchQueue(label: "OpenWalkthrough.live-registration", qos: .utility)
    private let lock = NSLock()
    private let directory: URL?
    private let verify: Verify
    private let notify: @Sendable (Event) -> Void
    private var previous: RGBDKeyframe?
    private var displayPose: (Double, simd_float4x4)?
    private var abruptTimes: [Double] = []
    private var pending = 0
    private var cutoff: LiveRegistrationBoundary?
    private var cancelled = false
    private var lastOverloadNotice = -Double.infinity

    init(directory: URL? = nil, verify: @escaping Verify, notify: @escaping @Sendable (Event) -> Void) {
        self.directory = directory
        self.verify = verify
        self.notify = notify
    }

    /// Uses the same coordinate convention as the recorder: column-major camera-to-world, metres.
    static func candidate(from a: simd_float4x4, to b: simd_float4x4, interval: Double) -> Bool {
        guard interval > 0, interval <= 1.1 else { return false }
        let d = simd_distance(a.columns.3, b.columns.3)
        let cosine = (simd_dot(a.columns.0, b.columns.0) + simd_dot(a.columns.1, b.columns.1) + simd_dot(a.columns.2, b.columns.2) - 1) / 2
        let angle = acos(max(-1, min(1, cosine))) * (180 / Float.pi)
        if interval < 0.13 { return (d >= 0.16 && d / Float(interval) >= 2.8) || (angle >= 25 && angle / Float(interval) >= 400) }
        return (d >= 0.30 && d / Float(interval) >= 1.15) || d >= 0.50 || (angle >= 50 && angle / Float(interval) >= 100)
    }

    // This second cadence catches an instantaneous step even when ordinary walking partly cancels
    // it between committed photos. Never compare display frames across a tracking interruption.
    func observe(timestamp: Double, pose: simd_float4x4?) {
        lock.withLock {
            guard let pose, timestamp.isFinite, !cancelled, cutoff == nil else { displayPose = nil; return }
            if let (time, last) = displayPose, timestamp > time, timestamp - time < 0.13,
               Self.candidate(from: last, to: pose, interval: timestamp - time) {
                abruptTimes.append(timestamp)
                if abruptTimes.count > 16 { abruptTimes.removeFirst() }
            }
            displayPose = (timestamp, pose)
        }
    }

    private static func matrix(_ a: [Float]) -> simd_float4x4? {
        guard a.count == 16, a.allSatisfy(\.isFinite) else { return nil }
        return simd_float4x4(SIMD4(a[0], a[1], a[2], a[3]), SIMD4(a[4], a[5], a[6], a[7]),
                             SIMD4(a[8], a[9], a[10], a[11]), SIMD4(a[12], a[13], a[14], a[15]))
    }

    /// Called synchronously after a durable commit. All expensive work goes to the utility queue.
    func accept(_ current: RGBDKeyframe) {
        lock.withLock {
            let prior = previous
            previous = current
            guard !cancelled, cutoff == nil, let prior, current.id > 0, current.id - 1 == prior.id,
                  let a = Self.matrix(prior.cameraToWorld), let b = Self.matrix(current.cameraToWorld) else { return }
            let dt = current.timestamp - prior.timestamp
            let abrupt = abruptTimes.contains { $0 > prior.timestamp && $0 <= current.timestamp }
            abruptTimes.removeAll { $0 <= current.timestamp }
            guard dt.isFinite, dt > 0 else { return }
            if dt > 1.1 {
                if dt >= 3 || simd_distance(a.columns.3, b.columns.3) >= 0.30 { notify(.gap(dt)) }
                return
            }
            guard abrupt || Self.candidate(from: a, to: b, interval: dt) else { return }
            guard pending < 3 else {
                if current.timestamp - lastOverloadNotice > 5 { lastOverloadNotice = current.timestamp; notify(.overloaded) }
                return
            }
            let boundary = LiveRegistrationBoundary(version: 1, lastTrustedFrameID: prior.id, firstSuspectFrameID: current.id,
                                                    previousTimestamp: prior.timestamp, currentTimestamp: current.timestamp)
            pending += 1
            notify(.checking(boundary))
            queue.async { [self] in
                if lock.withLock({ cutoff != nil || cancelled }) {
                    lock.withLock { pending -= 1 }
                    return
                }
                let (measured, verdict) = autoreleasepool { check(boundary, previous: prior, current: current) }
                let shouldPublish = lock.withLock {
                    pending -= 1
                    guard !cancelled else { return false }
                    if verdict == .jump || verdict == .checkpointUnavailable { cutoff = measured }
                    return true
                }
                if shouldPublish { notify(.checked(measured, verdict)) }
            }
        }
    }

    private func check(_ boundary: LiveRegistrationBoundary, previous: RGBDKeyframe,
                       current: RGBDKeyframe) -> (LiveRegistrationBoundary, Verdict) {
        var pending = boundary
        pending.pendingVerification = true
        if let directory {
            do { try pending.write(in: directory) }
            catch { return (pending, .checkpointUnavailable) }
        }
        let (verdict, evidence) = verify(previous, current)
        var measured = boundary
        measured.evidence = evidence
        guard let directory else { return (measured, verdict) }
        if verdict == .jump {
            // A failed replacement leaves the staged cutoff on disk. Finalization retries.
            try? measured.write(in: directory)
        } else {
            do { try FileManager.default.removeItem(at: directory.appendingPathComponent(LiveRegistrationBoundary.filename)) }
            catch { return (pending, .checkpointUnavailable) }
        }
        return (measured, verdict)
    }

    func cancel() { lock.withLock { cancelled = true } }

    /// Called only after the recorder drains its writer. The barrier includes the last durable pair.
    func finish() async -> LiveRegistrationBoundary? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: lock.withLock { cutoff }) }
        }
    }

    static func classify(inliers: Int, fittedError: Float, savedError: Float) -> Verdict {
        guard inliers >= 12, fittedError.isFinite, savedError.isFinite, fittedError >= 0,
              savedError >= 0, fittedError <= 0.045 else { return .inconclusive }
        if LiveRegistrationBoundary.Evidence(inlierCount: inliers, fittedResidualMeters: fittedError,
                                             savedResidualMeters: savedError).confirmsJump { return .jump }
        if savedError <= max(0.07, fittedError * 2) { return .consistent }
        return .inconclusive
    }
}

/// Retain the first room and a short window, then pin the preceding room while a candidate is checked.
struct LiveRegistrationCheckpoints<Value> {
    private var recent: [(Double, Value)] = []
    private var pinned: [Int: Value] = [:]

    mutating func observe(at timestamp: Double, value: @autoclosure () -> Value) {
        guard timestamp.isFinite, timestamp - (recent.last?.0 ?? -.infinity) >= 1 else { return }
        recent.append((timestamp, value()))
        if recent.count > 6 { recent.remove(at: 1) }
    }

    func preceding(_ boundary: LiveRegistrationBoundary) -> Value? {
        pinned[boundary.firstSuspectFrameID] ?? recent.last { $0.0 <= boundary.previousTimestamp - 0.15 }?.1
    }

    mutating func pin(_ boundary: LiveRegistrationBoundary) { pinned[boundary.firstSuspectFrameID] = preceding(boundary) }
    mutating func release(_ boundary: LiveRegistrationBoundary) { pinned.removeValue(forKey: boundary.firstSuspectFrameID) }
}
