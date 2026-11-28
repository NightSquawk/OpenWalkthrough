import ARKit
import CoreImage
import CoreVideo
import Darwin
import Foundation
import ImageIO
import simd

struct RGBDKeyframe: Codable, Sendable {
    let id: Int
    let timestamp: Double
    let imageWidth: Int
    let imageHeight: Int
    let depthWidth: Int
    let depthHeight: Int
    let fx: Float
    let fy: Float
    let cx: Float
    let cy: Float
    let cameraToWorld: [Float]
    let imageFile: String
    let depthFile: String
    let confidenceFile: String?
    var peopleMaskFile: String? = nil
    var peopleMaskWidth: Int? = nil
    var peopleMaskHeight: Int? = nil
}

struct RGBDStats: Codable, Sendable {
    fileprivate(set) var offered = 0
    fileprivate(set) var written = 0
    fileprivate(set) var dropped = 0
    fileprivate(set) var missingDepth = 0
    fileprivate(set) var bytes: Int64 = 0
    fileprivate(set) var issue: String?
    fileprivate(set) var pending = 0
    fileprivate(set) var duplicates = 0
    fileprivate(set) var throttled = 0
    fileprivate(set) var backpressure = 0
    fileprivate(set) var limitedTracking = 0
}

final class RGBDRecorder: @unchecked Sendable {
    private struct Manifest: Encodable {
        let version = 1
        let status: String
        let stats: RGBDStats
        let image = "JPEG, native ARKit pixel orientation and resolution"
        let depth = "Row-packed UInt16 little-endian millimeters, 0 invalid"
        let confidence = "Optional row-packed UInt8 ARConfidenceLevel values at depth resolution"
        let peopleMask = "Optional row-packed UInt8 ARKit segmentationBuffer at native mask resolution"
        let intrinsics = "Native RGB pixel coordinates"
        let pose = "ARKit camera-to-world transform, 16 floats in column-major order"
        let commit = "Numbered JSON files are commit records. All paths are relative to this directory."
    }

    private struct Sample: @unchecked Sendable {
        let timestamp: Double
        let transform: simd_float4x4
        let intrinsics: simd_float3x3
        let image: CVPixelBuffer
        let depth: CVPixelBuffer
        let confidence: CVPixelBuffer?
        let peopleMask: CVPixelBuffer?
        let coverageWorker: LiveCoverageWorker?
        let coverageRequiresPeopleMask: Bool
    }

    private struct WrittenFrame {
        let bytes: Int64
        let coverage: LiveCoverageFrame?
    }

    private enum RecorderError: LocalizedError {
        case directoryNotEmpty
        case depthBuffer
        case jpegEncoding
        case storageLow

        var errorDescription: String? {
            switch self {
            case .directoryNotEmpty: return "The raw recording folder already contains files."
            case .depthBuffer: return "The scene depth buffer could not be read."
            case .jpegEncoding: return "The camera image could not be encoded as JPEG."
            case .storageLow: return "Low storage stopped photo recording. Finish the scan to keep the saved frames and room layout."
            }
        }
    }

    private static let minimumInterval = 0.25
    private static let stationaryInterval = 0.75
    private static let minimumDistance: Float = 0.05
    private static let minimumRotationCosine = cos(5 * Float.pi / 180)
    private static let maxPending = 3

    private let directory: URL
    private let queue = DispatchQueue(label: "OpenWalkthrough.rgbd-recorder", qos: .utility)
    private let lock = NSLock()
    private var counters = RGBDStats()
    private var closing = false
    private var finished: RGBDStats?
    private var waiters: [CheckedContinuation<RGBDStats, Never>] = []
    private var lastSeenTimestamp = -Double.infinity
    private var lastAcceptedTimestamp = -Double.infinity
    private var lastAcceptedTransform = matrix_identity_float4x4

