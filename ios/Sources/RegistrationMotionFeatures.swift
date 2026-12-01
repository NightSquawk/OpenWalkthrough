import Accelerate
import Foundation
import simd

/// Difference-of-Gaussian extrema and orientation-normalized gradient histograms in native camera pixels.
/// Features are bounded by scale and image region so one textured object cannot spend the whole budget.
nonisolated enum RegistrationMotionFeatures {
    struct Landmark {
        let point: SIMD3<Float>
        let uv: SIMD2<Float>
        let descriptor: [Float]
    }

    private struct Corner {
        let x: Int, y: Int
        let strength: Float
        let point: SIMD3<Float>
    }

    private enum Failure: Error { case convolution(vImage_Error) }

    private static func smooth(_ src: [Float], _ width: Int, _ height: Int, sigma: Float) throws -> [Float] {
        let radius = Int(ceil(3 * sigma))
        var kernel = (-radius...radius).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let sum = kernel.reduce(0, +)
        kernel = kernel.map { $0 / sum }
        var dst = [Float](repeating: 0, count: src.count)
        let status = src.withUnsafeBufferPointer { a in
            dst.withUnsafeMutableBufferPointer { b in
                var input = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: a.baseAddress!), height: UInt(height), width: UInt(width),
                    rowBytes: width * 4)
                var output = vImage_Buffer(
                    data: b.baseAddress!, height: UInt(height), width: UInt(width), rowBytes: width * 4)
                return vImageSepConvolve_PlanarF(
                    &input, &output, nil, 0, 0, kernel, UInt32(kernel.count), kernel, UInt32(kernel.count), 0, 0,
                    vImage_Flags(kvImageEdgeExtend))
            }
        }
        guard status == kvImageNoError else { throw Failure.convolution(status) }
        return dst
    }

    static func extract(pixels: [Float], width: Int, height: Int, depth: (SIMD2<Float>) -> SIMD3<Float>?) throws
        -> [Landmark]
    {
        var w = width
        var h = height
        var base = try smooth(pixels, w, h, sigma: 1.5)
        let scales = (0...5).map { 1.6 * pow(Float(2), Float($0) / 3) }
        var result: [Landmark] = []
        for octave in 0..<3 {
            try Task.checkCancellation()
            guard min(w, h) >= 48 else { break }
            var previous = base
            base.removeAll()
            var gaussianWindow = [previous]
            var diff: [[Float]] = []
            for scaleIndex in 1...5 {
                try Task.checkCancellation()
                let sigmaStep = sqrt(
                    scales[scaleIndex] * scales[scaleIndex] - scales[scaleIndex - 1] * scales[scaleIndex - 1])
                let next = try smooth(previous, w, h, sigma: sigmaStep)
                diff.append(vDSP.subtract(next, previous))
                gaussianWindow.append(next)
                previous = next
                if scaleIndex == 3 && octave < 2 {
                    let nw = w / 2
                    let nh = h / 2
                    base = [Float](repeating: 0, count: nw * nh)
                    for y in 0..<nh {
                        for x in 0..<nw { base[y * nw + x] = next[2 * y * w + 2 * x] }
                    }
                }
                guard diff.count >= 3 else { continue }
                // Three adjacent DoG planes bracket the extrema. Retire old planes before the next scale.
                let image = gaussianWindow[1]
                defer {
                    diff.removeFirst()
                    gaussianWindow.removeFirst()
                }
                let sigma = scales[scaleIndex - 2]
                let margin = Int(ceil(8.4 * sigma)) + 2
                guard w > margin * 2, h > margin * 2 else { continue }
                let detection = diff[1]
                var tiles = [[Corner]](repeating: [], count: 48)
                for y in margin..<(h - margin) {
                    for x in margin..<(w - margin) {
                        let i = y * w + x
                        let v = detection[i]
                        guard abs(v) >= 0.7 else { continue }
                        let sign: Float = v > 0 ? 1 : -1
                        guard sign * detection[i - 1] < abs(v), sign * detection[i + 1] < abs(v),
                            sign * detection[i - w] < abs(v), sign * detection[i + w] < abs(v)
                        else { continue }
                        var unique = true
                        for s in 0...2 {
                            let plane = diff[s]
                            for dy in -1...1 {
                                for dx in -1...1 where s != 1 || dx != 0 || dy != 0 {
                                    if sign * plane[i + dy * w + dx] >= abs(v) {
                                        unique = false
                                        break
                                    }
                                }
                                if !unique { break }
                            }
                            if !unique { break }
                        }
                        guard unique else { continue }
                        let xx = detection[i - 1] + detection[i + 1] - 2 * v
                        let yy = detection[i - w] + detection[i + w] - 2 * v
                        let xy =
                            (detection[i - w - 1] + detection[i + w + 1] - detection[i + w - 1] - detection[i - w + 1])
                            * 0.25
                        let det = xx * yy - xy * xy
                        guard det > 0, (xx + yy) * (xx + yy) < 14.1 * det else { continue }
                        let uv = SIMD2(
                            (Float(x) * Float(1 << octave) + 0.5) / Float(width),
                            (Float(y) * Float(1 << octave) + 0.5) / Float(height))
                        guard let point = depth(uv) else { continue }
                        tiles[(y * 6 / h) * 8 + (x * 8 / w)].append(Corner(x: x, y: y, strength: abs(v), point: point))
                    }
                }
                for tile in tiles {
                    for corner in tile.sorted(by: { $0.strength > $1.strength }).prefix(6) {
                        let uv = SIMD2(
                            (Float(corner.x) * Float(1 << octave) + 0.5) / Float(width),
                            (Float(corner.y) * Float(1 << octave) + 0.5) / Float(height))
                        let angle = orientation(image, w, corner.x, corner.y, sigma)
                        if let vector = descriptor(image, w, corner.x, corner.y, sigma, angle) {
                            result.append(Landmark(point: corner.point, uv: uv, descriptor: vector))
                        }
                    }
                }
            }
            w /= 2
            h /= 2
        }
        return result
    }

    private static func orientation(_ image: [Float], _ w: Int, _ x: Int, _ y: Int, _ sigma: Float) -> Float {
        let weight = 1.5 * sigma
        let radius = Int(ceil(3 * weight))
        let factor = -0.5 / (weight * weight)
        var bins = [Float](repeating: 0, count: 36)
        for dy in -radius...radius {
            for dx in -radius...radius {
                let i = (y + dy) * w + x + dx
                let gx = image[i + 1] - image[i - 1]
                let gy = image[i + w] - image[i - w]
                let index = (Int((atan2(gy, gx) * 18 / Float.pi).rounded()) + 36) % 36
                bins[index] += sqrt(gx * gx + gy * gy) * exp(Float(dx * dx + dy * dy) * factor)
            }
        }
        let smoothed: [Float] = (0..<36).map { i in
            let outer = bins[(i + 34) % 36] + bins[(i + 2) % 36]
            let inner = bins[(i + 35) % 36] + bins[(i + 1) % 36]
            return outer + 4 * inner + 6 * bins[i]
        }
        let best = smoothed.indices.max { smoothed[$0] < smoothed[$1] }!
        let l = smoothed[(best + 35) % 36]
        let c = smoothed[best]
        let r = smoothed[(best + 1) % 36]
        let off = c * 2 > l + r ? 0.5 * (r - l) / (2 * c - l - r) : 0
        return (Float(best) + off) * Float.pi / 18
    }

    private static func descriptor(_ image: [Float], _ w: Int, _ x: Int, _ y: Int, _ sigma: Float, _ angle: Float)
        -> [Float]?
    {
        let cell = 3 * sigma
        let cs = cos(angle) / cell
        let sn = sin(angle) / cell
        let radius = Int(ceil(7.5 * sigma))
        var bins = [Float](repeating: 0, count: 128)
        for dy in -radius...radius {
            for dx in -radius...radius {
                let u = Float(dx) * cs + Float(dy) * sn
                let v = Float(dy) * cs - Float(dx) * sn
                let xx = u + 1.5
                let yy = v + 1.5
                guard xx > -1, xx < 4, yy > -1, yy < 4 else { continue }
                let i = (y + dy) * w + x + dx
                let gx = image[i + 1] - image[i - 1]
                let gy = image[i + w] - image[i - w]
                let a = (atan2(gy, gx) - angle) * (4 / Float.pi) + 16
                let bx = Int(floor(xx))
                let by = Int(floor(yy))
                let ba = Int(floor(a))
                let rx = xx - Float(bx)
                let ry = yy - Float(by)
                let ra = a - Float(ba)
                let mag = sqrt(gx * gx + gy * gy) * exp(-(u * u + v * v) * 0.125)
                for j in 0...1 where (0..<4).contains(by + j) {
                    for k in 0...1 where (0..<4).contains(bx + k) {
                        let b = ((by + j) * 4 + bx + k) * 8
                        let m = mag * (j == 0 ? 1 - ry : ry) * (k == 0 ? 1 - rx : rx)
                        bins[b + (ba & 7)] += m * (1 - ra)
                        bins[b + ((ba + 1) & 7)] += m * ra
                    }
                }
            }
        }
        let total = bins.reduce(0, +)
        guard total > 2 else { return nil }
        // Square-rooted L1 histograms have unit L2 norm and weight less common texture gradients.
        return bins.map { sqrt($0 / total) }
    }
}
