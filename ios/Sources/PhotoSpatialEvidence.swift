import CryptoKit
import Foundation
import simd

/// Local RoomPlan context for native, top-left-origin sensor regions. Only the two fields
/// in Fixture leave this calculation. An intersection locates a surface, not a condition or cause.
enum PhotoSpatialEvidence {
    struct Fixture: Codable, Hashable, Sendable {
        let label: String
        let reference: String?
    }

    /// Local identity of the commit used to select the JPEG, also retained until finding validation.
    struct Source: Sendable {
        fileprivate let metadata: URL
        fileprivate let digest: Data
        fileprivate let image: URL

        init(metadata: URL, bytes: Data, image: URL) {
            self.metadata = metadata
            digest = Data(SHA256.hash(data: bytes))
            self.image = image
        }
    }

    static func candidates(frameID: Int, raw: URL, region: CGRect, plan: FloorPlan?) -> [Fixture] {
        guard plan != nil, let frame = frame(frameID: frameID, raw: raw) else { return [] }
        return candidates(frame: frame, region: region, plan: plan)
    }

    static func candidates(frame: RoomPhotoCompiler.Frame, region: CGRect, plan: FloorPlan?) -> [Fixture] {
        var seen = Set<Fixture>()
        return Array(support(frame: frame, region: region, plan: plan)
            .filter { seen.insert($0.fixture).inserted }.prefix(6).map(\.fixture))
    }

    /// A plan pin needs a known classification, an unambiguous reference, and depth support
    /// covering most of both the finding and its center. Merely being visible in a tile is insufficient.
    static func locatedFixture(frameID: Int, raw: URL, region: CGRect, plan: FloorPlan?, source: Source? = nil) -> Fixture? {
        guard plan != nil, let frame = frame(frameID: frameID, raw: raw, source: source) else { return nil }
        return locatedFixture(frame: frame, region: region, plan: plan)
    }

    static func locatedFixture(frame: RoomPhotoCompiler.Frame, region: CGRect, plan: FloorPlan?) -> Fixture? {
        guard let first = support(frame: frame, region: region, plan: plan).first,
              first.fixture.reference != nil, !first.tentative,
              first.hits * 5 >= first.samples * 3, first.centerSamples > 0,
              first.centerHits * 4 >= first.centerSamples * 3 else { return nil }
        return first.fixture
    }

    private struct Support {
        let fixture: Fixture
        let tentative: Bool
        var hits = 0, centerHits = 0
        var samples = 0, centerSamples = 0
        var minColumn = Int.max, maxColumn = -1, minRow = Int.max, maxRow = -1
    }

    static func frame(frameID: Int, raw: URL, source: Source? = nil) -> RoomPhotoCompiler.Frame? {
        guard let poses = try? SavedRegistrationPoses.load(raw: raw) else { return nil }
        return frame(frameID: frameID, raw: raw, source: source, poses: poses)
    }

