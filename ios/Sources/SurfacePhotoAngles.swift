import Foundation
import simd

/// A measured match to a point in the saved mesh's ARKit world coordinates.
struct SurfacePhotoAngle: Sendable {
    let file: URL
    let nativePoint: CGPoint   // Normalized sensor coordinates, top left before image orientation.
    fileprivate let eye: SIMD3<Float>
    fileprivate let bearing: SIMD3<Float>
    fileprivate let score: Float
}

enum SurfacePhotoAngles {
    static let limit = 4

    static func find(in raw: URL, world: SIMD3<Float>) throws -> [SurfacePhotoAngle] {
        try Task.checkCancellation()
        guard let files = FileManager.default.enumerator(at: raw, includingPropertiesForKeys: [],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants, .skipsPackageDescendants]) else { return [] }
        let poses = try SavedRegistrationPoses.load(raw: raw)

        // Keep the best observation per ten-degree direction bin, even during a long stationary capture.
        // This caps storage at 36 × 18 small records without dropping the end of long recordings.
        var bins: [Int: SurfacePhotoAngle] = [:]
        for case let file as URL in files {
            try Task.checkCancellation()
            guard file.pathExtension == "json", let id = Int(file.deletingPathExtension().lastPathComponent), id >= 0,
                  poses.mayAdmit(id: id) else { continue }
            autoreleasepool {
                guard let original = try? RecordedPhotoCatalog.metadata(file), original.id == id,
                      let frame = poses.admittedRecord(original),
                      let match = match(world, frame: frame, file: file) else { return }
                let ray = match.bearing
                let column = min(35, Int((atan2(ray.x, ray.z) + .pi) * (18 / .pi)))
                let row = min(17, Int((asin(min(1, max(-1, ray.y))) + .pi / 2) * (18 / .pi)))
                let bin = row * 36 + column
                if let old = bins[bin], !better(match, than: old) { return }
                // Probe the original's header only when this frame would enter the shortlist.
                guard let source = try? RecordedPhotoSource(frame: frame, file: file),
                      source.width == frame.imageWidth, source.height == frame.imageHeight else { return }
                bins[bin] = match
            }
        }

        let ordered = bins.values.sorted { better($0, than: $1) }
        var result: [SurfacePhotoAngle] = []
        for _ in 0..<limit {
            try Task.checkCancellation()
            var winner: SurfacePhotoAngle?
            var bestScore = -Float.infinity
            for candidate in ordered {
                // A rotation in place cannot reveal another side of the spot. Favor new sight lines
                // while retaining a well-centered, accurately depth-matched first photo.
                let nearestCosine = result.map { simd_dot(candidate.bearing, $0.bearing) }.max() ?? 1
                if !result.isEmpty && (nearestCosine > 0.99027 || result.contains {
                    simd_distance_squared(candidate.eye, $0.eye) < 0.10 * 0.10
                }) { continue }
                let score = candidate.score + min(0.6, (1 - nearestCosine) * 2)
                if score > bestScore { winner = candidate; bestScore = score }
            }
            guard let winner else { break }
            result.append(winner)
        }
        return result
    }

    private static func better(_ a: SurfacePhotoAngle, than b: SurfacePhotoAngle) -> Bool {
        a.score == b.score ? a.file.lastPathComponent < b.file.lastPathComponent : a.score > b.score
    }

    private static func match(_ world: SIMD3<Float>, frame f: RGBDKeyframe, file: URL) -> SurfacePhotoAngle? {
        let m = f.cameraToWorld
        guard m.count == 16, m.allSatisfy(\.isFinite), f.timestamp.isFinite,
              abs(m[3]) < 0.001, abs(m[7]) < 0.001, abs(m[11]) < 0.001, abs(m[15] - 1) < 0.001,
              (1...8192).contains(f.imageWidth), (1...8192).contains(f.imageHeight),
              (1...1024).contains(f.depthWidth), (1...1024).contains(f.depthHeight),
              f.fx.isFinite, f.fy.isFinite, f.fx >= 1, f.fy >= 1,
              (0...Float(f.imageWidth)).contains(f.cx), (0...Float(f.imageHeight)).contains(f.cy) else { return nil }
        let x = SIMD3(m[0], m[1], m[2]), y = SIMD3(m[4], m[5], m[6]), z = SIMD3(m[8], m[9], m[10])
        guard abs(simd_length_squared(x) - 1) < 0.005, abs(simd_length_squared(y) - 1) < 0.005,
              abs(simd_length_squared(z) - 1) < 0.005, abs(simd_dot(x, y)) < 0.005,
              abs(simd_dot(y, z)) < 0.005, abs(simd_dot(z, x)) < 0.005,
              simd_dot(simd_cross(x, y), z) > 0.995 else { return nil }
        let eye = SIMD3(m[12], m[13], m[14])
        let delta = world - eye
        let depth = -simd_dot(delta, z)
        guard (0.1...8).contains(depth) else { return nil }
        let u = (f.fx * simd_dot(delta, x) / depth + f.cx + 0.5) / Float(f.imageWidth)
        let v = (f.cy - f.fy * simd_dot(delta, y) / depth + 0.5) / Float(f.imageHeight)
        guard (0..<1).contains(u), (0..<1).contains(v) else { return nil }
        func index(_ width: Int, _ height: Int) -> Int { Int(v * Float(height)) * width + Int(u * Float(width)) }

        let raw = file.deletingLastPathComponent()
        let count = f.depthWidth * f.depthHeight, pixel = index(f.depthWidth, f.depthHeight)
        guard let mm = sample(f.depthFile, in: raw, count: count, index: pixel, bytes: 2), mm > 0 else { return nil }
        let error = abs(Float(mm) * 0.001 - depth), tolerance = max(0.05, depth * 0.025)
        guard error <= tolerance else { return nil }
        var confidence: Float = 0
        if let name = f.confidenceFile {
            guard let level = sample(name, in: raw, count: count, index: pixel), (1...2).contains(level) else { return nil }
            confidence = Float(level) / 2
        }
        if let name = f.peopleMaskFile {
            guard let w = f.peopleMaskWidth, let h = f.peopleMaskHeight, (1...2048).contains(w), (1...2048).contains(h),
                  sample(name, in: raw, count: w * h, index: index(w, h)) == 0 else { return nil }
        } else if f.peopleMaskWidth != nil || f.peopleMaskHeight != nil { return nil }

        let center = 1 - 2 * max(abs(u - 0.5), abs(v - 0.5))
        let pixelsPerMeter = min(f.fx, f.fy) / depth
        let score = 0.35 * (1 - error / tolerance) + 0.25 * confidence + 0.20 * center + 0.20 * min(1, pixelsPerMeter / 1000)
        return SurfacePhotoAngle(file: file, nativePoint: CGPoint(x: CGFloat(u), y: CGFloat(v)), eye: eye,
                                 bearing: simd_normalize(-delta), score: score)
    }

    // The map dimensions are validated above. Read just one UInt8 or one little-endian UInt16.
    private static func sample(_ name: String, in raw: URL, count: Int, index: Int, bytes: Int = 1) -> Int? {
        guard let file = RecordedPhotoSource.sidecar(name, in: raw),
              let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, info.fileSize == count * bytes,
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(index * bytes))
            guard let data = try handle.read(upToCount: bytes), data.count == bytes else { return nil }
            return bytes == 1 ? Int(data[0]) : Int(data[0]) | (Int(data[1]) << 8)
        } catch { return nil }
    }
}
