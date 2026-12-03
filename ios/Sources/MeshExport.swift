import ARKit
import Foundation

struct MeshChunk: Sendable {
    let vertices: [SIMD3<Float>]
    let indices: [UInt32]
    let faceClasses: Data?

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
        if let classes = geometry.classification, classes.format == .uchar, classes.componentsPerVector == 1,
           classes.count == faces.count, faces.indexCountPerPrimitive == 3, classes.count > 0, classes.offset >= 0,
           classes.stride >= 1, classes.offset < classes.buffer.length,
           classes.count - 1 <= (classes.buffer.length - classes.offset - 1) / classes.stride {
            let start = classes.buffer.contents().advanced(by: classes.offset)
            // Snapshot while the anchor owns the Metal buffer. Read the classes off the capture thread on export.
            faceClasses = classes.stride == 1 ? Data(bytes: start, count: classes.count) :
                Data((0..<classes.count).map { start.load(fromByteOffset: $0 * classes.stride, as: UInt8.self) })
        } else {
            faceClasses = nil
        }
    }
}

enum MeshExport {
    static func writeClassifiedCeilings(_ chunks: [MeshChunk], scanID: UUID, in directory: URL) throws {
        let ceilingClass = UInt8(ARMeshClassification.ceiling.rawValue)
        var writer = ClassifiedCeilingSurfaces.Writer(scanID: scanID)
        for chunk in chunks {
            if let classes = chunk.faceClasses {
                writer.add(vertices: chunk.vertices, indices: chunk.indices, faceClasses: classes, ceilingClass: ceilingClass)
            }
        }
        try writer.save(in: directory)
    }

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