    // Only the serial writer uses these after initialization.
    private let encoder = JSONEncoder()
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty else {
            throw RecorderError.directoryNotEmpty
        }
        try writeManifest(status: "recording", stats: counters, exclusive: true)
    }

    var stats: RGBDStats {
        lock.withLock { counters }
    }

    func offer(_ frame: ARFrame, coverageWorker: LiveCoverageWorker? = nil,
               coverageRequiresPeopleMask: Bool = false) {
        lock.withLock {
            guard !closing else { return }
            counters.offered += 1
            guard counters.issue == nil else {
                counters.dropped += 1
                return
            }

            let timestamp = frame.timestamp
            guard timestamp.isFinite, timestamp > lastSeenTimestamp else {
                counters.duplicates += 1
                counters.dropped += 1
                return
            }
            lastSeenTimestamp = timestamp

            guard case .normal = frame.camera.trackingState else {
                counters.limitedTracking += 1
                counters.dropped += 1
                return
            }
            guard let depth = frame.sceneDepth else {
                counters.missingDepth += 1
                counters.dropped += 1
                return
            }
            let transform = frame.camera.transform
            let elapsed = timestamp - lastAcceptedTimestamp
            guard elapsed >= Self.minimumInterval,
                  elapsed >= Self.stationaryInterval || Self.moved(from: lastAcceptedTransform, to: transform) else {
                counters.throttled += 1
                counters.dropped += 1
                return
            }
            guard counters.pending < Self.maxPending else {
                counters.backpressure += 1
                counters.dropped += 1
                return
            }

            let sample = Sample(
                timestamp: timestamp, transform: transform, intrinsics: frame.camera.intrinsics,
                image: frame.capturedImage, depth: depth.depthMap, confidence: depth.confidenceMap,
                peopleMask: frame.segmentationBuffer, coverageWorker: coverageWorker,
                coverageRequiresPeopleMask: coverageRequiresPeopleMask
            )
            lastAcceptedTimestamp = timestamp
            lastAcceptedTransform = transform
            counters.pending += 1
            // Enqueue before releasing the lock so finish is ordered after every accepted sample.
            queue.async { [self] in autoreleasepool { consume(sample) } }
        }
    }

    func finish() async -> RGBDStats {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if let finished {
                    continuation.resume(returning: finished)
                    return
                }
                waiters.append(continuation)
                guard !closing else { return }
                closing = true
                queue.async { [self] in close() }
            }
        }
    }

    private static func moved(from previous: simd_float4x4, to current: simd_float4x4) -> Bool {
        let a = previous.columns
        let b = current.columns
        let rotationCosine = (simd_dot(a.0, b.0) + simd_dot(a.1, b.1) + simd_dot(a.2, b.2) - 1) / 2
        return simd_distance(a.3, b.3) >= minimumDistance || rotationCosine <= minimumRotationCosine
    }

    private func consume(_ sample: Sample) {
        let current = stats
        var committed: WrittenFrame?
        var failure: String?
        if current.issue == nil {
            do {
                // Leave space for final capture metadata and the coarse mesh when the phone fills up.
                if current.written.isMultiple(of: 16),
                   let available = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
                   available < 128 * 1024 * 1024 { throw RecorderError.storageLow }
                let written = try write(sample, id: current.written)
                try syncDirectory()
                committed = written
            } catch {
                failure = error.localizedDescription
            }
        }
        lock.withLock {
            counters.pending -= 1
            if let committed {
                counters.bytes += committed.bytes
                counters.written += 1
            } else {
                counters.dropped += 1
            }
            if let failure, counters.issue == nil { counters.issue = failure }
        }
        if let coverage = committed?.coverage {
            sample.coverageWorker?.submitCommitted(coverage) { Self.coverageLuminance(sample.image) }
        }
    }

    private func close() {
        do {
            let current = stats
            try writeManifest(status: current.issue == nil ? "finished" : "failed", stats: current)
        } catch {
            lock.withLock {
                if counters.issue == nil { counters.issue = error.localizedDescription }
            }
        }
        let (result, continuations) = lock.withLock {
            finished = counters
            let continuations = waiters
            waiters.removeAll()
            return (counters, continuations)
        }
        for continuation in continuations { continuation.resume(returning: result) }
    }

    private func write(_ sample: Sample, id: Int) throws -> WrittenFrame {
        let prefix = String(format: "%08lld", Int64(id))
        let imageWidth = CVPixelBufferGetWidth(sample.image)
        let imageHeight = CVPixelBufferGetHeight(sample.image)
        let depthWidth = CVPixelBufferGetWidth(sample.depth)
        let depthHeight = CVPixelBufferGetHeight(sample.depth)
        let depth = try Self.depthMillimeters(sample.depth, width: depthWidth, height: depthHeight)
        let confidence = sample.confidence.flatMap { map -> Data? in
            guard CVPixelBufferGetWidth(map) == depthWidth,
                  CVPixelBufferGetHeight(map) == depthHeight else { return nil }
            return Self.packedBytes(map)
        }
        let mask = sample.peopleMask.flatMap(Self.packedBytes)
        let image = CIImage(cvPixelBuffer: sample.image)
        guard let jpeg = context.jpegRepresentation(
            of: image, colorSpace: colorSpace,
            options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.90]
        ) else {
            throw RecorderError.jpegEncoding
        }

        let t = sample.transform.columns
        let k = sample.intrinsics.columns
        var record = RGBDKeyframe(
            id: id, timestamp: sample.timestamp,
            imageWidth: imageWidth, imageHeight: imageHeight,
            depthWidth: depthWidth, depthHeight: depthHeight,
            fx: k.0.x, fy: k.1.y, cx: k.2.x, cy: k.2.y,
            cameraToWorld: [t.0.x, t.0.y, t.0.z, t.0.w, t.1.x, t.1.y, t.1.z, t.1.w,
                            t.2.x, t.2.y, t.2.z, t.2.w, t.3.x, t.3.y, t.3.z, t.3.w],
            imageFile: "\(prefix).jpg", depthFile: "\(prefix).depth.bin",
            confidenceFile: confidence.map { _ in "\(prefix).confidence.bin" }
        )
        if mask != nil, let buffer = sample.peopleMask {
            record.peopleMaskFile = "\(prefix).people.bin"
            record.peopleMaskWidth = CVPixelBufferGetWidth(buffer)
            record.peopleMaskHeight = CVPixelBufferGetHeight(buffer)
        }
        let metadata = try encoder.encode(record)
        var sidecars = [(record.imageFile, jpeg), (record.depthFile, depth)]
        if let confidence, let file = record.confidenceFile { sidecars.append((file, confidence)) }
        if let mask, let file = record.peopleMaskFile { sidecars.append((file, mask)) }

        var installed: [String] = []
        var bytes = Int64(metadata.count)
        do {
            for (name, data) in sidecars {
                try publish(data, as: name, exclusive: true)
                installed.append(name)
                bytes += Int64(data.count)
            }
            // Persist all sidecar entries before publishing the commit record.
            try syncDirectory()
            try publish(metadata, as: "\(prefix).json", exclusive: true)
        } catch {
            for name in installed { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
            throw error
        }
        let coverage = sample.coverageWorker.map { _ in
            let people: LiveCoverageRaster?
            if let mask, let width = record.peopleMaskWidth, let height = record.peopleMaskHeight {
                people = LiveCoverageRaster(width: width, height: height, bytes: mask)
            } else {
                people = nil
            }
            return LiveCoverageFrame(
                transform: sample.transform, intrinsics: sample.intrinsics,
                imageWidth: imageWidth, imageHeight: imageHeight, depthWidth: depthWidth, depthHeight: depthHeight,
                depth: depth, confidence: confidence, people: people,
                requiresPeopleMask: sample.coverageRequiresPeopleMask || sample.peopleMask != nil
            )
        }
        return WrittenFrame(bytes: bytes, coverage: coverage)
    }

    private static func coverageLuminance(_ image: CVPixelBuffer) -> LiveCoverageRaster? {
        let format = CVPixelBufferGetPixelFormatType(image)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
              format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPlaneCount(image) == 2,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let sourceWidth = CVPixelBufferGetWidthOfPlane(image, 0)
        let sourceHeight = CVPixelBufferGetHeightOfPlane(image, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        guard sourceWidth >= 64, sourceHeight >= 48, stride >= sourceWidth,
              let base = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { return nil }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        let width = 32, height = 24
        var bytes = [UInt8]()
        bytes.reserveCapacity(width * height)
        for y in 0..<height {
            let row = (2 * y + 1) * sourceHeight / (2 * height)
            for x in 0..<width {
                let column = (2 * x + 1) * sourceWidth / (2 * width)
                let offset = row * stride + column
                let raw = (Int(pixels[offset]) + Int(pixels[offset - 1]) +
                           Int(pixels[offset - stride]) + Int(pixels[offset - stride - 1])) / 4
                let full = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? (raw - 16) * 255 / 219 : raw
                bytes.append(UInt8(clamping: full))
            }
        }
        return LiveCoverageRaster(width: width, height: height, bytes: Data(bytes))
    }

    private static func depthMillimeters(_ map: CVPixelBuffer, width: Int, height: Int) throws -> Data {
        guard width > 0, height > 0, CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_DepthFloat32,
              CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else {
            throw RecorderError.depthBuffer
        }
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(map)
        guard let base = CVPixelBufferGetBaseAddress(map), stride >= width * MemoryLayout<Float>.stride else {
            throw RecorderError.depthBuffer
        }
        var data = Data(count: width * height * MemoryLayout<UInt16>.stride)
        data.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
            for y in 0..<height {
                let row = base.advanced(by: y * stride)
                for x in 0..<width {
                    let meters = row.loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
                    guard meters.isFinite, meters > 0, meters <= 65.535 else { continue }
                    let millimeters = UInt16(min(65_535, max(1, (meters * 1_000).rounded())))
                    let offset = (y * width + x) * 2
                    output[offset] = UInt8(truncatingIfNeeded: millimeters)
                    output[offset + 1] = UInt8(millimeters >> 8)
                }
            }
        }
        return data
    }

    private static func packedBytes(_ map: CVPixelBuffer) -> Data? {
        let width = CVPixelBufferGetWidth(map)
        let height = CVPixelBufferGetHeight(map)
        guard width > 0, height > 0, CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_OneComponent8,
              CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(map)
        guard let base = CVPixelBufferGetBaseAddress(map), stride >= width else { return nil }

        var data = Data(count: width * height)
        data.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
            guard let destination = output.baseAddress else { return }
            for y in 0..<height {
                destination.advanced(by: y * width).copyMemory(from: base.advanced(by: y * stride), byteCount: width)
            }
        }
        return data
    }

    private func writeManifest(status: String, stats: RGBDStats, exclusive: Bool = false) throws {
        let manifest = try encoder.encode(Manifest(status: status, stats: stats))
        try publish(manifest, as: "manifest.json", exclusive: exclusive)
        try syncDirectory()
    }

    private func publish(_ data: Data, as name: String, exclusive: Bool) throws {
        let destination = directory.appendingPathComponent(name)
        let staging = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: staging) }
        try data.write(to: staging, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: staging)
        defer { try? file.close() }
        try file.synchronize()
        let result = exclusive
            ? renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL))
            : rename(staging.path, destination.path)
        guard result == 0 else { throw Self.posixError(errno) }
    }

    private func syncDirectory() throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { throw Self.posixError(errno) }
        defer { _ = Darwin.close(fd) }
        guard fsync(fd) == 0 else { throw Self.posixError(errno) }
    }

    private static func posixError(_ code: Int32) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
}
