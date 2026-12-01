import Foundation
import CoreGraphics
import simd
import RoomPlan

/// Camera positions in one segment's AR world. A tracking interruption can be shorter than the sampling interval.
struct StairCameraPath: Codable, Sendable {
    private(set) var samples: [StairEvidence.Pose] = []
    private(set) var breaks: [Int] = []
    private var breakPending = false
    private enum CodingKeys: String, CodingKey { case samples, breaks }
    private static let limit = 96_000

    mutating func interrupt() { breakPending = true }

    mutating func append(_ pose: StairEvidence.Pose) {
        guard pose.time.isFinite, pose.x.isFinite, pose.y.isFinite, pose.z.isFinite else { interrupt(); return }
        if let previous = samples.last {
            guard pose.time > previous.time else { interrupt(); return }
            guard breakPending || pose.time - previous.time >= 0.24 else { return }
        }
        if samples.count == Self.limit {
            // At four samples per second this is over six hours. Never connect across a discarded prefix.
            samples.removeFirst(1024)
            breaks = breaks.compactMap { $0 > 1024 ? $0 - 1024 : nil }
        }
        if breakPending && !samples.isEmpty { breaks.append(samples.count) }
        samples.append(pose)
        breakPending = false
    }

    var continuousLegs: [StairEvidence.Pose] {
        guard !breaks.isEmpty else { return samples }
        let starts = Set(breaks)
        var offset = 0.0
        return samples.enumerated().map { index, p in
            // Preserve the recorded timestamps on disk. Analysis treats intervals longer than two seconds as a break.
            if starts.contains(index) { offset += 5 }
            return StairEvidence.Pose(time: p.time + offset, x: p.x, y: p.y, z: p.z)
        }
    }
}

struct StairCaptureDocument: Codable, Sendable {
    static let filename = "StairCapture.json"
    let version: Int
    let plan: FloorPlan
    let path: StairCameraPath
    let lastTrustedFrameID: Int?

    init(plan: FloorPlan, path: StairCameraPath, lastTrustedFrameID: Int? = nil) {
        self.lastTrustedFrameID = lastTrustedFrameID
        self.version = 1
        self.plan = plan
        self.path = path
    }

    func save(in directory: URL) throws {
        guard !FileManager.default.fileExists(atPath: directory.appending(path: ".discard").path) else { return }
        try JSONEncoder().encode(self).write(to: directory.appending(path: Self.filename), options: .atomic)
    }

