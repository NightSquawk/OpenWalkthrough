import Foundation

@main enum SavedTrackingSummaryRegression {
    static func main() throws {
        // The diagnostic regression runner creates these short, congested, and interrupted records with the production writer.
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        let logs = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let summaries = logs.compactMap { url -> SavedTrackingSummary? in
            if case .ready(let summary) = SavedTrackingSummary.read(log: url) { return summary }
            return nil
        }
        let short = summaries.first { $0.tracking.duration == 18 }!
        precondition(short.tracking.limited.intervalSeconds == 0.5 && short.tracking.unavailable.intervalSeconds == 0.5)
        precondition(short.tracking.unknown.intervalSeconds == 0.5 && short.tracking.relocalizingPolls == 1 && short.tracking.relocalizingIntervalSeconds == 0)
        precondition(short.tracking.gapSeconds == 13.5 && short.tracking.longestGapSeconds == 7)
        precondition(short.details.first { $0.label.contains("Relocalizing") }?.value == "0 s · 1 sample")
        let congested = summaries.first { $0.tracking.duration == 5_400 }!
        precondition(congested.tracking.relocalizingIntervalSeconds == 900 && congested.tracking.gapCount == 0)
        let empty = summaries.first { $0.tracking.duration == 20 }!
        precondition(empty.tracking.gapSeconds == 20 && !empty.details.contains { $0.label == "Tracking unavailable" })
        let changed = summaries.first { $0.wallFits?.revisions == 900 }!
        precondition(abs(changed.wallFits!.strongest[0].perpendicularShiftMeters - 1.93) < 0.000_001 && changed.wallDetail != nil)

        let temp = directory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let zero = ["polls": 0, "intervalSeconds": 0]
        var continuity: [String: Any] = ["normal": zero, "limited": ["polls": 2, "intervalSeconds": 1],
            "unavailable": zero, "unknown": zero, "relocalizingPolls": 1, "gapCount": 0, "gapSeconds": 0,
            "longestGapSeconds": 0, "transitionIntervals": 0, "transitionSeconds": 0, "unobservedEdgeSeconds": 0,
            "windowStartSeconds": 0, "windowEndSeconds": 1]
        func write(_ tracking: [String: Any], prefix: Data = Data(), suffix: Data = Data()) throws {
            let row: [String: Any] = ["kind": "terminal", "payload": ["producer": ["trackingContinuity": tracking]]]
            var data = prefix
            data.append(try JSONSerialization.data(withJSONObject: row)); data.append(10); data.append(suffix)
            try data.write(to: temp)
        }
        var large = Data(repeating: 120, count: 2 * SavedTrackingSummary.tailBytes)
        large.append(10)
        try write(continuity, prefix: large)
        guard case .ready(let legacyCount) = SavedTrackingSummary.read(log: temp) else { fatalError("terminal at end of large log") }
        precondition(legacyCount.details.first { $0.label.contains("Relocalizing") }?.value == "1 sample")
        try write(continuity, suffix: Data("{\"kind\":\"terminal\"".utf8))
        guard case .pending = SavedTrackingSummary.read(log: temp) else { fatalError("partial terminal should not reuse earlier outcome") }
        try Data("{\"kind\":\"terminal\",\"payload\":{\"producer\":{}}}\n".utf8).write(to: temp)
        guard case .legacy = SavedTrackingSummary.read(log: temp) else { fatalError("older diagnostic logs should have no summary") }
        continuity["windowEndSeconds"] = 120
        try write(continuity)
        guard case .legacy = SavedTrackingSummary.read(log: temp) else { fatalError("inconsistent tracking time must not be shown") }
        print("PASS terminal-only tracking summary: duration, relocations, unavailable tracking, gaps, wall revisions, older logs and bounded tail")
    }
}
