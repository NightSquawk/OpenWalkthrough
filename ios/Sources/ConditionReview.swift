import Foundation
import ImageIO
import simd
import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Suggestions are local appearance differences on surfaces supported by the saved floor plan and measured depth.
/// Only an inspector can assign a condition or put evidence into a report.
struct ConditionCandidate: Identifiable, Sendable {
    let frame: InspectionFrame
    let region: CGRect  // Native sensor pixels, normalized, origin at top left.
    let world: SIMD3<Float>
    let pin: InspectionPin
    let isFloor: Bool
    let score: Float
    let pattern: String
    let row: Int
    let column: Int
    var id: String { "v1-\(frame.id)-\(row)-\(column)" }
    var surface: String { isFloor ? "Floor" : pin.title }

    func detailImage() -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(frame.url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height) else { return nil }
        let image: CGImage
        if width * height <= 10_000_000,
           let original = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) {
            image = original
        } else if let thumbnail = frame.image(maxPixels: 3_072)?.cgImage {
            image = thumbnail
        } else {
            return nil
        }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let crop = CGRect(x: region.minX * bounds.width, y: region.minY * bounds.height,
                          width: region.width * bounds.width, height: region.height * bounds.height)
            .integral.intersection(bounds)
        guard let part = image.cropping(to: crop) else { return nil }
        return UIImage(cgImage: part, scale: 1, orientation: image.width > image.height ? .right : .up)
    }
}

struct ConditionReviewResult: Sendable {
    var selected = 0
    var readable = 0
    var eligible = 0
    var candidates: [ConditionCandidate] = []
}

private struct ConditionPlan {
    struct Wall {
        let pin: InspectionPin
        let feature: FloorPlan.Feature
    }
    let floor: RoomGeometry
    let walls: [Wall]
    let openings: [FloorPlan.Feature]
    let furnishings: [FloorPlan.Feature]

    init(_ plan: FloorPlan) {
        floor = plan.roomGeometry
        let pins = InspectionPin.choices(in: plan).dropFirst()
        let labeled = zip(plan.features, plan.referenceIDs).filter { $0.1 != nil }.map(\.0)
        walls = zip(labeled, pins).compactMap { feature, pin in
            feature.kind == .wall ? Wall(pin: pin, feature: feature) : nil
        }
        openings = plan.features.filter { [.window, .door, .opening].contains($0.kind) }
        furnishings = plan.features.filter { $0.kind == .object && $0.outline.count > 2 }
    }

    func surface(_ samples: [SIMD3<Float>]) -> (pin: InspectionPin, floor: Bool)? {
        let center = samples[0]
        let normal = simd_normalize(simd_cross(samples[2] - samples[1], samples[4] - samples[3]))
        guard normal.y.isFinite else { return nil }
        let floorPoints = samples.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.z)) }
        if abs(normal.y) > 0.92, let y = floor.floorY,
           samples.allSatisfy({ abs(Double($0.y) - y) < 0.07 }),
           floorPoints.allSatisfy({ contains($0, floor.footprint) }) {
            return (.room, true)
        }
        guard abs(normal.y) < 0.28 else { return nil }
        func near(_ f: FloorPlan.Feature, _ p: CGPoint, _ tolerance: CGFloat) -> Bool {
            zip(f.outline, f.outline.dropFirst()).contains { RoomGeometry.distance(p, from: $0, to: $1) < tolerance }
        }
        func inHeight(_ f: FloorPlan.Feature, _ y: Float, margin: Double) -> Bool {
            let h = Double(y)
            return (f.bottomY.map { h >= $0 - margin } ?? true) && (f.topY.map { h <= $0 + margin } ?? true)
        }
        guard !openings.contains(where: { opening in
            zip(samples, floorPoints).contains { inHeight(opening, $0.0.y, margin: 0.07) && near(opening, $0.1, 0.15) }
        }) else { return nil }
        guard !furnishings.contains(where: { item in
            inHeight(item, center.y, margin: 0.05) && contains(floorPoints[0], item.outline)
        }) else { return nil }
        guard let wall = walls.first(where: { wall in
            zip(samples, floorPoints).allSatisfy { inHeight(wall.feature, $0.0.y, margin: 0.02) && near(wall.feature, $0.1, 0.09) }
        }) else { return nil }
        return (wall.pin, false)
    }

    private func contains(_ point: CGPoint, _ polygon: [CGPoint]) -> Bool {
        guard var previous = polygon.last else { return false }
        var inside = false
        for next in polygon {
            if (next.y > point.y) != (previous.y > point.y),
               point.x < (previous.x - next.x) * (point.y - next.y) / (previous.y - next.y) + next.x { inside.toggle() }
            previous = next
        }
        return inside
    }
}

