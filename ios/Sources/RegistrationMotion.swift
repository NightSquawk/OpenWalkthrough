import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import simd

/// Estimates motion between native camera coordinate systems from the images and depth alone.
/// The recorded poses participate only in the independent residual reported to the caller.
nonisolated enum RegistrationMotion {
    struct Estimate: Sendable {
        let currentToPrevious: simd_float4x4
        let inlierCount: Int
        let matchedCount: Int
        let medianResidual: Float
        let savedMedianResidual: Float
    }

    struct Prepared: Sendable {
        fileprivate let features: [Feature]
        fileprivate let descriptors: [Float]
        fileprivate let cameraToWorld: simd_float4x4
    }

    fileprivate struct Feature: Sendable {
        let point: SIMD3<Float>
        let uv: SIMD2<Float>
    }

    static func estimate(previous: RGBDKeyframe, current: RGBDKeyframe, raw: URL) throws -> Estimate? {
        try estimate(
            previous: RoomPhotoCompiler.Frame(record: previous, raw: raw, conservativeMask: true),
            current: RoomPhotoCompiler.Frame(record: current, raw: raw, conservativeMask: true), raw: raw)
    }

    static func estimate(previous: RoomPhotoCompiler.Frame, current: RoomPhotoCompiler.Frame, raw: URL) throws
        -> Estimate?
    {
        guard let a = try prepare(previous, raw: raw), let b = try prepare(current, raw: raw) else { return nil }
        return estimate(previous: a, current: b)
    }

    static func prepare(_ frame: RoomPhotoCompiler.Frame, raw: URL) throws -> Prepared? {
        let k = frame.record
        guard frame.confidence != nil, frame.peopleAtDepthResolution != nil,
            !k.imageFile.isEmpty, !k.imageFile.utf8.contains(0), !k.imageFile.contains("/"),
            !k.imageFile.contains("\\"),
            k.imageFile != ".", k.imageFile != ".."
        else { return nil }
        let data = try RoomPhotoCompiler.read(raw.appendingPathComponent(k.imageFile), limit: 16 * 1024 * 1024)
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
            props[kCGImagePropertyPixelWidth] as? Int == k.imageWidth,
            props[kCGImagePropertyPixelHeight] as? Int == k.imageHeight
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 1920,
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        let w = cg.width
        let h = cg.height
        guard min(w, h) >= 48, max(w, h) <= 1920,
            let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
            let buf = ctx.data?.assumingMemoryBound(to: UInt8.self)
        else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = UnsafeBufferPointer(start: buf, count: w * h).map(Float.init)
        let extracted = try RegistrationMotionFeatures.extract(pixels: pixels, width: w, height: h) { uv in
            measuredPoint(uv, frame: frame)
        }
        guard extracted.count >= 10 else { return nil }
        let c = frame.camera
        let pose = simd_float4x4(SIMD4(c.x, 0), SIMD4(c.y, 0), SIMD4(c.z, 0), SIMD4(c.origin, 1))
        return Prepared(
            features: extracted.map { Feature(point: $0.point, uv: $0.uv) },
            descriptors: extracted.flatMap(\.descriptor), cameraToWorld: pose)
    }

    private static func measuredPoint(_ uv: SIMD2<Float>, frame: RoomPhotoCompiler.Frame) -> SIMD3<Float>? {
        let k = frame.record
        let w = k.depthWidth
        let x = Int(uv.x * Float(w))
        let y = Int(uv.y * Float(k.depthHeight))
        guard x > 0, x < w - 1, y > 0, y < k.depthHeight - 1,
            let confidence = frame.confidence, let mask = frame.peopleAtDepthResolution
        else { return nil }
        let i = y * w + x
        let z = frame.measuredDepth(at: i)
        guard (0.25...5).contains(z) else { return nil }
        for dy in -1...1 {
            for dx in -1...1 {
                let n = i + dy * w + dx
                guard confidence[n] == 2, mask[n] == 0, abs(frame.measuredDepth(at: n) - z) <= 0.08 else { return nil }
            }
        }
        return SIMD3(
            (uv.x * Float(k.imageWidth) - 0.5 - k.cx) * z / k.fx,
            -(uv.y * Float(k.imageHeight) - 0.5 - k.cy) * z / k.fy, -z)
    }

    private struct Pair {
        let old: Feature
        let new: Feature
    }

    static func estimate(previous: Prepared, current: Prepared) -> Estimate? {
        let a = previous.features.count
        let b = current.features.count
        let dims = 128
        guard a >= 10, b >= 10, !Task.isCancelled else { return nil }
        var similarities = [Float](repeating: 0, count: a * b)
        // Unit-length descriptors: squared Euclidean distance is 2 * (1 - dot).
        var transposed = [Float](repeating: 0, count: b * dims)
        vDSP_mtrans(current.descriptors, 1, &transposed, 1, vDSP_Length(dims), vDSP_Length(b))
        vDSP_mmul(
            previous.descriptors, 1, transposed, 1, &similarities, 1, vDSP_Length(a), vDSP_Length(b), vDSP_Length(dims))
        struct Choice {
            var best: Float = -1, next: Float = -1, index = -1
            mutating func add(_ value: Float, _ i: Int) {
                if value > best {
                    next = best
                    best = value
                    index = i
                } else if value > next {
                    next = value
                }
            }
            var distinctive: Bool { index >= 0 && (1 - best) < 0.78 * (1 - next) && best > 0.64 }
        }
        var rows = [Choice](repeating: Choice(), count: a)
        var cols = [Choice](repeating: Choice(), count: b)
        for i in 0..<a {
            for j in 0..<b {
                let d = similarities[i * b + j]
                rows[i].add(d, j)
                cols[j].add(d, i)
            }
        }
        var pairs: [Pair] = []
        for (i, row) in rows.enumerated() where row.distinctive {
            let j = row.index
            if cols[j].distinctive, cols[j].index == i {
                pairs.append(Pair(old: previous.features[i], new: current.features[j]))
            }
        }
        let saved = previous.cameraToWorld.inverse * current.cameraToWorld
        return consensus(pairs, saved: saved)
    }

    private struct Rigid {
        var r: simd_float3x3
        var t: SIMD3<Float>
        func transform(_ p: SIMD3<Float>) -> SIMD3<Float> { r * p + t }
        var matrix: simd_float4x4 {
            simd_float4x4(SIMD4(r.columns.0, 0), SIMD4(r.columns.1, 0), SIMD4(r.columns.2, 0), SIMD4(t, 1))
        }
    }

    private static func basis(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) -> simd_float3x3? {
        let d = b - a
        guard simd_length_squared(d) > 0.008 else { return nil }
        let x = simd_normalize(d)
        let v = simd_cross(x, c - a)
        guard simd_length_squared(v) > 0.0025 else { return nil }
        let z = simd_normalize(v)
        return simd_float3x3(x, simd_cross(z, x), z)
    }

    private static func refine(_ p: [Pair], indices: [Int], initial: Rigid) -> Rigid {
        let inv = 1 / Float(indices.count)
        let now = indices.reduce(SIMD3<Float>.zero) { $0 + p[$1].new.point } * inv
        let prior = indices.reduce(SIMD3<Float>.zero) { $0 + p[$1].old.point } * inv
        var r = initial.r
        for _ in 0..<6 {
            var h = simd_float3x3()
            var g = SIMD3<Float>.zero
            for i in indices {
                let a = r * (p[i].new.point - now)
                let b = p[i].old.point - prior
                let err = b - a
                let w: Float = min(1, 0.025 / max(0.00001, simd_length(err)))
                let outer = simd_float3x3(a * a.x, a * a.y, a * a.z)
                h += (matrix_identity_float3x3 * simd_dot(a, a) - outer) * w
                g += simd_cross(a, err) * w
            }
            guard h.determinant > 1e-8 else { break }
            let step = h.inverse * g
            let angle = simd_length(step)
            guard angle.isFinite, angle >= 0.00001 else { break }
            r = simd_float3x3(simd_quatf(angle: angle, axis: step / angle)) * r
        }
        return Rigid(r: r, t: prior - r * now)
    }

    private static func fitConsensus(_ p: [Pair]) -> (fit: Rigid, inliers: [Int], median: Float)? {
        let count = p.count
        guard count >= 10 else { return nil }
        var seed: UInt64 = 0x2139_8906
        func pick() -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 32) % UInt64(count))
        }
        var best: Rigid?
        var bestInliers: [Int] = []
        var bestLoss = Float.infinity
        let threshold: Float = 0.065
        for iteration in 0..<900 {
            if iteration % 100 == 0 && Task.isCancelled { return nil }
            let i = pick()
            let j = pick()
            let k = pick()
            guard i != j, j != k, i != k,
                let a = basis(p[i].new.point, p[j].new.point, p[k].new.point),
                let b = basis(p[i].old.point, p[j].old.point, p[k].old.point)
            else { continue }
            let r = b * a.transpose
            let fit = Rigid(r: r, t: p[i].old.point - r * p[i].new.point)
            var ix: [Int] = []
            var loss: Float = 0
            for n in p.indices {
                let d2 = simd_distance_squared(fit.transform(p[n].new.point), p[n].old.point)
                if d2 <= threshold * threshold {
                    ix.append(n)
                    loss += d2
                }
            }
            if ix.count > bestInliers.count || (ix.count == bestInliers.count && loss < bestLoss) {
                best = fit
                bestInliers = ix
                bestLoss = loss
                if iteration >= 24 && ix.count * 10 > count * 9 { break }
            }
        }
        guard var fit = best, bestInliers.count >= max(10, (count + 2) / 3) else { return nil }
        for _ in 0..<2 {
            guard bestInliers.count >= 3 else { return nil }
            fit = refine(p, indices: bestInliers, initial: fit)
            bestInliers = p.indices.filter {
                simd_distance(fit.transform(p[$0].new.point), p[$0].old.point) <= threshold
            }
        }
        guard bestInliers.count >= max(10, (count + 2) / 3) else { return nil }
        // Reject concentrated matches and repeated features on a single narrow line or object edge.
        for previous in [false, true] {
            let points = bestInliers.map { previous ? p[$0].old.uv : p[$0].new.uv }
            let bins = Set(points.map { Int($0.x * 12) + 12 * Int($0.y * 12) })
            let minXY = points.reduce(SIMD2<Float>(repeating: 1), simd_min)
            let maxXY = points.reduce(SIMD2<Float>.zero, simd_max)
            guard bins.count >= 5, maxXY.x - minXY.x >= 0.12, maxXY.y - minXY.y >= 0.10 else { return nil }
            let mean = points.reduce(.zero, +) / Float(points.count)
            let cov =
                points.reduce(SIMD3<Float>.zero) { acc, q in
                    let d = q - mean
                    return acc + SIMD3(d.x * d.x, d.y * d.y, d.x * d.y)
                } / Float(points.count)
            guard cov.x * cov.y - cov.z * cov.z > 1.5e-6 else { return nil }
        }
        let residual = bestInliers.map { simd_distance(fit.transform(p[$0].new.point), p[$0].old.point) }.sorted()
        let medianResidual = residual[residual.count / 2]
        guard medianResidual <= 0.032 else { return nil }
        return (fit, bestInliers, medianResidual)
    }

    private static func consensus(_ p: [Pair], saved: simd_float4x4) -> Estimate? {
        guard let primary = fitConsensus(p) else { return nil }
        // If another substantial region moves independently we cannot identify which one is the room.
        let outside = p.filter { simd_distance(primary.fit.transform($0.new.point), $0.old.point) > 0.11 }
        let rivalMinimum = max(10, (2 * primary.inliers.count + 2) / 3)
        if outside.count >= rivalMinimum, let rival = fitConsensus(outside), rival.inliers.count >= rivalMinimum {
            let differences = primary.inliers.map {
                let point = p[$0].new.point
                return simd_distance(primary.fit.transform(point), rival.fit.transform(point))
            }.sorted()
            if differences[differences.count / 2] > 0.12 { return nil }
        }
        let recorded = primary.inliers.map { i -> Float in
            let q = saved * SIMD4(p[i].new.point, 1)
            return simd_distance(SIMD3(q.x, q.y, q.z), p[i].old.point)
        }.sorted()
        return Estimate(
            currentToPrevious: primary.fit.matrix, inlierCount: primary.inliers.count, matchedCount: p.count,
            medianResidual: primary.median, savedMedianResidual: recorded[recorded.count / 2])
    }
}
