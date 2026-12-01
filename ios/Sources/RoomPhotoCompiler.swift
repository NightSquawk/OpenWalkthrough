import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Reprojects native, unrotated camera photos onto the measured mesh in ARKit world meters.
/// The GLB crops each embedded photo to its assigned surfaces. After pose repair, even gray
/// triangles need independent depth support because the fused OBJ has no per-pass lineage.
/// The point cloud uses the very same calibration and contains measured depth samples only.
nonisolated enum RoomPhotoCompiler {
    static let version = 6

    private enum Limits {
        static let keyframes = 256
        static let coverageCandidates = 4_096
        static let coverageSamples = 8_192
        static let meshBytes = 96 * 1024 * 1024
        static let vertices = 1_000_000
        // Even with zero vertex reuse, XYZ, UV and UInt16 indices for this many faces
        // fit the photographic viewer's 80 MiB geometry budget.
        static let faces = 1_250_000
        static let facesPerPrimitive = 20_000
        static let photoBytes = 16 * 1024 * 1024
        static let nativeDimension = 8192
        static let depthDimension = 512
        // Cap the extra raster work per selected camera. A face that exceeds the remaining
        // budget needs verification in another view before it can enter the GLB.
        static let supportCellsPerFrame = 4_000_000
        static let textureDimension = 1920
        static let sourceDecodeDimension = 3072
        static let colorSampleDimension = 1024
        // Alongside 80 MiB of geometry, this fits the viewer's 192 MiB GLB file limit.
        static let totalTextureBytes = 96 * 1024 * 1024
        // The GLB streams these pixels to disk. The viewer decodes bounded previews and a single focused photo.
        static let totalTexturePixels = 384 * 1024 * 1024
        static let pointsPerFrame = 20_000
        static let totalPoints = 1_440_000
        static let maxDepth: Float = 8
        static let minConfidence: UInt8 = 1
    }

    private enum Failure: String, LocalizedError {
        case meshLimit, invalidFile, invalidCalibration, invalidImage, invalidDepth, invalidConfidence
        case noMeasuredOutput

        var errorDescription: String? {
            switch self {
            case .noMeasuredOutput: return "The recorded views yielded no usable color and depth samples. Check the recorded photos and the processing report."
            case .meshLimit: return "The measured mesh exceeds the on-device processing limit."
            default: return "Couldn’t read the recorded image, depth or calibration (\(rawValue))."
            }
        }
    }

    typealias Vector = SIMD3<Float>

    private struct Face {
        let indices: SIMD3<UInt32>
        let normal: Vector
    }

    private struct Mesh {
        var vertices: [Vector] = []
        var faces: [Face] = []
        var rejectedFaces = 0
        var area: Double = 0
    }

    private struct CoverageSample {
        let a: Vector
        let b: Vector
        let c: Vector
        let normal: Vector
    }

    private struct CoverageCandidate {
        let metadata: URL
        let camera: Camera?
        let coverage: [UInt64]
    }

    struct Camera {
        let imageWidth: Float
        let imageHeight: Float
        let fx: Float
        let fy: Float
        let cx: Float
        let cy: Float
        let x: Vector
        let y: Vector
        let z: Vector
        let origin: Vector

        init(_ k: RGBDKeyframe) throws {
            let matrix = k.cameraToWorld
            guard k.timestamp.isFinite,
                  (1...Limits.nativeDimension).contains(k.imageWidth),
                  (1...Limits.nativeDimension).contains(k.imageHeight),
                  (1...Limits.depthDimension).contains(k.depthWidth),
                  (1...Limits.depthDimension).contains(k.depthHeight),
                  k.fx.isFinite, k.fy.isFinite, k.cx.isFinite, k.cy.isFinite,
                  k.fx >= 1, k.fy >= 1,
                  (0...Float(k.imageWidth)).contains(k.cx), (0...Float(k.imageHeight)).contains(k.cy),
                  matrix.count == 16, matrix.allSatisfy(\.isFinite),
                  abs(matrix[3]) < 0.001, abs(matrix[7]) < 0.001,
                  abs(matrix[11]) < 0.001, abs(matrix[15] - 1) < 0.001 else {
                throw Failure.invalidCalibration
            }
            let x = Vector(matrix[0], matrix[1], matrix[2])
            let y = Vector(matrix[4], matrix[5], matrix[6])
            let z = Vector(matrix[8], matrix[9], matrix[10])
            let origin = Vector(matrix[12], matrix[13], matrix[14])
            guard abs(dot(x, x) - 1) < 0.005, abs(dot(y, y) - 1) < 0.005,
                  abs(dot(z, z) - 1) < 0.005, abs(dot(x, y)) < 0.005,
                  abs(dot(x, z)) < 0.005, abs(dot(y, z)) < 0.005,
                  dot(cross(x, y), z) > 0.995, dot(origin, origin).isFinite else {
                throw Failure.invalidCalibration
            }
            imageWidth = Float(k.imageWidth)
            imageHeight = Float(k.imageHeight)
            fx = k.fx
            fy = k.fy
            cx = k.cx
            cy = k.cy
            self.x = x
            self.y = y
            self.z = z
            self.origin = origin
        }

        func project(_ world: Vector) -> Vector {
            let delta = world - origin
            let distance = -dot(delta, z)
            guard distance >= 0.1, distance <= Limits.maxDepth else { return .zero }
            return Vector(
                (fx * dot(delta, x) / distance + cx + 0.5) / imageWidth,
                (cy - fy * dot(delta, y) / distance + 0.5) / imageHeight,
                distance
            )
        }

        func unproject(u: Float, v: Float, depth: Float) -> Vector {
            let px = u * imageWidth - 0.5
            let py = v * imageHeight - 0.5
            return origin + x * ((px - cx) * depth / fx)
                + y * ((cy - py) * depth / fy) - z * depth
        }
    }

    struct Frame {
        let record: RGBDKeyframe
        let camera: Camera
        let depth: Data
        let confidence: Data?
        let peopleAtDepthResolution: Data?

        init(record k: RGBDKeyframe, raw: URL, conservativeMask: Bool = false) throws {
            record = k
            camera = try Camera(k)
            let samples = k.depthWidth * k.depthHeight
            let depth = try read(rawFile(k.depthFile, in: raw), limit: samples * 2)
            guard depth.count == samples * 2 else { throw Failure.invalidDepth }
            self.depth = depth
            if let name = k.confidenceFile {
                let confidence = try read(rawFile(name, in: raw), limit: samples)
                guard confidence.count == samples else { throw Failure.invalidConfidence }
                self.confidence = confidence
            } else {
                self.confidence = nil
            }
            if let file = k.peopleMaskFile {
                guard let w = k.peopleMaskWidth, let h = k.peopleMaskHeight,
                      (1...2048).contains(w), (1...2048).contains(h) else { throw Failure.invalidFile }
                let mask = try read(rawFile(file, in: raw), limit: w * h)
                guard mask.count == w * h else { throw Failure.invalidFile }
                if w == k.depthWidth, h == k.depthHeight {
                    peopleAtDepthResolution = mask
                    return
                }
                var aligned = Data(count: samples)
                for row in 0..<k.depthHeight {
                    let maskRow = ((2 * row + 1) * h) / (2 * k.depthHeight)
                    let firstRow = row * h / k.depthHeight
                    let endRow = ((row + 1) * h + k.depthHeight - 1) / k.depthHeight
                    for col in 0..<k.depthWidth {
                        let index = row * k.depthWidth + col
                        if conservativeMask {
                            // A thin masked region can miss the center of a depth cell.
                            let firstCol = col * w / k.depthWidth
                            let endCol = ((col + 1) * w + k.depthWidth - 1) / k.depthWidth
                            for y in firstRow..<endRow {
                                let cells = (y * w + firstCol)..<(y * w + endCol)
                                if mask[cells].contains(where: { $0 != 0 }) {
                                    aligned[index] = 1
                                    break
                                }
                            }
                        } else {
                            let maskCol = ((2 * col + 1) * w) / (2 * k.depthWidth)
                            aligned[index] = mask[maskRow * w + maskCol]
                        }
                    }
                }
                peopleAtDepthResolution = aligned
            } else {
                peopleAtDepthResolution = nil
            }
        }

        func measuredDepth(at index: Int) -> Float {
            if let peopleAtDepthResolution, peopleAtDepthResolution[index] != 0 { return 0 }
            if let confidence {
                let value = confidence[index]
                guard value >= Limits.minConfidence, value <= 2 else { return 0 }
            }
            let low = UInt16(depth[index * 2])
            let high = UInt16(depth[index * 2 + 1])
            let meters = Float(low | (high << 8)) * 0.001
            return meters >= 0.1 && meters <= Limits.maxDepth ? meters : 0
        }

        func agrees(_ projection: Vector) -> Bool {
            guard visible(projection) else { return false }
            let column = Int(projection.x * Float(record.depthWidth))
            let row = Int(projection.y * Float(record.depthHeight))
            let measured = measuredDepth(at: row * record.depthWidth + column)
            // Allow mesh quantization and LiDAR error, rejecting foreground and background mismatches.
            return measured > 0 && abs(measured - projection.z) <= max(0.05, projection.z * 0.025)
        }
    }

    private struct Assignment {
        var frame: Int32 = -1
        var score: Float = 0
        var alternative: Int32 = -1
        var alternativeScore: Float = 0
    }

    private struct Summary: Encodable {
        let compilerVersion = RoomPhotoCompiler.version
        let availableKeyframes: Int
        var admittedKeyframes: Int?
        var selectedKeyframes = 0
        var coverageCandidateKeyframes = 0
        var usableKeyframes = 0
        var framesWithoutConfidence = 0
        var framesWithPeopleMask = 0
        var failures: [String] = []
        var meshVertices = 0
        var meshTriangles = 0
        var rejectedMeshFaces = 0
        var depthSupportedTriangles: Int?
        var suppressedTriangles: Int?
        var supportBudgetLimitedFrames: Int?
        var texturedTriangles = 0
        var untexturedTriangles = 0
        var texturedAreaFraction: Double = 0
        var embeddedTextures = 0
        var embeddedFrameIDs: [Int] = []
        var embeddedTexturePixels = 0
        var projectedTexelsPerMeter: Double = 0
        var seamAdjustedTriangles = 0
        var glbGeometryBytes = 0
        var pointCount = 0
        var outputs: [String] = []
        var elapsedSeconds: Double = 0
        let limits: [String: Int] = [
            "keyframes": Limits.keyframes, "meshBytes": Limits.meshBytes,
            "coverageCandidates": Limits.coverageCandidates, "coverageSamples": Limits.coverageSamples,
            "supportCellsPerFrame": Limits.supportCellsPerFrame,
            "meshVertices": Limits.vertices, "meshTriangles": Limits.faces,
            "meshTrianglesPerPrimitive": Limits.facesPerPrimitive,
            "jpegBytes": Limits.photoBytes, "nativeImageMaxDimension": Limits.nativeDimension,
            "depthMaxDimension": Limits.depthDimension, "textureMaxDimension": Limits.textureDimension,
            "totalTextureBytes": Limits.totalTextureBytes, "totalTexturePixels": Limits.totalTexturePixels,
            "totalPoints": Limits.totalPoints,
            "pointsPerFrame": Limits.pointsPerFrame, "maximumDepthMeters": Int(Limits.maxDepth),
            "minimumConfidence": Int(Limits.minConfidence)
        ]
    }

    static func compile(
        raw: URL, mesh: URL, output: URL, admit: ((RGBDKeyframe) -> RGBDKeyframe?)? = nil,
        requireDepthSupport: Bool = false,
        progress: @escaping @Sendable (Double, String) -> Void
    ) throws {
        let start = ProcessInfo.processInfo.systemUptime
        let allFiles = try FileManager.default.contentsOfDirectory(at: raw, includingPropertiesForKeys: nil)
            .filter { url in
                let stem = url.deletingPathExtension().lastPathComponent
                return url.pathExtension == "json" && !stem.isEmpty && stem.utf8.allSatisfy { (48...57).contains($0) }
            }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var summary = Summary(availableKeyframes: allFiles.count)
        // Exclude unknown coordinate epochs before sampling, so they cannot displace admitted views.
        var accepted = [URL: RGBDKeyframe]()
        if let admit {
            for url in allFiles {
                try Task.checkCancellation()
                guard let record = try? JSONDecoder().decode(RGBDKeyframe.self, from: read(url, limit: 64 * 1024)),
                      Int(url.deletingPathExtension().lastPathComponent) == record.id,
                      let admitted = admit(record) else { continue }
                accepted[url] = admitted
            }
        }
        let files = admit == nil ? allFiles : allFiles.filter { accepted[$0] != nil }
        summary.admittedKeyframes = files.count
        func frameFor(_ url: URL) throws -> Frame {
            let record = try accepted[url] ?? JSONDecoder().decode(RGBDKeyframe.self, from: read(url, limit: 64 * 1024))
            return try Frame(record: record, raw: raw, conservativeMask: requireDepthSupport)
        }
        let working = output.appendingPathComponent(".work-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: working, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: working) }

        progress(0.02, "Reading measured mesh")
        let geometry: Mesh
        do {
            geometry = try loadMesh(mesh)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            summary.failures.append("Mesh: \(error)")
            geometry = Mesh()
        }
        summary.meshVertices = geometry.vertices.count
        summary.meshTriangles = geometry.faces.count
        summary.rejectedMeshFaces = geometry.rejectedFaces
        let candidates = try coverageCandidates(files, mesh: geometry, load: frameFor, progress: progress)
        let selectionCount = min(Limits.keyframes, candidates.count)
        summary.selectedKeyframes = selectionCount
        summary.coverageCandidateKeyframes = candidates.first?.coverage.isEmpty == false ? candidates.count : 0
        var assignments = Array(repeating: Assignment(), count: geometry.faces.count)
        var supported = Array(repeating: false, count: requireDepthSupport ? geometry.faces.count : 0)
        var budgetLimitedFrames = 0
        var textureSources = Array<TextureSource?>(repeating: nil, count: selectionCount)
        var unselected = Array(candidates.indices)
        var covered = Array(repeating: UInt64(0), count: candidates.first?.coverage.count ?? 0)
        var viewDistances = Array(repeating: Float.infinity, count: candidates.count)
        let pointBudget = min(Limits.pointsPerFrame, Limits.totalPoints / max(1, selectionCount))
        // Stream vertex records first so the final PLY header can contain the exact count.
        let pointBody = working.appendingPathComponent("points.bin")
        let points = try createFile(pointBody)
        defer { try? points.close() }

        for index in 0..<selectionCount {
            try Task.checkCancellation()
            progress(0.27 + 0.53 * Double(index) / Double(selectionCount),
                     "Projecting photo \(index + 1) of \(selectionCount)")
            let choice = bestCandidate(candidates, unselected: unselected, covered: covered,
                                       viewDistances: viewDistances)
            let candidateIndex = unselected.remove(at: choice)
            let candidate = candidates[candidateIndex]
            // Each autorelease pool owns at most one decoded photo and its CPU bitmap.
            let cloud: (data: Data, count: Int)
            do {
                cloud = try autoreleasepool {
                    let frame = try frameFor(candidate.metadata)
                    let projected = geometry.vertices.map { frame.camera.project($0) }
                    // A usable depth map can verify gray geometry even when its JPEG cannot be decoded.
                    var verified: [Bool] = []
                    if requireDepthSupport && !geometry.faces.isEmpty {
                        verified = try verifyFaces(geometry, projected: projected, frame: frame, supported: &supported,
                                                   budgetLimitedFrames: &budgetLimitedFrames)
                    }
                    let source = try TextureSource(frame: frame, raw: raw)
                    let photo = try source.image(maxDimension: Limits.colorSampleDimension)
                    let cloud = try pointRecords(frame: frame, photo: photo, budget: pointBudget)
                    if !geometry.faces.isEmpty {
                        let quality = try imageQuality(photo)
                        try assignFaces(geometry, projectedVertices: projected, verified: verified, frame: frame,
                                        index: Int32(index), imageQuality: quality, assignments: &assignments)
                        textureSources[index] = source
                    }
                    if frame.confidence == nil { summary.framesWithoutConfidence += 1 }
                    if frame.peopleAtDepthResolution != nil { summary.framesWithPeopleMask += 1 }
                    return cloud
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                summary.failures.append("Frame \(candidate.metadata.lastPathComponent): \(error)")
                continue
            }
            for word in covered.indices { covered[word] |= candidate.coverage[word] }
            for remaining in unselected {
                let order = Float(abs(candidateIndex - remaining)) / Float(candidates.count)
                var distance = order
                if let a = candidate.camera, let b = candidates[remaining].camera {
                    let delta = a.origin - b.origin
                    distance = min(4, sqrt(dot(delta, delta))) + 2 * (1 - min(1, max(-1, dot(a.z, b.z)))) + 0.05 * order
                }
                viewDistances[remaining] = min(viewDistances[remaining], distance)
            }
            try points.write(contentsOf: cloud.data)
            summary.pointCount += cloud.count
            summary.usableKeyframes += 1
        }
        try points.close()
        try Task.checkCancellation()
        let retained = requireDepthSupport ? supported.lazy.filter { $0 }.count : geometry.faces.count
        if requireDepthSupport {
            summary.depthSupportedTriangles = retained
            summary.suppressedTriangles = geometry.faces.count - retained
            summary.supportBudgetLimitedFrames = budgetLimitedFrames
        } else {
            summary.untexturedTriangles = geometry.faces.count
        }
        if assignments.contains(where: { $0.frame >= 0 }) {
            progress(0.81, "Reducing seams between photos")
            summary.seamAdjustedTriangles = try reduceSeams(geometry, assignments: &assignments)
            progress(0.82, "Writing textured room model")
            let counts = try writeGLB(geometry, assignments: assignments, supported: supported, sources: textureSources,
                                      working: working, output: output.appendingPathComponent("Room.glb"))
            summary.texturedTriangles = counts.textured
            summary.untexturedTriangles = retained - counts.textured
            summary.embeddedTextures = counts.frameIDs.count
            summary.embeddedFrameIDs = counts.frameIDs
            summary.embeddedTexturePixels = counts.texturePixels
            summary.projectedTexelsPerMeter = sqrt(counts.projectedTexels / counts.texturedArea)
            summary.glbGeometryBytes = counts.geometryBytes
            summary.texturedAreaFraction = min(1, counts.texturedArea / geometry.area)
            summary.outputs.append("Room.glb")
        }
        if summary.pointCount > 0 {
            progress(0.94, "Writing colored depth points")
            try writePLY(count: summary.pointCount, body: pointBody, output: output.appendingPathComponent("Depth.ply"))
            summary.outputs.append("Depth.ply")
        }
        if requireDepthSupport {
            // A retry into a reused output directory must not expose an earlier, unfiltered artifact.
            for name in ["Room.glb", "Depth.ply"] where !summary.outputs.contains(name) {
                let stale = output.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: stale.path) { try FileManager.default.removeItem(at: stale) }
            }
        }
        summary.elapsedSeconds = ProcessInfo.processInfo.systemUptime - start
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(summary).write(to: output.appendingPathComponent("summary.json"), options: .atomic)
        guard !summary.outputs.isEmpty else { throw Failure.noMeasuredOutput }
        progress(1, "Photo processing complete")
    }

    private static func evenlySpaced(_ files: [URL], limit: Int) -> [URL] {
        guard files.count > limit else { return files }
        return (0..<limit).map { files[$0 * (files.count - 1) / (limit - 1)] }
    }

    private static func sampleMesh(_ mesh: Mesh) throws -> [CoverageSample] {
        let interval = mesh.area / Double(Limits.coverageSamples)
        var samples: [CoverageSample] = []
        samples.reserveCapacity(Limits.coverageSamples)
        var cumulative = 0.0
        // One sample per equal-area interval. Large triangles can represent multiple intervals.
        for (index, face) in mesh.faces.enumerated() {
            if index.isMultiple(of: 16_384) { try Task.checkCancellation() }
            let a = mesh.vertices[Int(face.indices.x)]
            let b = mesh.vertices[Int(face.indices.y)]
            let c = mesh.vertices[Int(face.indices.z)]
            cumulative += area(a, b, c)
            while samples.count < Limits.coverageSamples,
                  (Double(samples.count) + 0.5) * interval <= cumulative {
                samples.append(CoverageSample(a: a, b: b, c: c, normal: face.normal))
            }
        }
        return samples
    }

    private static func coverageCandidates(
        _ files: [URL], mesh: Mesh, load: (URL) throws -> Frame, progress: @escaping @Sendable (Double, String) -> Void
    ) throws -> [CoverageCandidate] {
        guard files.count > Limits.keyframes, !mesh.faces.isEmpty else {
            return evenlySpaced(files, limit: Limits.keyframes).map { CoverageCandidate(metadata: $0, camera: nil, coverage: []) }
        }
        progress(0.05, "Checking recorded views for mesh coverage")
        let samples = try sampleMesh(mesh)
        let shortlist = evenlySpaced(files, limit: Limits.coverageCandidates)
        return try shortlist.enumerated().map { index, metadata in
            try Task.checkCancellation()
            if index.isMultiple(of: 32) {
                progress(0.05 + 0.22 * Double(index) / Double(shortlist.count),
                         "Checking recorded views for mesh coverage")
            }
            // Keep only one packed coverage mask per frame. No image decoding in this pass.
            return autoreleasepool {
                var coverage = Array(repeating: UInt64(0), count: (samples.count + 63) / 64)
                let frame = try? load(metadata)
                if let frame {
                    for (i, sample) in samples.enumerated() {
                        let a = frame.camera.project(sample.a)
                        let b = frame.camera.project(sample.b)
                        let c = frame.camera.project(sample.c)
                        guard visible(a), visible(b), visible(c) else { continue }
                        let facing = (sample.a + sample.b + sample.c) / 3 - frame.camera.origin
                        if faceScore(a, b, c, normal: sample.normal, facing: facing, hasConfidence: frame.confidence != nil) > 0,
                           agrees(a, b, c, frame: frame) {
                            coverage[i / 64] |= UInt64(1) << (i % 64)
                        }
                    }
                }
                return CoverageCandidate(metadata: metadata, camera: frame?.camera, coverage: coverage)
            }
        }
    }

    private static func bestCandidate(
        _ candidates: [CoverageCandidate], unselected: [Int], covered: [UInt64], viewDistances: [Float]
    ) -> Int {
        guard !covered.isEmpty else { return 0 }
        var best = 0
        var bestGain = -1
        for (index, candidate) in unselected.enumerated() {
            let mask = candidates[candidate].coverage
            var gain = 0
            for word in covered.indices { gain += (mask[word] & ~covered[word]).nonzeroBitCount }
            // Prioritize unseen measured surface. Break ties with a different viewing position or direction.
            if gain > bestGain || (gain == bestGain && viewDistances[candidate] > viewDistances[unselected[best]]) {
                best = index
                bestGain = gain
            }
        }
        return best
    }

    private static func rawFile(_ name: String, in raw: URL) throws -> URL {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\"),
              !name.utf8.contains(0) else {
            throw Failure.invalidFile
        }
        return raw.appendingPathComponent(name)
    }

    static func read(_ url: URL, limit: Int) throws -> Data {
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true,
              let size = properties.fileSize, size <= limit else {
            throw Failure.invalidFile
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count <= limit else { throw Failure.invalidFile }
        return data
    }

    private static func loadMesh(_ url: URL) throws -> Mesh {
        guard FileManager.default.fileExists(atPath: url.path) else { return Mesh() }
        let data = try read(url, limit: Limits.meshBytes)
        var mesh = Mesh()
        // MeshExport emits one vertex or triangle per line with absolute, 1-based indices.
        try data.withUnsafeBytes { bytes in
            let bytes = bytes.bindMemory(to: UInt8.self)
            var cursor = 0
            var nextCancellationCheck = 0
            while cursor < bytes.count {
                if cursor >= nextCancellationCheck {
                    try Task.checkCancellation()
                    nextCancellationCheck = cursor + 256 * 1024
                }
                let start = cursor
                while cursor < bytes.count && bytes[cursor] != 10 { cursor += 1 }
                let line = bytes[start..<cursor]
                cursor += 1
                guard line.count >= 2, line[1 + start] == 32 else { continue }
                switch line[start] {
                case 118:
                    guard mesh.vertices.count < Limits.vertices else { throw Failure.meshLimit }
                    let fields = String(decoding: line, as: UTF8.self).split(maxSplits: 4, whereSeparator: \.isWhitespace)
                    if fields.count >= 4, let x = Float(fields[1]), let y = Float(fields[2]), let z = Float(fields[3]) {
                        mesh.vertices.append(Vector(x, y, z))
                    } else {
                        mesh.vertices.append(Vector(repeating: .nan))
                    }
                case 102:
                    let fields = String(decoding: line, as: UTF8.self).split(maxSplits: 4, whereSeparator: \.isWhitespace)
                    guard fields.count == 4, let a = Int(fields[1]), let b = Int(fields[2]), let c = Int(fields[3]),
                          a > 0, b > 0, c > 0,
                          a <= mesh.vertices.count, b <= mesh.vertices.count, c <= mesh.vertices.count else {
                        mesh.rejectedFaces += 1
                        continue
                    }
                    let normal = cross(mesh.vertices[b - 1] - mesh.vertices[a - 1],
                                       mesh.vertices[c - 1] - mesh.vertices[a - 1])
                    let squared = dot(normal, normal)
                    guard squared.isFinite, squared > 0 else {
                        mesh.rejectedFaces += 1
                        continue
                    }
                    guard mesh.faces.count < Limits.faces else { throw Failure.meshLimit }
                    let indices = SIMD3(UInt32(a - 1), UInt32(b - 1), UInt32(c - 1))
                    let length = sqrt(squared)
                    mesh.faces.append(Face(indices: indices, normal: normal / length))
                    mesh.area += Double(length) * 0.5
                default:
                    continue
                }
            }
        }
        return mesh
    }

    private static func dot(_ a: Vector, _ b: Vector) -> Float {
        a.x * b.x + a.y * b.y + a.z * b.z
    }

    private static func cross(_ a: Vector, _ b: Vector) -> Vector {
        Vector(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
    }

    private static func visible(_ p: Vector) -> Bool {
        p.z > 0 && p.x >= 0 && p.x < 1 && p.y >= 0 && p.y < 1
    }

    private static func area(_ a: Vector, _ b: Vector, _ c: Vector) -> Double {
        let normal = cross(b - a, c - a)
        return Double(sqrt(dot(normal, normal))) * 0.5
    }

    /// Test a whole face in a single admitted view. Disjoint observations on opposite sides of
    /// a depth discontinuity must not jointly authorize a triangle spanning the gap.
    private static func verifyFaces(
        _ mesh: Mesh, projected: [Vector], frame: Frame, supported: inout [Bool], budgetLimitedFrames: inout Int
    ) throws -> [Bool] {
        let width = frame.record.depthWidth, height = frame.record.depthHeight
        let depths = (0..<(width * height)).map { frame.measuredDepth(at: $0) }
        var verified = Array(repeating: false, count: mesh.faces.count)
        var remainingCells = Limits.supportCellsPerFrame
        var budgetLimited = false
        for (i, face) in mesh.faces.enumerated() {
            if i.isMultiple(of: 16_384) { try Task.checkCancellation() }
            let ia = Int(face.indices.x), ib = Int(face.indices.y), ic = Int(face.indices.z)
            let a = projected[ia], b = projected[ib], c = projected[ic]
            guard visible(a), visible(b), visible(c) else { continue }
            let facing = (mesh.vertices[ia] + mesh.vertices[ib] + mesh.vertices[ic]) / 3 - frame.camera.origin
            let incidence = dot(face.normal, facing)
            guard incidence * incidence >= 0.25 * dot(facing, facing) else { continue } // within 60° of the normal
            guard footprintAgrees(a, b, c, width: width, height: height, depths: depths,
                                  remainingCells: &remainingCells, budgetLimited: &budgetLimited) else { continue }
            verified[i] = true
            supported[i] = true
        }
        if budgetLimited { budgetLimitedFrames += 1 }
        return verified
    }

    private static func footprintAgrees(
        _ a: Vector, _ b: Vector, _ c: Vector, width: Int, height: Int, depths: [Float],
        remainingCells: inout Int, budgetLimited: inout Bool
    ) -> Bool {
        func matches(_ measured: Float, _ expected: Float) -> Bool {
            measured > 0 && expected >= 0.1 && expected <= Limits.maxDepth
                && abs(measured - expected) <= min(0.04, max(0.02, 0.01 * expected))
        }
        func depthPixel(_ p: Vector) -> SIMD2<Float> { SIMD2(p.x * Float(width), p.y * Float(height)) }
        let p = depthPixel(a), q = depthPixel(b), r = depthPixel(c)
        guard matches(depths[Int(p.y) * width + Int(p.x)], a.z),
              matches(depths[Int(q.y) * width + Int(q.x)], b.z),
              matches(depths[Int(r.y) * width + Int(r.x)], c.z) else { return false }
        let minX = Int(min(p.x, q.x, r.x)), maxX = Int(max(p.x, q.x, r.x))
        let minY = Int(min(p.y, q.y, r.y)), maxY = Int(max(p.y, q.y, r.y))
        let cells = (maxX - minX + 1) * (maxY - minY + 1)
        if cells == 1 { return true } // all triangle depths lie between the three checked depths
        guard cells <= remainingCells else {
            budgetLimited = true
            return false
        }
        let pq = q - p, pr = r - p
        let det = pq.x * pr.y - pq.y * pr.x
        guard abs(det) > 0.000001 else { return false }
        remainingCells -= cells
        // Barycentric weights vary linearly across the depth image. Expand each edge
        // by half a cell to visit even partly covered mask, confidence and depth pixels.
        let dx = Vector(pq.y - pr.y, pr.y, -pq.y) / det
        let dy = Vector(pr.x - pq.x, -pr.x, pq.x) / det
        let slack = Vector(abs(dx.x) + abs(dy.x), abs(dx.y) + abs(dy.y), abs(dx.z) + abs(dy.z)) * 0.5
        let inverseDepth = Vector(1 / a.z, 1 / b.z, 1 / c.z)
        for y in minY...maxY {
            let row = Vector(1, 0, 0) + (Float(y) + 0.5 - p.y) * dy
            for x in minX...maxX {
                let weights = row + (Float(x) + 0.5 - p.x) * dx
                if weights.x < -slack.x || weights.y < -slack.y || weights.z < -slack.z { continue }
                // ARKit stores optical Z. Its reciprocal interpolates linearly in screen space.
                let expected = 1 / dot(weights, inverseDepth)
                if !matches(depths[y * width + x], expected) { return false }
            }
        }
        return true
    }

    private static func assignFaces(
        _ mesh: Mesh, projectedVertices: [Vector], verified: [Bool], frame: Frame, index: Int32,
        imageQuality: Float, assignments: inout [Assignment]
    ) throws {
        for (i, face) in mesh.faces.enumerated() {
            if i.isMultiple(of: 16_384) { try Task.checkCancellation() }
            if !verified.isEmpty && !verified[i] { continue }
            let ia = Int(face.indices.x)
            let ib = Int(face.indices.y)
            let ic = Int(face.indices.z)
            let a = projectedVertices[ia]
            let b = projectedVertices[ib]
            let c = projectedVertices[ic]
            guard visible(a), visible(b), visible(c) else { continue }
            let center = (mesh.vertices[ia] + mesh.vertices[ib] + mesh.vertices[ic]) / 3
            // The same face occupies more source pixels in a closer, higher-detail view.
            let uvArea = abs((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x))
            let sourcePixels = uvArea * frame.camera.imageWidth * frame.camera.imageHeight
            let score = sqrt(sourcePixels) * imageQuality *
                faceScore(a, b, c, normal: face.normal, facing: center - frame.camera.origin,
                          hasConfidence: frame.confidence != nil)
            guard score > assignments[i].alternativeScore, agrees(a, b, c, frame: frame) else { continue }
            if score > assignments[i].score {
                assignments[i].alternative = assignments[i].frame
                assignments[i].alternativeScore = assignments[i].score
                assignments[i].frame = index
                assignments[i].score = score
            } else {
                assignments[i].alternative = index
                assignments[i].alternativeScore = score
            }
        }
    }

    /// A small triangle at a photo boundary can agree with either view. Prefer a neighboring
    /// material only when that view independently passed all depth checks and nearly tied for detail.
    private static func reduceSeams(_ mesh: Mesh, assignments: inout [Assignment]) throws -> Int {
        struct Vote {
            var frame: Int32 = -1
            var balance: Int32 = 0
        }
        var votes = Array(repeating: Vote(), count: mesh.vertices.count)
        for (index, face) in mesh.faces.enumerated() {
            if index.isMultiple(of: 16_384) { try Task.checkCancellation() }
            let frame = assignments[index].frame
            guard frame >= 0 else { continue }
            for corner in 0..<3 {
                let vertex = Int(face.indices[corner])
                if votes[vertex].balance == 0 { votes[vertex].frame = frame }
                votes[vertex].balance += votes[vertex].frame == frame ? 1 : -1
            }
        }
        var changed = 0
        for (index, face) in mesh.faces.enumerated() {
            if index.isMultiple(of: 16_384) { try Task.checkCancellation() }
            let assignment = assignments[index]
            guard assignment.alternative >= 0, assignment.alternativeScore >= 0.92 * assignment.score else { continue }
            var matching = 0
            for corner in 0..<3 {
                let vote = votes[Int(face.indices[corner])]
                if vote.balance >= 2, vote.frame == assignment.alternative { matching += 1 }
            }
            if matching >= 2 {
                assignments[index].frame = assignment.alternative
                changed += 1
            }
        }
        return changed
    }

    private static func faceScore(
        _ a: Vector, _ b: Vector, _ c: Vector, normal: Vector, facing: Vector, hasConfidence: Bool
    ) -> Float {
        let ab = b - a
        let ac = c - a
        guard abs(ab.x * ac.y - ab.y * ac.x) > 0.00000001 else { return 0 }
        let distance = sqrt(dot(facing, facing))
        guard distance.isFinite, distance > 0 else { return 0 }
        let cosine = abs(dot(normal, facing)) / distance
        guard cosine >= 0.25 else { return 0 }
        let abc = (a * a.z + b * b.z + c * c.z) / (a.z + b.z + c.z)
        let radial = abs(abc.x - 0.5) + abs(abc.y - 0.5)
        let score = cosine * (1 - 0.4 * radial) / (1 + 0.2 * distance)
        return hasConfidence ? score : score * 0.8
    }

    private static func agrees(_ a: Vector, _ b: Vector, _ c: Vector, frame: Frame) -> Bool {
        guard frame.agrees(a), frame.agrees(b), frame.agrees(c),
              frame.agrees(middle(a, b)), frame.agrees(middle(b, c)), frame.agrees(middle(c, a)) else { return false }
        let abc = (a * a.z + b * b.z + c * c.z) / (a.z + b.z + c.z)
        return frame.agrees(Vector(abc.x, abc.y, (a.z + b.z + c.z) / 3))
    }

    private static func middle(_ a: Vector, _ b: Vector) -> Vector {
        let weighted = (a * a.z + b * b.z) / (a.z + b.z)
        return Vector(weighted.x, weighted.y, (a.z + b.z) / 2)
    }

    private struct TextureSource {
        let id: Int
        let camera: Camera
        let url: URL

        init(frame: Frame, raw: URL) throws {
            id = frame.record.id
            camera = frame.camera
            url = try rawFile(frame.record.imageFile, in: raw)
        }

        func image(maxDimension: Int) throws -> CGImage {
            let jpeg = try read(url, limit: Limits.photoBytes)
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(jpeg as CFData, options),
                  CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
                  properties[kCGImagePropertyPixelWidth as String] as? Int == Int(camera.imageWidth),
                  properties[kCGImagePropertyPixelHeight as String] as? Int == Int(camera.imageHeight),
                  let photo = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: false,
                kCGImageSourceThumbnailMaxPixelSize: maxDimension,
                kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary) else { throw Failure.invalidImage }
            return photo
        }
    }

    /// A bounded tie-breaker for comparably resolved views. Sharp edges retain more of their
    /// second derivative than motion-blurred edges; clipped blacks and whites lower the weight.
    private static func imageQuality(_ photo: CGImage) throws -> Float {
        let scale = min(1, 384 / Double(max(photo.width, photo.height)))
        let w = max(1, Int(Double(photo.width) * scale))
        let h = max(1, Int(Double(photo.height) * scale))
        guard let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                     space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let p = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { throw Failure.invalidImage }
        guard w >= 3, h >= 3 else { return 1 }
        bitmap.interpolationQuality = .high
        bitmap.draw(photo, in: CGRect(x: 0, y: 0, width: w, height: h))
        var clipped = 0, gradient = 0, curvature = 0
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let i = y * w + x
                let c = Int(p[i]), l = Int(p[i - 1]), r = Int(p[i + 1])
                let t = Int(p[i - w]), b = Int(p[i + w])
                if c < 12 || c > 248 { clipped += 1 }
                gradient += abs(c - l) + abs(c - t)
                curvature += abs(2 * c - l - r) + abs(2 * c - t - b)
            }
        }
        let sharp = min(1, Float(curvature) / Float(max(1, gradient)))
        let clipping = Float(clipped) / Float((w - 2) * (h - 2))
        return (0.8 + 0.2 * sharp) * (1 - 0.35 * clipping)
    }

    /// Keep disconnected surface patches from spending the texture budget on the empty space between them.
    /// Each triangle belongs to one region, including triangles that cross a grid boundary.
    private struct PhotoLayout {
        static let columns = 64
        static let rows = 32
        struct Region {
            let source: CGRect    // Native photo pixels, top-left origin, including the filtering gutter.
            let destination: CGPoint
        }
        let imageSize: SIMD2<Float>
        let size: CGSize
        let regions: [Region]
        let faceRegions: [UInt16]
        var pixels: Int { Int(size.width) * Int(size.height) }

        init(source: TextureSource, mesh: Mesh, faces: [UInt32]) throws {
            let camera = source.camera
            imageSize = SIMD2(camera.imageWidth, camera.imageHeight)
            let width = CGFloat(camera.imageWidth), height = CGFloat(camera.imageHeight)
            let photoRect = CGRect(x: 0, y: 0, width: width, height: height)
            var bounds = Array(repeating: CGRect.null, count: Self.columns * Self.rows)
            var tiles: [UInt16] = []
            tiles.reserveCapacity(faces.count)
            for (i, face) in faces.enumerated() {
                if i.isMultiple(of: 16_384) { try Task.checkCancellation() }
                let ids = mesh.faces[Int(face)].indices
                let a = camera.project(mesh.vertices[Int(ids.x)])
                let b = camera.project(mesh.vertices[Int(ids.y)])
                let c = camera.project(mesh.vertices[Int(ids.z)])
                let center = (a + b + c) / 3
                let col = min(Self.columns - 1, Int(center.x * Float(Self.columns)))
                let row = min(Self.rows - 1, Int(center.y * Float(Self.rows)))
                let tile = row * Self.columns + col
                let x = CGFloat(min(a.x, b.x, c.x)) * width, y = CGFloat(min(a.y, b.y, c.y)) * height
                let right = CGFloat(max(a.x, b.x, c.x)) * width, bottom = CGFloat(max(a.y, b.y, c.y)) * height
                bounds[tile] = bounds[tile].union(CGRect(x: x, y: y, width: right - x, height: bottom - y))
                tiles.append(UInt16(tile))
            }
            // Merge neighboring tiles when drawing their shared rectangle takes less space
            // than separate patches. This avoids both gaps on dense faces and oversized crops on thin objects.
            let cellCount = Self.columns * Self.rows
            var boxes = Array(repeating: CGRect.null, count: cellCount * 2)
            var split = Array(repeating: false, count: boxes.count)
            func arrange(_ id: Int, x: Int, y: Int, w: Int, h: Int) -> CGFloat {
                if w == 1 && h == 1 {
                    let box = bounds[y * Self.columns + x]
                    guard !box.isNull else { return 0 }
                    let rect = box.integral.insetBy(dx: -4, dy: -4).intersection(photoRect)
                    boxes[id] = rect
                    return rect.width * rect.height
                }
                let dx = w >= h ? w / 2 : 0, dy = w < h ? h / 2 : 0
                let childW = w - dx, childH = h - dy
                let left = arrange(2 * id, x: x, y: y, w: childW, h: childH)
                let right = arrange(2 * id + 1, x: x + dx, y: y + dy, w: childW, h: childH)
                let rect = boxes[2 * id].union(boxes[2 * id + 1]); boxes[id] = rect
                guard !rect.isNull else { return 0 }
                let area = rect.width * rect.height
                split[id] = left + right < area * 0.92
                return split[id] ? left + right : area
            }
            _ = arrange(1, x: 0, y: 0, w: Self.columns, h: Self.rows)
            guard !boxes[1].isNull else { throw Failure.invalidImage }
            let whole = boxes[1].insetBy(dx: -4, dy: -4).intersection(photoRect)
            var tileToRegion = Array(repeating: UInt16(0), count: cellCount)
            var pieces: [CGRect] = []
            func collect(_ id: Int, x: Int, y: Int, w: Int, h: Int) {
                guard !boxes[id].isNull else { return }
                if split[id] {
                    let dx = w >= h ? w / 2 : 0, dy = w < h ? h / 2 : 0
                    collect(2 * id, x: x, y: y, w: w - dx, h: h - dy)
                    collect(2 * id + 1, x: x + dx, y: y + dy, w: w - dx, h: h - dy)
                } else {
                    let index = UInt16(pieces.count)
                    for row in y..<(y + h) {
                        for column in x..<(x + w) { tileToRegion[row * Self.columns + column] = index }
                    }
                    pieces.append(boxes[id])
                }
            }
            collect(1, x: 0, y: 0, w: Self.columns, h: Self.rows)
            var packed = [Region(source: whole, destination: .zero)]
            var packedSize = whole.size
            if pieces.count > 1 {
                // Shelf packing with descending heights. Try a few widths, keeping a single rectangle if cheaper.
                let order = pieces.indices.sorted { pieces[$0].height > pieces[$1].height }
                let widest = pieces.map(\.width).max() ?? 1
                let area = pieces.reduce(CGFloat.zero) { $0 + $1.width * $1.height }
                for widthScale: CGFloat in [0.8, 1, 1.25] {
                    let rowWidth = max(widest, ceil(sqrt(area) * widthScale))
                    var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
                    var regions = Array(repeating: packed[0], count: pieces.count)
                    for index in order {
                        let rect = pieces[index]
                        if x > 0, x + rect.width > rowWidth { x = 0; y += rowHeight; rowHeight = 0 }
                        regions[index] = Region(source: rect, destination: CGPoint(x: x, y: y))
                        x += rect.width
                        maxX = max(maxX, x)
                        rowHeight = max(rowHeight, rect.height)
                    }
                    let h = y + rowHeight
                    if maxX * h < packedSize.width * packedSize.height * 0.99 {
                        packed = regions
                        packedSize = CGSize(width: maxX, height: h)
                    }
                }
            }
            size = packedSize
            regions = packed
            faceRegions = packed.count == 1 ? [] : tiles.map { tileToRegion[Int($0)] }
        }

        func regionIndex(for face: Int) -> UInt16 { faceRegions.isEmpty ? 0 : faceRegions[face] }

        func uv(_ p: Vector, region index: Int) -> SIMD2<Float> {
            let region = regions[index]
            let offset = SIMD2(Float(region.destination.x - region.source.minX), Float(region.destination.y - region.source.minY))
            return (SIMD2(p.x, p.y) * imageSize + offset) / SIMD2(Float(size.width), Float(size.height))
        }
    }

    private struct TextureCrop {
        let width, height: Int
        let jpeg: Data
    }

    private static func cropTexture(_ source: TextureSource, layout: PhotoLayout,
                                    byteBudget: Int, pixelBudget: Int) throws -> TextureCrop {
        let nativeLongEdge = max(source.camera.imageWidth, source.camera.imageHeight)
        let layoutLongEdge = max(layout.size.width, layout.size.height)
        var scale = min(1, sqrt(CGFloat(pixelBudget) / CGFloat(layout.pixels)),
                        CGFloat(Limits.textureDimension) / layoutLongEdge)
        while true {
            try Task.checkCancellation()
            let w = max(1, Int(layout.size.width * scale)), h = max(1, Int(layout.size.height * scale))
            let crop = try autoreleasepool { () throws -> TextureCrop in
                let image = try source.image(maxDimension: min(Int(nativeLongEdge), Limits.sourceDecodeDimension))
                let sx = CGFloat(image.width) / CGFloat(source.camera.imageWidth)
                let sy = CGFloat(image.height) / CGFloat(source.camera.imageHeight)
                if sx == 1, sy == 1, layout.regions.count == 1, let sourceRect = layout.regions.first?.source,
                   sourceRect.width == CGFloat(w), sourceRect.height == CGFloat(h), let photo = image.cropping(to: sourceRect) {
                    return try TextureCrop(width: w, height: h, jpeg: encodeJPEG(photo))
                }
                guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                      let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: colorSpace,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Failure.invalidImage }
                bitmap.interpolationQuality = .high
                bitmap.setBlendMode(.copy)
                bitmap.setFillColor(gray: 0, alpha: 1)
                bitmap.fill(CGRect(x: 0, y: 0, width: w, height: h))
                bitmap.scaleBy(x: CGFloat(w) / layout.size.width, y: CGFloat(h) / layout.size.height)
                for region in layout.regions {
                    let reduced = region.source.applying(CGAffineTransform(scaleX: sx, y: sy)).integral
                        .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
                    guard let tile = image.cropping(to: reduced) else { throw Failure.invalidImage }
                    let dest = CGRect(x: region.destination.x, y: layout.size.height - region.destination.y - region.source.height,
                                      width: region.source.width, height: region.source.height)
                    if sx == 1, sy == 1 {
                        bitmap.draw(tile, in: dest)
                    } else {
                        // The decoder rounds crop bounds to pixels. Preserve the exact native-camera UV transform.
                        let rect = CGRect(x: dest.minX + reduced.minX / sx - region.source.minX,
                                          y: dest.maxY + region.source.minY - reduced.maxY / sy,
                                          width: reduced.width / sx, height: reduced.height / sy)
                        bitmap.saveGState()
                        bitmap.clip(to: dest)
                        bitmap.draw(tile, in: rect)
                        bitmap.restoreGState()
                    }
                }
                guard let atlas = bitmap.makeImage() else { throw Failure.invalidImage }
                return try TextureCrop(width: w, height: h, jpeg: encodeJPEG(atlas))
            }
            if crop.jpeg.count <= byteBudget && w * h <= pixelBudget { return crop }
            guard max(w, h) > 16 else { throw Failure.invalidImage }
            scale *= 0.75
        }
    }

    private static func encodeJPEG(_ photo: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw Failure.invalidImage
        }
        CGImageDestinationAddImage(destination, photo, [kCGImageDestinationLossyCompressionQuality: 0.93] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure.invalidImage }
        return data as Data
    }

    private static func pointRecords(frame: Frame, photo: CGImage, budget: Int) throws -> (data: Data, count: Int) {
        let photoWidth = photo.width
        let photoHeight = photo.height
        let bytesPerRow = photoWidth * 4
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: photoWidth, height: photoHeight,
                                     bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: colorSpace,
                                     bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue),
              let pixels = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { throw Failure.invalidImage }
        // Drawing a CGImage directly into a bitmap preserves the raster's first row at the top.
        bitmap.setBlendMode(.copy)
        bitmap.draw(photo, in: CGRect(x: 0, y: 0, width: photoWidth, height: photoHeight))

        let width = frame.record.depthWidth
        let height = frame.record.depthHeight
        var step = max(1, Int(ceil(sqrt(Double(width * height) / Double(budget)))))
        while ((width + step - 1) / step) * ((height + step - 1) / step) > budget { step += 1 }
        var result = Data()
        result.reserveCapacity(((width + step - 1) / step) * ((height + step - 1) / step) * 15)
        // Rotate the sampling grid between frames without exceeding the per-frame limit.
        let seed = UInt(bitPattern: frame.record.id)
        let xOffset = Int(seed % UInt(step))
        let yOffset = Int((seed / UInt(step)) % UInt(step))
        for row in stride(from: yOffset, to: height, by: step) {
            let v = (Float(row) + 0.5) / Float(height)
            let py = min(photoHeight - 1, Int(v * Float(photoHeight)))
            for column in stride(from: xOffset, to: width, by: step) {
                let depth = frame.measuredDepth(at: row * width + column)
                guard depth > 0 else { continue }
                let u = (Float(column) + 0.5) / Float(width)
                let world = frame.camera.unproject(u: u, v: v, depth: depth)
                guard world.x.isFinite, world.y.isFinite, world.z.isFinite else { continue }
                let px = min(photoWidth - 1, Int(u * Float(photoWidth)))
                let offset = py * bytesPerRow + px * 4
                appendWord(world.x.bitPattern, to: &result)
                appendWord(world.y.bitPattern, to: &result)
                appendWord(world.z.bitPattern, to: &result)
                result.append(pixels[offset])
                result.append(pixels[offset + 1])
                result.append(pixels[offset + 2])
            }
        }
        return (result, result.count / 15)
    }

    private static func writeGLB(
        _ mesh: Mesh, assignments: [Assignment], supported: [Bool], sources: [TextureSource?], working: URL, output: URL
    ) throws -> (textured: Int, frameIDs: [Int], geometryBytes: Int, texturedArea: Double,
                 texturePixels: Int, projectedTexels: Double) {
        var groups: [Int32: [UInt32]] = [:]
        for (index, assignment) in assignments.enumerated() {
            if !supported.isEmpty && !supported[index] { continue }
            groups[assignment.frame, default: []].append(UInt32(index))
        }
        let body = working.appendingPathComponent("glb.bin")
        let bin = try createFile(body)
        defer { try? bin.close() }
        var binaryLength = 0
        var views: [[String: Any]] = []
        var accessors: [[String: Any]] = []
        var images: [[String: Any]] = []
        var textures: [[String: Any]] = []
        var frameIDs: [Int] = []
        var materials: [[String: Any]] = []
        var primitives: [[String: Any]] = []
        var textured = 0
        var geometryBytes = 0
        var texturedArea = 0.0
        var projectedTexels = 0.0
        var texturePixels = 0
        var layouts: [Int32: PhotoLayout] = [:]
        var requestedPixels = 0
        for (index, faces) in groups where index >= 0 {
            guard let source = sources[Int(index)] else { throw Failure.invalidImage }
            let layout = try PhotoLayout(source: source, mesh: mesh, faces: faces)
            layouts[index] = layout
            requestedPixels += layout.pixels
        }
        // Reserve a small JPEG header allowance; distribute the remaining compressed bytes by packed area.
        let minimumBytes = 4096
        let sharedBytes = Limits.totalTextureBytes - minimumBytes * layouts.count
        let pixelRatio = min(1, Double(Limits.totalTexturePixels) / Double(max(1, requestedPixels)))
        let unmapped = UInt16.max
        var localIndex = Array(repeating: unmapped, count: mesh.vertices.count)
        var localRegion = Array(repeating: UInt16(0), count: mesh.vertices.count)

        func addView(_ data: Data, target: Int? = nil) throws -> Int {
            let padding = (4 - binaryLength % 4) % 4
            if padding > 0 { try bin.write(contentsOf: Data(repeating: 0, count: padding)) }
            binaryLength += padding
            var view: [String: Any] = ["buffer": 0, "byteOffset": binaryLength, "byteLength": data.count]
            if let target { view["target"] = target }
            try bin.write(contentsOf: data)
            binaryLength += data.count
            views.append(view)
            return views.count - 1
        }

        for frame in groups.keys.sorted() {
            try Task.checkCancellation()
            guard let faceIndices = groups[frame] else { continue }
            let textureSource = frame >= 0 ? sources[Int(frame)] : nil
            let layout = layouts[frame]
            var crop: TextureCrop?
            if let textureSource, let layout {
                let share = Int(Double(sharedBytes) * Double(layout.pixels) / Double(max(1, requestedPixels)))
                crop = try cropTexture(textureSource, layout: layout, byteBudget: min(Limits.photoBytes, minimumBytes + share),
                                       pixelBudget: max(1, Int(Double(layout.pixels) * pixelRatio)))
                frameIDs.append(textureSource.id)
            }
            var pbr: [String: Any] = ["metallicFactor": 0, "roughnessFactor": 1]
            if let crop {
                texturePixels += crop.width * crop.height
                images.append(["bufferView": try addView(crop.jpeg), "mimeType": "image/jpeg"])
                textures.append(["source": images.count - 1, "sampler": 0])
                pbr["baseColorTexture"] = ["index": textures.count - 1]
                textured += faceIndices.count
            } else {
                pbr["baseColorFactor"] = [0.42, 0.45, 0.49, 1.0]
            }
            let material = materials.count
            materials.append([
                "doubleSided": true, "pbrMetallicRoughness": pbr,
                "extensions": ["KHR_materials_unlit": [String: String]()]
            ])

            // Keep the working buffers small even when one material covers most of the room.
            // Index the original OBJ vertices within each batch. Material seams and batch
            // boundaries duplicate positions exactly, so neither opens cracks in the mesh.
            for start in stride(from: 0, to: faceIndices.count, by: Limits.facesPerPrimitive) {
                try Task.checkCancellation()
                let end = min(start + Limits.facesPerPrimitive, faceIndices.count)
                let cornerCount = (end - start) * 3
                var sourceVertices: [Int] = []
                var indices: [UInt16] = []
                var positions: [Float] = []
                var coordinates: [Float] = []
                sourceVertices.reserveCapacity(cornerCount)
                indices.reserveCapacity(cornerCount)
                positions.reserveCapacity(cornerCount * 3)
                if crop != nil { coordinates.reserveCapacity(cornerCount * 2) }
                var lower = Vector(repeating: .infinity)
                var upper = Vector(repeating: -.infinity)
                for offset in start..<end {
                    let corners = mesh.faces[Int(faceIndices[offset])].indices
                    let region = layout?.regionIndex(for: offset) ?? 0
                    for corner in 0..<3 {
                        let source = Int(corners[corner])
                        if localIndex[source] == unmapped || localRegion[source] != region {
                            localRegion[source] = region
                            localIndex[source] = UInt16(sourceVertices.count)
                            sourceVertices.append(source)
                            let p = mesh.vertices[source]
                            positions.append(p.x)
                            positions.append(p.y)
                            positions.append(p.z)
                            for axis in 0..<3 {
                                lower[axis] = min(lower[axis], p[axis])
                                upper[axis] = max(upper[axis], p[axis])
                            }
                            if let layout, let textureSource {
                                let projected = layout.uv(textureSource.camera.project(p), region: Int(region))
                                coordinates.append(projected.x)
                                coordinates.append(projected.y)
                            }
                        }
                        indices.append(localIndex[source])
                    }
                    if let crop {
                        texturedArea += area(mesh.vertices[Int(corners.x)], mesh.vertices[Int(corners.y)],
                                             mesh.vertices[Int(corners.z)])
                        func coord(_ corner: UInt32) -> SIMD2<Float> {
                            let offset = 2 * Int(localIndex[Int(corner)])
                            return SIMD2(coordinates[offset], coordinates[offset + 1])
                        }
                        let a = coord(corners.x), ab = coord(corners.y) - a, ac = coord(corners.z) - a
                        projectedTexels += Double(abs(ab.x * ac.y - ab.y * ac.x)) * Double(crop.width * crop.height) * 0.5
                    }
                }
                for source in sourceVertices { localIndex[source] = unmapped }

                // Supported Apple targets are little-endian, as required by glTF binary accessors.
                let positionsView = try positions.withUnsafeBytes { try addView(Data($0), target: 34962) }
                var attributes = ["POSITION": accessors.count]
                accessors.append([
                    "bufferView": positionsView, "componentType": 5126, "count": sourceVertices.count, "type": "VEC3",
                    "min": [lower.x, lower.y, lower.z], "max": [upper.x, upper.y, upper.z]
                ])
                if crop != nil {
                    let coordinatesView = try coordinates.withUnsafeBytes { try addView(Data($0), target: 34962) }
                    attributes["TEXCOORD_0"] = accessors.count
                    accessors.append(["bufferView": coordinatesView, "componentType": 5126,
                                      "count": sourceVertices.count, "type": "VEC2"])
                }
                let indexView = try indices.withUnsafeBytes { try addView(Data($0), target: 34963) }
                let indexAccessor = accessors.count
                accessors.append(["bufferView": indexView, "componentType": 5123, "count": cornerCount, "type": "SCALAR"])
                primitives.append(["attributes": attributes, "indices": indexAccessor, "material": material, "mode": 4])
                geometryBytes += (positions.count + coordinates.count) * 4 + indices.count * 2
            }
        }
        let padding = (4 - binaryLength % 4) % 4
        if padding > 0 { try bin.write(contentsOf: Data(repeating: 0, count: padding)) }
        try bin.close()

        var document: [String: Any] = [
            "asset": ["version": "2.0", "generator": "OpenWalkthrough"],
            "scene": 0, "scenes": [["nodes": [0]]], "nodes": [["mesh": 0]],
            "meshes": [["primitives": primitives]], "extensionsUsed": ["KHR_materials_unlit"],
            "materials": materials, "accessors": accessors, "bufferViews": views,
            "buffers": [["byteLength": binaryLength]]
        ]
        if !textures.isEmpty {
            document["images"] = images
            document["textures"] = textures
            document["samplers"] = [["magFilter": 9729, "minFilter": 9729, "wrapS": 33071, "wrapT": 33071]]
        }
        var json = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        json.append(Data(repeating: 32, count: (4 - json.count % 4) % 4))
        let length = UInt32(binaryLength + padding)
        var header = Data()
        appendWord(0x46546C67, to: &header)
        appendWord(2, to: &header)
        appendWord(28 + UInt32(json.count) + length, to: &header)
        appendWord(UInt32(json.count), to: &header)
        appendWord(0x4E4F534A, to: &header)
        header.append(json)
        appendWord(length, to: &header)
        appendWord(0x004E4942, to: &header)
        try writeContainer(header: header, body: body, to: output)
        return (textured, frameIDs, geometryBytes, texturedArea, texturePixels, projectedTexels)
    }

    private static func writePLY(count: Int, body: URL, output: URL) throws {
        let header = """
            ply
            format binary_little_endian 1.0
            comment World coordinates in meters, right-handed and Y-up
            element vertex \(count)
            property float x
            property float y
            property float z
            property uchar red
            property uchar green
            property uchar blue
            end_header

            """
        try writeContainer(header: Data(header.utf8), body: body, to: output)
    }

    private static func appendWord(_ word: UInt32, to data: inout Data) {
        var littleEndian = word.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }

    private static func createFile(_ url: URL) throws -> FileHandle {
        try Data().write(to: url)
        return try FileHandle(forWritingTo: url)
    }

    private static func writeContainer(header: Data, body: URL, to output: URL) throws {
        let source = try FileHandle(forReadingFrom: body)
        defer { try? source.close() }
        let destination = try createFile(output)
        defer { try? destination.close() }
        try destination.write(contentsOf: header)
        while let bytes = try source.read(upToCount: 256 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            try destination.write(contentsOf: bytes)
        }
        try destination.synchronize()
    }
}
