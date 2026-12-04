import Foundation
import simd

@main
struct StairStepDepthRegression {
    typealias V = SIMD3<Float>
    static let rises: [Float] = [0.15, 0.19, 0.16, 0.18, 0.17, 0.16, 0.15]
    static let runs: [Float] = [0.26, 0.31, 0.30, 0.27, 0.29, 0.28, 0.35]
    static let width = 256, height = 192

    static func footprint(start: Float, end: Float, bottom: Float, top: Float) -> StairEvidence.Stair {
        StairEvidence.Stair(id: UUID(), outline: [CGPoint(x: -0.55, y: Double(start)), CGPoint(x: 0.55, y: Double(start)),
                                                 CGPoint(x: 0.55, y: Double(end)), CGPoint(x: -0.55, y: Double(end))],
                            bottom: Double(bottom), top: Double(top))
    }

    /// Ray-cast actual tread tops and vertical fronts. The recorder stores camera-axis
    /// depth in millimetres, so distances along an unnormalised ray have exactly its on-disk units.
    static func frame(id: Int, eye: V, at target: V, raw: URL) throws -> RGBDKeyframe {
        let back = simd_normalize(eye - target), right = simd_normalize(simd_cross(V(0,1,0), back))
        let up = simd_cross(back, right)
        let pose: [Float] = [right.x,right.y,right.z,0, up.x,up.y,up.z,0, back.x,back.y,back.z,0, eye.x,eye.y,eye.z,1]
        let rec = RGBDKeyframe(id: id, timestamp: 10 + Double(id), imageWidth: width * 4, imageHeight: height * 4,
                               depthWidth: width, depthHeight: height, fx: 740, fy: 740,
                               cx: Float(width * 2) - 0.5, cy: Float(height * 2) - 0.5,
                               cameraToWorld: pose, imageFile: "\(id).jpg", depthFile: "\(id).depth", confidenceFile: "\(id).conf")
        let camera = try RoomPhotoCompiler.Camera(rec)
        var pixels = Data(repeating: 0, count: width * height * 2)
        var confidence = Data(repeating: 2, count: width * height)
        var state = UInt32(id + 1)
        var surfaces: [(front: Float, end: Float, bottom: Float, top: Float)] = []
        var z: Float = 0, y: Float = 0
        for i in rises.indices {
            surfaces.append((z, z + runs[i], y, y + rises[i]))
            z += runs[i]; y += rises[i]
        }
        for row in 0..<height {
            for col in 0..<width {
                let ray = camera.unproject(u: (Float(col) + 0.5)/Float(width), v: (Float(row) + 0.5)/Float(height), depth: 1) - eye
                var nearest = Float.infinity
                for surface in surfaces {
                    let h = (surface.top - eye.y) / ray.y, p = eye + ray * h
                    if h > 0 && abs(p.x) <= 0.55 && p.z >= surface.front && p.z <= surface.end { nearest = min(nearest, h) }
                    let v = (surface.front - eye.z) / ray.z, q = eye + ray * v
                    if v > 0 && abs(q.x) <= 0.55 && q.y >= surface.bottom && q.y <= surface.top { nearest = min(nearest, v) }
                }
                let h = -eye.y / ray.y, base = eye + ray * h
                if h > 0 && abs(base.x) <= 0.55 && base.z >= -0.24 && base.z <= 0 { nearest = min(nearest, h) }
                guard (0.1...5.0).contains(nearest) else { continue }
                state = state &* 1_664_525 &+ 1_013_904_223
                let jitterMM = Int((state >> 15) % 5) - 2
                let mm = UInt16(Int((nearest * 1000).rounded()) + jitterMM), i = (row * width + col) * 2
                if state % 47 == 0 { confidence[i / 2] = 0 }
                pixels[i] = UInt8(truncatingIfNeeded: mm); pixels[i+1] = UInt8(mm >> 8)
            }
        }
        try pixels.write(to: raw.appending(path: rec.depthFile))
        try confidence.write(to: raw.appending(path: rec.confidenceFile!))
        try write(rec, raw)
        return rec
    }

