import CoreGraphics
import Foundation
import simd

/// RoomPlan supplies classified centers in world meters. Depth locates the surfaces seen
/// in a photo or finding relative to those centers and the measured walls.
struct PhotoRoomHint {
    struct Finding: Sendable {
        let label: String
        let floorOutline: [CGPoint]?
    }

    private struct Archive: Decodable {
        struct Section: Decodable { let center: [Float], story: Int, label: String }
        struct Surface: Decodable { let story: Int }
        let sections: [Section]
        let story: Int?
        let floors, walls: [Surface]?
    }

    private struct Section {
        let center: SIMD3<Float>
        let label: String?
    }

    private struct Wall {
        struct Aperture {
            let along, height: ClosedRange<Float>
        }
        let a, axis: SIMD2<Float>
        let length: Float
        let openings: [Aperture]

        init?(from p: CGPoint, to q: CGPoint, openings features: [FloorPlan.Feature]) {
            let start = SIMD2<Float>(Float(p.x), Float(p.y)), end = SIMD2<Float>(Float(q.x), Float(q.y))
            let length = simd_distance(start, end)
            guard length >= 0.001 else { return nil }
            let axis = (end - start) / length
            self.a = start
            self.axis = axis
            self.length = length
            self.openings = features.compactMap { opening in
                guard opening.outline.count == 2, let low = opening.bottomY, let high = opening.topY,
                      abs(low) < 10_000, abs(high) < 10_000, high - low > 0.1 else { return nil }
                let offsets = opening.outline.map { SIMD2(Float($0.x), Float($0.y)) - start }
                guard offsets.allSatisfy({ abs(simd_dot($0, SIMD2(-axis.y, axis.x))) < 0.035 }) else { return nil }
                let u = simd_dot(offsets[0], axis), v = simd_dot(offsets[1], axis)
                let lower = max(0, min(u, v)) + 0.04, upper = min(length, max(u, v)) - 0.04
                guard lower < upper else { return nil }
                return Aperture(along: lower...upper, height: Float(low + 0.04)...Float(high - 0.04))
            }
        }

        /// Include wall ends and short seams so a grazing ray cannot establish the room.
        func blocks(_ p: SIMD3<Float>, _ q: SIMD3<Float>) -> Bool {
            let normal = SIMD2(-axis.y, axis.x), tolerance: Float = 0.025
            let u = SIMD2(p.x, p.z) - a, v = SIMD2(q.x, q.z) - a
            let pSide = simd_dot(u, normal), qSide = simd_dot(v, normal)
            if min(pSide, qSide) > tolerance || max(pSide, qSide) < -tolerance { return false }
            let pAlong = simd_dot(u, axis), qAlong = simd_dot(v, axis)
            if min(pAlong, qAlong) > length + tolerance || max(pAlong, qAlong) < -tolerance { return false }
            guard abs(pSide - qSide) > 0.001 else { return true }
            let t = min(1, max(0, pSide / (pSide - qSide)))
            let along = pAlong + t * (qAlong - pAlong), y = p.y + t * (q.y - p.y)
            guard along >= -tolerance, along <= length + tolerance else { return false }
            return !openings.contains { $0.along.contains(along) && $0.height.contains(y) }
        }
    }

    private var sections: [Section] = []
    private var walls: [Wall] = []
    private var footprint: CGPath?
    private var floors: [(outline: [CGPoint], path: CGPath)] = []

