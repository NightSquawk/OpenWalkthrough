import Foundation
import simd

extension RegistrationRepair {
    struct Record {
        let frame: RGBDKeyframe
        let pose: simd_float4x4
        var origin: V3 { V3(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z) }
        var direction: V3 { V3(pose.columns.2.x, pose.columns.2.y, pose.columns.2.z) }
    }
    private struct Epoch {
        let range: Range<Int>
        let group: Int
        let toGroup: simd_float4x4
        var disposition: SegmentState = .quarantined
        var correction = matrix_identity_float4x4
    }
    struct CheckedReturn {
        let start, end: Int
        let evidence: Revisit
        let currentToPrevious: simd_float4x4
        let cameraPoints: [V3]
    }
    struct MatchCache {
        let raw: URL
        var prepared: [Int: RegistrationMotion.Prepared] = [:], unavailable: Set<Int> = []
        mutating func get(_ r: Record) throws -> RegistrationMotion.Prepared? {
            let id = r.frame.id
            if let p = prepared[id] { return p }
            if unavailable.contains(id) { return nil }
            do {
                try Task.checkCancellation()
                let p = try autoreleasepool {
                    let frame = try RoomPhotoCompiler.Frame(record: r.frame, raw: raw, conservativeMask: true)
                    return try RegistrationMotion.prepare(frame, raw: raw)
                }
                if let p {
                    if prepared.count >= 12 { prepared.removeAll(keepingCapacity: true) }
                    prepared[id] = p
                    return p
                }
            } catch is CancellationError { throw CancellationError() } catch {}
            unavailable.insert(id)
            return nil
        }
        mutating func match(_ a: Record, _ b: Record) throws -> RegistrationMotion.Estimate? {
            guard let old = try get(a), let new = try get(b) else { return nil }
            return RegistrationMotion.estimate(previous: old, current: new)
        }
    }
    static func analyze(raw: URL, progress: (Double) -> Void = { _ in }) throws -> Report {
        let inventory = try source(raw)
        let decoder = JSONDecoder()
        let dir = raw.deletingLastPathComponent()
        var records: [Record] = []
        for (id, url) in inventory.files {
            try Task.checkCancellation()
            let k = try autoreleasepool {
                try decoder.decode(RGBDKeyframe.self, from: RoomPhotoCompiler.read(url, limit: 64 * 1024))
            }
            guard k.id == id, let m = matrix(k.cameraToWorld), k.timestamp.isFinite,
                k.timestamp > (records.last?.frame.timestamp ?? -.infinity)
            else { throw Failure.invalidSource }
            records.append(.init(frame: k, pose: m))
        }
        progress(0.10)
        var limit = records.count
        var liveEvent: Event?
        do {
            if let b = try LiveRegistrationBoundary.read(in: dir) {
                limit = 0
                if let last = records.lastIndex(where: { $0.frame.id == b.lastTrustedFrameID }),
                    abs(records[last].frame.timestamp - b.previousTimestamp) <= 0.001,
                    last + 1 == records.count
                        || (records[last + 1].frame.id == b.firstSuspectFrameID
                            && abs(records[last + 1].frame.timestamp - b.currentTimestamp) <= 0.001)
                {
                    limit = last + 1
                    if limit < records.count { liveEvent = checkpointEvent(b) }
                }
            }
        } catch { limit = 0 }  // An unreadable checkpoint must not release the suspect suffix.
        let visible = Array(records.prefix(limit))
        var cache = MatchCache(raw: raw)
        var events: [Event] = []
        var epochs: [Epoch] = []
        var start = 0
        var group = 0
        var toGroup = matrix_identity_float4x4
        var attempts = 0
        for i in visible.indices.dropFirst() {
            let a = visible[i - 1]
            let b = visible[i]
            let dt = b.frame.timestamp - a.frame.timestamp
            let d = simd_distance(a.origin, b.origin)
            let rel = a.pose.inverse * b.pose
            let angle = acos(max(-1, min(1, (rel[0][0] + rel[1][1] + rel[2][2] - 1) / 2))) * 180 / .pi
            // A gap carries less information than a continuous series. Inspect large changes across
            // gaps too, and split disconnected history even if the camera returned to the same place.
            let gap = dt > 3 || b.frame.id != a.frame.id + 1
            guard gap || (d >= 0.33 && (d / Float(dt) > 1.15 || d > 0.65)) || (angle > 55 && angle / Float(dt) > 100)
            else { continue }
            try Task.checkCancellation()
            attempts += 1
            let m = attempts <= 48 ? try cache.match(a, b) : nil
            let state: EventState
            if let m, m.savedMedianResidual > max(0.13, m.medianResidual * 4), m.inlierCount >= 12,
                m.medianResidual <= 0.045
            {
                state = .confirmed
            } else if let m, m.savedMedianResidual < max(0.07, m.medianResidual * 2), !gap || m.inlierCount >= 16 {
                state = .corroborated
            } else {
                state = .unverified
            }
            events.append(
                .init(
                    previousFrameID: a.frame.id, currentFrameID: b.frame.id, state: state,
                    inlierCount: m?.inlierCount ?? 0, savedResidualMeters: m?.savedMedianResidual,
                    measuredResidualMeters: m?.medianResidual))
            if state == .corroborated { continue }
            epochs.append(.init(range: start..<i, group: group, toGroup: toGroup))
            if state == .confirmed, let m {
                toGroup = toGroup * a.pose * m.currentToPrevious * b.pose.inverse
            } else {
                group += 1
                toGroup = matrix_identity_float4x4
            }
            start = i
        }
        // The terminal pair is outside `visible`; adding it after the prefix keeps a single
        // chronological event even when the pose-step screen would also detect this jump.
        if let liveEvent { events.append(liveEvent) }
        if start < limit { epochs.append(.init(range: start..<limit, group: group, toGroup: toGroup)) }
        progress(0.35)
        let checked = try checkRevisits(visible, cache: &cache) { progress(0.35 + $0 * 0.22) }
        if epochs.count == 1 {
            epochs[0].disposition = .original
        } else if epochs.count > 1 && epochs.count <= 32 {
            var index: SurfaceIndex?
            do { index = try SurfaceIndex(url: dir.appendingPathComponent("Room.obj")) } catch is CancellationError {
                throw CancellationError()
            } catch {}
            if let index {
                for i in epochs.indices {
                    try Task.checkCancellation()
                    let e = epochs[i]
                    var candidates = epochs.filter { $0.group == e.group }.map { $0.toGroup.inverse * e.toGroup }
                    // A depth-verified old view can supply another transform when a pairwise chain
                    // has accumulated drift. Only anchor to epochs already located in the final mesh.
                    for r in checked where e.range.contains(r.end) {
                        guard let anchor = epochs.prefix(i).first(where: { $0.range.contains(r.start) }),
                            anchor.disposition != .quarantined
                        else { continue }
                        candidates.append(
                            anchor.correction * visible[r.start].pose * r.currentToPrevious
                                * visible[r.end].pose.inverse)
                    }
                    let observations = try sampledFrames(e.range, raw: raw, records: visible)
                    if let choice = anchored(index: index, observations: observations, candidates: candidates) {
                        epochs[i].disposition = choice.isIdentity ? .original : .corrected
                        epochs[i].correction = choice.isIdentity ? matrix_identity_float4x4 : choice.matrix
                    }
                    progress(0.57 + 0.42 * Double(i + 1) / Double(epochs.count))
                }
            }
        }
        // Keep an independently revisited surface aligned. A locally persuasive mesh fit can
        // otherwise move an entire epoch into a repeated room or a second copy of a drifted wall.
        var veto = Set<Int>()
        for r in checked {
            guard let ia = epochs.firstIndex(where: { $0.range.contains(r.start) }),
                let ib = epochs.firstIndex(where: { $0.range.contains(r.end) }), ia != ib,
                epochs[ia].disposition != .quarantined, epochs[ib].disposition != .quarantined
            else { continue }
            let old = visible[r.start].pose
            let new = visible[r.end].pose
            func error(_ m: simd_float4x4) -> Float {
                let d = r.cameraPoints.map { simd_length((m - r.currentToPrevious) * SIMD4($0, 1)) }.sorted()
                return d[d.count / 2]
            }
            let initial = error(old.inverse * new)
            let adjusted = error((epochs[ia].correction * old).inverse * (epochs[ib].correction * new))
            if adjusted > max(0.18, initial + 0.10), adjusted > initial * 1.3 {
                if epochs[ia].disposition == .corrected { veto.insert(ia) }
                if epochs[ib].disposition == .corrected { veto.insert(ib) }
            }
        }
        for i in veto {
            epochs[i].disposition = .quarantined
            epochs[i].correction = matrix_identity_float4x4
        }
        var held = Set<Int>()
        var revisits: [Revisit] = []
        var remainingChecks = 72
        for r in checked {
            var evidence = r.evidence
            if evidence.savedResidualMeters >= 0.30,
                let epoch = epochs.first(where: { $0.range.contains(r.start) && $0.range.contains(r.end) }),
                epoch.disposition != .quarantined
            {
                let ids = try corroboratedInterval(
                    r, range: epoch.range, records: visible, cache: &cache,
                    remaining: &remainingChecks)
                if !ids.isEmpty {
                    evidence.heldFrameIDs = ids.map { visible[$0].frame.id }
                    held.formUnion(ids)
                }
            }
            revisits.append(evidence)
        }
        if limit < records.count {
            epochs.append(.init(range: limit..<records.count, group: -1, toGroup: matrix_identity_float4x4))
        }
        var segments: [Segment] = []
        for epoch in epochs {
            var begin = epoch.range.lowerBound
            func append(end: Int) {
                let a = records[begin].frame
                let b = records[end].frame
                segments.append(
                    .init(
                        firstFrameID: a.id, lastFrameID: b.id, firstTimestamp: a.timestamp, lastTimestamp: b.timestamp,
                        state: held.contains(begin) ? .quarantined : epoch.disposition,
                        worldCorrection: held.contains(begin) ? identity : values(epoch.correction)))
            }
            for i in epoch.range.dropFirst()
            where records[i].frame.id != records[i - 1].frame.id + 1 || held.contains(i) != held.contains(i - 1) {
                append(end: i - 1)
                begin = i
            }
            append(end: epoch.range.upperBound - 1)
        }
        try Task.checkCancellation()
        guard try source(raw).identity == inventory.identity else { throw Failure.invalidSource }
        progress(1)
        return Report(
            version: 1, sourceIdentity: inventory.identity, events: events, segments: segments, revisits: revisits)
    }

