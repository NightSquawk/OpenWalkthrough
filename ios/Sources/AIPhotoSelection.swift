import Foundation
import ImageIO
import simd
import UIKit
import UniformTypeIdentifiers

struct AIPhotoContext: Codable, Equatable, Sendable {
    var area = WalkthroughArea()
    var roomHint: String? = nil
    var fixtures: [PhotoSpatialEvidence.Fixture] = []

    var areaSummary: String {
        let labels = [("Building", area.structure), ("Level", area.level), ("Room", area.room)]
        let supplied = labels.filter { !$0.1.isEmpty }.map { "\($0.0): \($0.1)" }
        let explicit = supplied.isEmpty ? "Area unassigned" : supplied.joined(separator: " · ")
        if area.room.isEmpty, let roomHint { return "\(explicit) · RoomPlan suggests \(roomHint)" }
        return explicit
    }

    var fixtureSummary: String {
        guard !fixtures.isEmpty else { return "No measured fixture identified in this image" }
        return fixtures.map { fixture in
            fixture.reference.map { "\(fixture.label) (\($0))" } ?? fixture.label
        }.joined(separator: ", ")
    }

    func requestJSON() throws -> String {
        struct Fields: Encodable {
            let building, level, room, possibleRoomTypeFromRoomPlan: String?
            let measuredFixtures: [PhotoSpatialEvidence.Fixture]?
        }
        let fields = Fields(building: area.structure.isEmpty ? nil : area.structure,
                            level: area.level.isEmpty ? nil : area.level,
                            room: area.room.isEmpty ? nil : area.room,
                            possibleRoomTypeFromRoomPlan: area.room.isEmpty ? roomHint : nil,
                            measuredFixtures: fixtures.isEmpty ? nil : fixtures)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(fields), as: UTF8.self)
    }
}

/// The rect covers exactly the pixels used from the unrotated camera image, measured from its top left.
struct AIPhotoTile: Identifiable, Sendable {
    let id: String
    let jpeg: Data
    let frame: InspectionFrame
    let sourceRegion: CGRect
    let rotatedClockwise: Bool
    let isDetail: Bool
    let pin: InspectionPin?
    var context = AIPhotoContext()
    var spatialSource: PhotoSpatialEvidence.Source? = nil
    var measuredSurfaceRegion: CGRect? = nil

    func surfacePin(for finding: CGRect) -> InspectionPin? {
        guard pin != .room else { return .room }
        guard let pin, let measuredSurfaceRegion,
              measuredSurfaceRegion.contains(CGPoint(x: finding.midX, y: finding.midY)) else { return nil }
        let overlap = measuredSurfaceRegion.intersection(finding)
        return !overlap.isNull && overlap.width * overlap.height >= finding.width * finding.height * 0.5 ? pin : nil
    }

    func originalRegion(for tileRect: CGRect) -> CGRect {
        guard [tileRect.origin.x, tileRect.origin.y, tileRect.width, tileRect.height].allSatisfy(\.isFinite),
              tileRect.width > 0, tileRect.height > 0 else { return .null }
        let clipped = tileRect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clipped.isEmpty else { return .null }
        let rect = rotatedClockwise ? CGRect(x: clipped.minY, y: 1 - clipped.maxX, width: clipped.height, height: clipped.width) : clipped
        return CGRect(x: sourceRegion.minX + rect.minX * sourceRegion.width, y: sourceRegion.minY + rect.minY * sourceRegion.height,
                      width: rect.width * sourceRegion.width, height: rect.height * sourceRegion.height)
    }
}

enum AIPhotoReviewMode: Sendable {
    case walkthrough, coverageTest

    var imageLimit: Int { self == .coverageTest ? 3 : AIPhotoSelection.maxTiles }
}

struct AIPhotoSelection: Sendable {
    struct Registration: Equatable, Sendable {
        struct Changed: LocalizedError {
            var errorDescription: String? { "Scan alignment changed. Prepare a new photo selection to review the updated locations." }
        }

        private let generation: URL?
        private let boundary: LiveRegistrationBoundary?

        init(in directory: URL) throws {
            generation = try RegistrationLocation.current(in: directory)
            boundary = try LiveRegistrationBoundary.read(in: directory)
        }
    }

    static let maxTiles = 12
    static let maxJPEGBytes = 100_000
    static let maxLongEdge = 768
    let recordedCount: Int
    let tiles: [AIPhotoTile]
    let registration: Registration
    /// Snapshot used to validate a suggested fixture against the same measured geometry after review.
    let plan: FloorPlan?
    var byteCount: Int { tiles.reduce(0) { $0 + $1.jpeg.count } }