    init(directory: URL, plan: FloorPlan?) {
        let archiveURL = directory.appendingPathComponent("CapturedRoom.json")
        let byteLimit = 16 * 1024 * 1024
        guard let plan, (1...512).contains(plan.features.count),
              let info = try? archiveURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink == false,
              let size = info.fileSize, (1...byteLimit).contains(size),
              let data = try? Data(contentsOf: archiveURL, options: .mappedIfSafe), data.count <= byteLimit,
              let archive = try? JSONDecoder().decode(Archive.self, from: data),
              (1...32).contains(archive.sections.count), let story = archive.sections.first?.story,
              archive.story.map({ $0 == story }) != false,
              archive.walls?.allSatisfy({ $0.story == story }) != false,
              archive.floors?.allSatisfy({ $0.story == story }) != false else { return }

        // Preserve unidentified and future categories as competing centers, never as output.
        let names = ["bathroom": "bathroom", "bedroom": "bedroom", "kitchen": "kitchen",
                     "diningRoom": "dining room", "livingRoom": "living room"]
        var centers: [Section] = []
        for section in archive.sections {
            let c = section.center
            guard section.story == story, c.count == 3, c.allSatisfy({ abs($0) < 10_000 }) else { return }
            centers.append(Section(center: SIMD3(c[0], c[1], c[2]), label: names[section.label]))
        }
        guard let low = centers.map(\.center.y).min(), let high = centers.map(\.center.y).max(),
              high - low < 1, centers.contains(where: { $0.label != nil }) else { return }
        if let floor = plan.floorPolygons.first?.elevation {
            guard plan.floorPolygons.count <= 32 else { return }
            let path = CGMutablePath()
            for polygon in plan.floorPolygons {
                guard abs(polygon.elevation - floor) <= 0.45, (3...256).contains(polygon.outline.count),
                      let points = RoomGeometry.floorOutline(polygon.outline) else { return }
                let roomPath = CGMutablePath()
                roomPath.addLines(between: points)
                roomPath.closeSubpath()
                floors.append((polygon.outline, roomPath))
                path.addPath(roomPath)
            }
            footprint = path
            guard centers.allSatisfy({ path.contains(CGPoint(x: CGFloat($0.center.x), y: CGFloat($0.center.z))) })
            else { return }
        }
        let measuredWalls = plan.features.filter { $0.kind == .wall }
        let wallIDs = Dictionary(grouping: measuredWalls.compactMap(\.identifier), by: { $0 })
        let openings = Dictionary(grouping: plan.features.filter { $0.kind == .opening }, by: \.parentIdentifier)
        for feature in measuredWalls {
            let line = feature.outline
            guard (2...128).contains(line.count), walls.count + line.count - 1 <= 512,
                  line.allSatisfy({ abs($0.x) < 10_000 && abs($0.y) < 10_000 }) else { return }
            let clear = feature.identifier.flatMap { wallIDs[$0]?.count == 1 ? openings[$0] : nil } ?? []
            for (p, q) in zip(line, line.dropFirst()) {
                guard let wall = Wall(from: p, to: q, openings: clear) else { return }
                walls.append(wall)
            }
        }
        if !walls.isEmpty { sections = centers }
    }

    func label(frameID: Int, raw: URL, region: CGRect) -> String? {
        guard !sections.isEmpty, let frame = PhotoSpatialEvidence.frame(frameID: frameID, raw: raw) else { return nil }
        return label(frame: frame, region: region)
    }

    func label(frame: RoomPhotoCompiler.Frame, region: CGRect) -> String? {
        room(frame: frame, region: region, requireCameraRoom: true, locateFloor: false)?.label
    }

    func labelForFinding(frame: RoomPhotoCompiler.Frame, region: CGRect) -> String? {
        room(frame: frame, region: region, requireCameraRoom: false, locateFloor: false)?.label
    }

    func finding(frame: RoomPhotoCompiler.Frame, region: CGRect) -> Finding? {
        room(frame: frame, region: region, requireCameraRoom: false, locateFloor: true)
    }