    private static func checkpointEvent(_ boundary: LiveRegistrationBoundary) -> Event {
        let evidence = boundary.evidence
        let checkpoint: LiveCheckpoint
        if boundary.pendingVerification == true {
            checkpoint = .pendingVerification
        } else if let evidence {
            checkpoint = evidence.confirmsJump ? .confirmed : .unconfirmed
        } else {
            checkpoint = .unverifiable
        }
        return Event(
            previousFrameID: boundary.lastTrustedFrameID, currentFrameID: boundary.firstSuspectFrameID,
            state: checkpoint == .confirmed ? .confirmed : .unverified, inlierCount: evidence?.inlierCount ?? 0,
            savedResidualMeters: evidence?.savedResidualMeters, measuredResidualMeters: evidence?.fittedResidualMeters,
            liveCheckpoint: checkpoint)
    }

    private static func sampledFrames(_ range: Range<Int>, raw: URL, records: [Record]) throws -> [[SurfaceSample]] {
        let count = min(21, range.count)
        var result: [[SurfaceSample]] = []
        var views: [Record] = []
        for n in 0..<count {
            try Task.checkCancellation()
            let i = range.lowerBound + (2 * n + 1) * range.count / (2 * count)
            let candidate = records[i]
            if views.contains(where: {
                simd_distance($0.origin, candidate.origin) < 0.075
                    && simd_dot($0.direction, candidate.direction) > 0.995
            }) {
                continue
            }
            guard let f = try? RoomPhotoCompiler.Frame(record: candidate.frame, raw: raw, conservativeMask: true) else {
                continue
            }
            let points = samples(f)
            if points.count >= 12 {
                views.append(candidate)
                result.append(points)
            }
        }
        return result
    }

