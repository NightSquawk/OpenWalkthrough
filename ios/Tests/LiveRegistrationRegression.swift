import Foundation
import simd
import Darwin

@main enum LiveRegistrationRegression {
    private static func pose(_ x: Float) -> simd_float4x4 {
        var value = matrix_identity_float4x4
        value.columns.3.x = x
        return value
    }

    private static func frame(_ id: Int, _ x: Float, at time: Double) -> RGBDKeyframe {
        let m = pose(x)
        return RGBDKeyframe(id: id, timestamp: time, imageWidth: 2, imageHeight: 2, depthWidth: 2, depthHeight: 2,
                            fx: 1, fy: 1, cx: 1, cy: 1, cameraToWorld: (0..<4).flatMap { c in (0..<4).map { m[c][$0] } },
                            imageFile: "photo.jpg", depthFile: "depth.bin", confidenceFile: nil)
    }

    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var gaps = 0, overloads = 0, decisions = 0
        func record(_ event: LiveRegistrationGuard.Event) {
            lock.withLock {
                switch event {
                case .gap: gaps += 1
                case .overloaded: overloads += 1
                case .checked: decisions += 1
                case .checking: break
                }
            }
        }
        var totals: (Int, Int, Int) { lock.withLock { (gaps, overloads, decisions) } }
    }

    static func main() async throws {
        let a = frame(4, 0, at: 19), b = frame(5, 0.6, at: 19.25)
        if CommandLine.arguments.count == 3 {
            let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            if CommandLine.arguments[1] == "--terminate-during-fit" {
                let interrupted = LiveRegistrationGuard(directory: directory, verify: { _, _ in
                    // Hard exit after independent classification and before the caller can publish it.
                    precondition(LiveRegistrationGuard.classify(inliers: 18, fittedError: 0.012, savedError: 0.48) == .jump)
                    Darwin._exit(81)
                }, notify: { _ in })
                interrupted.accept(a); interrupted.accept(b)
                _ = await interrupted.finish()
                fatalError("Expected process termination")
            }
            guard CommandLine.arguments[1] == "--reopen", let cutoff = try LiveRegistrationBoundary.read(in: directory) else {
                fatalError("Lost interrupted fit cutoff")
            }
            precondition(cutoff.lastTrustedFrameID == a.id && cutoff.firstSuspectFrameID == b.id && cutoff.pendingVerification == true)
            print("PASS interrupted fit in a separate process retains provisional cutoff on reopen")
            return
        }
        let agreed = LiveRegistrationGuard(verify: { _, _ in (.consistent, nil) }, notify: { _ in })
        agreed.accept(a); agreed.accept(b)
        let noCut = await agreed.finish()
        precondition(noCut == nil)
        let evidence = LiveRegistrationBoundary.Evidence(inlierCount: 33, fittedResidualMeters: 0.019, savedResidualMeters: 0.71)
        let jumped = LiveRegistrationGuard(verify: { _, _ in (.jump, evidence) }, notify: { _ in })
        jumped.accept(a); jumped.accept(b); jumped.accept(frame(6, -1.5, at: 19.50))
        guard let boundary = await jumped.finish() else { fatalError("Failed to drain jump at final commit") }
        precondition(boundary.lastTrustedFrameID == 4 && boundary.firstSuspectFrameID == 5 && boundary.previousTimestamp == 19 && boundary.evidence == evidence)
        let events = Events()
        let quiet = LiveRegistrationGuard(verify: { _, _ in fatalError("Stationary pair scheduled a check") }, notify: { events.record($0) })
        quiet.accept(a); quiet.accept(frame(5, 0.08, at: 19.25)); quiet.accept(frame(6, 1, at: 24))
        _ = await quiet.finish()
        precondition(events.totals == (1, 0, 0))
        let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let waiting = LiveRegistrationGuard(verify: { _, _ in started.signal(); resume.wait(); return (.jump, nil) },
                                            notify: { events.record($0) })
        waiting.accept(a); waiting.accept(b)
        precondition(started.wait(timeout: .now() + 3) == .success)
        for id in 6...10 { waiting.accept(frame(id, Float(id), at: 19 + Double(id-4)*0.25)) }
        waiting.cancel(); resume.signal()
        let discarded = await waiting.finish()
        precondition(discarded == nil && events.totals == (1, 1, 0))
        let withinPair = LiveRegistrationGuard(verify: { _, _ in (.jump, nil) }, notify: { _ in })
        withinPair.accept(a)
        withinPair.observe(timestamp: 19.02, pose: pose(0))
        withinPair.observe(timestamp: 19.04, pose: pose(0.3))
        withinPair.accept(frame(5, 0.08, at: 19.25))
        let within = await withinPair.finish()
        precondition(within?.firstSuspectFrameID == 5)
        precondition(LiveRegistrationGuard.classify(inliers: 11, fittedError: 0.01, savedError: 1) == .inconclusive)
        precondition(LiveRegistrationGuard.classify(inliers: 15, fittedError: 0.06, savedError: 1) == .inconclusive)
        precondition(LiveRegistrationGuard.classify(inliers: 15, fittedError: 0.04, savedError: 0.15) == .inconclusive)
        precondition(LiveRegistrationGuard.classify(inliers: 15, fittedError: 0.02, savedError: 0.15) == .jump)
        precondition(LiveRegistrationGuard.classify(inliers: 15, fittedError: 0.02, savedError: 0.03) == .consistent)
        var rooms = LiveRegistrationCheckpoints<Int>()
        precondition(rooms.preceding(boundary) == nil)
        for second in 10...20 { rooms.observe(at: Double(second), value: second) }
        rooms.pin(boundary)
        for second in 21...50 { rooms.observe(at: Double(second), value: second) }
        precondition(rooms.preceding(boundary) == 18)
        rooms.release(boundary)
        precondition(rooms.preceding(boundary) == 10)
        let fm = FileManager.default, temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        let missing = try LiveRegistrationBoundary.read(in: temp)
        precondition(missing == nil)
        for verdict in [LiveRegistrationGuard.Verdict.consistent, .inconclusive, .jump] {
            let disk = LiveRegistrationGuard(directory: temp, verify: { _, _ in
                let staged = try? LiveRegistrationBoundary.read(in: temp)
                precondition(staged?.pendingVerification == true && staged?.firstSuspectFrameID == b.id)
                return (verdict, verdict == .jump ? evidence : nil)
            }, notify: { _ in })
            disk.accept(a); disk.accept(b)
            let finished = await disk.finish()
            let reopened = try LiveRegistrationBoundary.read(in: temp)
            precondition(finished == reopened && finished == (verdict == .jump ? boundary : nil))
        }
        let noStorage = LiveRegistrationGuard(directory: temp.appendingPathComponent("unavailable"),
                                              verify: { _, _ in fatalError("Fit started without a recoverable cutoff") }, notify: { _ in })
        noStorage.accept(a); noStorage.accept(b)
        let unresolved = await noStorage.finish()
        precondition(unresolved?.pendingVerification == true && unresolved?.lastTrustedFrameID == a.id)
        try boundary.write(in: temp)
        let restored = try LiveRegistrationBoundary.read(in: temp)
        precondition(restored == boundary)
        let file = temp.appendingPathComponent(LiveRegistrationBoundary.filename)
        for invalid in [Data(), Data("{}".utf8), Data(repeating: 32, count: 4097),
                        try JSONEncoder().encode(LiveRegistrationBoundary(version: 1, lastTrustedFrameID: 4, firstSuspectFrameID: 7, previousTimestamp: 5, currentTimestamp: 5))] {
            try invalid.write(to: file)
            do { _ = try LiveRegistrationBoundary.read(in: temp); fatalError("Corrupt marker admitted") } catch { }
        }
        print("PASS live registration: durable pair, independent verdicts, display-cadence alarm, finish drain, pinned room, atomic boundary, missing and corrupt files")
    }
}