enum ConditionPhotoReview {
    private static let maxFrames = 96
    private static let maxCandidates = 16

    /// Recheck a saved floor/wall suggestion after the camera that measured it has been registered.
    static func surfacePin(frame: RoomPhotoCompiler.Frame, region: CGRect, plan: FloorPlan) -> InspectionPin? {
        guard region.width > 0, region.height > 0,
              CGRect(x: 0, y: 0, width: 1, height: 1).contains(region) else { return nil }
        let w = frame.record.depthWidth, h = frame.record.depthHeight
        let left = Int(ceil(region.minX * CGFloat(w) - 0.5)), right = Int(floor(region.maxX * CGFloat(w) - 0.5))
        let top = Int(ceil(region.minY * CGFloat(h) - 0.5)), bottom = Int(floor(region.maxY * CGFloat(h) - 0.5))
        guard left >= 0, right < w, top >= 0, bottom < h, right - left >= 2, bottom - top >= 2 else { return nil }
        let x = (left + right) / 2, y = (top + bottom) / 2
        let pixels = [(x, y), (left, y), (right, y), (x, top), (x, bottom),
                      (left, top), (left, bottom), (right, top), (right, bottom)]
        let points = pixels.compactMap { column, row -> SIMD3<Float>? in
            let d = frame.measuredDepth(at: row * w + column)
            guard (0.35...3.8).contains(d) else { return nil }
            return frame.camera.unproject(u: (Float(column) + 0.5) / Float(w), v: (Float(row) + 0.5) / Float(h), depth: d)
        }
        guard points.count == pixels.count else { return nil }
        return ConditionPlan(plan).surface(points)?.pin
    }

    static func analyze(raw: URL, plan: FloorPlan?) throws -> ConditionReviewResult {
        guard let plan else { return ConditionReviewResult() }
        return try analyze(raw: raw, plan: plan, poses: SavedRegistrationPoses.load(raw: raw))
    }

    static func analyze(raw: URL, plan: FloorPlan, poses: SavedRegistrationPoses) throws -> ConditionReviewResult {
        let geometry = ConditionPlan(plan)
        let files = try FileManager.default.contentsOfDirectory(at: raw, includingPropertiesForKeys: nil,
                                                                options: [.skipsHiddenFiles]).filter {
            $0.pathExtension == "json" && Int($0.deletingPathExtension().lastPathComponent).map { $0 >= 0 && poses.mayAdmit(id: $0) } == true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var result = ConditionReviewResult()
        var regionCandidates: [ConditionCandidate] = []
        let count = min(files.count, maxFrames)
        result.selected = count
        for index in 0..<count {
            try Task.checkCancellation()
            let file = files[index * (files.count - 1) / max(1, count - 1)]
            try autoreleasepool {
                guard let photo = ConditionFrame(file, poses: poses) else { return }
                result.readable += 1
                let regions = try photo.regions(on: geometry, eligible: &result.eligible)
                regionCandidates.append(contentsOf: regions.sorted { $0.score > $1.score }.prefix(2))
            }
        }
        let ordered = regionCandidates.sorted { $0.score == $1.score ? $0.id < $1.id : $0.score > $1.score }
        for candidate in ordered {
            if result.candidates.contains(where: { $0.pin == candidate.pin && simd_distance($0.world, candidate.world) < 0.45 }) { continue }
            result.candidates.append(candidate)
            if result.candidates.count == maxCandidates { break }
        }
        return result
    }
}

private struct ConditionFrame {
    let record: RGBDKeyframe
    let frame: InspectionFrame
    let color: [UInt8]
    let width: Int
    let height: Int
    let depth: Data
    let confidence: Data?
    let mask: Data?
    let transform: simd_float4x4

