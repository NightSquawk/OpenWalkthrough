import Foundation
import simd

/// Evaluates one immutable captured plan in its own AR world. Only the caller supplies admitted
/// camera poses. The upper-wall mesh proposes a line; separated depth observations test it.
nonisolated enum RegistrationWalls {
    struct Result {
        let plan: FloorPlan
        let decisions: [Decision]
        var coverage = Coverage()
        var correctedWallIDs: [String] { decisions.filter { $0.status == .corrected }.map(\.wallID) }
        var rescanWallIDs: [String] {
            let uncertain = decisions.filter(\.needsRescan).flatMap { [$0.wallID] + $0.changedNeighborDimensions }
            let flagged = Set(uncertain)
            return plan.referenceIDs.compactMap { $0 }.filter(flagged.contains)
        }
    }

    /// Sample counts, not a certification of unseen walls. A quarantined view with no
    /// previously observed matching patches has no trustworthy wall ID to flag.
    struct Coverage: Codable, Sendable {
        var sampledCommits = 0
        var admittedDepthFrames = 0
        var excludedDepthFrames = 0
        /// Walls with no supported straight run, or fewer than three strips seen independently.
        var insufficientlyObservedWallIDs = [String]()
    }

    struct Decision: Codable, Sendable {
        enum Status: String, Codable { case corrected, rescan }
        enum Reason: String, Codable {
            case corroboratedSurface, conflictingPasses, excludedPassOverlap, insufficientDepthAgreement, parallelSurface, constrainedJunction
        }
        let wallID: String
        let status: Status
        let reason: Reason
        let independentCells, conflictingCells: Int
        /// Median of the largest confirmed temporal separations in disputed wall-normal offsets (meters).
        let repeatDisagreementMeters: Double?
        /// Tentative associations using quarantined frames' raw poses, never used for geometry or RMS.
        let excludedConflictCells: Int
        let excludedDisagreementMeters: Double?
        var needsRescan: Bool { status == .rescan || (afterRMSMeters ?? 0) > 0.06 }
        /// RMS normal distance in meters. Equally weight measured longitudinal strips;
        /// within each strip, equally weight its corroborated physical patches.
        let beforeRMSMeters, afterRMSMeters: Double?
        var startNormalAdjustmentMeters: Double?
        var endNormalAdjustmentMeters: Double?
        var meshFitRMSMeters: Double?
        /// IDs of adjoining walls whose length changed by at least 3 cm at this junction.
        var changedNeighborDimensions = [String]()
    }

    private typealias Point = SIMD2<Double>
    private typealias MeshLine = WallRescanAnalysis.MeshLine
    private static func xz(_ p: CGPoint) -> Point { Point(Double(p.x), Double(p.y)) }
    private static func cg(_ p: Point) -> CGPoint { CGPoint(x: p.x, y: p.y) }
    private static func normal(_ p: Point) -> Point { Point(-p.y, p.x) }

    private struct Mask {
        let along, height: ClosedRange<Double>
        func contains(_ u: Double, _ y: Double) -> Bool { along.contains(u) && height.contains(y) }
    }

    private struct Observation {
        let u, d, time: Double
        let eye: SIMD3<Float>
        let side: Bool
        func independent(of other: Self) -> Bool {
            side == other.side && abs(time - other.time) >= 1 && simd_distance(eye, other.eye) >= 0.28
        }
    }

    private struct Probe {
        let u, y: Double
        let column: Int
        let upper: Bool
        var observations = [Observation](), excluded = [Observation]()

        mutating func add(_ o: Observation, admitted: Bool, limit: Int) {
            if admitted { Self.retain(o, in: &observations, limit: limit) }
            else { Self.retain(o, in: &excluded, limit: limit) }
        }

        private static func retain(_ o: Observation, in observations: inout [Observation], limit: Int) {
            // Consecutive frames at one viewpoint must never dominate a stationary patch.
            if let last = observations.last, last.side == o.side, abs(o.time - last.time) < 1.0,
               simd_distance(last.eye, o.eye) < 0.18 { return }
            // Bound memory; retain the first observation and distant passes when a phone dwells.
            if observations.count == limit {
                let closest = (1..<observations.count).min {
                    observations[$0].time - observations[$0 - 1].time < observations[$1].time - observations[$1 - 1].time
                }!
                observations.remove(at: closest)
            }
            observations.append(o)
        }

        /// A same-side surface seen from two distinct camera positions. A separate return-mode
        /// needs two observations at each offset, with at least six seconds between those modes.
        func evidence() -> (value: Point?, disagreement: Double?, excludedDisagreement: Double?) {
            var supports = [Int](), disagreement: Double?, excludedDisagreement: Double?
            for side in [true, false] {
                let indices = observations.indices.filter { observations[$0].side == side }
                guard indices.count >= 2 else { continue }
                var modes = [Observation]()
                for i in indices {
                    let anchor = observations[i]
                    let neighbors = indices.filter { abs(observations[$0].d - anchor.d) <= 0.035 }
                    if neighbors.contains(where: { observations[$0].independent(of: anchor) }) { supports.append(i) }
                    if neighbors.contains(where: { abs(observations[$0].time - anchor.time) >= 0.4 }) { modes.append(anchor) }
                }
                func change(_ a: Observation, _ b: Observation) -> Double? {
                    let distance = abs(a.d - b.d)
                    return abs(a.time-b.time) >= 6 && distance >= 0.105 && abs(a.u-b.u) <= 0.16 ? distance : nil
                }
                for (i,a) in modes.enumerated() {
                    for b in modes.dropFirst(i+1) {
                        if let d = change(a,b) { disagreement = max(disagreement ?? 0, d) }
                    }
                }
                // Quarantined coordinates can point near the wrong wall. Only emit a tentative
                // review hint where several same-side depth patches persist in *both* epochs.
                // A single excluded frame, or an area never covered by admitted views, cannot
                // establish a wall identity. Neither kind can supply a geometric constraint.
                for b in excluded where b.side == side && excluded.contains(where: {
                    $0.side == side && abs($0.time-b.time) >= 0.4 && abs($0.d-b.d) <= 0.035
                }) {
                    for a in modes {
                        if let d = change(a,b) { excludedDisagreement = max(excludedDisagreement ?? 0, d) }
                    }
                }
            }
            guard !supports.isEmpty else { return (nil, disagreement, excludedDisagreement) }
            let sorted = supports.sorted { observations[$0].d < observations[$1].d }
            let value = observations[sorted[sorted.count / 2]]
            // Opposite sides of a partition and competing foreground/background modes cannot
            // be averaged into a fictitious surface in the middle.
            guard supports.filter({ abs(observations[$0].d - value.d) <= 0.055 }).count * 4 >= supports.count * 3
            else { return (nil, disagreement, excludedDisagreement) }
            return (Point(value.u, value.d), disagreement, excludedDisagreement)
        }
    }

    private struct Wall {
        let index: Int
        let id: String
        let a, axis, n: Point
        let length, base, top: Double
        let columns: Int
        let reference: MeshLine?
        var masks = [Mask](), probes = [Probe]()

        init?(_ plan: FloorPlan, index: Int, id: String, reference: MeshLine?, knownWalls: Set<UUID>) {
            let f = plan.features[index]
            guard f.kind == .wall, f.outline.count == 2,
                  let base = f.bottomY, let top = f.topY, (1.2...12).contains(top - base) else { return nil }
            let a = xz(f.outline[0]), b = xz(f.outline[1]), length = simd_distance(a, b)
            guard (1.1...40).contains(length), abs(a.x) < 10_000, abs(a.y) < 10_000 else { return nil }
            let axis = (b-a) / length, n = normal(axis)
            self.index = index
            self.id = id
            self.a = a
            self.axis = axis
            self.n = n
            self.length = length
            self.base = base
            self.top = top
            self.reference = reference
            columns = min(32, max(6, Int(ceil(length / 0.27))))
            for o in plan.features where o.kind != .wall {
                let points = o.outline.map { xz($0) - a }
                let along = points.map { simd_dot($0, axis) }, across = points.map { simd_dot($0, n) }
                guard let lo = along.min(), let hi = along.max(), let near = across.min(), let far = across.max(),
                      hi >= 0, lo <= length, lo.isFinite, hi.isFinite, near.isFinite, far.isFinite else { continue }
                if o.kind == .object {
                    guard near < 0.32 && far > -0.32 else { continue }
                } else if let parent = o.parentIdentifier, knownWalls.contains(parent) {
                    guard parent == f.identifier else { continue }
                } else {
                    // An opening with no identifiable parent can still mask the nearby surface.
                    guard abs(near) <= 0.12, abs(far) <= 0.12 else { continue }
                }
                let bottom = o.bottomY ?? base, ceiling = o.topY ?? top
                guard bottom.isFinite, ceiling.isFinite, bottom <= ceiling else { return nil }
                masks.append(Mask(along: (lo-0.06)...(hi+0.06), height: (bottom-0.06)...(ceiling+0.06)))
            }
            for column in 0..<columns {
                let u = (Double(column) + 0.5) * length / Double(columns)
                for fraction in [0.18, 0.36, 0.55, 0.73, 0.85, 0.93] {
                    let y = base + fraction * (top-base)
                    if !masks.contains(where: { $0.contains(u, y) }) {
                        probes.append(Probe(u: u, y: y, column: column, upper: fraction >= 0.73))
                    }
                }
            }
        }

        mutating func observe(_ frame: RoomPhotoCompiler.Frame, admitted: Bool, limit: Int) {
            let eye = frame.camera.origin, eyeXZ = Point(Double(eye.x), Double(eye.z))
            let eyeD = simd_dot(eyeXZ - a, n), eyeU = simd_dot(eyeXZ - a, axis)
            guard abs(eyeD) >= 0.32, abs(eyeD) <= 5, eyeU >= -4.5, eyeU <= length + 4.5 else { return }
            for i in probes.indices {
                let u = probes[i].u, y = probes[i].y
                let center = a + axis*u + n*(reference?.offset(at: u) ?? 0)
                let target = SIMD3<Float>(Float(center.x), Float(y), Float(center.y))
                let ray = target-eye
                guard abs(eyeD) >= 0.48 * Double(simd_length(ray)),
                      let point = Self.surface(near: target, frame: frame, normal: n) else { continue }
                let delta = Point(Double(point.x), Double(point.z)) - a
                let along = simd_dot(delta, axis), d = simd_dot(delta, n)
                guard abs(d) <= 0.32, abs(along - u) <= 0.18, abs(Double(point.y) - y) <= 0.2,
                      along > 0.04, along < length - 0.04,
                      !masks.contains(where: { $0.contains(along, Double(point.y)) }) else { continue }
                probes[i].add(Observation(u: along, d: d, time: frame.record.timestamp, eye: eye, side: eyeD > 0), admitted: admitted, limit: limit)
            }
        }

        /// Check the depth patch's measured orientation, confidence, range and any people mask.
        private static func surface(near target: SIMD3<Float>, frame: RoomPhotoCompiler.Frame, normal: Point) -> SIMD3<Float>? {
            let projected = frame.camera.project(target)
            guard projected.x >= 0, projected.x < 1, projected.y >= 0, projected.y < 1, projected.z > 0 else { return nil }
            let w = frame.record.depthWidth, h = frame.record.depthHeight
            let x = Int(projected.x * Float(w)), y = Int(projected.y * Float(h))
            let step = max(2, w / 90)
            guard x >= step, y >= step, x + step < w, y + step < h else { return nil }
            func point(_ col: Int, _ row: Int) -> SIMD3<Float>? {
                let index = row*w + col
                guard frame.confidence?[index] == 2 else { return nil }
                let d = frame.measuredDepth(at: index)
                guard (0.35...4.8).contains(d), abs(projected.z - d) <= 0.58 else { return nil }
                return frame.camera.unproject(u: (Float(col) + 0.5) / Float(w), v: (Float(row) + 0.5) / Float(h), depth: d)
            }
            guard let p = point(x,y), let l = point(x-step,y), let r = point(x+step,y),
                  let t = point(x,y-step), let b = point(x,y+step), simd_distance(l,r) < 0.42,
                  simd_distance(t,b) < 0.42 else { return nil }
            let face = simd_normalize(simd_cross(r-l,b-t))
            guard abs(Double(face.x)*normal.x + Double(face.z)*normal.y) >= 0.88,
                  abs(simd_dot(p - (l+r+t+b) / 4, face)) < 0.022 else { return nil }
            return p
        }
    }

    static func repair(original: FloorPlan, raw: URL, meshURL: URL?, correctedPose: (RGBDKeyframe) -> [Float]?) throws -> Result {
        try Task.checkCancellation()
        guard (1...512).contains(original.features.count), original.features.allSatisfy({ $0.outline.count <= 512 }),
              original.floorPolygons.count <= 128, original.floorPolygons.allSatisfy({ $0.outline.count <= 1024 })
        else { return Result(plan: original, decisions: []) }
        let ids = original.referenceIDs
        let counts = Dictionary(grouping: ids.compactMap { $0 }, by: { $0 }).mapValues(\.count)
        var references = [String: MeshLine]()
        if let url = meshURL {
            do { references = try WallRescanAnalysis.meshReferences(for: original, meshURL: url) }
            catch is CancellationError { throw CancellationError() }
            catch { /* Repeat-view conflicts can still be located in an archive without a usable final mesh. */ }
        }
        let knownWalls = Set(original.features.filter { $0.kind == .wall }.compactMap(\.identifier))
        var walls = original.features.indices.compactMap { index -> Wall? in
            guard let id = ids[index], counts[id] == 1 else { return nil }
            return Wall(original, index: index, id: id, reference: references[id], knownWalls: knownWalls)
        }
        var coverage = Coverage()
        let observed = Set(walls.map(\.index))
        coverage.insufficientlyObservedWallIDs = original.features.indices.compactMap { index in
            original.features[index].kind == .wall && !observed.contains(index) ? ids[index] : nil
        }
        if !walls.isEmpty { try observe(raw: raw, correctedPose: correctedPose, walls: &walls, coverage: &coverage) }
        var plan = original, decisions = [Decision](), touched = Set<Int>()
        for wall in walls {
            try Task.checkCancellation()
            let review = evaluate(wall, original: original, current: plan, touched: touched, coverage: &coverage)
            if let decision = review.decision { decisions.append(decision) }
            if let change = review.change { plan = change.plan; touched.formUnion(change.affected) }
        }
        return Result(plan: plan, decisions: decisions, coverage: coverage)
    }

    private static func observe(raw: URL, correctedPose: (RGBDKeyframe) -> [Float]?, walls: inout [Wall], coverage: inout Coverage) throws {
        guard let props = try? raw.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              props.isDirectory == true, props.isSymbolicLink != true else { return }
        let files = try FileManager.default.contentsOfDirectory(at: raw, includingPropertiesForKeys: nil)
        let numbered: [(Int, URL)] = files.compactMap { url in
            let stem = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "json", stem.utf8.allSatisfy({ (48...57).contains($0) }), let id = Int(stem) else { return nil }
            return (id, url)
        }.sorted { $0.0 < $1.0 }
        guard !numbered.isEmpty, numbered.count <= 32_768 else { return }
        let count = min(numbered.count, 1024)
        // Distribute the observation budget across the complete plan. A large archive may
        // have thousands of patches, each with independent admitted and quarantined histories.
        let probes = walls.reduce(0) { $0 + $1.probes.count }
        let observationsPerPatch = min(28, max(4, 240_000 / max(1, probes)))
        for slot in 0..<count {
            try Task.checkCancellation()
            coverage.sampledCommits += 1
            let i = slot * (numbered.count - 1) / max(1, count - 1), (id, url) = numbered[i]
            guard (i == 0 || numbered[i-1].0 != id), (i+1 == numbered.count || numbered[i+1].0 != id),
                  let bytes = try? RoomPhotoCompiler.read(url, limit: 32_768),
                  var record = try? JSONDecoder().decode(RGBDKeyframe.self, from: bytes), record.id == id,
                  record.confidenceFile != nil, record.peopleMaskFile != nil || (record.peopleMaskWidth == nil && record.peopleMaskHeight == nil),
                  (try? RoomPhotoCompiler.Camera(record)) != nil else { continue }
            let pose = correctedPose(record)
            if let pose { record.cameraToWorld = pose }
            guard abs(Double(record.depthWidth * record.imageHeight) / Double(record.depthHeight * record.imageWidth) - 1) < 0.01,
                  let frame = try? RoomPhotoCompiler.Frame(record: record, raw: raw, conservativeMask: true) else { continue }
            if pose != nil { coverage.admittedDepthFrames += 1 } else { coverage.excludedDepthFrames += 1 }
            for w in walls.indices { walls[w].observe(frame, admitted: pose != nil, limit: observationsPerPatch) }
        }
    }

    private struct Cell {
        let value: Point
        let column: Int
        let upper: Bool
    }

    private struct Change {
        let plan: FloorPlan
        let affected: Set<Int>
    }

    private static func evaluate(_ wall: Wall, original: FloorPlan, current: FloorPlan, touched: Set<Int>, coverage: inout Coverage)
        -> (decision: Decision?, change: Change?) {
        var cells = [Cell](), conflicts = [Int](), discrepancies = [Double]()
        var excludedColumns = [Int](), excludedDeltas = [Double]()
        for p in wall.probes {
            let evidence = p.evidence()
            if let v = evidence.value { cells.append(Cell(value: v, column: p.column, upper: p.upper)) }
            if let difference = evidence.disagreement { conflicts.append(p.column); discrepancies.append(difference) }
            if let difference = evidence.excludedDisagreement { excludedColumns.append(p.column); excludedDeltas.append(difference) }
        }
        if Set(cells.map(\.column)).count < 3 { coverage.insufficientlyObservedWallIDs.append(wall.id) }
        let ordered = discrepancies.sorted(), excluded = excludedDeltas.sorted()
        func result(_ reason: Decision.Reason, _ before: Double? = nil, _ after: Double? = nil) -> Decision {
            .init(wallID: wall.id, status: reason == .corroboratedSurface ? .corrected : .rescan, reason: reason,
                  independentCells: cells.count, conflictingCells: conflicts.count,
                  repeatDisagreementMeters: ordered.isEmpty ? nil : ordered[ordered.count / 2],
                  excludedConflictCells: excluded.count, excludedDisagreementMeters: excluded.isEmpty ? nil : excluded[excluded.count / 2],
                  beforeRMSMeters: before, afterRMSMeters: after)
        }
        // A spatially extended return disagreement merits review even when the final mesh and
        // final RoomPlan agree. One isolated patch can be a person, trim, or a moved object.
        if conflicts.count >= 4 && Set(conflicts).count >= 3 && conflicts.count >= max(4, cells.count / 7) {
            return (result(.conflictingPasses), nil)
        }
        if excluded.count >= 4 && Set(excludedColumns).count >= 3 && excluded.count >= max(4, cells.count / 7) {
            return (result(.excludedPassOverlap), nil)
        }
        guard let line = wall.reference else { return (nil, nil) }
        // RoomPlan does not identify which face of a partition its centerline represents.
        // One coherent parallel surface may be the plaster face, even across several views.
        guard line.angularConflict else { return (result(.parallelSurface), nil) }
        let agrees = cells.filter { abs($0.value.y - line.offset(at: $0.value.x)) <= 0.055 }
        let along = agrees.map { $0.value.x }
        let low = agrees.filter { !$0.upper }
        let high = agrees.filter(\.upper)
        guard agrees.count >= 6, agrees.count * 3 >= cells.count * 2,
              Set(agrees.map(\.column)).count >= max(4, wall.columns / 3),
              let lo = along.min(), let hi = along.max(), hi-lo >= wall.length * 0.58,
              Set(low.map(\.column)).count >= 2, Set(high.map(\.column)).count >= 2,
              max(abs(line.intercept), abs(line.offset(at: wall.length))) <= 0.30 else {
            return (result(.insufficientDepthAgreement), nil)
        }
        guard !touched.contains(wall.index) else { return (result(.constrainedJunction), nil) }
        // Fit only subject to the local junction limits. All scan data remain in the original
        // frame. A constrained end may move less than the nominal upper-mesh proposal.
        let joints = [joint(wall, end: 0, plan: original), joint(wall, end: 1, plan: original)]
        let target = [line.intercept, line.offset(at: wall.length)]
        let limits = zip(joints, target).map { min($0.limit, abs($1)) }
        func bounded(_ d: Double, end: Int) -> Double {
            target[end] > 0 ? min(limits[end], max(0, d)) : max(-limits[end], min(0, d))
        }
        var moves = [bounded(target[0], end: 0), bounded(target[1], end: 1)]
        // Evaluate the proposal uniformly along the wall, independent of camera dwell time.
        // For a straight displacement field the least-squares projection onto endpoint bounds
        // has one free coefficient when the other first hits its constraint.
        for _ in 0..<6 {
            moves[0] = bounded(target[0] + 0.5 * (target[1] - moves[1]), end: 0)
            moves[1] = bounded(target[1] + 0.5 * (target[0] - moves[0]), end: 1)
        }
        let old = [wall.a, wall.a + wall.axis * wall.length]
        let next = old.indices.map { old[$0] + joints[$0].direction * moves[$0] }
        let delta = next[1]-next[0], length = simd_length(delta)
        guard length >= 0.8 * wall.length else { return (result(.constrainedJunction), nil) }
        let fittedN = normal(delta / length)
        let strips = Dictionary(grouping: cells, by: \.column)
        func rms(_ residual: (Point) -> Double) -> Double {
            let sum = strips.keys.sorted().reduce(0.0) { sum, key in
                let patches = strips[key]!
                return sum + patches.reduce(0.0) { $0 + pow(residual($1.value), 2) } / Double(patches.count)
            }
            return sqrt(sum / Double(strips.count))
        }
        let before = rms { $0.y }
        let after = rms { simd_dot(wall.a + wall.axis*$0.x + wall.n*$0.y - next[0], fittedN) }
        guard before - after >= 0.012, after <= before * 0.86,
              let change = apply(wall: wall, new: next, original: original, current: current, touched: touched) else {
            return (result(.constrainedJunction, before), nil)
        }
        var decision = result(.corroboratedSurface, before, after)
        decision.startNormalAdjustmentMeters = moves[0]
        decision.endNormalAdjustmentMeters = moves[1]
        decision.meshFitRMSMeters = line.rms
        let ids = original.referenceIDs
        decision.changedNeighborDimensions = change.affected.sorted().compactMap { i in
            guard i != wall.index, original.features[i].kind == .wall,
                  let before = original.features[i].drawableLength, let after = change.plan.features[i].drawableLength,
                  abs(after - before) >= 0.03 else { return nil }
            return ids[i]
        }
        return (decision, change)
    }

    private static let seam = 0.025

    /// A single perpendicular neighbor guides displacement along its own line. At a multiway
    /// junction bound lateral movement of every other line to 18 mm. Bound both the absolute
    /// and fractional change at short returns. Fix a T junction meeting another wall's interior.
    private static func joint(_ wall: Wall, end: Int, plan: FloorPlan) -> (direction: Point, limit: Double) {
        let corner = wall.a + wall.axis * (end == 0 ? 0 : wall.length)
        var neighbors = [(axis: Point, length: Double)](), limit = 0.24
        for (i,f) in plan.features.enumerated() where i != wall.index && f.kind == .wall && sameLevel(f, wall) {
            for (a0,b0) in zip(f.outline, f.outline.dropFirst()) {
                let a = xz(a0), b = xz(b0), size = simd_distance(a,b)
                guard size > 0.01 else { continue }
                let axis = (b-a) / size, u = simd_dot(corner-a,axis)
                if min(simd_distance(corner,a), simd_distance(corner,b)) <= seam {
                    if f.outline.count != 2 || f.bottomY == nil || f.topY == nil { limit = 0 }
                    neighbors.append((axis,size))
                } else if u > 0 && u < size && abs(simd_dot(corner-a,normal(axis))) <= seam { limit = 0 }
            }
        }
        let best = neighbors.max { abs(simd_dot($0.axis,wall.n)) < abs(simd_dot($1.axis,wall.n)) }
        var direction = wall.n
        if let axis = best?.axis, abs(simd_dot(axis,wall.n)) > 0.70 { direction = axis / simd_dot(axis,wall.n) }
        for neighbor in neighbors {
            let side = abs(simd_dot(direction, normal(neighbor.axis)))
            if side > 0.001 { limit = min(limit, 0.018 / side) }
            limit = min(limit, 0.15 * neighbor.length / simd_length(direction))
        }
        return (direction,limit)
    }

    private static func sameLevel(_ f: FloorPlan.Feature, _ wall: Wall) -> Bool {
        guard let low = f.bottomY, let high = f.topY else { return true }
        return abs(low - wall.base) <= 0.20 && min(high, wall.top) - max(low, wall.base) >= 0.6
    }

    private static func withOutline(_ f: FloorPlan.Feature, _ points: [CGPoint]) -> FloorPlan.Feature {
        var copy = FloorPlan.Feature(outline: points, label: f.label, kind: f.kind, bottomY: f.bottomY, topY: f.topY,
                                     identifier: f.identifier, parentIdentifier: f.parentIdentifier, wallTopIsLevel: f.wallTopIsLevel)
        copy.doorSwing = f.doorSwing
        copy.verifiedFixture = f.verifiedFixture
        copy.recoveredStorage = f.recoveredStorage
        return copy
    }

    private static func apply(wall: Wall, new: [Point], original: FloorPlan, current: FloorPlan, touched: Set<Int>) -> Change? {
        let old = [wall.a, wall.a + wall.axis * wall.length]
        func moved(_ q: CGPoint) -> CGPoint {
            for end in old.indices where simd_distance(xz(q), old[end]) <= seam {
                return cg(xz(q) + (new[end] - old[end]))
            }
            return q
        }
        var features = current.features, affected = Set<Int>()
        for (i,f) in original.features.enumerated() where f.kind == .wall && sameLevel(f,wall) {
            let points = f.outline.map(moved)
            if points != f.outline {
                guard f.outline.count == 2, !touched.contains(i) else { return nil }
                features[i] = withOutline(f, points); affected.insert(i)
            }
        }
        guard affected.contains(wall.index) else { return nil }
        // Preserve a branch touching the interior of either the host or any adjoining adjusted
        // segment. Only explicit endpoint junctions are moved; a detached T is refused.
        let changedWalls = affected.sorted()
        let knownWalls = Set(original.features.filter { $0.kind == .wall }.compactMap(\.identifier))
        for i in changedWalls {
            let f = original.features[i], a = xz(f.outline[0]), b = xz(f.outline[1]), axis = simd_normalize(b-a)
            let c = xz(features[i].outline[0]), d = xz(features[i].outline[1]), direction = simd_normalize(d-c)
            for (j,other) in original.features.enumerated() where i != j && other.kind == .wall && sameLevel(other,wall) {
                let previous = current.features[j].outline, adjusted = features[j].outline
                for k in previous.indices.dropFirst() {
                    if crosses(c, d, xz(adjusted[k-1]), xz(adjusted[k])) && !crosses(a, b, xz(previous[k-1]), xz(previous[k])) {
                        return nil
                    }
                }
                for k in previous.indices {
                    let q = xz(previous[k]), u = simd_dot(q-a,axis)
                    guard u > seam, u < simd_distance(a,b)-seam, abs(simd_dot(q-a,normal(axis))) <= seam else { continue }
                    let after = xz(adjusted[k])
                    if abs(simd_dot(after-c,normal(direction))) > seam || simd_dot(after-c,direction) < -seam || simd_dot(after-d,direction) > seam { return nil }
                }
            }
            for (j,other) in original.features.enumerated() where [.window,.opening,.door].contains(other.kind) {
                if other.parentIdentifier.map(knownWalls.contains) != true {
                    // Never leave a plausible unparented opening behind on an adjusted wall.
                    if (other.topY ?? wall.top) > wall.base && (other.bottomY ?? wall.base) < wall.top,
                       !other.outline.isEmpty, other.outline.allSatisfy({ p in
                        let v = xz(p)-a, u = simd_dot(v,axis)
                        return abs(simd_dot(v,normal(axis))) < 0.10 && (-0.05...simd_distance(a,b)+0.05).contains(u)
                    }) { return nil }
                    continue
                }
                guard let id = f.identifier, other.parentIdentifier == id else { continue }
                guard original.features.filter({ $0.kind == .wall && $0.identifier == id }).count == 1,
                      !touched.contains(j), !affected.contains(j), other.outline.count >= 2 else { return nil }
                // Map the opening rigidly about a point on the new line. Keep its width and
                // offset from the wall. If a jamb would overrun the new wall, isolate the wall.
                let mid = (a+b) * 0.5, mapped = c + direction*simd_dot(mid-c,direction)
                var outline = [CGPoint]()
                for point in other.outline {
                    let v = xz(point)-mid, q = mapped + direction*simd_dot(v,axis) + normal(direction)*simd_dot(v,normal(axis))
                    let along = simd_dot(q-c,direction)
                    guard along >= -0.025, along <= simd_distance(c,d)+0.025 else { return nil }
                    outline.append(cg(q))
                }
                features[j] = withOutline(other, outline); affected.insert(j)
            }
        }
        var floors = current.floorPolygons
        for (i,f) in original.floorPolygons.enumerated() where abs(f.elevation-wall.base) <= 0.18 {
            var points = floors[i].outline
            for k in f.outline.indices {
                let p = f.outline[k], joint = moved(p)
                if joint != p { points[k] = joint; continue }
                // Some measured floors subdivide a straight boundary. Keep those vertices on
                // their original wall, preserving their relative location and the polygon order.
                for j in changedWalls {
                    let src = original.features[j].outline, dst = features[j].outline
                    let a = xz(src[0]), b = xz(src[1]), axis = simd_normalize(b-a), v = xz(p)-a
                    let t = simd_dot(v,axis) / simd_distance(a,b)
                    guard t > 0, t < 1, abs(simd_dot(v,normal(axis))) < 0.005 else { continue }
                    let shift = (1-t)*(xz(dst[0])-a) + t*(xz(dst[1])-b)
                    points[k] = cg(xz(p) + shift)
                    break
                }
            }
            guard points != floors[i].outline else { continue }
            guard let ring = RoomGeometry.floorOutline(points), let prior = RoomGeometry.floorOutline(f.outline),
                  ring.count == prior.count, signedArea(points) * signedArea(f.outline) > 0 else { return nil }
            floors[i] = .init(outline: points, elevation: f.elevation)
        }
        return Change(plan: FloorPlan(features: features, floorPolygons: floors, referenceIDs: original.referenceIDs), affected: affected)
    }

    private static func signedArea(_ points: [CGPoint]) -> Double {
        guard let last = points.last else { return 0 }
        var sum = 0.0, previous = xz(last)
        for point in points {
            let p = xz(point)
            sum += previous.x * p.y - previous.y * p.x
            previous = p
        }
        return sum * 0.5
    }

    /// Strict interior segment intersection, allowing the existing endpoint seam tolerance.
    private static func crosses(_ a: Point, _ b: Point, _ c: Point, _ d: Point) -> Bool {
        let ab = b-a, cd = d-c, det = simd_dot(cd,normal(ab))
        guard abs(det) > 1e-8 else { return false }
        let u = simd_dot(cd,normal(c-a)) / det, v = simd_dot(c-a,normal(ab)) / det * -1
        let edgeAB = seam / simd_length(ab), edgeCD = seam / simd_length(cd)
        return u > edgeAB && u < 1-edgeAB && v > edgeCD && v < 1-edgeCD
    }

}
