import Foundation
import SwiftUI

struct SavedTrackingSummary: Sendable {
    struct Totals: Decodable, Sendable {
        let polls: Int
        let intervalSeconds: Double
        var valid: Bool { polls >= 0 && intervalSeconds.isFinite && intervalSeconds >= 0 }
    }

    struct Continuity: Decodable, Sendable {
        let windowStartSeconds, windowEndSeconds: Double?
        let normal, limited, unavailable, unknown: Totals
        let relocalizingPolls, transitionIntervals, gapCount: Int
        let relocalizingIntervalSeconds: Double?
        let transitionSeconds, unobservedEdgeSeconds, gapSeconds, longestGapSeconds: Double

        var duration: Double? {
            guard let start = windowStartSeconds, let end = windowEndSeconds,
                  start.isFinite, end.isFinite, end > start else { return nil }
            return end - start
        }
        var valid: Bool {
            guard let duration, [normal, limited, unavailable, unknown].allSatisfy(\.valid),
                  [transitionSeconds, unobservedEdgeSeconds, gapSeconds, longestGapSeconds].allSatisfy({ $0.isFinite && $0 >= 0 }),
                  gapCount >= 0, transitionIntervals >= 0, (0...limited.polls).contains(relocalizingPolls), longestGapSeconds <= gapSeconds else { return false }
            if let seconds = relocalizingIntervalSeconds, !seconds.isFinite || seconds < 0 || seconds > limited.intervalSeconds + 0.000_001 { return false }
            let stateSeconds = normal.intervalSeconds + limited.intervalSeconds + unavailable.intervalSeconds + unknown.intervalSeconds
            let accounted = stateSeconds + gapSeconds + transitionSeconds + unobservedEdgeSeconds
            return abs(duration - accounted) <= max(0.01, duration * 0.000_001)
        }
    }

    struct Revision: Decodable, Sendable {
        let axisChangeDegrees, perpendicularShiftMeters, elapsedSeconds: Double
        var valid: Bool { [axisChangeDegrees, perpendicularShiftMeters, elapsedSeconds].allSatisfy { $0.isFinite && $0 >= 0 } }
    }
    struct WallFits: Decodable, Sendable {
        let revisions: Int
        let strongest: [Revision]
    }
    let tracking: Continuity
    let wallFits: WallFits?

    enum ReadResult: Sendable { case ready(SavedTrackingSummary), legacy, pending }
    // The diagnostic writer reserves 4 KiB for the terminal record. Ignore earlier depth images and camera records.
    static let tailBytes = 16 * 1024
    static func read(log: URL) -> ReadResult {
        struct Terminal: Decodable {
            let kind: String
            let payload: Payload
            struct Payload: Decodable { let producer: Producer? }
            struct Producer: Decodable { let trackingContinuity: Continuity?; let wallFits: WallFits? }
        }
        do {
            let properties = try log.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard properties.isRegularFile == true, properties.isSymbolicLink != true else { return .legacy }
            let handle = try FileHandle(forReadingFrom: log)
            defer { try? handle.close() }
            let end = try handle.seekToEnd(), size = Int(min(end, UInt64(tailBytes)))
            guard size > 0 else { return .pending }
            try handle.seek(toOffset: end - UInt64(size))
            guard let bytes = try handle.read(upToCount: size) else { return .pending }
            var lines = bytes.split(separator: 10, omittingEmptySubsequences: false)[...]
            if end > UInt64(size) { lines = lines.dropFirst() } // The first bytes may be the tail of an image or JSON string.
            guard let last = lines.last(where: { !$0.isEmpty }),
                  let terminal = try? JSONDecoder().decode(Terminal.self, from: Data(last)), terminal.kind == "terminal" else { return .pending }
            guard let producer = terminal.payload.producer, let continuity = producer.trackingContinuity, continuity.valid else { return .legacy }
            return .ready(Self(tracking: continuity, wallFits: producer.wallFits))
        } catch { return .pending }
    }

