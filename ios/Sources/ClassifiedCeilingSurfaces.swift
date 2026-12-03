import Foundation

/// Final ARKit mesh faces classified as ceiling, in the capture segment's world coordinates.
/// Each triangle stores three little-endian XYZ float32 vertices after a version and scan ID.
enum ClassifiedCeilingSurfaces {
    static let filename = "ClassifiedCeilings-v1.bin"
    private static let recordSize = 36
    private static let maximumFaces = 400_000

    private static func header(_ scanID: UUID) -> Data {
        Data("OWCEIL1\n\(scanID.uuidString)\n".utf8)
    }

    struct Writer {
        private var data: Data
        private var count = 0
        private var overflowed = false

        init(scanID: UUID) { data = header(scanID) }

        mutating func add(vertices: [SIMD3<Float>], indices: [UInt32], faceClasses: Data, ceilingClass: UInt8) {
            guard indices.count.isMultiple(of: 3), faceClasses.count == indices.count / 3 else { return }
            for (index, classification) in faceClasses.enumerated() where classification == ceilingClass {
                if overflowed { return }
                let a = Int(indices[3 * index]), b = Int(indices[3 * index + 1]), c = Int(indices[3 * index + 2])
                guard a < vertices.count, b < vertices.count, c < vertices.count else { continue }
                add(vertices[a], vertices[b], vertices[c])
            }
        }

        mutating func add(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) {
            guard !overflowed else { return }
            guard a.x.isFinite, a.y.isFinite, a.z.isFinite, b.x.isFinite, b.y.isFinite, b.z.isFinite,
                  c.x.isFinite, c.y.isFinite, c.z.isFinite else { return }
            guard count < maximumFaces else {
                // A truncated set might omit a lower, competing ceiling.
                overflowed = true
                data = Data()
                return
            }
            for vertex in [a, b, c] {
                for component in [vertex.x, vertex.y, vertex.z] {
                    withUnsafeBytes(of: component.bitPattern.littleEndian) { data.append(contentsOf: $0) }
                }
            }
            count += 1
        }

        func save(in directory: URL) throws {
            guard count > 0, !overflowed else { return }
            try data.write(to: directory.appending(path: filename), options: .atomic)
        }
    }

    /// Call only after independent, admitted depth views agree on this overhead point and
    /// the segment's final mesh still shares their original coordinate frame.
    static func matches(overhead: SIMD3<Float>, floorY: Double, directory: URL) throws -> Bool {
        guard overhead.x.isFinite, overhead.y.isFinite, overhead.z.isFinite,
              floorY.isFinite, Double(overhead.y) > floorY else { return false }
        let url = directory.appending(path: filename)
        let file: FileHandle
        do { file = try FileHandle(forReadingFrom: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { return false }
        defer { try? file.close() }
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }
        // Real saved segments use their UUID as their directory. Private archive copies can be renamed.
        let id: UUID
        if let directoryID = UUID(uuidString: directory.lastPathComponent) { id = directoryID }
        else {
            struct Identity: Decodable { let id: UUID }
            let scan = directory.appending(path: "Scan.json")
            let metadata = try scan.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard metadata.isRegularFile == true, metadata.isSymbolicLink != true,
                  let size = metadata.fileSize, size <= 16 * 1024 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
            id = try JSONDecoder().decode(Identity.self, from: Data(contentsOf: scan, options: .mappedIfSafe)).id
        }
        let expected = header(id)
        let limit = expected.count + maximumFaces * recordSize
        guard let size = properties.fileSize, size > expected.count, size <= limit,
              (size - expected.count).isMultiple(of: recordSize),
              try file.read(upToCount: expected.count) == expected else { throw CocoaError(.fileReadCorruptFile) }
        let radius: Float = 0.04
        let probes: [SIMD2<Float>] = [.zero, .init(radius, 0), .init(-radius, 0), .init(0, radius), .init(0, -radius)]
        // Require local support around the selection, including the center. The second floor may
        // overlap the first in X/Z, so an intervening ceiling invalidates a match to the upper one.
        var support = [Bool](repeating: false, count: probes.count)
        var remains = size - expected.count
        while remains > 0 {
            try Task.checkCancellation()
            let bytes = min(remains, 4096 * recordSize)
            guard let block = try file.read(upToCount: bytes), block.count == bytes else { throw CocoaError(.fileReadCorruptFile) }
            let conflict = try block.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
                func number(_ offset: Int) -> Float {
                    Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                }
                for offset in stride(from: 0, to: raw.count, by: recordSize) {
                    let a = SIMD3(number(offset), number(offset + 4), number(offset + 8))
                    let b = SIMD3(number(offset + 12), number(offset + 16), number(offset + 20))
                    let c = SIMD3(number(offset + 24), number(offset + 28), number(offset + 32))
                    guard a.x.isFinite, a.y.isFinite, a.z.isFinite, b.x.isFinite, b.y.isFinite, b.z.isFinite,
                          c.x.isFinite, c.y.isFinite, c.z.isFinite else { throw CocoaError(.fileReadCorruptFile) }
                    guard overhead.x >= min(a.x, b.x, c.x) - radius, overhead.x <= max(a.x, b.x, c.x) + radius,
                          overhead.z >= min(a.z, b.z, c.z) - radius, overhead.z <= max(a.z, b.z, c.z) + radius else { continue }
                    let ab = b - a, ac = c - a
                    let determinant = ab.x * ac.z - ac.x * ab.z
                    guard determinant.isFinite, abs(determinant) > 1e-8 else { continue }
                    for (index, delta) in probes.enumerated() {
                        let dx = overhead.x + delta.x - a.x, dz = overhead.z + delta.y - a.z
                        let u = (dx * ac.z - dz * ac.x) / determinant, v = (ab.x * dz - ab.z * dx) / determinant
                        guard u >= 0, v >= 0, u + v <= 1 else { continue }
                        let y = a.y + u * ab.y + v * ac.y
                        if Double(y) > floorY + 0.10, y < overhead.y - 0.05 { return true }
                        if abs(y - overhead.y) <= 0.05 { support[index] = true }
                    }
                }
                return false
            }
            if conflict { return false }
            remains -= bytes
        }
        return support.allSatisfy { $0 }
    }
}