    static func frame(frameID: Int, raw: URL, source: Source? = nil, poses: SavedRegistrationPoses) -> RoomPhotoCompiler.Frame? {
        guard frameID >= 0,
              let info = try? raw.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              info.isDirectory == true, info.isSymbolicLink != true else { return nil }
        let url: URL
        if let source {
            let directory = raw.standardizedFileURL.path
            guard source.metadata.deletingLastPathComponent().standardizedFileURL.path == directory,
                  source.image.deletingLastPathComponent().standardizedFileURL.path == directory,
                  source.metadata.pathExtension == "json",
                  Int(source.metadata.deletingPathExtension().lastPathComponent) == frameID else { return nil }
            url = source.metadata
        } else {
            // Archives may use any zero padding. Without a selected source, duplicate IDs are ambiguous.
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: raw.path) else { return nil }
            let matches = names.filter { $0.hasSuffix(".json") && Int($0.dropLast(5)) == frameID }
            guard matches.count == 1, let name = matches.first else { return nil }
            url = raw.appendingPathComponent(name)
        }
        guard let bytes = try? RoomPhotoCompiler.read(url, limit: 32_768),
              source.map({ Data(SHA256.hash(data: bytes)) == $0.digest }) != false,
              let record = try? JSONDecoder().decode(RGBDKeyframe.self, from: bytes), record.id == frameID,
              source.map({ record.imageFile == $0.image.lastPathComponent }) != false,
              let admitted = poses.admittedRecord(record),
              let frame = try? RoomPhotoCompiler.Frame(record: admitted, raw: raw), usable(frame) else { return nil }
        return frame
    }

    private static func usable(_ frame: RoomPhotoCompiler.Frame) -> Bool {
        // ARKit's depth map covers the native RGB image. A different aspect ratio would need
        // additional registration metadata before normalized RGB and depth pixels can be paired.
        let r = frame.record
        return frame.confidence != nil &&
            (r.peopleMaskFile != nil || (r.peopleMaskWidth == nil && r.peopleMaskHeight == nil)) &&
            abs(Double(r.depthWidth * r.imageHeight) / Double(r.depthHeight * r.imageWidth) - 1) < 0.01
    }

    private static func support(frame: RoomPhotoCompiler.Frame, region: CGRect, plan: FloorPlan?) -> [Support] {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        guard let plan, (1...512).contains(plan.features.count), usable(frame),
              [region.origin.x, region.origin.y, region.size.width, region.size.height].allSatisfy(\.isFinite),
              region.size.width > 0, region.size.height > 0, unit.contains(region) else { return [] }
        let ids = plan.referenceIDs
        let idCounts = ids.compactMap { $0 }.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        let features = zip(plan.features, ids).compactMap { feature, id in
            MeasuredFeature(feature, id: id.flatMap { idCounts[$0] == 1 ? $0 : nil })
        }
        guard !features.isEmpty else { return [] }

        let width = frame.record.depthWidth, height = frame.record.depthHeight
        // A depth pixel straddling the crop boundary may observe something outside the crop.
        let left = Int(ceil(region.minX * CGFloat(width))), right = Int(floor(region.maxX * CGFloat(width)))
        let top = Int(ceil(region.minY * CGFloat(height))), bottom = Int(floor(region.maxY * CGFloat(height)))
        let columns = min(48, right - left), rows = min(36, bottom - top)
        guard columns >= 2, rows >= 2 else { return [] }
        var votes = features.map { Support(fixture: $0.fixture, tentative: $0.tentative) }
        let origin = frame.camera.origin
        var centerSamples = 0
        for row in 0..<rows {
            let y = top + (2 * row + 1) * (bottom - top) / (2 * rows)
            for column in 0..<columns {
                let x = left + (2 * column + 1) * (right - left) / (2 * columns)
                let central = abs(2 * row + 1 - rows) * 2 <= rows && abs(2 * column + 1 - columns) * 2 <= columns
                if central { centerSamples += 1 }
                let depth = frame.measuredDepth(at: y * width + x)
                guard (0.25...4.0).contains(depth) else { continue }
                let u = (Float(x) + 0.5) / Float(width), v = (Float(y) + 0.5) / Float(height)
                let ray = frame.camera.unproject(u: u, v: v, depth: 1) - origin
                var match: Int?
                for index in features.indices where features[index].shape.agrees(origin: origin, ray: ray, depth: depth) {
                    if match != nil { match = nil; break } // Overlapping plan detections cannot claim this sample.
                    match = index
                }
                guard let index = match else { continue }
                votes[index].hits += 1
                if central { votes[index].centerHits += 1 }
                votes[index].minColumn = min(votes[index].minColumn, column)
                votes[index].maxColumn = max(votes[index].maxColumn, column)
                votes[index].minRow = min(votes[index].minRow, row)
                votes[index].maxRow = max(votes[index].maxRow, row)
            }
        }
        let total = columns * rows
        for index in votes.indices { votes[index].samples = total; votes[index].centerSamples = centerSamples }
        return votes.indices.filter {
            let vote = votes[$0]
            return vote.hits >= max(4, total / 240) && vote.minColumn < vote.maxColumn && vote.minRow < vote.maxRow
        }.sorted {
            votes[$0].hits == votes[$1].hits ? $0 < $1 : votes[$0].hits > votes[$1].hits
        }.map { votes[$0] }
    }

    private struct MeasuredFeature {
        let fixture: Fixture
        let tentative: Bool
        let shape: Shape

        init?(_ feature: FloorPlan.Feature, id: String?) {
            guard let low = feature.bottomY, let high = feature.topY, low.isFinite, high.isFinite,
                  high - low > 0.02, high - low < 20,
                  (2...128).contains(feature.outline.count),
                  feature.outline.allSatisfy({ abs($0.x) < 10_000 && abs($0.y) < 10_000 }) else { return nil }
            let label: String, prefix: String
            let base = Float(low), top = Float(high)
            guard base.isFinite, top.isFinite else { return nil }
            let outline = feature.outline.map { SIMD2<Float>(Float($0.x), Float($0.y)) }
            switch feature.kind {
            case .object:
                // Original RoomPlan object footprints are the four projected corners of its box.
                guard outline.count == 4 else { return nil }
                let a = outline[1] - outline[0], b = outline[3] - outline[0]
                let determinant = a.x * b.y - a.y * b.x
                guard abs(determinant) > 0.002, simd_length(a) < 20, simd_length(b) < 20,
                      simd_distance(outline[2], outline[0] + a + b) <= 0.015 else { return nil }
                let name = feature.displayLabel
                let category = name.hasSuffix("?") ? String(name.dropLast()) : name
                // Only exact, finite-vocabulary category names can cross the review boundary.
                guard let canonical = Self.objects.first(where: { $0 == category }) else { return nil }
                tentative = feature.isLowConfidenceObject && feature.verifiedFixture == nil
                label = tentative ? "Possible \(canonical.lowercased())" : canonical
                prefix = "F"
                shape = .box(origin: outline[0], u: SIMD2(b.y, -b.x) / determinant,
                             v: SIMD2(-a.y, a.x) / determinant, low: base, high: top)
            case .door, .window:
                let edges = zip(outline, outline.dropFirst()).compactMap(Segment.init)
                guard !edges.isEmpty else { return nil }
                tentative = false
                label = feature.kind == .door ? "Door" : "Window"
                prefix = feature.kind == .door ? "D" : "WN"
                shape = .surface(edges, low: base, high: top)
            case .wall, .opening:
                return nil
            }
            let reference = id.flatMap { value -> String? in
                guard value.hasPrefix(prefix) else { return nil }
                let digits = value.dropFirst(prefix.count).utf8
                guard (1...6).contains(digits.count), digits.first != 48,
                      digits.allSatisfy({ (48...57).contains($0) }) else { return nil }
                return value
            }
            fixture = Fixture(label: label, reference: reference)
        }

        private static let objects = ["Bathtub", "Bed", "Chair", "Closet", "Cupboard", "Dishwasher", "Fireplace",
                                      "Oven", "Refrigerator", "Shelving", "Sink", "Sofa", "Stairs", "Storage",
                                      "Stove", "Table", "Television", "Toilet", "Washer/dryer"]
    }

    private struct Segment {
        let a: SIMD2<Float>
        let direction: SIMD2<Float>
        let normal: SIMD2<Float>
        let length: Float

        init?(_ a: SIMD2<Float>, _ b: SIMD2<Float>) {
            let length = simd_distance(a, b)
            guard (0.02...30).contains(length) else { return nil }
            self.a = a
            self.length = length
            direction = (b - a) / length
            normal = SIMD2(-direction.y, direction.x)
        }
    }

    private enum Shape {
        case box(origin: SIMD2<Float>, u: SIMD2<Float>, v: SIMD2<Float>, low: Float, high: Float)
        case surface([Segment], low: Float, high: Float)

        func agrees(origin: SIMD3<Float>, ray: SIMD3<Float>, depth: Float) -> Bool {
            let eyeXZ = SIMD2(origin.x, origin.z), rayXZ = SIMD2(ray.x, ray.z)
            let tolerance = max(0.035, depth * 0.018)
            switch self {
            case let .box(corner, u, v, low, high):
                // Clip the actual camera ray against all six faces in box coordinates. Only the
                // near portion can supply evidence; a wall/floor at the rear of an empty box cannot.
                let eye = eyeXZ - corner
                var near: Float = -.infinity, far: Float = .infinity
                guard Self.clip(eye: simd_dot(eye, u), ray: simd_dot(rayXZ, u), low: 0, high: 1, near: &near, far: &far),
                      Self.clip(eye: simd_dot(eye, v), ray: simd_dot(rayXZ, v), low: 0, high: 1, near: &near, far: &far),
                      Self.clip(eye: origin.y, ray: ray.y, low: low, high: high, near: &near, far: &far),
                      near >= 0.1, far - near >= 0.03 else { return false }
                return depth >= near - tolerance && depth <= near + min(0.18, (far - near) * 0.55)
            case let .surface(edges, low, high):
                return edges.contains { edge in
                    let incidence = simd_dot(rayXZ, edge.normal)
                    guard abs(incidence) > 0.2 else { return false }
                    let t = simd_dot(edge.a - eyeXZ, edge.normal) / incidence
                    guard abs(t - depth) <= tolerance else { return false }
                    let along = simd_dot(eyeXZ + rayXZ * t - edge.a, edge.direction)
                    let height = origin.y + ray.y * t
                    return along >= 0 && along <= edge.length && height >= low && height <= high
                }
            }
        }

        private static func clip(eye: Float, ray: Float, low: Float, high: Float, near: inout Float, far: inout Float) -> Bool {
            if abs(ray) < 0.000001 { return (low...high).contains(eye) }
            let a = (low - eye) / ray, b = (high - eye) / ray
            near = max(near, min(a, b))
            far = min(far, max(a, b))
            return near <= far
        }
    }
}