    static func anchored(index: SurfaceIndex, observations: [[SurfaceSample]], candidates: [simd_float4x4]) -> (
        matrix: simd_float4x4, isIdentity: Bool
    )? {
        var results: [(matrix: simd_float4x4, scores: [Float], median: Float)] = []
        func similar(_ a: simd_float4x4, _ b: simd_float4x4) -> Bool {
            let rel = a.inverse * b
            return simd_length(rel.columns.3 - SIMD4<Float>(0, 0, 0, 1)) < 0.025
                && rel[0][0] + rel[1][1] + rel[2][2] > 2.9997
        }
        for candidate in [matrix_identity_float4x4] + candidates {
            if Task.isCancelled { return nil }
            if results.contains(where: { similar($0.matrix, candidate) }) { continue }
            let scores = index.scores(observations, correction: candidate)
            let sorted = scores.filter { $0 >= 0 }.sorted()
            if sorted.count >= 3 { results.append((candidate, scores, sorted[sorted.count / 2])) }
        }
        results.sort { $0.median > $1.median }
        guard let best = results.first, best.median >= 0.36,
            best.scores.filter({ $0 >= 0.32 }).count >= max(3, best.scores.count / 2)
        else { return nil }
        for other in results.dropFirst() {
            let deltas = zip(best.scores, other.scores).compactMap { a, b -> Float? in a >= 0 && b >= 0 ? a - b : nil }
                .sorted()
            guard deltas.count >= 3, deltas[deltas.count / 2] >= 0.08,
                deltas.filter({ $0 >= 0.045 }).count >= max(3, (deltas.count * 3 + 4) / 5)
            else { return nil }
        }
        return (best.matrix, similar(best.matrix, matrix_identity_float4x4))
    }

