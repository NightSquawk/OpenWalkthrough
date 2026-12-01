import CoreGraphics
import Foundation
import ImageIO
import simd

extension RegistrationRepair {
    struct ReturnPoint {
        let camera, normal: V3
        let observedUV, referenceUV: SIMD2<Float>
    }
    struct ReturnOverlap {
        var visible = 0, sectors = 0
        var points: [ReturnPoint] = []
        var supportsContainment: Bool { points.count >= 24 && points.count * 10 >= visible * 7 && sectors >= 4 }
        var hasDifferentPlanes: Bool {
            // The later location of a single repeated planar pattern is underdetermined.
            var groups: [(normal: V3, count: Int)] = []
            for point in points {
                if let i = groups.firstIndex(where: { abs(simd_dot($0.normal, point.normal)) > 0.94 }) {
                    groups[i].count += 1
                } else if groups.count < 12 {
                    groups.append((point.normal, 1))
                }
            }
            let supported = groups.filter { $0.count >= max(4, points.count / 20) }
            return supported.contains { group in supported.contains { abs(simd_dot($0.normal, group.normal)) < 0.76 } }
        }
    }
    static func returnOverlap(
        observed: RoomPhotoCompiler.Frame, reference: RoomPhotoCompiler.Frame,
        transform: simd_float4x4
    ) -> ReturnOverlap {
        var result = ReturnOverlap()
        var sectors = Set<Int>()
        guard let pose = matrix(observed.record.cameraToWorld), let other = matrix(reference.record.cameraToWorld)
        else { return result }
        let inverse = pose.inverse
        let k = reference.record
        for sample in samples(observed) {
            let p = inverse * SIMD4(sample.point, 1)
            let mapped = other * transform * p
            let uv = reference.camera.project(V3(mapped.x, mapped.y, mapped.z))
            guard uv.z > 0.1, (0..<1).contains(uv.x), (0..<1).contains(uv.y) else { continue }
            let i = Int(uv.y * Float(k.depthHeight)) * k.depthWidth + Int(uv.x * Float(k.depthWidth))
            guard reference.confidence?[i] == 2 else { continue }
            let z = reference.measuredDepth(at: i)
            guard z > 0 else { continue }
            result.visible += 1
            if abs(z - uv.z) < max(0.05, uv.z * 0.023) {
                let native = observed.camera.project(sample.point)
                result.points.append(
                    .init(
                        camera: V3(p.x, p.y, p.z), normal: sample.normal,
                        observedUV: .init(native.x, native.y), referenceUV: .init(uv.x, uv.y)))
                sectors.insert(Int(uv.x * 3) + 3 * Int(uv.y * 3))
            }
        }
        result.sectors = sectors.count
        return result
    }
    private struct Luminance {
        let w, h: Int
        let pixels: [UInt8]
        init?(frame: RoomPhotoCompiler.Frame, raw: URL) throws {
            let k = frame.record
            guard !k.imageFile.contains("/"), !k.imageFile.contains("\\"), !k.imageFile.isEmpty else { return nil }
            let file = try RoomPhotoCompiler.read(raw.appendingPathComponent(k.imageFile), limit: 16 * 1024 * 1024)
            guard let source = CGImageSourceCreateWithData(file as CFData, nil),
                let dimensions = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                dimensions[kCGImagePropertyPixelWidth] as? Int == k.imageWidth,
                dimensions[kCGImagePropertyPixelHeight] as? Int == k.imageHeight
            else { return nil }
            w = k.depthWidth
            h = k.depthHeight
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: false,
                kCGImageSourceThumbnailMaxPixelSize: max(w, h),
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                let ctx = CGContext(
                    data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
                let data = ctx.data?.assumingMemoryBound(to: UInt8.self)
            else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            pixels = Array(UnsafeBufferPointer(start: data, count: w * h))
        }
        func sample(_ uv: SIMD2<Float>) -> SIMD2<Float>? {
            let x = uv.x * Float(w) - 0.5
            let y = uv.y * Float(h) - 0.5
            guard x >= 3, y >= 3, x < Float(w - 4), y < Float(h - 4) else { return nil }
            let col = Int(x)
            let row = Int(y)
            let dx = x - Float(col)
            let dy = y - Float(row)
            func intensity(_ ox: Int, _ oy: Int) -> Float {
                let i = (row + oy) * w + col + ox
                return (1 - dy) * (Float(pixels[i]) * (1 - dx) + Float(pixels[i + 1]) * dx) + dy
                    * (Float(pixels[i + w]) * (1 - dx) + Float(pixels[i + w + 1]) * dx)
            }
            let center = intensity(0, 0)
            let surround = (intensity(-3, 0) + intensity(3, 0) + intensity(0, -3) + intensity(0, 3)) * 0.25
            return .init(center, center - surround)
        }
    }
    private static func appearanceAgrees(_ overlap: ReturnOverlap, observed: Luminance, reference: Luminance) -> Bool {
        var observedSum = SIMD2<Float>.zero
        var referenceSum = SIMD2<Float>.zero
        var observedSquares = SIMD2<Float>.zero
        var referenceSquares = SIMD2<Float>.zero
        var products = SIMD2<Float>.zero
        var count: Float = 0
        for point in overlap.points {
            guard let x = observed.sample(point.observedUV), let y = reference.sample(point.referenceUV) else {
                continue
            }
            observedSum += x
            referenceSum += y
            observedSquares += x * x
            referenceSquares += y * y
            products += x * y
            count += 1
        }
        guard count >= 20 else { return false }
        let varianceX = observedSquares - observedSum * observedSum / count
        let varianceY = referenceSquares - referenceSum * referenceSum / count
        // Demand texture as well as brightness. A blank, similarly lit wall cannot verify a place.
        guard min(varianceX.y, varianceY.y) / count > 4 else { return false }
        let covariance = products - observedSum * referenceSum / count
        let variance = simd_max(varianceX * varianceY, SIMD2<Float>(repeating: 0.001))
        let correlation = covariance / SIMD2<Float>(sqrt(variance.x), sqrt(variance.y))
        return correlation.x >= 0.68 && correlation.y >= 0.36
    }
    private static func witness(_ a: Record, _ b: Record, fit: simd_float4x4, raw: URL) throws -> (ReturnOverlap, Bool)?
    {
        try Task.checkCancellation()
        return autoreleasepool {
            guard let old = try? RoomPhotoCompiler.Frame(record: a.frame, raw: raw, conservativeMask: true),
                let new = try? RoomPhotoCompiler.Frame(record: b.frame, raw: raw, conservativeMask: true)
            else { return nil }
            let forward = returnOverlap(observed: new, reference: old, transform: fit)
            let reverse = returnOverlap(observed: old, reference: new, transform: fit.inverse)
            guard forward.supportsContainment, reverse.supportsContainment,
                let ia = try? Luminance(frame: old, raw: raw), let ib = try? Luminance(frame: new, raw: raw),
                appearanceAgrees(forward, observed: ib, reference: ia),
                appearanceAgrees(reverse, observed: ia, reference: ib)
            else { return nil }
            return (forward, forward.hasDifferentPlanes || reverse.hasDifferentPlanes)
        }
    }
    /// Corroborate a large return discrepancy in an epoch whose adjacent poses remain continuous.
    /// A local hold needs distinct earlier and later frames, a coherent transform on held-out points,
    /// bidirectional depth and texture, and a nonplanar observation somewhere in the group.
    static func corroboratedInterval(
        _ revisit: CheckedReturn, range: Range<Int>, records: [Record],
        cache: inout MatchCache, remaining: inout Int
    ) throws -> [Int] {
        let original = records[revisit.start]
        let returned = records[revisit.end]
        guard revisit.evidence.inlierCount >= 15, remaining > 0,
            let (_, nonplanar) = try witness(original, returned, fit: revisit.currentToPrevious, raw: cache.raw)
        else { return [] }
        let centralCorrection = original.pose * revisit.currentToPrevious * returned.pose.inverse
        var sawDifferentPlanes = nonplanar
        var earlierIndices = Set([revisit.start])
        var laterIndices = Set([revisit.end])
        for laterOffset in [-2, -1, 1, 2] {
            let laterIndex = revisit.end + laterOffset
            guard range.contains(laterIndex),
                abs(records[laterIndex].frame.timestamp - returned.frame.timestamp) <= 1.25
            else { continue }
            var attempted = Set<Int>()
            for earlierOffset in [laterOffset, -laterOffset, 1, 2, -1, -2]
            where attempted.insert(earlierOffset).inserted {
                let earlierIndex = revisit.start + earlierOffset
                guard range.contains(earlierIndex),
                    abs(records[earlierIndex].frame.timestamp - original.frame.timestamp) <= 1.25
                else { continue }
                if remaining == 0 { break }
                remaining -= 1
                let earlier = records[earlierIndex]
                let later = records[laterIndex]
                guard let match = try cache.match(earlier, later), match.inlierCount >= 15,
                    match.savedMedianResidual >= 0.30,
                    let (overlap, differentPlanes) = try witness(
                        earlier, later, fit: match.currentToPrevious, raw: cache.raw)
                else { continue }
                let neighborCorrection = earlier.pose * match.currentToPrevious * later.pose.inverse
                let errors = overlap.points.map { point in
                    simd_length((centralCorrection - neighborCorrection) * later.pose * SIMD4(point.camera, 1))
                }.sorted()
                guard errors[errors.count / 2] <= 0.12, errors[errors.count * 4 / 5] <= 0.18 else { continue }
                earlierIndices.insert(earlierIndex)
                laterIndices.insert(laterIndex)
                sawDifferentPlanes = sawDifferentPlanes || differentPlanes
                break
            }
        }
        func distinctView(_ indices: Set<Int>, from center: Record) -> Bool {
            indices.contains {
                simd_distance(records[$0].origin, center.origin) >= 0.075
                    || simd_dot(records[$0].direction, center.direction) < 0.99
            }
        }
        guard earlierIndices.count >= 3, laterIndices.count >= 3, sawDifferentPlanes,
            distinctView(earlierIndices, from: original) || distinctView(laterIndices, from: returned)
        else { return [] }
        return laterIndices.sorted()
    }
}