    private static let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
    private struct Metadata: Decodable {
        var id: Int?
        var timestamp: Double?
        let imageFile: String
        var imageWidth: Int?
        var imageHeight: Int?
        var cameraToWorld: [Float]?
        var peopleMaskFile: String?
        var peopleMaskWidth: Int?
        var peopleMaskHeight: Int?
    }

    private struct Pose {
        let position: SIMD3<Float>
        let forward: SIMD3<Float>

        init?(_ matrix: [Float]?) {
            guard let m = matrix, m.count == 16, m.allSatisfy(\.isFinite), abs(m[15] - 1) < 0.001 else { return nil }
            let axis = SIMD3(-m[8], -m[9], -m[10])
            guard (0.95...1.05).contains(simd_length(axis)) else { return nil }
            position = SIMD3(m[12], m[13], m[14])
            forward = simd_normalize(axis)
        }
    }

    private struct Frame {
        let photo: InspectionFrame
        let metadata: Metadata
        let pose: Pose?
        let area: WalkthroughArea
        let spatialSource: PhotoSpatialEvidence.Source
    }

    /// A correction can verify a label or hide a detection. Depth and camera rays still
    /// belong to the original geometry, even if the drawing has since been translated.
    static func measuredPlan(original: FloorPlan?, directory: URL) -> FloorPlan? {
        guard let original else { return nil }
        return measuredPlan(original, edits: PlanEditStore.load(original: original, directory: directory))
    }

    static func measuredPlan(for scan: SavedScan) throws -> FloorPlan? {
        guard let plan = try SavedAlignmentPlan.effectivePlan(for: scan) else { return nil }
        guard let captured = scan.floorPlan else { return plan }
        return measuredPlan(plan, edits: PlanEditStore.load(original: captured, directory: scan.directory))
    }

    private static func measuredPlan(_ original: FloorPlan, edits: PlanEditSnapshot) -> FloorPlan {
        guard edits.hasEdits else { return original }
        let visible = zip(edits.effectivePlan.features, edits.effectivePlan.referenceIDs).compactMap { feature, reference in
            reference.map { ($0, feature) }
        }
        let byReference = Dictionary(grouping: visible, by: \.0)
        let originalIDs = original.referenceIDs
        let originalCounts = Dictionary(grouping: originalIDs.compactMap { $0 }, by: { $0 })
        var features: [FloorPlan.Feature] = [], references: [String?] = []
        for (feature, reference) in zip(original.features, originalIDs) {
            var measured = feature
            if feature.kind != .wall && feature.kind != .opening {
                guard let reference, originalCounts[reference]?.count == 1,
                      let matches = byReference[reference], matches.count == 1,
                      matches[0].1.kind == feature.kind else { continue }
                measured.verifiedFixture = matches[0].1.verifiedFixture
            }
            features.append(measured)
            references.append(reference)
        }
        return FloorPlan(features: features, floorPolygons: original.floorPolygons, referenceIDs: references)
    }

    static func prepare(for scan: SavedScan, mode: AIPhotoReviewMode) throws -> Self {
        let registration = try Registration(in: scan.directory)
        return try prepare(raw: scan.rawURL, plan: measuredPlan(for: scan), mode: mode, registration: registration)
    }

    static func prepare(raw: URL, plan: FloorPlan?, mode: AIPhotoReviewMode = .walkthrough) throws -> Self {
        try prepare(raw: raw, plan: plan, mode: mode, registration: Registration(in: raw.deletingLastPathComponent()))
    }

