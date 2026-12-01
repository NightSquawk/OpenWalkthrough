import Foundation
import simd

extension RegistrationRepair {
    typealias V3 = SIMD3<Float>
    struct SurfaceSample { let point, normal: V3 }

    /// A bounded spatial index of surfaces in the final mesh. Distances use oriented triangle
    /// samples so a point merely falling in the bounding box of a wall is not an observation.
    struct SurfaceIndex {
        static let cell: Float = 0.10
        private var cells: [SIMD3<Int32>: [SurfaceSample]] = [:]
        static func key(_ p: V3) -> SIMD3<Int32> { SIMD3<Int32>(floor(p / cell)) }
        init(url: URL) throws {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard (1...350_000_000).contains(size) else { throw Failure.limit }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            var vertices: [V3] = []
            var faces = 0
            var lines = 0
            var sampleCount = 0
            try data.withUnsafeBytes { bytes in
                var fields = OBJFields(bytes: bytes)
                while let tag = fields.next() {
                    defer { fields.advanceLine() }
                    lines += 1
                    if lines % 8192 == 0 { try Task.checkCancellation() }
                    guard tag.count == 1 else { continue }
                    if tag.first == 118 {
                        guard vertices.count < 4_500_000, let x = fields.float(), let y = fields.float(),
                            let z = fields.float(),
                            max(abs(x), abs(y), abs(z)) < 10_000
                        else { throw Failure.invalidSource }
                        vertices.append(V3(x, y, z))
                    } else if tag.first == 102 {
                        faces += 1
                        // Limit redundant samples from the densest Apple meshes. Small or synthetic
                        // meshes use every triangle and include interior samples on larger faces.
                        guard faces % max(1, size / 8_000_000) == 0 else { continue }
                        guard let a = fields.index(vertexCount: vertices.count),
                            let b = fields.index(vertexCount: vertices.count),
                            let c = fields.index(vertexCount: vertices.count), max(a, b, c) < vertices.count
                        else { throw Failure.invalidSource }
                        let p = vertices[Int(a)]
                        let q = vertices[Int(b)]
                        let r = vertices[Int(c)]
                        let cross = simd_cross(q - p, r - p)
                        let length = simd_length(cross)
                        guard length > 1e-7 else { continue }
                        let n = cross / length
                        let steps = min(
                            64,
                            max(1, Int(ceil(max(simd_distance(p, q), simd_distance(p, r), simd_distance(q, r)) / 0.12)))
                        )
                        sampleCount += (steps + 1) * (steps + 2) / 2
                        guard sampleCount <= 12_000_000 else { throw Failure.limit }
                        for i in 0...steps {
                            for j in 0...(steps - i) {
                                let v = p + ((q - p) * Float(i) + (r - p) * Float(j)) / Float(steps)
                                let key = Self.key(v)
                                if cells[key, default: []].count < 3,
                                    cells[key]?.contains(where: {
                                        abs(simd_dot($0.normal, n)) > 0.85 && abs(simd_dot(v - $0.point, n)) < 0.022
                                    }) != true
                                {
                                    cells[key, default: []].append(.init(point: v, normal: n))
                                }
                            }
                        }
                        guard cells.count < 600_000 else { throw Failure.limit }
                    }
                }
            }
            guard !cells.isEmpty else { throw Failure.invalidSource }
        }

        private func fits(_ p: V3, _ n: V3) -> Bool {
            let key = Self.key(p)
            for x: Int32 in -1...1 {
                for y: Int32 in -1...1 {
                    for z: Int32 in -1...1 {
                        guard let entries = cells[key &+ SIMD3(x, y, z)] else { continue }
                        for entry in entries {
                            let d = p - entry.point
                            if simd_length_squared(d) <= 0.020 && abs(simd_dot(entry.normal, n)) > 0.86
                                && abs(simd_dot(d, entry.normal)) < 0.045
                            {
                                return true
                            }
                        }
                    }
                }
            }
            return false
        }
        /// Each score is the fraction of consistently oriented surface samples on the final mesh.
        /// Frame scores stay separate so one close view cannot decide an epoch by itself.
        func scores(_ frames: [[SurfaceSample]], correction: simd_float4x4) -> [Float] {
            frames.map { frame in
                guard frame.count >= 12 else { return -1 }
                var count = 0
                var directions: [(normal: V3, count: Int)] = []
                for s in frame {
                    let p = (correction * SIMD4(s.point, 1)).xyz
                    let n = (correction * SIMD4(s.normal, 0)).xyz
                    if fits(p, n) {
                        count += 1
                        if let i = directions.firstIndex(where: { abs(simd_dot($0.normal, n)) > 0.94 }) {
                            directions[i].count += 1
                        } else if directions.count < 12 {
                            directions.append((n, 1))
                        }
                    }
                }
                // A single featureless plane cannot locate a camera in all three dimensions.
                let supported = directions.filter { $0.count >= 4 }
                let independent = supported.contains { a in
                    supported.contains { b in abs(simd_dot(a.normal, b.normal)) < 0.76 }
                }
                return independent ? Float(count) / Float(frame.count) : 0
            }
        }
    }
    static func samples(_ frame: RoomPhotoCompiler.Frame) -> [SurfaceSample] {
        guard let confidence = frame.confidence, let mask = frame.peopleAtDepthResolution else { return [] }
        let w = frame.record.depthWidth
        let h = frame.record.depthHeight
        guard min(w, h) >= 10 else { return [] }
        let radius = 2
        func read(_ x: Int, _ y: Int) -> (Float, V3)? {
            let i = y * w + x
            let z = frame.measuredDepth(at: i)
            guard confidence[i] == 2, mask[i] == 0, (0.3...5).contains(z) else { return nil }
            return (z, frame.camera.unproject(u: (Float(x) + 0.5) / Float(w), v: (Float(y) + 0.5) / Float(h), depth: z))
        }
        var points = [SurfaceSample]()
        for y in stride(from: radius + 1, to: h - radius, by: max(5, h / 11)) {
            for x in stride(from: radius + 1, to: w - radius, by: max(5, w / 15)) {
                guard let (z, p) = read(x, y), let (zl, l) = read(x - radius, y), let (zr, r) = read(x + radius, y),
                    let (zu, u) = read(x, y - radius), let (zd, d) = read(x, y + radius),
                    max(abs(z - zl), abs(z - zr), abs(z - zu), abs(z - zd)) < max(0.08, z * 0.045)
                else { continue }
                let n = simd_cross(r - l, d - u)
                let length = simd_length(n)
                if length > 1e-7 { points.append(.init(point: p, normal: n / length)) }
            }
        }
        return points
    }
}

extension SIMD4 where Scalar == Float { fileprivate var xyz: SIMD3<Float> { SIMD3(x, y, z) } }