    private func room(frame: RoomPhotoCompiler.Frame, region: CGRect, requireCameraRoom: Bool, locateFloor: Bool) -> Finding? {
        guard !sections.isEmpty, frame.confidence != nil, frame.record.peopleMaskFile != nil ||
                (frame.record.peopleMaskWidth == nil && frame.record.peopleMaskHeight == nil),
              [region.origin.x, region.origin.y, region.size.width, region.size.height].allSatisfy(\.isFinite),
              region.size.width > 0, region.size.height > 0,
              CGRect(x: 0, y: 0, width: 1, height: 1).contains(region) else { return nil }
        let eye = frame.camera.origin
        var target: Int?
        if requireCameraRoom {
            guard let home = nearest(to: eye), sections[home].label != nil else { return nil }
            target = home
        } else if let footprint {
            guard footprint.contains(CGPoint(x: CGFloat(eye.x), y: CGFloat(eye.z))),
                  sections.contains(where: { abs(eye.y - $0.center.y) <= 1.6 }) else { return nil }
        } else {
            guard nearest(to: eye) != nil else { return nil }
        }
        let w = frame.record.depthWidth, h = frame.record.depthHeight
        let left = Int(ceil(region.minX * CGFloat(w))), right = Int(floor(region.maxX * CGFloat(w)))
        let top = Int(ceil(region.minY * CGFloat(h))), bottom = Int(floor(region.maxY * CGFloat(h)))
        guard right - left >= 3, bottom - top >= 3 else { return nil }
        let rows = min(5, bottom - top), columns = min(5, right - left)
        var supporting = 0, quadrants: Set<Int> = []
        var samples: [CGPoint] = []
        for row in 0..<rows {
            let y = top + (2 * row + 1) * (bottom - top) / (2 * rows)
            for col in 0..<columns {
                let x = left + (2 * col + 1) * (right - left) / (2 * columns)
                let d = frame.measuredDepth(at: y * w + x)
                guard d > 0 else { continue }
                // LiDAR points on a room boundary can lie a few centimeters behind the fitted wall.
                // Test the camera-facing side of that measured surface, allowing a small fit tolerance.
                let point = frame.camera.unproject(u: (Float(x) + 0.5) / Float(w), v: (Float(y) + 0.5) / Float(h),
                                                   depth: d - min(0.15, d * 0.15))
                guard let index = nearest(to: point) else { continue }
                if let target, target != index { return nil }
                guard !walls.contains(where: { $0.blocks(eye, point) }) else { continue }
                target = index
                supporting += 1
                if locateFloor { samples.append(CGPoint(x: CGFloat(point.x), y: CGFloat(point.z))) }
                if 2 * row + 1 != rows && 2 * col + 1 != columns {
                    quadrants.insert((2 * row + 1 > rows ? 2 : 0) + (2 * col + 1 > columns ? 1 : 0))
                }
            }
        }
        // A single close surface or several missing samples cannot label a whole tile.
        guard quadrants.count == 4, supporting * 3 >= 2 * rows * columns,
              let target, let label = sections[target].label else { return nil }
        return Finding(label: label, floorOutline: locateFloor ? measuredFloor(section: target, samples: samples) : nil)
    }

    /// Room names may repeat and a single measured floor may span several RoomPlan sections.
    /// Tint only a floor uniquely containing this section and every supporting depth sample.
    private func measuredFloor(section: Int, samples: [CGPoint]) -> [CGPoint]? {
        let centers = sections.map { CGPoint(x: CGFloat($0.center.x), y: CGFloat($0.center.z)) }
        let matches = floors.indices.filter { floors[$0].path.contains(centers[section]) }
        guard matches.count == 1, let index = matches.first else { return nil }
        let floor = floors[index]
        guard centers.indices.allSatisfy({ $0 == section || !floor.path.contains(centers[$0]) }),
              samples.allSatisfy({ point in
                  floor.path.contains(point) && !floors.indices.contains { $0 != index && floors[$0].path.contains(point) }
              }) else { return nil }
        // An interior partition can divide the floor even when only one classified center was saved.
        for wall in walls {
            let normal = SIMD2(-wall.axis.y, wall.axis.x) * 0.12
            for t: Float in [0.25, 0.5, 0.75] {
                let mid = wall.a + wall.axis * (wall.length * t)
                let sides = [mid + normal, mid - normal]
                if sides.allSatisfy({ floor.path.contains(CGPoint(x: CGFloat($0.x), y: CGFloat($0.y))) }) { return nil }
            }
        }
        return floor.outline
    }

    private func nearest(to point: SIMD3<Float>) -> Int? {
        if let footprint, !footprint.contains(CGPoint(x: CGFloat(point.x), y: CGFloat(point.z))) { return nil }
        let p = SIMD2(point.x, point.z)
        var nearest: Int?, best = Float.infinity, next = Float.infinity
        for (index, section) in sections.enumerated() {
            let distance = simd_distance(p, SIMD2(section.center.x, section.center.z))
            guard distance <= 3.5, abs(point.y - section.center.y) <= 1.6,
                  !walls.contains(where: { $0.blocks(point, section.center) }) else { continue }
            if distance < best {
                next = best
                best = distance
                nearest = index
            } else {
                next = min(next, distance)
            }
        }
        return best <= 3 && next - best >= 0.5 ? nearest : nil
    }
}