    init?(_ url: URL, poses: SavedRegistrationPoses) {
        func regular(_ url: URL, maxBytes: Int) -> Bool {
            guard let meta = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  let size = meta.fileSize, size > 0 && size <= maxBytes else { return false }
            return meta.isRegularFile == true && meta.isSymbolicLink != true
        }
        guard regular(url, maxBytes: 32_768), let json = try? Data(contentsOf: url),
              let original = try? JSONDecoder().decode(RGBDKeyframe.self, from: json),
              original.id == Int(url.deletingPathExtension().lastPathComponent),
              let k = poses.admittedRecord(original),
              (32...8192).contains(k.imageWidth), (32...8192).contains(k.imageHeight),
              (16...1024).contains(k.depthWidth), (16...1024).contains(k.depthHeight),
              k.fx.isFinite, k.fy.isFinite, k.fx > 0, k.fy > 0,
              (0..<Float(k.imageWidth)).contains(k.cx), (0..<Float(k.imageHeight)).contains(k.cy),
              k.cameraToWorld.count == 16, k.cameraToWorld.allSatisfy(\.isFinite) else { return nil }
        func sidecar(_ name: String, limit: Int) -> URL? {
            guard !name.contains("/"), !name.contains("\\"), !name.isEmpty, name != ".", name != ".." else { return nil }
            let file = url.deletingLastPathComponent().appendingPathComponent(name)
            return regular(file, maxBytes: limit) ? file : nil
        }
        func load(_ name: String, count: Int) -> Data? {
            guard let file = sidecar(name, limit: count), let data = try? Data(contentsOf: file), data.count == count else { return nil }
            return data
        }
        let n = k.depthWidth * k.depthHeight
        guard let depth = load(k.depthFile, count: 2 * n),
              let photo = sidecar(k.imageFile, limit: 24 * 1024 * 1024),
              let source = CGImageSourceCreateWithURL(photo as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              props[kCGImagePropertyPixelWidth] as? Int == k.imageWidth, props[kCGImagePropertyPixelHeight] as? Int == k.imageHeight,
              (props[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: false, kCGImageSourceThumbnailMaxPixelSize: 384] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        if let file = k.confidenceFile {
            guard let data = load(file, count: n) else { return nil }
            confidence = data
        } else { confidence = nil }
        if let file = k.peopleMaskFile {
            guard let w = k.peopleMaskWidth, let h = k.peopleMaskHeight,
                  (1...1024).contains(w), (1...1024).contains(h), let bytes = load(file, count: w * h) else { return nil }
            mask = bytes
        } else { mask = nil }
        width = image.width
        height = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                     bytesPerRow: image.width * 4, space: space,
                                     bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue),
              let ptr = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        color = Array(UnsafeBufferPointer(start: ptr, count: image.width * image.height * 4))
        frame = InspectionFrame(id: k.id, url: photo)
        record = k
        self.depth = depth
        let t = k.cameraToWorld
        func axis(_ i: Int) -> SIMD4<Float> { .init(t[i], t[i+1], t[i+2], t[i+3]) }
        transform = simd_float4x4(columns: (axis(0), axis(4), axis(8), axis(12)))
    }

    private func personInPatch(_ x: Int, _ y: Int, radius: Int) -> Bool {
        guard let mask, let w = record.peopleMaskWidth, let h = record.peopleMaskHeight else { return false }
        let left = (x - radius) * w / width
        let right = min(w - 1, (x + radius + 1) * w / width)
        let top = (y - radius) * h / height
        let bottom = min(h - 1, (y + radius + 1) * h / height)
        for row in top...bottom {
            if mask[(row * w + left)...(row * w + right)].contains(where: { $0 != 0 }) { return true }
        }
        return false
    }

    private func world(_ x: Int, _ y: Int) -> SIMD3<Float>? {
        let k = record
        let u = (Float(x) + 0.5) / Float(width)
        let v = (Float(y) + 0.5) / Float(height)
        let column = min(k.depthWidth - 1, Int(u * Float(k.depthWidth)))
        let row = min(k.depthHeight - 1, Int(v * Float(k.depthHeight)))
        let i = row * k.depthWidth + column
        if let confidence, !(1...2).contains(confidence[i]) { return nil }
        if let mask, let w = k.peopleMaskWidth, let h = k.peopleMaskHeight {
            let index = min(h - 1, Int(v * Float(h))) * w + min(w - 1, Int(u * Float(w)))
            if mask[index] != 0 { return nil }
        }
        let d = Float(Int(depth[2 * i]) + 256 * Int(depth[2 * i + 1])) * 0.001
        guard (0.35...3.8).contains(d) else { return nil }
        let px = (u * Float(k.imageWidth) - 0.5 - k.cx) * d / k.fx
        let py = (k.cy - v * Float(k.imageHeight) + 0.5) * d / k.fy
        let point = transform * SIMD4(px, py, -d, 1)
        return SIMD3(point.x, point.y, point.z)
    }

    private func rgb(_ x: Int, _ y: Int) -> SIMD3<Float> {
        let i = 4 * (y * width + x)
        return SIMD3(Float(color[i]), Float(color[i + 1]), Float(color[i + 2]))
    }

    /// Compare the central patch with its surrounding ring. Strong repeated texture across the ring,
    /// gradients, and highlights should not receive the same score as an isolated irregular patch.
    private func contrast(_ x: Int, _ y: Int, radius: Int) -> (score: Float, pattern: String)? {
        var inner = SIMD3<Float>.zero, outer = SIMD3<Float>.zero
        var innerEdge: Float = 0, outerEdge: Float = 0, inside = 0, outside = 0, outerLuma2: Float = 0
        let luminance = SIMD3<Float>(0.299, 0.587, 0.114)
        for dy in stride(from: -radius, through: radius, by: 2) {
            for dx in stride(from: -radius, through: radius, by: 2) {
                let value = rgb(x + dx, y + dy)
                let lum = simd_dot(value, luminance)
                let horizontal = rgb(x + dx + 1, y + dy) - value
                let vertical = rgb(x + dx, y + dy + 1) - value
                let edge = abs(simd_dot(horizontal, luminance)) + abs(simd_dot(vertical, luminance))
                let distance = max(abs(dx), abs(dy))
                if distance <= radius / 2 {
                    inner += value
                    innerEdge += edge
                    inside += 1
                } else if distance >= (radius * 3) / 4 {
                    outer += value
                    outerEdge += edge
                    outerLuma2 += lum * lum
                    outside += 1
                }
            }
        }
        guard inside > 0, outside > 0 else { return nil }
        inner /= Float(inside)
        outer /= Float(outside)
        innerEdge /= Float(inside)
        outerEdge /= Float(outside)
        let surrounding = simd_dot(outer, luminance), center = simd_dot(inner, luminance)
        guard (28...237).contains(surrounding), (16...245).contains(center) else { return nil }
        let variation = sqrt(max(0, outerLuma2 / Float(outside) - surrounding * surrounding))
        let colorChange = simd_length(inner - outer) / sqrt(3) - 1.25 * variation
        let textureChange = innerEdge - 1.65 * outerEdge
        guard colorChange > 17 || textureChange > 12 else { return nil }
        return (max(colorChange / 17, textureChange / 12), textureChange / 12 > colorChange / 17 ? "Texture change" : "Color change")
    }

    func regions(on plan: ConditionPlan, eligible: inout Int) throws -> [ConditionCandidate] {
        var result: [ConditionCandidate] = []
        let radius = max(6, min(width, height) / 16)
        let offsets = [(0, 0), (-1, 0), (1, 0), (0, -1), (0, 1), (-1, -1), (-1, 1), (1, -1), (1, 1)]
        for y in stride(from: radius + 2, to: height - radius - 2, by: radius) {
            try Task.checkCancellation()
            for x in stride(from: radius + 2, to: width - radius - 2, by: radius) {
                let points = offsets.compactMap {
                    world(x + $0.0 * radius, y + $0.1 * radius)
                }
                guard points.count == 9, let surface = plan.surface(points) else { continue }
                eligible += 1
                guard let match = contrast(x, y, radius: radius), !personInPatch(x, y, radius: radius) else { continue }
                let region = CGRect(x: Double(x - radius) / Double(width), y: Double(y - radius) / Double(height),
                                    width: Double(2 * radius + 1) / Double(width), height: Double(2 * radius + 1) / Double(height))
                result.append(.init(frame: frame, region: region, world: points[0], pin: surface.pin, isFloor: surface.floor,
                                    score: match.score, pattern: match.pattern, row: y, column: x))
            }
        }
        return result
    }
}

struct ConditionReviewView: View {
    let scan: SavedScan
    let visitID: UUID?
    @State private var revision = 0
    @State private var registration: RegistrationLocation.Snapshot?
    @State private var result: ConditionReviewResult?
    @State private var reviewed: Set<String> = []
    @State private var error: String?

