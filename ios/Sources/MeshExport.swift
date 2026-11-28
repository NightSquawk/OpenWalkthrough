import ARKit
import Foundation

struct MeshChunk: Sendable {
    let vertices: [SIMD3<Float>]
    let indices: [UInt32]

    init(_ anchor: ARMeshAnchor) {
        let geometry = anchor.geometry
        let source = geometry.vertices
        let faces = geometry.faces
        let transform = anchor.transform
        let vertices = source.buffer.contents()
        self.vertices = (0..<source.count).map { index in
            let address = vertices.advanced(by: source.offset + source.stride * index)
            let point = SIMD4<Float>(
                address.loadUnaligned(as: Float.self),
                address.loadUnaligned(fromByteOffset: 4, as: Float.self),
                address.loadUnaligned(fromByteOffset: 8, as: Float.self),
                1
            )
            let world = transform * point
            return SIMD3(world.x, world.y, world.z)
        }

        let indices = faces.buffer.contents()
        switch faces.bytesPerIndex {
        case 2:
            self.indices = (0..<(faces.count * faces.indexCountPerPrimitive)).map {
                UInt32(indices.loadUnaligned(fromByteOffset: $0 * 2, as: UInt16.self))
            }
        case 4:
            self.indices = (0..<(faces.count * faces.indexCountPerPrimitive)).map {
                indices.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)
            }
        default:
            self.indices = []
        }
    }
}

enum MeshExport {
    static func write(_ chunks: [MeshChunk], to url: URL) throws -> Int {
        try Data("# Coordinates in meters. Right-handed, Y up.\n".utf8).write(to: url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        var nextIndex = 1
        var triangleCount = 0
        for chunk in chunks {
            guard !chunk.vertices.isEmpty, chunk.vertices.allSatisfy({
                $0.x.isFinite && $0.y.isFinite && $0.z.isFinite
            }) else { continue }
            var text = chunk.vertices.map { "v \($0.x) \($0.y) \($0.z)\n" }.joined()
            for start in stride(from: 0, to: max(0, chunk.indices.count - 2), by: 3) {
                let a = Int(chunk.indices[start])
                let b = Int(chunk.indices[start + 1])
                let c = Int(chunk.indices[start + 2])
                guard a < chunk.vertices.count, b < chunk.vertices.count, c < chunk.vertices.count,
                      a != b, b != c, c != a else { continue }
                text += "f \(nextIndex + a) \(nextIndex + b) \(nextIndex + c)\n"
                triangleCount += 1
            }
            try file.write(contentsOf: Data(text.utf8))
            nextIndex += chunk.vertices.count
        }
        try file.synchronize()
        return triangleCount
    }
}