    private static func checkRevisits(_ records: [Record], cache: inout MatchCache, progress: (Double) -> Void) throws
        -> [CheckedReturn]
    {
        guard records.count >= 4 else { return [] }
        struct Candidate {
            let a, b: Int
            let score: Float
        }
        let count = min(180, records.count)
        let indices = (0..<count).map { $0 * (records.count - 1) / (count - 1) }
        var candidates: [Candidate] = []
        for (j, b) in indices.enumerated() {
            let end = records[b]
            var best: Candidate?
            for a in indices.prefix(j) {
                let start = records[a]
                let dt = end.frame.timestamp - start.frame.timestamp
                guard dt >= 15 else { continue }
                let d = simd_distance(start.origin, end.origin)
                let dot = simd_dot(start.direction, end.direction)
                guard d < 1.25, dot > 0.85 else { continue }
                let departed = (1...5).contains { fraction in
                    let mid = records[a + (b - a) * fraction / 6]
                    return simd_distance(start.origin, mid.origin) > 1.0
                        || simd_dot(start.direction, mid.direction) < 0.3
                }
                guard departed else { continue }
                let score = d + 2 * (1 - dot)
                if score < (best?.score ?? .infinity) { best = Candidate(a: a, b: b, score: score) }
            }
            if let best { candidates.append(best) }
        }
        var tested: [Candidate] = []
        var output: [CheckedReturn] = []
        for pair in candidates.sorted(by: { $0.score < $1.score }) {
            if tested.count >= 12 { break }
            let a = records[pair.a]
            let b = records[pair.b]
            if tested.contains(where: {
                abs(records[$0.b].frame.timestamp - b.frame.timestamp) < 7
                    && abs(records[$0.a].frame.timestamp - a.frame.timestamp) < 7
            }) {
                continue
            }
            tested.append(pair)
            try Task.checkCancellation()
            if let m = try cache.match(a, b), m.inlierCount >= 15,
                let old = try? RoomPhotoCompiler.Frame(record: a.frame, raw: cache.raw, conservativeMask: true),
                let new = try? RoomPhotoCompiler.Frame(record: b.frame, raw: cache.raw, conservativeMask: true)
            {
                let overlap = returnOverlap(observed: new, reference: old, transform: m.currentToPrevious)
                let support = overlap.points
                if support.count >= 18, support.count * 10 >= overlap.visible * 6, overlap.sectors >= 4 {
                    output.append(
                        .init(
                            start: pair.a, end: pair.b,
                            evidence: .init(
                                previousFrameID: a.frame.id,
                                currentFrameID: b.frame.id, inlierCount: m.inlierCount,
                                savedResidualMeters: m.savedMedianResidual,
                                measuredResidualMeters: m.medianResidual,
                                separationSeconds: b.frame.timestamp - a.frame.timestamp),
                            currentToPrevious: m.currentToPrevious,
                            cameraPoints: support.map(\.camera)))
                }
            }
            progress(Double(tested.count) / 12)
        }
        return output
    }
}