    private var candidates: [ConditionCandidate] {
        result?.candidates.filter { !reviewed.contains(InspectionStore.reviewKey($0.id, visitID: visitID)) } ?? []
    }

    var body: some View {
        List {
            if let result, let registration {
                Section {
                    if result.readable == 0 || result.eligible == 0 {
                        Text("No comparable floor or wall patches were available. You can add photos and notes manually.")
                    } else if candidates.isEmpty {
                        Text(result.candidates.isEmpty ? "No patches met the review threshold." : "All suggested areas have been reviewed.")
                    }
                    Text("Checked \(result.readable) of \(result.selected) sampled photos. Shadows, materials and fixtures can also create visible changes. Review unflagged areas during your inspection.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if !candidates.isEmpty {
                    Section("Suggested areas") {
                        ForEach(candidates) { candidate in
                            NavigationLink {
                                ConditionEvidenceView(scan: scan, visitID: visitID, candidate: candidate, registration: registration) { key in reviewed.insert(key) }
                            } label: {
                                VStack(alignment: .leading) {
                                    Text("\(candidate.surface) · \(candidate.pattern)")
                                    Text(candidate.frame.title).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            } else if let error {
                Text(error)
            } else {
                ProgressView("Checking recorded photos…")
            }
        }
        .navigationTitle("Condition review").navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: RegistrationLocation.didPublish).receive(on: RunLoop.main)) { notification in
            if notification.object as? URL == scan.directory.standardizedFileURL { revision += 1 }
        }
        .task(id: "\(scan.id)-\(revision)") {
            result = nil
            registration = nil
            error = nil
            do {
                reviewed = try InspectionStore().load(scan.id).reviewedPhotoRegions ?? []
                let source = scan
                let job = Task.detached(priority: .utility) {
                    let registration = try RegistrationLocation.Snapshot(in: source.directory)
                    let review = try ConditionPhotoReview.analyze(raw: source.rawURL, plan: SavedAlignmentPlan.effectivePlan(for: source))
                    return (review, registration)
                }
                let value = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                try Task.checkCancellation()
                try value.1.requireCurrent()
                (result, registration) = value
            } catch is CancellationError {} catch {
                self.error = "Couldn't review this recording. \(error.localizedDescription)"
            }
        }
    }
}

private struct ConditionEvidenceView: View {
    let scan: SavedScan
    let visitID: UUID?
    let candidate: ConditionCandidate
    let registration: RegistrationLocation.Snapshot
    let saved: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var detail: UIImage?
    @State private var context: UIImage?
    @State private var loaded = false
    @State private var selection: String?
    @State private var error: String?

    var body: some View {
        Form {
            Section(candidate.surface) {
                if let detail {
                    Image(uiImage: detail).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 230)
                        .accessibilityLabel("Close-up of the suggested area")
                } else if loaded { Text("Photo unavailable") } else { ProgressView() }
                if let context {
                    DisclosureGroup("See area in original photo") {
                        Image(uiImage: context).resizable().scaledToFit().frame(maxWidth: .infinity)
                            .accessibilityLabel("Recorded photo with a box around the reviewed patch")
                    }
                }
            }
            Section {
                Picker("Observed condition", selection: $selection) {
                    Text("Choose a condition").tag(nil as String?)
                    Text(candidate.isFloor ? "Dirty floor" : "Dirty wall").tag(Optional(candidate.isFloor ? "Dirty floor" : "Dirty wall"))
                    if !candidate.isFloor { Text("Peeling paint").tag(Optional("Peeling paint")) }
                    Text("Other surface blemish").tag(Optional("Other surface blemish"))
                }
                Button("Confirm and save inspection note", action: { decide(selection) })
                    .disabled(selection == nil || detail == nil)
                Button("Dismiss suggestion", action: { decide(nil) })
            } footer: {
                Text("Only confirm a condition you can identify. The inspection note includes the source photo number and a close-up.")
            }
        }
        .navigationTitle(candidate.frame.title).navigationBarTitleDisplayMode(.inline)
        .task(id: candidate.id) {
            let detail = candidate.detailImage()
            if let img = candidate.frame.image(maxPixels: 960)?.cgImage {
                let source = UIImage(cgImage: img)
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                let marked = UIGraphicsImageRenderer(size: source.size, format: format).image { context in
                    source.draw(at: .zero)
                    let rect = CGRect(x: candidate.region.minX * source.size.width, y: candidate.region.minY * source.size.height,
                                      width: candidate.region.width * source.size.width, height: candidate.region.height * source.size.height)
                    context.cgContext.setStrokeColor(UIColor.systemYellow.cgColor)
                    context.cgContext.stroke(rect, width: 4)
                }
                if let pixels = marked.cgImage { context = UIImage(cgImage: pixels, scale: 1, orientation: img.width > img.height ? .right : .up) }
            }
            self.detail = detail
            loaded = true
        }
        .alert("Couldn't save review", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private func decide(_ condition: String?) {
        do {
            var note: InspectionNote?
            if let condition {
                guard let detail else { throw InspectionFailure.photo }
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                let upright = UIGraphicsImageRenderer(size: detail.size, format: format).image { _ in detail.draw(at: .zero) }
                let photo = try InspectionPhoto.make(upright, source: "\(candidate.frame.title) · detail", capturedAt: scan.date)
                note = InspectionNote(visitID: visitID, pin: candidate.pin,
                                      text: "Inspector confirmed: \(condition). \(candidate.frame.title), \(candidate.surface).",
                                      photo: photo, baseline: nil)
            }
            try registration.requireCurrent()
            try InspectionStore().reviewPhotoRegion(candidate.id, visitID: visitID, scan: InspectionScan(scan), note: note)
            saved(InspectionStore.reviewKey(candidate.id, visitID: visitID))
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