    struct Detail: Identifiable, Equatable {
        let label, value: String
        var id: String { label }
    }
    var caption: String {
        var parts = ["\(Self.time(tracking.duration ?? 0)) capture"]
        if tracking.limited.polls > 0 {
            parts.append(tracking.limited.intervalSeconds > 0 ? "\(Self.time(tracking.limited.intervalSeconds)) limited" : "limited tracking observed")
        }
        if tracking.unavailable.polls > 0 {
            parts.append(tracking.unavailable.intervalSeconds > 0 ? "\(Self.time(tracking.unavailable.intervalSeconds)) unavailable" : "unavailable tracking observed")
        }
        if tracking.gapCount > 0 { parts.append("\(Self.time(tracking.gapSeconds)) without samples") }
        return parts.joined(separator: " · ")
    }
    var details: [Detail] {
        var rows: [Detail] = []
        for (label, state) in [("Normal tracking", tracking.normal), ("Limited tracking", tracking.limited), ("Tracking unavailable", tracking.unavailable), ("Unknown tracking state", tracking.unknown)] where state.polls > 0 {
            rows.append(Detail(label: label, value: "\(Self.time(state.intervalSeconds)) · \(Self.count(state.polls, singular: "sample"))"))
            if label == "Limited tracking", tracking.relocalizingPolls > 0 {
                let polls = Self.count(tracking.relocalizingPolls, singular: "sample")
                let text = tracking.relocalizingIntervalSeconds.map { "\(Self.time($0)) · \(polls)" } ?? polls
                rows.append(Detail(label: "Relocalizing within limited tracking", value: text))
            }
        }
        if tracking.gapCount > 0 {
            rows.append(Detail(label: "Gaps without tracking samples", value: "\(Self.time(tracking.gapSeconds)) · \(Self.count(tracking.gapCount, singular: "gap"))"))
            if tracking.gapCount > 1 { rows.append(Detail(label: "Longest gap", value: Self.time(tracking.longestGapSeconds))) }
        }
        if tracking.transitionIntervals > 0 { rows.append(Detail(label: "Between different states", value: Self.time(tracking.transitionSeconds))) }
        if tracking.unobservedEdgeSeconds > 0 { rows.append(Detail(label: "Unsampled start or end", value: Self.time(tracking.unobservedEdgeSeconds))) }
        return rows
    }

    var wallDetail: String? {
        guard let wallFits, wallFits.revisions > 0, let change = wallFits.strongest.first, change.valid else { return nil }
        let distance = (change.perpendicularShiftMeters * 100).formatted(.number.precision(.fractionLength(0...1)))
        let angle = change.axisChangeDegrees.formatted(.number.precision(.fractionLength(0...1)))
        return "Largest recorded wall-fit revision at \(Self.time(change.elapsedSeconds)) into the session. RoomPlan shifted the fitted wall by \(distance) cm and changed its angle by \(angle)°."
    }
    private static func time(_ seconds: Double) -> String {
        if seconds > 0 && seconds < 0.1 { return "<0.1 s" }
        if seconds < 60 || seconds >= Double(Int64.max) { return "\(seconds.formatted(.number.precision(.fractionLength(0...1)))) s" }
        return Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }
    private static func count(_ number: Int, singular: String) -> String { "\(number) \(singular)\(number == 1 ? "" : "s")" }
}

struct SavedTrackingSummaryView: View {
    let log: URL
    @State private var loaded: SavedTrackingSummary?
    @State private var loadedLog: URL?
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if loadedLog == log, let loaded {
                DisclosureGroup(isExpanded: $expanded) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(loaded.details) { row in LabeledContent(row.label, value: row.value) }
                        if let revision = loaded.wallDetail { Text(revision).foregroundStyle(.secondary) }
                        Text("State times count intervals between consecutive samples in the same state.").foregroundStyle(.secondary)
                    }.font(.caption).padding(.top, 8)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Scan tracking").font(.headline)
                        Text(loaded.caption).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
        }.task(id: log) {
            loaded = nil
            loadedLog = nil
            expanded = false
            // Saving the scan and closing its diagnostic writer finish independently.
            for attempt in 0..<4 {
                let url = log
                let result = await Task.detached(priority: .utility) { SavedTrackingSummary.read(log: url) }.value
                guard !Task.isCancelled else { return }
                switch result {
                case .ready(let summary): loaded = summary; loadedLog = url; return
                case .legacy: return
                case .pending:
                    guard attempt < 3 else { return }
                    do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                }
            }
        }
    }
}