    /// Builds the complete bounded request locally. The preview, poses, and measured plan share one generation.
    private static func prepare(raw: URL, plan: FloorPlan?, mode: AIPhotoReviewMode, registration: Registration) throws -> Self {
        let values = try raw.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadInvalidFileName) }
        let timeline = try WalkthroughAreaTimeline.load(in: raw.deletingLastPathComponent())
        let poses = try SavedRegistrationPoses.load(raw: raw)
        let roomHints = PhotoRoomHint(directory: raw.deletingLastPathComponent(), plan: plan)
        let files = try FileManager.default.contentsOfDirectory(at: raw, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        var framesByID: [Int: Frame] = [:]
        var recordedIDs: Set<Int> = []
        var duplicateIDs: Set<Int> = []
        let decoder = JSONDecoder()
        for url in files where url.pathExtension == "json" {
            try Task.checkCancellation()
            guard let id = Int(url.deletingPathExtension().lastPathComponent), id >= 0, regular(url, maxBytes: 32_768),
                  let data = try? Data(contentsOf: url), let entry = try? decoder.decode(Metadata.self, from: data),
                  entry.id == nil || entry.id == id,
                  let photo = child(entry.imageFile, in: raw), ["jpeg", "jpg"].contains(photo.pathExtension.lowercased()) else { continue }
            guard recordedIDs.insert(id).inserted else { duplicateIDs.insert(id); continue }
            guard regular(photo, maxBytes: 24 * 1024 * 1024) else { continue }
            // Old image-only metadata may lack a clock. Keep its photo available with the capture label.
            let matrix: [Float]?
            if poses.hasPublishedReport {
                if let timestamp = entry.timestamp, let original = entry.cameraToWorld, entry.id == id {
                    matrix = poses.admittedPose(id: id, timestamp: timestamp, cameraToWorld: original)
                } else { matrix = nil }
            } else { matrix = entry.cameraToWorld }
            framesByID[id] = Frame(photo: InspectionFrame(id: id, url: photo), metadata: entry, pose: Pose(matrix),
                                   area: timeline.area(at: id), spatialSource: .init(metadata: url, bytes: data, image: photo))
        }
        for id in duplicateIDs { framesByID.removeValue(forKey: id) }
        let frames = framesByID.values.sorted { $0.photo.id < $1.photo.id }
        var tiles: [AIPhotoTile] = []
        let candidateRegions: [ConditionCandidate]
        if mode == .walkthrough, let plan {
            candidateRegions = try ConditionPhotoReview.analyze(raw: raw, plan: plan, poses: poses).candidates
        } else { candidateRegions = [] }
        for candidate in candidateRegions {
            try Task.checkCancellation()
            guard let frame = framesByID[candidate.frame.id] else { continue }
            // Include neighboring material so the reviewer can tell a blemish from a pattern, shadow or edge.
            let rect = candidate.region.insetBy(dx: -candidate.region.width * 0.65, dy: -candidate.region.height * 0.65).intersection(unit)
            guard var image = autoreleasepool(invoking: { tile(frame, rect: rect, pin: candidate.pin, ordinal: tiles.count, plan: plan, roomHints: roomHints, poses: poses) }) else { continue }
            image.measuredSurfaceRegion = candidate.region
            tiles.append(image)
            if tiles.count == 4 { break }
        }
        var available = Set(frames.indices)
        var overviews: [Int] = []
        while tiles.count < mode.imageLimit && !available.isEmpty {
            try Task.checkCancellation()
            // Farthest-first sampling accounts for looking in opposite directions from the same spot.
            // Recordings with missing poses use their ordered scan positions instead.
            let coveredAreas = Set(overviews.map { frames[$0].area })
            let ranked: [(index: Int, newArea: Bool, score: Float)] = available.map { index in
                let nearest = overviews.map { distance(frames, index, $0) }.min()
                let area = frames[index].area
                return (index, !area.displayName.isEmpty && !coveredAreas.contains(area), nearest ?? (1 - Float(index) / Float(max(frames.count, 1))))
            }.sorted {
                if $0.newArea != $1.newArea { return $0.newArea }
                return $0.score == $1.score ? $0.index < $1.index : $0.score > $1.score
            }
            let priorCount = tiles.count
            for choice in ranked {
                try Task.checkCancellation()
                available.remove(choice.index)
                guard choice.newArea || choice.score > 0,
                      let image = autoreleasepool(invoking: { tile(frames[choice.index], rect: unit, pin: nil, ordinal: tiles.count, plan: plan, roomHints: roomHints, poses: poses) }) else { continue }
                tiles.append(image)
                overviews.append(choice.index)
                break
            }
            if priorCount == tiles.count { break }
        }
        guard try Registration(in: raw.deletingLastPathComponent()) == registration else { throw Registration.Changed() }
        return Self(recordedCount: recordedIDs.count, tiles: tiles, registration: registration, plan: plan)
    }

    private static func distance(_ frames: [Frame], _ a: Int, _ b: Int) -> Float {
        let order = Float(abs(a - b)) / Float(max(1, frames.count - 1))
        guard let first = frames[a].pose, let second = frames[b].pose else { return order }
        let meters = simd_distance(first.position, second.position)
        let dot = min(1, max(-1, simd_dot(first.forward, second.forward)))
        if meters < 0.28 && dot > 0.956 { return 0 } // < 17 degrees and almost the same camera position.
        return min(meters, 6) / 2 + (1 - dot) + order * 0.12
    }

    private static func child(_ name: String, in directory: URL) -> URL? {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\") else { return nil }
        return directory.appendingPathComponent(name)
    }

    private static func regular(_ file: URL, maxBytes: Int) -> Bool {
        guard let info = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              let size = info.fileSize else { return false }
        return info.isRegularFile == true && info.isSymbolicLink != true && (1...maxBytes).contains(size)
    }

    private static func personFree(_ frame: Frame, rect: CGRect) -> Bool {
        let record = frame.metadata
        guard let name = record.peopleMaskFile else { return true }
        guard let width = record.peopleMaskWidth, let height = record.peopleMaskHeight,
              (1...1024).contains(width), (1...1024).contains(height),
              let file = child(name, in: frame.photo.url.deletingLastPathComponent()), regular(file, maxBytes: width * height),
              let mask = try? Data(contentsOf: file), mask.count == width * height else { return false }
        let x0 = max(0, Int(floor(rect.minX * CGFloat(width))) - 1), x1 = min(width, Int(ceil(rect.maxX * CGFloat(width))) + 1)
        let y0 = max(0, Int(floor(rect.minY * CGFloat(height))) - 1), y1 = min(height, Int(ceil(rect.maxY * CGFloat(height))) + 1)
        for y in y0..<y1 where mask[(y * width + x0)..<(y * width + x1)].contains(where: { $0 != 0 }) { return false }
        return true
    }

    private static func tile(_ frame: Frame, rect: CGRect, pin: InspectionPin?, ordinal: Int, plan: FloorPlan?,
                             roomHints: PhotoRoomHint, poses: SavedRegistrationPoses) -> AIPhotoTile? {
        guard !rect.isEmpty, rect.width.isFinite, rect.height.isFinite, personFree(frame, rect: rect),
              let source = CGImageSourceCreateWithURL(frame.photo.url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height),
              frame.metadata.imageWidth.map({ $0 == width }) != false, frame.metadata.imageHeight.map({ $0 == height }) != false else { return nil }
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        guard orientation == 1 || orientation == 6 else { return nil }
        let rotate = orientation == 6 || width > height
        let detail = pin != nil
        let thumb: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: false,
                                       kCGImageSourceThumbnailMaxPixelSize: detail ? min(max(width, height), 3072) : maxLongEdge]
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, thumb as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        let size = CGSize(width: decoded.width, height: decoded.height)
        let pixelRect = CGRect(x: rect.minX * size.width, y: rect.minY * size.height, width: rect.width * size.width, height: rect.height * size.height)
            .integral.intersection(CGRect(origin: .zero, size: size))
        guard !pixelRect.isEmpty, let crop = decoded.cropping(to: pixelRect) else { return nil }
        let actual = CGRect(x: pixelRect.minX / size.width, y: pixelRect.minY / size.height, width: pixelRect.width / size.width, height: pixelRect.height / size.height)
        let upright = UIImage(cgImage: crop, scale: 1, orientation: rotate ? .right : .up)
        for edge in [maxLongEdge, 512, 320] {
            let scale = min(1, CGFloat(edge) / max(upright.size.width, upright.size.height))
            let target = CGSize(width: max(1, (upright.size.width * scale).rounded()), height: max(1, (upright.size.height * scale).rounded()))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            format.preferredRange = .standard
            let image = UIGraphicsImageRenderer(size: target, format: format).image { _ in upright.draw(in: CGRect(origin: .zero, size: target)) }
            for quality in [0.8, 0.62, 0.44] {
                guard let jpeg = image.jpegData(compressionQuality: quality), jpeg.count <= maxJPEGBytes else { continue }
                let raw = frame.photo.url.deletingLastPathComponent()
                let measured = PhotoSpatialEvidence.frame(frameID: frame.photo.id, raw: raw, source: frame.spatialSource, poses: poses)
                let fixtures = measured.map { PhotoSpatialEvidence.candidates(frame: $0, region: actual, plan: plan) } ?? []
                let hint = frame.area.room.isEmpty ? measured.flatMap { roomHints.label(frame: $0, region: actual) } : nil
                return AIPhotoTile(id: String(format: "V%02d", ordinal + 1), jpeg: jpeg, frame: frame.photo,
                                   sourceRegion: actual, rotatedClockwise: rotate, isDetail: detail, pin: pin,
                                   context: AIPhotoContext(area: frame.area, roomHint: hint, fixtures: fixtures), spatialSource: frame.spatialSource)
            }
            if target.width <= 320 && target.height <= 320 { break }
        }
        return nil
    }
}