    static func write(_ frame: RGBDKeyframe, _ raw: URL) throws {
        try JSONEncoder().encode(frame).write(to: raw.appending(path: String(format: "%08d.json", frame.id)))
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let raw = root.appending(path: "raw")
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bounds = footprint(start: -0.24, end: runs.reduce(0,+), bottom: 0, top: rises.reduce(0,+))
        func measure(_ stair: StairEvidence.Stair = bounds, _ all: [StairEvidence.Stair]? = nil) throws -> [StairStepMeasurements.Step] {
            try StairStepDepth.measure(stair: stair, stairs: all ?? [bounds], raw: raw)
        }
        func check(_ ok: Bool, _ message: String) { precondition(ok, message) }
        check(try measure().isEmpty, "A saved staircase box alone has no measured steps")
        var frames = [RGBDKeyframe]()
        for pair in 0..<3 {
            for side in [-0.22 as Float, 0.22] {
                let z = Float(pair) * 0.58
                frames.append(try frame(id: frames.count, eye: V(side, 1.08 + 0.32 * Float(pair), -0.82 + z),
                                        at: V(0, 0.28 + 0.32 * Float(pair), 0.5 + z), raw: raw))
            }
        }
        let original = try measure()
        check(original.count >= 2, "Multiview ray-cast stairs should produce multiple individual rises")
        check(original.filter({ $0.treadRun != nil }).count >= 2, "Directly seen fronts should produce individual spacings")
        let measuredRuns = original.compactMap(\.treadRun).count
        let goings = original.compactMap(\.leadingEdgeGoing).count
        check(goings >= 1, "At least one going must be supported directly by both leading edges")
        var maxRiseError: Float = 0, maxRunError: Float = 0, maxGoingError: Float = 0
        var upperLevels = [Float](), level: Float = 0
        for rise in rises { level += rise; upperLevels.append(level) }
        for step in original {
            let i = upperLevels.indices.min { abs(upperLevels[$0] - step.upperElevation) < abs(upperLevels[$1] - step.upperElevation) }!
            check(abs(upperLevels[i] - step.upperElevation) < 0.012 && abs(step.riserHeight - rises[i]) < 0.012 && step.viewCount >= 2,
                  "Recovered rise or its elevation is wrong")
            maxRiseError = max(maxRiseError, abs(step.riserHeight - rises[i]))
            if let run = step.treadRun {
                maxRunError = max(maxRunError, abs(runs[i] - run))
                check(abs(runs[i] - run) < 0.012, "Recovered spacing must match this individual tread")
            }
            if let going = step.leadingEdgeGoing {
                maxGoingError = max(maxGoingError, abs(runs[i] - going))
                check(abs(runs[i] - going) < 0.025, "Independently bounded leading edges")
            }
        }
        let stacked = footprint(start: -0.24, end: runs.reduce(0,+), bottom: 3, top: 4.2)
        check(try measure(bounds, [stacked, bounds]).count == original.count, "Neighboring storey at same X/Z")
        check(try measure(stacked, [stacked, bounds]).isEmpty, "Wrong storey must not see the lower flight")
        let sameBox = footprint(start: -0.24, end: runs.reduce(0,+), bottom: 0, top: rises.reduce(0,+))
        check(try measure(bounds, [sameBox, bounds]).isEmpty, "Indistinguishable flights")
        let overlap = footprint(start: 1.43, end: 3, bottom: 0.59, top: 2)
        let partial = try measure(bounds, [bounds, overlap])
        check(!partial.isEmpty && partial.allSatisfy({ $0.upperElevation < 1.01 }), "Retain only the non-overlapping observations")
        check(try measure(sameBox).isEmpty, "Foreign selection")
        try LiveRegistrationBoundary(version: 1, lastTrustedFrameID: 0, firstSuspectFrameID: 1,
                                     previousTimestamp: 10, currentTimestamp: 11).write(in: root)
        check(try measure().isEmpty, "Untrusted views cannot corroborate the first trusted view")
        try FileManager.default.removeItem(at: root.appending(path: LiveRegistrationBoundary.filename))
        let confidences = try frames.map { try Data(contentsOf: raw.appending(path: $0.confidenceFile!)) }
        for frame in frames {
            try Data(repeating: 1, count: width * height).write(to: raw.appending(path: frame.confidenceFile!))
        }
        check(try measure().isEmpty, "Medium confidence is insufficient")
        var mask = Data(repeating: 0, count: width * height * 4)
        for row in 0..<height { for col in 0..<width { mask[(2 * row) * (2 * width) + 2 * col] = 255 } }
        try mask.write(to: raw.appending(path: "people.mask"))
        for var frame in frames {
            try confidences[frame.id].write(to: raw.appending(path: frame.confidenceFile!))
            frame.peopleMaskFile = "people.mask"; frame.peopleMaskWidth = 2 * width; frame.peopleMaskHeight = 2 * height
            try write(frame, raw)
        }
        check(try measure().isEmpty, "Fine-resolution off-center people mask")
        for var frame in frames { frame.cameraToWorld[12] += 12; try write(frame, raw) }
        check(try measure().isEmpty, "Original poses are far from the captured stair")
        let source = try RegistrationRepair.source(raw).identity
        var shift = RegistrationRepair.identity; shift[12] = -12
        let report = RegistrationRepair.Report(version: 1, sourceIdentity: source, events: [], segments: [
            .init(firstFrameID: 0, lastFrameID: frames.count - 1, firstTimestamp: 10,
                  lastTimestamp: 9 + Double(frames.count), state: .corrected, worldCorrection: shift)
        ], revisits: [])
        let generationID = UUID(), generation = RegistrationLocation.generation(generationID, in: root)
        try FileManager.default.createDirectory(at: generation, withIntermediateDirectories: false)
        try JSONEncoder().encode(report).write(to: generation.appending(path: "RegistrationRepair.json"))
        try RegistrationLocation.publish(generationID, in: root, sourceIdentity: source)
        check(try measure().count == original.count, "Apply admitted, registered poses before cropping or fitting")
        check(try RegistrationRepair.source(raw).identity == source, "Measuring must preserve the source recording")
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try measure()
        }
        do { _ = try await cancelled.value; preconditionFailure("Cancelled read") } catch is CancellationError {}
        print(String(format: "Maximum synthetic errors (mm): rise %.1f; face spacing %.1f; leading-edge going %.1f",
                     maxRiseError * 1000, maxRunError * 1000, maxGoingError * 1000))
        print("PASS file-backed stair depth: \(original.count) independent rises, \(measuredRuns) face spacings and \(goings) nose-to-nose goings, calibrated oblique views of a nonuniform staircase with ±2 mm noise and scattered confidence holes, overlap, stacked floors, confidence, people masks, registered poses, cancellation and immutable inputs")
    }
}
