import CoreVideo
import Foundation
import os

@main
struct DiagnosticTrackingRegression {
    typealias Row = [String: Any]
    typealias Clock = OSAllocatedUnfairLock<Double>

    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try await checkBudget(in: root)
        try await checkIntervals(in: root)
        try await checkCongestion(in: root)
        try await checkWallFits(in: root)
        print("PASS bounded depth, late metadata, tracking under backpressure, missing-frame gaps, straight wall-fit changes and revision log bounds")
    }

    @MainActor static func checkBudget(in root: URL) async throws {
        let clock = Clock(initialState: 0)
        let scan = try ScanDiagnostics(runID: UUID(), directory: root, includeDepth: true, clock: { clock.withLock { $0 } })
        let buffers = DepthBuffers(depth: buffer(format: kCVPixelFormatType_DepthFloat32),
                                   confidence: buffer(format: kCVPixelFormatType_OneComponent8))
        scan.record(.scanning)
        var time = 0.0
        var offered = 0
        var admittedAfterBudget = 0
        for _ in 0..<800 {
            time += 2
            clock.withLock { [time] in $0 = time }
            let priorOffers = offered
            scan.recordFrame(timestamp: time, tracking: "normal", camera: { state in
                if priorOffers == 160 { admittedAfterBudget += 1 }
                return metadata(time, state)
            }, depthBuffers: { offered += 1; return buffers })
            if admittedAfterBudget == 3 { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        precondition(offered == 160 && admittedAfterBudget == 3)
        // The scan continues for an hour. Wait for the previous write, then verify a later camera
        // pose, intrinsics, mesh count and tracking state actually made it into the same file.
        time = 3600
        var finalAdmitted = false
        for _ in 0..<100 where !finalAdmitted {
            time += 0.5
            clock.withLock { [time] in $0 = time }
            try await Task.sleep(for: .milliseconds(2))
            scan.recordFrame(timestamp: time, tracking: "limited_relocalizing", camera: { state in
                finalAdmitted = true
                return metadata(time, state)
            }, depthBuffers: { preconditionFailure("Retained a depth buffer after reaching the independent limit") })
        }
        precondition(finalAdmitted)
        scan.record(.finishRequested)
        try await scan.close(.completed).value
        let rows = try records(scan)
        let payloads = rows.filter { $0["kind"] as? String == "ar_frame" }.map(payload)
        let sampled = payloads.filter { $0["depthStatus"] as? String == "sampled" }
        precondition(sampled.count == 160)
        let sample = sampled[0]["depth"] as! Row
        precondition((sample["metersFloat32LE"] as! String).utf8.count == 16384)
        precondition((sample["confidenceUInt8"] as! String).utf8.count == 4096)
        let last = payloads.last!, camera = last["camera"] as! Row
        precondition(last["depthStatus"] as? String == "budget_exhausted" && last["depth"] == nil)
        precondition(camera["arTimestampSeconds"] as? Double == time && camera["tracking"] as? String == "limited_relocalizing")
        precondition((camera["cameraToWorldColumnMajor"] as! [Double]).count == 16 && (camera["imageIntrinsicsColumnMajor"] as! [Double]).count == 9)
        precondition((camera["mesh"] as! Row)["faces"] as? Int == 42)
        let terminal = payload(rows.last!), counts = terminal["producer"] as! Row
        precondition(terminal["sampleRecordsDroppedBySize"] as? Int == 0 && counts["depthSamplesOffered"] as? Int == 160)
        precondition(counts["framesWithoutDepthDueToBudget"] as? Int == 4)
        let data = try Data(contentsOf: scan.fileURL)
        precondition(data.count < 4 * 1024 * 1024)
    }

    @MainActor static func checkIntervals(in root: URL) async throws {
        let clock = Clock(initialState: 0)
        let scan = try ScanDiagnostics(runID: UUID(), directory: root, clock: { clock.withLock { $0 } })
        scan.record(.scanning)
        let trace: [(Double, String)] = [(0.5, "normal"), (1, "normal"), (1.25, "unknown"),
            (1.5, "limited_excessive_motion"), (2, "limited_relocalizing"), (2.5, "not_available"), (3, "not_available"),
            (10, "not_available"), (10.5, "normal"), (11, "unknown"), (11.5, "unknown")]
        for (time, state) in trace {
            clock.withLock { [time] in $0 = time }
            scan.recordFrame(timestamp: time, tracking: state, camera: { metadata(time, $0) }, depthBuffers: { preconditionFailure() })
        }
        clock.withLock { $0 = 15 }
        scan.recordFrame(timestamp: 11.5, tracking: "normal", camera: { _ in preconditionFailure() }, depthBuffers: { preconditionFailure() })
        clock.withLock { $0 = 18 }
        scan.record(.finishRequested)
        clock.withLock { $0 = 300 }
        scan.record(.captureEnded)
        try await scan.close(.completed).value
        let summary = try tracking(scan)
        precondition(summary["windowStartSeconds"] as? Double == 0 && summary["windowEndSeconds"] as? Double == 18)
        precondition(summary["firstPollSeconds"] as? Double == 0.5 && summary["lastPollSeconds"] as? Double == 11.5)
        for (state, polls) in [("normal", 3), ("limited", 2), ("unavailable", 3), ("unknown", 2)] {
            let totals = summary[state] as! Row
            precondition(totals["polls"] as? Int == polls && totals["intervalSeconds"] as? Double == 0.5)
        }
        precondition(summary["gapCount"] as? Int == 2 && summary["gapSeconds"] as? Double == 13.5)
        precondition(summary["longestGapStartSeconds"] as? Double == 3 && summary["longestGapSeconds"] as? Double == 7)
        precondition(summary["transitionIntervals"] as? Int == 4 && summary["transitionSeconds"] as? Double == 2)
        precondition(summary["unobservedEdgeSeconds"] as? Double == 0.5 && summary["relocalizingPolls"] as? Int == 1)
        precondition(summary["relocalizingIntervalSeconds"] as? Double == 0)

        let empty = try ScanDiagnostics(runID: UUID(), directory: root, clock: { clock.withLock { $0 } })
        empty.record(.scanning)
        clock.withLock { $0 += 20 }
        try await empty.close(.failed).value
        let emptySummary = try tracking(empty)
        precondition(emptySummary["gapSeconds"] as? Double == 20 && emptySummary["firstPollSeconds"] == nil)
        precondition((emptySummary["unavailable"] as! Row)["polls"] as? Int == 0)
    }

    @MainActor static func checkCongestion(in root: URL) async throws {
        let clock = Clock(initialState: 0)
        let scan = try ScanDiagnostics(runID: UUID(), directory: root, clock: { clock.withLock { $0 } })
        scan.record(.scanning)
        // The metadata closure runs while the production writer's single frame slot is occupied.
        // Exercise ninety minutes of polls with deterministic backpressure and no sleeps.
        scan.recordFrame(timestamp: 0, tracking: "normal", camera: { state in
            for tick in 1...10800 {
                let time = Double(tick) / 2
                clock.withLock { [time] in $0 = time }
                scan.recordFrame(timestamp: time, tracking: tick >= 9000 ? "limited_relocalizing" : "normal",
                                 camera: { _ in preconditionFailure("expected congestion") }, depthBuffers: { preconditionFailure() })
            }
            return metadata(0, state)
        }, depthBuffers: { preconditionFailure() })
        scan.record(.finishRequested)
        try await scan.close(.completed).value
        let rows = try records(scan), summary = try tracking(scan)
        let producer = payload(rows.last!)["producer"] as! Row
        precondition(producer["framesDroppedByQueue"] as? Int == 10800)
        precondition(rows.filter { $0["kind"] as? String == "ar_frame" }.count == 1)
        precondition((summary["normal"] as! Row)["polls"] as? Int == 9000)
        precondition((summary["normal"] as! Row)["intervalSeconds"] as? Double == 4499.5)
        precondition((summary["limited"] as! Row)["intervalSeconds"] as? Double == 900)
        precondition(summary["relocalizingIntervalSeconds"] as? Double == 900)
        precondition(summary["gapCount"] as? Int == 0 && summary["transitionSeconds"] as? Double == 0.5)
    }

    @MainActor static func checkWallFits(in root: URL) async throws {
        func wall(_ id: UUID, left: Double = 0, right: Double = 4, shift: Double = 0, angle: Double = 0,
                  elevation: Double = 0) -> DiagnosticWallFit {
            let mid = (left + right) * 0.5, r = angle * .pi / 180
            func end(_ x: Double) -> SIMD2<Double> { SIMD2(mid + (x - mid) * cos(r), shift + (x - mid) * sin(r)) }
            return DiagnosticWallFit(id: id, start: end(left), end: end(right), bottom: elevation, top: elevation + 2.5)
        }
        let id = UUID()
        var monitor = DiagnosticWallMonitor()
        precondition(monitor.inspect([wall(id)], at: 0) == nil)
        precondition(monitor.inspect([wall(id, left: 6, right: -1)], at: 1) == nil) // reversed and extended
        precondition(monitor.inspect([wall(id, left: 1, right: 5)], at: 2) == nil) // center moved down the same line
        let rotation = monitor.inspect([wall(id, angle: 6)], at: 3)!
        precondition(rotation.wallID == id && abs(rotation.axisChangeDegrees - 6) < 1e-6)
        precondition(rotation.perpendicularShiftMeters < 0.00001 && rotation.overlapMeters > 3.9)
        var translations = DiagnosticWallMonitor()
        precondition(translations.inspect([wall(id)], at: 0) == nil)
        precondition(translations.inspect([wall(id, shift: 0.025)], at: 1) == nil)
        precondition(translations.inspect([wall(id, shift: 0.05)], at: 2) == nil)
        let shifted = translations.inspect([wall(id, shift: 0.075)], at: 3)!
        precondition(abs(shifted.perpendicularShiftMeters - 0.075) < 1e-6 && shifted.axisChangeDegrees < 0.001)
        precondition(shifted.referenceElapsedSeconds == 0 && shifted.elapsedSeconds == 3)
        precondition(translations.inspect([wall(UUID(), shift: 0.5)], at: 4) == nil) // different identifier
        precondition(translations.inspect([wall(id, left: 30, right: 34, shift: 1)], at: 5) == nil) // no shared span
        precondition(translations.inspect([wall(id, left: 30, right: 34, shift: 2, elevation: 3)], at: 6) == nil) // another level
        let ids = (0..<145).map { _ in UUID() }
        var overflow = DiagnosticWallMonitor()
        precondition(overflow.inspect(ids.map { wall($0) }, at: 0) == nil)
        _ = overflow.inspect(ids.map { wall($0, shift: 0.2) }, at: 1)
        precondition(overflow.summary.revisions == 128 && overflow.summary.strongest.count == 3)
        precondition(overflow.inspect([wall(ids.last!, shift: 1)], at: 8) == nil)

        let clock = Clock(initialState: 0)
        let scan = try ScanDiagnostics(runID: UUID(), directory: root, clock: { clock.withLock { $0 } })
        scan.record(.scanning)
        let tracked = Array(ids.prefix(6))
        for i in 0...150 {
            clock.withLock { $0 = Double(i) }
            var fits = tracked.enumerated().map { item in wall(item.element, shift: i.isMultiple(of: 2) ? 0 : 0.07 * Double(item.offset + 1)) }
            if i == 150 { fits[0] = wall(tracked[0], shift: 2) } // strongest revision occurs after the event budget
            scan.recordWallFits(fits, at: Double(i))
            try await Task.sleep(for: .milliseconds(1))
        }
        scan.record(.finishRequested)
        try await scan.close(.completed).value
        let rows = try records(scan), terminal = payload(rows.last!)
        let summary = (terminal["producer"] as! Row)["wallFits"] as! Row
        let peaks = summary["strongest"] as! [Row], events = rows.filter { $0["kind"] as? String == "wall_fit_revision" }
        precondition(summary["revisions"] as? Int == 900 && summary["eventsOffered"] as? Int == 24)
        precondition(events.count == 24 && peaks.count == 3 && peaks[0]["elapsedSeconds"] as? Double == 150)
        precondition(peaks[0]["wallID"] as? String == tracked[0].uuidString && peaks[0]["perpendicularShiftMeters"] as! Double > 1.9)
        let eventTimes = events.map { $0["elapsedSeconds"] as! Double }
        precondition(zip(eventTimes.dropFirst(), eventTimes).allSatisfy { $0 - $1 >= 5 })
        let finalRow = try JSONSerialization.data(withJSONObject: rows.last!)
        precondition(finalRow.count < 4096)
    }

    static func metadata(_ time: Double, _ state: String) -> FrameMetadata {
        FrameMetadata(arTimestampSeconds: time, cameraToWorldColumnMajor: Array(repeating: 1, count: 16),
                      imageIntrinsicsColumnMajor: Array(repeating: 2, count: 9), imageWidthPixels: 1920,
                      imageHeightPixels: 1080, tracking: state, worldMapping: "mapped", mesh: MeshCounts(anchors: 1, vertices: 30, faces: 42))
    }

    static func buffer(format: OSType) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        precondition(CVPixelBufferCreate(kCFAllocatorDefault, 64, 48, format, nil, &buffer) == kCVReturnSuccess)
        let result = buffer!
        precondition(CVPixelBufferLockBaseAddress(result, []) == kCVReturnSuccess)
        memset(CVPixelBufferGetBaseAddress(result), 1, CVPixelBufferGetDataSize(result))
        CVPixelBufferUnlockBaseAddress(result, [])
        return result
    }

    @MainActor static func records(_ scan: ScanDiagnostics) throws -> [Row] {
        try Data(contentsOf: scan.fileURL).split(separator: 10).map { try JSONSerialization.jsonObject(with: Data($0)) as! Row }
    }
    static func payload(_ row: Row) -> Row { row["payload"] as! Row }
    @MainActor static func tracking(_ scan: ScanDiagnostics) throws -> Row {
        let last = try records(scan).last!
        precondition(last["kind"] as? String == "terminal")
        return (payload(last)["producer"] as! Row)["trackingContinuity"] as! Row
    }
}
