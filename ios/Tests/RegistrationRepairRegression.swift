import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import simd

@main
struct RegistrationRepairRegression {
    enum Failure: Error { case check(String) }
    static func require(_ value: Bool, _ message: String) throws {
        if !value { throw Failure.check(message) }
    }
    static func main() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let raw = dir.appendingPathComponent("raw")
        try fm.createDirectory(at: raw, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        // Ray-cast the walls and floor of a narrow alcove. Each stationary camera image and
        // measured depth is generated from the physical pose independently of the stored pose.
        let width = 480
        let height = 360
        let w = 120
        let h = 90
        let fx: Float = 340
        func hit(x: Float, y: Float, eye: Float) -> SIMD3<Float> {
            let dx = (x - 239.5) / fx
            let dy = (179.5 - y) / fx
            var z: Float = 2.4
            if dx < -0.00001 { z = min(z, (-0.55 - eye) / dx) }
            if dx > 0.00001 { z = min(z, (0.74 - eye) / dx) }
            if dy < -0.00001 { z = min(z, -0.48 / dy) }
            return SIMD3(eye + dx * z, dy * z, -z)
        }
        let positions: [Float] = [-0.18, -0.09, 0, 0.09, 0.18, 0.09, 0, -0.09, -0.18]
        let confidence = "confidence.bin"
        let mask = "people.bin"
        try Data(repeating: 2, count: w * h).write(to: raw.appendingPathComponent(confidence))
        try Data(repeating: 0, count: w * h).write(to: raw.appendingPathComponent(mask))
        for eye in Set(positions) {
            let stem = String(Int((eye * 100).rounded()))
            let image = raw.appendingPathComponent(stem + ".jpg")
            var pixels = [UInt8]()
            pixels.reserveCapacity(width * height)
            for y in 0..<height {
                for x in 0..<width {
                    let p = hit(x: Float(x), y: Float(y), eye: eye)
                    var n = UInt64(truncatingIfNeeded: Int(floor(p.x * 52))) &* 0x9e37_79b1
                    n ^= UInt64(truncatingIfNeeded: Int(floor(p.y * 52))) &* 0x85eb_ca77
                    n ^= UInt64(truncatingIfNeeded: Int(floor(p.z * 52))) &* 0xc2b2_ae3d
                    n = (n ^ (n >> 17)) &* 0xb7e1_5162_8aed_2a6b
                    pixels.append(UInt8(truncatingIfNeeded: n >> 28))
                }
            }
            guard let data = CGDataProvider(data: Data(pixels) as CFData),
                let cg = CGImage(
                    width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: .init(rawValue: CGImageAlphaInfo.none.rawValue),
                    provider: data, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
                let dest = CGImageDestinationCreateWithURL(image as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw Failure.check("image") }
            CGImageDestinationAddImage(dest, cg, nil)
            try require(CGImageDestinationFinalize(dest), "write fixture image")
            var depth = Data()
            for y in 0..<h {
                for x in 0..<w {
                    let p = hit(x: (Float(x) + 0.5) * 4 - 0.5, y: (Float(y) + 0.5) * 4 - 0.5, eye: eye)
                    let mm = UInt16((-p.z * 1000).rounded())
                    depth.append(UInt8(truncatingIfNeeded: mm))
                    depth.append(UInt8(mm >> 8))
                }
            }
            try depth.write(to: raw.appendingPathComponent(stem + ".bin"))
        }
        var obj = ""
        var vertex = 1
        func quad(_ corners: [SIMD3<Float>]) {
            for p in corners { obj += "v \(p.x) \(p.y) \(p.z)\n" }
            obj += "f \(vertex) \(vertex+1) \(vertex+2)\nf \(vertex) \(vertex+2) \(vertex+3)\n"
            vertex += 4
        }
        for x: Float in [-0.55, 0.74] {
            quad([.init(x, -0.48, 0), .init(x, -0.48, -2.4), .init(x, 2, -2.4), .init(x, 2, 0)])
        }
        quad([.init(-0.55, -0.48, 0), .init(0.74, -0.48, 0), .init(0.74, -0.48, -2.4), .init(-0.55, -0.48, -2.4)])
        quad([.init(-0.55, -0.48, -2.4), .init(0.74, -0.48, -2.4), .init(0.74, 2, -2.4), .init(-0.55, 2, -2.4)])
        let mesh = dir.appendingPathComponent("Room.obj")
        try obj.write(to: mesh, atomically: true, encoding: .utf8)
        let shift = SIMD3<Float>(0.58, 0.30, 0.40)
        var frames: [RGBDKeyframe] = []
        for i in 0..<(2 * positions.count) {
            let eye = positions[i % positions.count]
            let stem = String(Int((eye * 100).rounded()))
            var pose = matrix_identity_float4x4
            pose.columns.3 = SIMD4(SIMD3(eye, 0, 0) + (i >= positions.count ? shift : .zero), 1)
            let k = RGBDKeyframe(
                id: i, timestamp: 1 + Double(i) / 4, imageWidth: width, imageHeight: height, depthWidth: w,
                depthHeight: h,
                fx: fx, fy: fx, cx: 239.5, cy: 179.5, cameraToWorld: RegistrationRepair.values(pose),
                imageFile: stem + ".jpg",
                depthFile: stem + ".bin", confidenceFile: confidence, peopleMaskFile: mask, peopleMaskWidth: w,
                peopleMaskHeight: h)
            try JSONEncoder().encode(k).write(to: raw.appendingPathComponent("\(i).json"))
            frames.append(k)
        }
        let report = try RegistrationRepair.analyze(raw: raw)
        try require(
            report.confirmedJumpCount == 1 && report.correctedFrameCount == positions.count
                && report.excludedFrameCount == 0, "correct only the displaced epoch")
        for k in frames {
            guard let f = report.admittedRecord(k) else { throw Failure.check("accepted frame") }
            try require(
                abs(f.cameraToWorld[12] - positions[k.id % positions.count]) < 0.012 && abs(f.cameraToWorld[13]) < 0.01
                    && abs(f.cameraToWorld[14]) < 0.01, "known world coordinates")
            try require(
                f.peopleMaskFile == k.peopleMaskFile && f.timestamp == k.timestamp && f.imageFile == k.imageFile,
                "preserve source evidence")
        }
        let reportURL = dir.appendingPathComponent("report.json")
        try report.save(to: reportURL)
        let loaded = try RegistrationRepair.Report.load(from: reportURL, raw: raw)
        try require(
            loaded?.correctedFrameCount == positions.count && loaded?.mayAdmit(id: 20) == false,
            "validated report round trip")
        // Reverse which epoch contains the injected shift. Fitting to the first pose blindly
        // would now move a correct later camera away from the physical scene.
        for var k in frames {
            let sign: Float = k.id < positions.count ? 1 : -1
            for j in 0..<3 { k.cameraToWorld[12 + j] += shift[j] * sign }
            try JSONEncoder().encode(k).write(to: raw.appendingPathComponent("\(k.id).json"), options: .atomic)
        }
        do {
            _ = try RegistrationRepair.Report.load(from: reportURL, raw: raw)
            throw Failure.check("stale source accepted")
        } catch RegistrationRepair.Failure.invalidSource {}
        let reversed = try RegistrationRepair.analyze(raw: raw)
        try require(
            reversed.segments.first?.state == .corrected && reversed.segments.last?.state == .original,
            "anchored to later map epoch")
        // A duplicated wall shell makes both anchors look valid. That ambiguity must survive
        // processing rather than choosing whichever duplicate happens to win by a few pixels.
        var doubled = obj
        for line in obj.split(separator: "\n") {
            let fields = line.split(separator: " ")
            if fields[0] == "v" {
                let p = SIMD3<Float>(Float(fields[1])!, Float(fields[2])!, Float(fields[3])!) + shift
                doubled += "v \(p.x) \(p.y) \(p.z)\n"
            } else {
                let indices = fields.dropFirst().map { String(Int($0)! + vertex - 1) }
                doubled += "f " + indices.joined(separator: " ") + "\n"
            }
        }
        try doubled.write(to: mesh, atomically: true, encoding: .utf8)
        let ambiguous = try RegistrationRepair.analyze(raw: raw)
        try require(ambiguous.excludedFrameCount == frames.count, "doubled mesh cannot authorize an anchor")
        try fm.removeItem(at: mesh)
        let unsupported = try RegistrationRepair.analyze(raw: raw)
        try require(
            unsupported.confirmedJumpCount == 1 && unsupported.excludedFrameCount == frames.count,
            "no unanchored correction")
        let last = positions.count - 1
        var boundary = LiveRegistrationBoundary(
            version: 1, lastTrustedFrameID: last, firstSuspectFrameID: last + 1,
            previousTimestamp: frames[last].timestamp, currentTimestamp: frames[last + 1].timestamp)
        func checkBoundary(_ expected: RegistrationRepair.LiveCheckpoint, confirmed: Int) throws {
            try boundary.write(in: dir)
            let cut = try RegistrationRepair.analyze(raw: raw)
            try require(
                cut.excludedFrameCount == positions.count && !cut.mayAdmit(id: last + 1),
                "live boundary excludes post-jump records")
            try require(
                cut.events.count == 1 && cut.events.first?.liveCheckpoint == expected
                    && cut.events.first?.currentFrameID == last + 1 && cut.confirmedJumpCount == confirmed,
                "bound live checkpoint verdict: \(expected)")
            try cut.save(to: reportURL)
            let saved = try RegistrationRepair.Report.load(from: reportURL, raw: raw)
            try require(saved?.events.first?.liveCheckpoint == expected, "durable checkpoint evidence")
        }
        try checkBoundary(.unverifiable, confirmed: 0)
        boundary.evidence = .init(inlierCount: 48, fittedResidualMeters: 0.015, savedResidualMeters: 0.77)
        try checkBoundary(.confirmed, confirmed: 1)
        boundary.pendingVerification = true
        try checkBoundary(.pendingVerification, confirmed: 0)
        boundary.evidence = nil
        try checkBoundary(.pendingVerification, confirmed: 0)
        boundary.pendingVerification = nil
        boundary.evidence = .init(inlierCount: 2, fittedResidualMeters: 0.015, savedResidualMeters: 0.77)
        try checkBoundary(.unconfirmed, confirmed: 0)
        boundary = .init(
            version: 1, lastTrustedFrameID: last, firstSuspectFrameID: last + 1,
            previousTimestamp: frames[last].timestamp, currentTimestamp: frames[last + 1].timestamp + 0.1,
            evidence: .init(inlierCount: 48, fittedResidualMeters: 0.015, savedResidualMeters: 0.77))
        try boundary.write(in: dir)
        let unbound = try RegistrationRepair.analyze(raw: raw)
        try require(
            unbound.events.isEmpty && unbound.excludedFrameCount == frames.count,
            "mismatched checkpoint identity cannot confirm a jump")
        let later = last + 3
        var second = frames[later + 1]
        second.cameraToWorld[12] += 1
        try JSONEncoder().encode(second).write(to: raw.appendingPathComponent("\(second.id).json"), options: .atomic)
        try LiveRegistrationBoundary(
            version: 1, lastTrustedFrameID: later, firstSuspectFrameID: later + 1,
            previousTimestamp: frames[later].timestamp, currentTimestamp: second.timestamp,
            evidence: .init(inlierCount: 48, fittedResidualMeters: 0.015, savedResidualMeters: 0.77)
        ).write(in: dir)
        let both = try RegistrationRepair.analyze(raw: raw)
        try require(
            both.events.map(\.currentFrameID) == [last + 1, later + 1] && both.confirmedJumpCount == 2,
            "prefix and confirmed terminal event retain their order")
        try Data("{}".utf8).write(to: dir.appendingPathComponent(LiveRegistrationBoundary.filename))
        let corrupt = try RegistrationRepair.analyze(raw: raw)
        try require(corrupt.excludedFrameCount == frames.count, "malformed boundary fails closed")
        let returnRaw = dir.appendingPathComponent("revisited/raw")
        try fm.createDirectory(at: returnRaw, withIntermediateDirectories: true)
        for f in try fm.contentsOfDirectory(at: raw, includingPropertiesForKeys: nil) where f.pathExtension != "json" {
            try fm.linkItem(at: f, to: returnRaw.appendingPathComponent(f.lastPathComponent))
        }
        let flat = "planar.bin"
        var plane = Data()
        for _ in 0..<(w * h) {
            plane.append(0xd0)
            plane.append(0x07)
        }
        try plane.write(to: returnRaw.appendingPathComponent(flat))
        let covered = "covered.bin"
        try Data(repeating: 255, count: w * h).write(to: returnRaw.appendingPathComponent(covered))
        // Repeat the same textured alcove at two distinct points in a walk. A smooth injected
        // offset cannot trigger the adjacent-step alarm. The transit frames have no valid depth.
        func tour(offset: Float, planar: Bool = false, sparse: Set<Int>? = nil) throws -> RegistrationRepair.Report {
            for id in 0..<90 {
                let late = id >= 72
                let transit = (15..<72).contains(id)
                let frame = frames[(late ? id - 72 : id) % positions.count]
                let t = min(1, max(0, Float(id - 14) / 58))
                let eye = positions[(late ? id - 72 : id) % positions.count]
                var pose = matrix_identity_float4x4
                let bearing = sin(Float.pi * t) * 2.3
                pose.columns.0 = SIMD4(cos(bearing), 0, -sin(bearing), 0)
                pose.columns.2 = SIMD4(sin(bearing), 0, cos(bearing), 0)
                pose.columns.3 = SIMD4(eye + t * offset, 0, 1.8 * sin(Float.pi * t) + t * offset * 0.58, 1)
                let hide = transit || (late && sparse?.contains(id) == false)
                let k = RGBDKeyframe(
                    id: id, timestamp: Double(id) * 0.31 + 1, imageWidth: width, imageHeight: height,
                    depthWidth: w, depthHeight: h, fx: fx, fy: fx, cx: 239.5, cy: 179.5,
                    cameraToWorld: RegistrationRepair.values(pose),
                    imageFile: planar ? frames[0].imageFile : frame.imageFile,
                    depthFile: planar ? flat : frame.depthFile,
                    confidenceFile: confidence, peopleMaskFile: hide ? covered : mask, peopleMaskWidth: w,
                    peopleMaskHeight: h)
                try JSONEncoder().encode(k).write(to: returnRaw.appendingPathComponent("\(id).json"), options: .atomic)
            }
            return try RegistrationRepair.analyze(raw: returnRaw)
        }
        let drift = try tour(offset: 0.40)
        let affected = Set(drift.revisits.flatMap { $0.heldFrameIDs ?? [] })
        try require(
            drift.events.isEmpty && drift.correctedFrameCount == 0 && affected.count >= 3
                && affected.allSatisfy { (72..<90).contains($0) } && drift.excludedFrameCount == affected.count
                && (0..<90).allSatisfy { drift.mayAdmit(id: $0) == !affected.contains($0) },
            "continuous same-epoch drift holds only independently reproduced later views")
        try drift.save(to: reportURL)
        let restored = try RegistrationRepair.Report.load(from: reportURL, raw: returnRaw)
        try require(restored?.excludedFrameCount == affected.count, "same-epoch hold survives reopening")
        guard let center = drift.revisits.first(where: { $0.heldFrameIDs?.isEmpty == false })?.currentFrameID
        else { throw Failure.check("witnessed center") }
        let single = try tour(offset: 0.40, sparse: [center])
        try require(
            single.excludedFrameCount == 0 && single.revisits.contains(where: \.disagrees),
            "one disagreeing pair without independently corroborated neighbors cannot hold a frame")
        let repeated = try tour(offset: 0.4, planar: true)
        try require(
            repeated.revisits.contains(where: \.disagrees) && repeated.excludedFrameCount == 0,
            "identical planar appearance across a walk is insufficient place evidence")
        let genuine = try tour(offset: 0)
        try require(
            genuine.confirmedJumpCount == 0 && genuine.correctedFrameCount == 0 && genuine.excludedFrameCount == 0,
            "returning to the same surface with consistent poses retains the walk")
        print(
            "Registration repair passed. Both anchor directions, measured correction, missing geometry, provenance and live boundary verified."
        )
    }
}
