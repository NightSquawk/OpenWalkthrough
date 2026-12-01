import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main struct PhotoMeshSupportRegression {
    typealias V = SIMD3<Float>
    struct Triangle {
        let name: String
        let vertices: [V]
    }

    struct Stats: Decodable {
        let admittedKeyframes, meshTriangles, texturedTriangles, untexturedTriangles, pointCount: Int
        let depthSupportedTriangles, suppressedTriangles, supportBudgetLimitedFrames: Int?
        let outputs: [String]
    }

    struct Failure: Error { let reason: String }
    static func check(_ ok: Bool, _ reason: String) throws {
        if !ok { throw Failure(reason: reason) }
    }

    static let width = 64, height = 48
    static let identity: [Float] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]

    static func triangle(_ name: String, _ x: Int, _ y: Int, _ w: Int, _ h: Int,
                         depth: (Float) -> Float) -> Triangle {
        let vertices = [(x, y), (x + w, y), (x, y + h)].map { col, row in
            let u = Float(col) + 0.5, v = Float(row) + 0.5, z = depth(u)
            return V((u - 32) * z / 32, (24 - v) * z / 32, -z)
        }
        return Triangle(name: name, vertices: vertices)
    }

    static func writeMesh(_ faces: [Triangle], to path: URL) throws {
        var obj = ""
        for (i, face) in faces.enumerated() {
            for p in face.vertices { obj += "v \(p.x) \(p.y) \(p.z)\n" }
            obj += "f \(3 * i + 1) \(3 * i + 2) \(3 * i + 3)\n"
        }
        try Data(obj.utf8).write(to: path)
    }

    static func writeJPEG(to url: URL) throws {
        guard let ctx = CGContext(data: nil, width: width * 2, height: height * 2, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw Failure(reason: "couldn't create fixture image") }
        CGImageDestinationAddImage(dest, image, nil)
        try check(CGImageDestinationFinalize(dest), "writing fixture JPEG")
    }

    static func slope(_ x: Float) -> Float { 1 / (1 / 3.2 + 0.006 * (x - 28.5)) }
    static func grazing(_ x: Float) -> Float { 1 / (1 / 3.0 + 0.031 * (x - 50.5)) }

    static func fixture(raw: URL) throws -> [Triangle] {
        try writeJPEG(to: raw.appendingPathComponent("photo.jpg"))
        var mask = Data(repeating: 0, count: 4 * width * height)
        // Only the top-left quarter of this depth cell is masked. Corners, edge
        // midpoints, centroid and center-downsampling would all miss it.
        mask[(2 * 9) * (2 * width) + 2 * 34] = 255
        try mask.write(to: raw.appendingPathComponent("mask"))
        var confidence = Data(repeating: 2, count: width * height)
        confidence[30 * width + 10] = 0
        try confidence.write(to: raw.appendingPathComponent("confidence"))
        for id in 0..<3 {
            var depth = [UInt16]()
            for y in 0..<height {
                for x in 0..<width {
                    var z: Float = 3
                    if x >= 47, y >= 24 { z = 2 } // nearer occluder in the textured view
                    if (26...45).contains(x), y >= 24 { z = slope(Float(x) + 0.5) }
                    if x >= 48, y < 22 { z = grazing(Float(x) + 0.5) }
                    if id == 1 { z = x >= 47 && y >= 24 ? 3 : 0 } // valid depth, unavailable photo
                    if id == 2 { z = 3.35 } // quarantined view would verify the distant phantom
                    depth.append(UInt16((z * 1_000).rounded()).littleEndian)
                }
            }
            try depth.withUnsafeBytes { try Data($0).write(to: raw.appendingPathComponent("depth\(id)")) }
            var pose = identity
            if id == 0 { pose[12] = 12 } // camera will be corrected into the reference frame
            let record = RGBDKeyframe(id: id, timestamp: Double(id + 1), imageWidth: width * 2, imageHeight: height * 2,
                                      depthWidth: width, depthHeight: height, fx: 64, fy: 64, cx: 63.5, cy: 47.5,
                                      cameraToWorld: pose, imageFile: id == 1 ? "missing.jpg" : "photo.jpg",
                                      depthFile: "depth\(id)", confidenceFile: "confidence", peopleMaskFile: "mask",
                                      peopleMaskWidth: width * 2, peopleMaskHeight: height * 2)
            try JSONEncoder().encode(record).write(to: raw.appendingPathComponent("\(id).json"))
        }
        return [
            triangle("measured", 5, 5, 19, 16) { _ in 3 },
            triangle("near phantom", 5, 5, 19, 16) { _ in 3.065 },
            triangle("far phantom", 5, 5, 19, 16) { _ in 3.35 },
            triangle("masked", 29, 6, 16, 14) { _ in 3 },
            triangle("low confidence", 6, 26, 17, 16) { _ in 3 },
            triangle("depth only", 49, 26, 11, 14) { _ in 3 },
            triangle("sloped", 28, 26, 14, 15, depth: slope),
            triangle("grazing", 50, 4, 8, 15, depth: grazing),
        ]
    }

    static func admit(_ record: RGBDKeyframe) -> RGBDKeyframe? {
        guard record.id != 2 else { return nil }
        var copy = record
        copy.cameraToWorld = identity
        return copy
    }

    // Inspect actual indexed positions and material assignments in the saved artifact.
    static func glbMaterials(_ url: URL, faces: [Triangle]) throws -> [String: Bool] {
        let bytes = try Data(contentsOf: url)
        func word(_ offset: Int) -> UInt32 {
            bytes.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }
        let jsonEnd = 20 + Int(word(12)), bin = jsonEnd + 8
        struct Document: Decodable {
            struct Accessor: Decodable { let bufferView, count: Int }
            struct View: Decodable { let byteOffset: Int }
            struct Primitive: Decodable { let material, indices: Int; let attributes: [String: Int] }
            struct Mesh: Decodable { let primitives: [Primitive] }
            struct Material: Decodable {
                struct PBR: Decodable { let baseColorTexture: [String: Int]? }
                let pbrMetallicRoughness: PBR
            }
            let accessors: [Accessor], bufferViews: [View], meshes: [Mesh], materials: [Material]
        }
        let doc = try JSONDecoder().decode(Document.self, from: bytes[20..<jsonEnd])
        var found = [String: Bool]()
        for prim in doc.meshes[0].primitives {
            guard let pos = prim.attributes["POSITION"] else { throw Failure(reason: "missing positions") }
            let vertices = bin + doc.bufferViews[doc.accessors[pos].bufferView].byteOffset
            let accessor = doc.accessors[prim.indices], indices = bin + doc.bufferViews[accessor.bufferView].byteOffset
            let textured = doc.materials[prim.material].pbrMetallicRoughness.baseColorTexture != nil
            for start in stride(from: 0, to: accessor.count, by: 3) {
                let points = (start..<(start + 3)).map { i in
                    let index = Int(bytes[indices + 2 * i]) | Int(bytes[indices + 2 * i + 1]) << 8
                    let at = vertices + index * 12
                    return V(Float(bitPattern: word(at)), Float(bitPattern: word(at + 4)), Float(bitPattern: word(at + 8)))
                }
                guard let face = faces.first(where: { $0.vertices == points }), found[face.name] == nil else {
                    throw Failure(reason: "unexpected or duplicate GLB face")
                }
                found[face.name] = textured
            }
        }
        return found
    }

    static func main() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let raw = root.appendingPathComponent("raw"), mesh = root.appendingPathComponent("Room.obj")
        try fm.createDirectory(at: raw, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let faces = try fixture(raw: raw)
        try writeMesh(faces, to: mesh)
        func run(_ mode: String, reusing directory: URL? = nil) throws -> (URL, Stats) {
            let out = directory ?? root.appendingPathComponent(mode)
            if directory == nil { try fm.createDirectory(at: out, withIntermediateDirectories: false) }
            if mode == "legacy" {
                try RoomPhotoCompiler.compile(raw: raw, mesh: mesh, output: out, admit: admit) { _, _ in }
            } else {
                try RoomPhotoCompiler.compile(raw: raw, mesh: mesh, output: out, admit: admit, requireDepthSupport: true) { _, _ in }
            }
            let stats = try JSONDecoder().decode(Stats.self, from: Data(contentsOf: out.appendingPathComponent("summary.json")))
            try check(stats.admittedKeyframes == 2 && stats.pointCount > 0, "admission or depth point regression")
            return (out, stats)
        }
        let (legacy, old) = try run("legacy")
        let oldFaces = try glbMaterials(legacy.appendingPathComponent("Room.glb"), faces: faces)
        try check(oldFaces.count == faces.count && oldFaces["far phantom"] == false && oldFaces["near phantom"] == true
                  && old.suppressedTriangles == nil && old.depthSupportedTriangles == nil, "legacy behavior changed")
        let (strict, counts) = try run("strict")
        let newFaces = try glbMaterials(strict.appendingPathComponent("Room.glb"), faces: faces)
        try check(newFaces == ["measured": true, "sloped": true, "depth only": false], "unexpected supported faces \(newFaces)")
        try check(counts.meshTriangles == 8 && counts.depthSupportedTriangles == 3 && counts.suppressedTriangles == 5
                  && counts.untexturedTriangles == 1 && counts.texturedTriangles == 2 && counts.supportBudgetLimitedFrames == 0,
                  "incorrect strict summary")
        try writeMesh([faces[2]], to: mesh)
        let (fallback, partial) = try run("fallback", reusing: legacy)
        try check(!fm.fileExists(atPath: fallback.appendingPathComponent("Room.glb").path)
                  && partial.outputs == ["Depth.ply"] && partial.suppressedTriangles == 1 && partial.depthSupportedTriangles == 0
                  && partial.texturedTriangles == 0 && partial.untexturedTriangles == 0, "failed PLY-only fallback")
        // Duplicate one large supported footprint until this view runs out of raster work.
        // Budget exhaustion must leave the remaining triangles out of both material groups.
        try writeMesh([faces[0]], to: mesh)
        let copies = 12_000
        var repeated = try Data(contentsOf: mesh)
        repeated.append(Data(String(repeating: "f 1 2 3\n", count: copies - 1).utf8))
        try repeated.write(to: mesh)
        let (_, limited) = try run("limited")
        try check(limited.supportBudgetLimitedFrames == 1 && limited.texturedTriangles > 0 && limited.texturedTriangles < copies
                  && limited.depthSupportedTriangles == limited.texturedTriangles && limited.untexturedTriangles == 0
                  && limited.suppressedTriangles == copies - limited.texturedTriangles, "budget did not fail closed")
        print("PASS: preserved default, filtered actual GLB geometry and materials, PLY-only retry, bounded raster work")
    }
}