    static func read(in directory: URL) throws -> Self? {
        let url = directory.appending(path: filename)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let document = try boundedDecode(Self.self, at: url, limit: 48 << 20)
        guard document.version == 1, document.path.samples.count <= 96_000,
              document.path.breaks.allSatisfy({ document.path.samples.indices.contains($0) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if let boundary = try LiveRegistrationBoundary.read(in: directory) {
            // During termination the most recent on-disk stair checkpoint may still include the jump.
            guard document.lastTrustedFrameID == boundary.lastTrustedFrameID,
                  document.path.samples.allSatisfy({ $0.time <= boundary.previousTimestamp }) else { return nil }
        }
        return document
    }
}

/// Capture history is owned by a single ScanController segment. RoomPlan may drop the previous storey from its final callback.
struct StairScanCapture: Sendable {
    private struct Observed<Value: Sendable>: Sendable {
        var value: Value
        var observations: Int
        var revision: Int
    }
    private var floors: [UUID: Observed<FloorPlan.FloorPolygon>] = [:]
    private var features: [UUID: Observed<FloorPlan.Feature>] = [:]
    private var revision = 0
    private var absentSince = [UUID: Double]()
    private var tracking = false
    private(set) var path = StairCameraPath()

    mutating func interrupt() { tracking = false; path.interrupt(); absentSince.removeAll() }
    mutating func append(_ pose: StairEvidence.Pose) {
        tracking = pose.time.isFinite && pose.x.isFinite && pose.y.isFinite && pose.z.isFinite
        path.append(pose)
    }

    mutating func observe(room: CapturedRoom, plan: FloorPlan) {
        let surfaces = room.floors.compactMap { surface in FloorPlan.floorPolygon(surface).map { (surface.identifier, $0) } }
        observe(plan: plan, floors: surfaces)
    }

    mutating func observe(plan: FloorPlan, floors currentFloors: [(UUID, FloorPlan.FloorPolygon)]) {
        revision += 1
        for (id, floor) in currentFloors where floors[id] != nil || floors.count < 512 {
            floors[id] = Observed(value: floor, observations: (floors[id]?.observations ?? 0) + 1, revision: revision)
        }
        let reported = Set(plan.features.compactMap(\.identifier))
        if tracking, let pose = path.samples.last {
            let elevations = floors.values.map(\.value.elevation)
            for (id, old) in features where !reported.contains(id) && old.value.measuredStair == nil {
                guard let y = old.value.bottomY else { continue }
                let floor = Self.supportingFloor(for: y, elevations: elevations)
                // RoomPlan can retract a wall and replace it with new IDs. Retire the old hypothesis
                // only after repeated callbacks while the operator can still observe its storey and vicinity.
                guard (0.55...2.45).contains(pose.y - floor),
                      old.value.outline.contains(where: { RoomGeometry.distance(pose.point, $0) < 6 }) else {
                    absentSince[id] = nil
                    continue
                }
                let first = absentSince[id] ?? pose.time
                if pose.time - first >= 3 { features[id] = nil; absentSince[id] = nil }
                else { absentSince[id] = first }
            }
        }
        for feature in plan.features {
            guard let id = feature.identifier, features[id] != nil || features.count < 8192 else { continue }
            features[id] = Observed(value: feature, observations: (features[id]?.observations ?? 0) + 1, revision: revision)
            absentSince[id] = nil
        }
    }

    private static func supportingFloor(for base: Double, elevations: [Double]) -> Double {
        elevations.filter { $0 <= base + 0.30 && base - $0 < 2.4 }.max() ?? base
    }

    var hasLevelEvidence: Bool {
        if features.values.contains(where: { $0.value.measuredStair != nil }) { return true }
        let elevations = floors.values.map(\.value.elevation)
        return (elevations.max() ?? 0) - (elevations.min() ?? 0) >= 1.85
    }

    func document(base: FloorPlan, lastTrustedFrameID: Int? = nil) -> StairCaptureDocument {
        let walls = base.features.filter { $0.kind == .wall }.compactMap(\.bottomY)
        let floorYs = floors.values.filter { $0.observations >= 2 }.map(\.value.elevation) + base.floorPolygons.map(\.elevation)
        let endFloor = path.samples.last.flatMap { pose in
            (floorYs + walls).filter { (0.55...2.45).contains(pose.y - $0) }
                .min { abs(pose.y - $0 - 1.5) < abs(pose.y - $1 - 1.5) }
        }
        let prior = features.values.compactMap { observation -> FloorPlan.Feature? in
            let feature = observation.value
            if feature.measuredStair != nil { return feature }
            // Recover a persistent feature on a storey omitted from the final walls. A later same-storey
            // RoomPlan refinement (e.g. a discarded wall hypothesis) takes precedence over its history.
            guard observation.observations >= 2, let y = feature.bottomY else { return nil }
            let floorY = Self.supportingFloor(for: y, elevations: floorYs)
            if let endFloor, abs(floorY - endFloor) >= 1.85 { return feature }
            return walls.contains(where: { abs($0 - floorY) < 0.85 }) ? nil : feature
        }.sorted { ($0.identifier?.uuidString ?? "") < ($1.identifier?.uuidString ?? "") }
        let stableFloors = floors.sorted { a, b in
            a.value.revision == b.value.revision ? a.key.uuidString < b.key.uuidString : a.value.revision > b.value.revision
        }.compactMap { $0.value.observations >= 2 ? $0.value.value : nil }
        let merged = StairScanSnapshot.merging(base: base, prior: prior, floors: stableFloors)
        return StairCaptureDocument(plan: merged, path: path, lastTrustedFrameID: lastTrustedFrameID)
    }
}

struct StairScanSnapshot: Sendable {
    let plan: FloorPlan
    let evidence: StairEvidence.Map

    init(document: StairCaptureDocument) {
        plan = document.plan
        evidence = Self.evidence(for: plan, path: document.path)
    }

    static func evidence(for plan: FloorPlan, path: StairCameraPath) -> StairEvidence.Map {
        StairEvidence.analyze(floors: plan.floorPolygons.map { .init(outline: $0.outline, elevation: $0.elevation) },
                              stairs: plan.features.compactMap(\.measuredStair), path: path.continuousLegs)
    }

    /// Apply edits against the original reference namespace. In particular, a hidden original ID stays hidden.
    func applying(plan editedPlan: FloorPlan, replacing originalPlan: FloorPlan) -> FloorPlan {
        let originals = Set(originalPlan.referenceIDs.compactMap { $0 })
        let originalIDs = Set(originalPlan.features.compactMap(\.identifier))
        var entries = editedPlan.features, references = editedPlan.referenceIDs
        let snapshotRefs = plan.referenceIDs
        // A legacy manifest can lack measurements and native IDs recovered by loading its RoomPlan archive.
        // Keep the operator's edited outline and identify it by the original, stable feature reference.
        let measuredByRef = Dictionary(grouping: zip(snapshotRefs, plan.features).compactMap { ref, feature in
            ref.map { ($0, feature) }
        }, by: { $0.0 })
        for (index, ref) in references.enumerated() where entries[index].identifier == nil {
            guard let ref, let matches = measuredByRef[ref], matches.count == 1,
                  let id = matches[0].1.identifier else { continue }
            let old = entries[index], measured = matches[0].1
            var feature = FloorPlan.Feature(outline: old.outline, label: old.label, kind: old.kind,
                                           bottomY: old.bottomY ?? measured.bottomY, topY: old.topY ?? measured.topY,
                                           identifier: id, parentIdentifier: old.parentIdentifier ?? measured.parentIdentifier,
                                           wallTopIsLevel: old.wallTopIsLevel ?? measured.wallTopIsLevel)
            feature.verifiedFixture = old.verifiedFixture
            feature.doorSwing = old.doorSwing
            feature.recoveredStorage = old.recoveredStorage
            entries[index] = feature
        }
        for (i, feature) in plan.features.enumerated() {
            guard let ref = snapshotRefs[i], !originals.contains(ref),
                  feature.identifier.map({ !originalIDs.contains($0) }) ?? true else { continue }
            entries.append(feature)
            references.append(ref)
        }
        return FloorPlan(features: entries, floorPolygons: Self.unionFloors(editedPlan.floorPolygons, plan.floorPolygons), referenceIDs: references)
    }

    static func load(in directory: URL, fallbackPlan: FloorPlan?) throws -> Self {
        Self(document: try loadDocument(in: directory, fallbackPlan: fallbackPlan))
    }

    static func loadDocument(in directory: URL, fallbackPlan: FloorPlan?) throws -> StairCaptureDocument {
        try Task.checkCancellation()
        if let document = try StairCaptureDocument.read(in: directory) {
            guard let fallbackPlan else { return document }
            let merged = merging(base: fallbackPlan, prior: document.plan.features, floors: document.plan.floorPolygons)
            return StairCaptureDocument(plan: merged, path: document.path, lastTrustedFrameID: document.lastTrustedFrameID)
        }
        let empty = FloorPlan(features: [])
        var measured = fallbackPlan ?? empty
        if try LiveRegistrationBoundary.read(in: directory) != nil {
            return StairCaptureDocument(plan: measured, path: StairCameraPath())
        }
        if fallbackPlan == nil || measured.floorPolygons.isEmpty || measured.features.contains(where: { $0.isStair && $0.identifier == nil }) {
            if let archive = try? boundedDecode(CapturedRoom.self, at: directory.appending(path: "CapturedRoom.json"), limit: 16 << 20) {
                let captured = FloorPlan(room: archive)
                measured = fallbackPlan.map { Self.merging(base: $0, prior: captured.features, floors: captured.floorPolygons) } ?? captured
            }
        }
        let elevations = measured.floorPolygons.map(\.elevation)
        let needsPoses = measured.features.contains(where: { $0.measuredStair != nil }) || (elevations.max() ?? 0) - (elevations.min() ?? 0) >= 1.85
        let path = needsPoses ? try legacyPath(in: directory.appending(path: "raw")) : StairCameraPath()
        return StairCaptureDocument(plan: measured, path: path)
    }

    fileprivate static func merging(base: FloorPlan, prior: [FloorPlan.Feature], floors: [FloorPlan.FloorPolygon]) -> FloorPlan {
        var features = base.features, references = base.referenceIDs
        var ids = Set(features.compactMap(\.identifier))
        var maxima = [FloorPlan.Kind: Int]()
        for (feature, reference) in zip(features, references) {
            if let ref = reference, let ordinal = Int(ref.drop(while: { !$0.isNumber })) {
                maxima[feature.kind] = max(maxima[feature.kind] ?? 0, ordinal)
            }
        }
        for feature in prior {
            guard let id = feature.identifier, ids.insert(id).inserted else { continue }
            // An older plan can omit native IDs. Match a unique native detection without duplicating it in the plan.
            let matches = features.indices.filter { index in
                let old = features[index]
                return old.identifier == nil && old.kind == feature.kind && old.outline.count == feature.outline.count &&
                    (old.bottomY == nil || feature.bottomY == nil || abs(old.bottomY! - feature.bottomY!) <= 0.05) &&
                    zip(old.outline, feature.outline).allSatisfy { RoomGeometry.distance($0.0, $0.1) <= 0.015 }
            }
            if matches.count == 1 { features[matches[0]] = feature; continue }
            features.append(feature)
            guard feature.drawableLength != nil else { references.append(nil); continue }
            let prefix: String = switch feature.kind {
            case .wall: "W"
            case .door: "D"
            case .opening: "O"
            case .window: "WN"
            case .object: "F"
            }
            maxima[feature.kind, default: 0] += 1
            references.append("\(prefix)\(maxima[feature.kind, default: 0])")
        }
        return FloorPlan(features: features, floorPolygons: unionFloors(base.floorPolygons, floors), referenceIDs: references)
    }

    private static func unionFloors(_ first: [FloorPlan.FloorPolygon], _ more: [FloorPlan.FloorPolygon]) -> [FloorPlan.FloorPolygon] {
        var result = first
        for floor in more where !result.contains(where: { representsSameFloor($0, floor) }) { result.append(floor) }
        return result
    }

    /// The final plane wins when RoomPlan reissues substantially the same floor under a new ID.
    /// Compare the actual polygon intersection so adjoining rooms with similar bounds remain separate.
    private static func representsSameFloor(_ a: FloorPlan.FloorPolygon, _ b: FloorPlan.FloorPolygon) -> Bool {
        guard abs(a.elevation - b.elevation) <= 0.18 else { return false }
        if a.outline.count == b.outline.count && zip(a.outline, b.outline).allSatisfy({ RoomGeometry.distance($0.0, $0.1) <= 0.05 }) {
            return true
        }
        let left = CGMutablePath(), right = CGMutablePath()
        left.addLines(between: a.outline); left.closeSubpath()
        right.addLines(between: b.outline); right.closeSubpath()
        let bounds = left.boundingBoxOfPath.intersection(right.boundingBoxOfPath)
        guard !bounds.isNull && !bounds.isEmpty else { return false }
        let leftArea = polygonArea(left), rightArea = polygonArea(right)
        let minimumOverlap = 0.75 * max(leftArea, rightArea)
        guard minimumOverlap > 0, min(leftArea, rightArea) >= minimumOverlap,
              bounds.width * bounds.height >= minimumOverlap else { return false }
        return polygonArea(left.intersection(right)) >= minimumOverlap
    }

    private static func polygonArea(_ path: CGPath) -> CGFloat {
        var twiceArea: CGFloat = 0, start = CGPoint.zero, previous = CGPoint.zero
        path.applyWithBlock { pointer in
            let element = pointer.pointee
            switch element.type {
            case .moveToPoint: start = element.points[0]; previous = start
            case .addLineToPoint, .closeSubpath:
                let point = element.type == .closeSubpath ? start : element.points[0]
                twiceArea += previous.x * point.y - previous.y * point.x
                previous = point
            default: break // Both inputs have exclusively straight sides.
            }
        }
        return abs(twiceArea) / 2
    }

    private static func legacyPath(in directory: URL) throws -> StairCameraPath {
        struct Commit: Decodable { let id: Int; let timestamp: Double; let cameraToWorld: [Double] }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let records = names.compactMap { name -> (id: Int, name: String)? in
            guard name.hasSuffix(".json") else { return nil }
            let stem = name.dropLast(5)
            guard !stem.isEmpty, stem.utf8.allSatisfy({ (48...57).contains($0) }), let id = Int(stem) else { return nil }
            return (id, name)
        }.sorted { $0.id < $1.id }
        var path = StairCameraPath(), previous: Int?
        for (index, record) in records.prefix(96_000).enumerated() {
            if index.isMultiple(of: 64) { try Task.checkCancellation() }
            if let previous, previous == Int.max || record.id != previous + 1 { path.interrupt() }
            previous = record.id
            guard let commit = try? boundedDecode(Commit.self, at: directory.appending(path: record.name), limit: 256 << 10),
                  commit.id == record.id, commit.cameraToWorld.count == 16 else { path.interrupt(); continue }
            let m = commit.cameraToWorld
            guard m.allSatisfy(\.isFinite), abs(m[3]) < 0.001, abs(m[7]) < 0.001,
                  abs(m[11]) < 0.001, abs(m[15] - 1) < 0.001 else { path.interrupt(); continue }
            let x = SIMD3(m[0], m[1], m[2]), y = SIMD3(m[4], m[5], m[6]), z = SIMD3(m[8], m[9], m[10])
            guard abs(simd_length_squared(x) - 1) <= 0.03, abs(simd_length_squared(y) - 1) <= 0.03,
                  abs(simd_length_squared(z) - 1) <= 0.03, simd_dot(simd_cross(x, y), z) > 0.98 else {
                path.interrupt(); continue
            }
            path.append(.init(time: commit.timestamp, x: m[12], y: m[13], z: m[14]))
        }
        return path
    }
}

private extension FloorPlan.Feature {
    var isStair: Bool { kind == .object && label == "Stairs" }
    var measuredStair: StairEvidence.Stair? {
        guard isStair, let id = identifier, let bottom = bottomY, let top = topY, bottom.isFinite, top.isFinite,
              top >= bottom, outline.count >= 3, outline.allSatisfy(RoomGeometry.isFinite) else { return nil }
        return .init(id: id, outline: outline, bottom: bottom, top: top)
    }
}

private func boundedDecode<T: Decodable>(_ type: T.Type, at url: URL, limit: Int) throws -> T {
    let file = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
    guard file.isRegularFile == true, file.isSymbolicLink == false, let size = file.fileSize, size > 0, size <= limit else {
        throw CocoaError(.fileReadCorruptFile)
    }
    let data = try Data(contentsOf: url, options: .mappedIfSafe)
    guard data.count <= limit else { throw CocoaError(.fileReadCorruptFile) }
    return try JSONDecoder().decode(type, from: data)
}
