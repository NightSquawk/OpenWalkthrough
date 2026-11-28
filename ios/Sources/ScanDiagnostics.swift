import ARKit
import CoreVideo
import Darwin
import Dispatch
import Foundation
import RoomPlan
import simd

/// One local diagnostic stream per attempted scan. Call close on every terminal path.
@MainActor
final class ScanDiagnostics {
    enum Event: String, Codable, Sendable {
        case starting, cameraPermissionGranted, cameraPermissionDenied
        case scanning, finishRequested, captureEnded, processing, saving, saved
        case noWalls, emptyScan, interrupted, interruptionEnded
    }

    enum Phase: String, Codable, Sendable {
        case startup, cameraPermission, arSession, roomCapture, roomBuild, meshExport, save
    }

    enum RoomUpdate: String, Codable, Sendable {
        case update, final
    }

    enum Outcome: String, Codable, Sendable {
        case completed, partial, cancelled, failed, abandoned
    }

    let fileURL: URL
    private let writer: ScanDiagnosticsWriter
    private let started = ProcessInfo.processInfo.systemUptime
    private let includeDepth: Bool
    private var lastFrameAt = -Double.infinity
    private var lastFrameTimestamp = -Double.infinity
    private var lastDepthAt = -Double.infinity
    private var lastRoomAt = -Double.infinity
    private var counts = ProducerCounts()
    private var closeTask: Task<Void, Error>?

    init(runID: UUID, directory: URL, includeDepth: Bool = false) throws {
        self.includeDepth = includeDepth
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var localDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try localDirectory.setResourceValues(values)
        let url = directory.appendingPathComponent("\(runID.uuidString).ndjson")
        fileURL = url
        writer = try ScanDiagnosticsWriter(url: url, header: Header(runID: runID, depthEnabled: includeDepth))
    }

    deinit {
        if closeTask == nil {
            writer.finish(.abandoned, elapsed: ProcessInfo.processInfo.systemUptime - started, counts: counts)
        }
    }

    func record(_ event: Event) {
        submitControl("lifecycle", EventPayload(event: event))
    }

    /// Only app-generated status text and numeric totals belong in this stream.
    func note(_ name: String, _ detail: String) {
        submitControl("observation", ["name": name, "detail": detail])
    }

    func recordError(_ error: any Error, phase: Phase) {
        let bridged = error as NSError
        let domain: String?
        switch error {
        case is RoomCaptureSession.CaptureError: domain = "RoomPlan.RoomCaptureSession.CaptureError"
        case is RoomBuilder.BuildError: domain = "RoomPlan.RoomBuilder.BuildError"
        default:
            switch bridged.domain {
            case NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain,
                 "ARErrorDomain", "AVFoundationErrorDomain":
                domain = bridged.domain
            default:
                domain = nil
            }
        }
        submitControl("error", ErrorPayload(phase: phase, domain: domain, code: domain == nil ? nil : bridged.code))
    }

    /// Accepts polling or delegate delivery. At most one frame's depth buffers wait on the writer.
    func recordFrame(_ frame: ARFrame) {
        let now = elapsed
        guard closeTask == nil, now - lastFrameAt >= 0.5,
              frame.timestamp.isFinite, frame.timestamp > lastFrameTimestamp else { return }
        lastFrameAt = now
        lastFrameTimestamp = frame.timestamp
        guard writer.reserve(.frame) else {
            counts.framesDroppedByQueue += 1
            return
        }

        let camera = frame.camera
        let pose = camera.transform
        let k = camera.intrinsics
        var mesh = MeshCounts()
        for case let anchor as ARMeshAnchor in frame.anchors {
            mesh.anchors += 1
            mesh.vertices += anchor.geometry.vertices.count
            mesh.faces += anchor.geometry.faces.count
        }
        let metadata = FrameMetadata(
            arTimestampSeconds: frame.timestamp,
            cameraToWorldColumnMajor: [pose.columns.0, pose.columns.1, pose.columns.2, pose.columns.3]
                .flatMap { [$0.x, $0.y, $0.z, $0.w] }.map { $0.isFinite ? $0 : nil },
            imageIntrinsicsColumnMajor: [k.columns.0, k.columns.1, k.columns.2]
                .flatMap { [$0.x, $0.y, $0.z] }.map { $0.isFinite ? $0 : nil },
            imageWidthPixels: Int(camera.imageResolution.width),
            imageHeightPixels: Int(camera.imageResolution.height),
            tracking: Self.tracking(camera.trackingState),
            worldMapping: Self.mapping(frame.worldMappingStatus),
            mesh: mesh
        )
        let depth: FrameDepth
        if !includeDepth {
            depth = .disabled
        } else if now - lastDepthAt < 2 {
            depth = .throttled
        } else if let sample = frame.sceneDepth {
            depth = .available(DepthBuffers(depth: sample.depthMap, confidence: sample.confidenceMap))
            lastDepthAt = now
        } else {
            depth = .unavailable
        }
        writer.submit("ar_frame", lane: .frame, elapsed: now) {
            FramePayload(camera: metadata, depth: depth)
        }
    }

    /// RoomPlan updates are coalesced to one per second. Final rooms bypass the update interval.
    func recordRoom(_ room: CapturedRoom, update: RoomUpdate = .update) {
        guard closeTask == nil else { return }
        let now = elapsed
        let lane: ScanDiagnosticsWriter.Lane
        switch update {
        case .update:
            counts.roomUpdatesReceived += 1
            guard now - lastRoomAt >= 1 else {
                counts.roomUpdatesCoalesced += 1
                return
            }
            lastRoomAt = now
            lane = .roomUpdate
        case .final:
            lane = .control
        }
        guard writer.reserve(lane) else {
            if update == .update { counts.roomUpdatesDroppedByQueue += 1 }
            else { counts.controlsDroppedByQueue += 1 }
            return
        }
        let payload = RoomPayload(
            update: update,
            walls: ConfidenceCounts(room.walls, confidence: \.confidence),
            floors: ConfidenceCounts(room.floors, confidence: \.confidence),
            doors: ConfidenceCounts(room.doors, confidence: \.confidence),
            openings: ConfidenceCounts(room.openings, confidence: \.confidence),
            windows: ConfidenceCounts(room.windows, confidence: \.confidence),
            objects: ConfidenceCounts(room.objects, confidence: \.confidence)
        )
        writer.submit("room_plan", lane: lane, elapsed: now) { payload }
    }

    /// Stop accepting records immediately. Await .value to confirm the file was synchronized and closed.
    /// This unstructured task also runs when called from a cancelled scan task or synchronous defer.
    @discardableResult
    func close(_ outcome: Outcome) -> Task<Void, Error> {
        if let closeTask { return closeTask }
        let finalElapsed = elapsed
        let writer = writer
        let finalCounts = counts
        let task = Task<Void, Error> {
            try await withCheckedThrowingContinuation { continuation in
                writer.finish(outcome, elapsed: finalElapsed, counts: finalCounts) { result in
                    continuation.resume(with: result)
                }
            }
        }
        closeTask = task
        return task
    }

    private var elapsed: Double { ProcessInfo.processInfo.systemUptime - started }

    private func submitControl<Payload: Encodable & Sendable>(_ kind: String, _ payload: Payload) {
        guard closeTask == nil else { return }
        guard writer.reserve(.control) else {
            counts.controlsDroppedByQueue += 1
            return
        }
        writer.submit(kind, lane: .control, elapsed: elapsed) { payload }
    }

    private static func tracking(_ state: ARCamera.TrackingState) -> String {
        switch state {
        case .normal: return "normal"
        case .notAvailable: return "not_available"
        case .limited(let reason):
            switch reason {
            case .initializing: return "limited_initializing"
            case .excessiveMotion: return "limited_excessive_motion"
            case .insufficientFeatures: return "limited_insufficient_features"
            case .relocalizing: return "limited_relocalizing"
            @unknown default: return "limited_unknown"
            }
        @unknown default: return "unknown"
        }
    }

    private static func mapping(_ status: ARFrame.WorldMappingStatus) -> String {
        switch status {
        case .notAvailable: return "not_available"
        case .limited: return "limited"
        case .extending: return "extending"
        case .mapped: return "mapped"
        @unknown default: return "unknown"
        }
    }
}

private struct Header: Encodable {
    let schemaVersion = 1
    let runID: UUID
    let depthEnabled: Bool
    let poseTranslationUnits = "meters"
    let elapsedClock = "seconds since diagnostics creation, monotonic uptime"
    let arFrameClock = "original ARKit timestamp in seconds"
    let depthEncoding = "sceneDepth, base64 IEEE 754 float32 little-endian, row-major, meters from camera plane, zero invalid"
    let confidenceEncoding = "base64 uint8 row-major, 0 low, 1 medium, 2 high, 255 unknown"
    let sampleCoordinates = "In each axis, sourcePixel = floor((2 * gridIndex + 1) * sourceSize / (2 * gridSize)); grid indices start at zero."
    let unprojection = "Scale fx,cx by sourceWidth/imageWidth and fy,cy by sourceHeight/imageHeight. For source pixel (u,v) and depth d in meters, multiply [d*(u-cx)/fx, -d*(v-cy)/fy, -d, 1] by cameraToWorldColumnMajor as a column vector."
}

private struct EventPayload: Encodable, Sendable {
    let event: ScanDiagnostics.Event
}

private struct ErrorPayload: Encodable, Sendable {
    let phase: ScanDiagnostics.Phase
    let domain: String?
    let code: Int?
}

private struct MeshCounts: Encodable, Sendable {
    var anchors = 0
    var vertices = 0
    var faces = 0
}

private struct FrameMetadata: Encodable, Sendable {
    let arTimestampSeconds: Double
    let cameraToWorldColumnMajor: [Float?]
    let imageIntrinsicsColumnMajor: [Float?]
    let imageWidthPixels: Int
    let imageHeightPixels: Int
    let tracking: String
    let worldMapping: String
    let mesh: MeshCounts
}

private struct FramePayload: Encodable, Sendable {
    let camera: FrameMetadata
    let depthStatus: String
    let depth: DepthSample?

    init(camera: FrameMetadata, depth: FrameDepth) {
        self.camera = camera
        let result: (status: String, sample: DepthSample?)
        switch depth {
        case .disabled: result = ("disabled", nil)
        case .throttled: result = ("throttled", nil)
        case .unavailable: result = ("unavailable", nil)
        case .available(let buffers):
            let sample = buffers.sample()
            result = (sample == nil ? "invalid_buffer" : "sampled", sample)
        }
        depthStatus = result.status
        self.depth = result.sample
    }
}

private enum FrameDepth: Sendable {
    case disabled, throttled, unavailable
    case available(DepthBuffers)
}

private struct DepthSample: Encodable, Sendable {
    let sourceWidth: Int
    let sourceHeight: Int
    let gridWidth: Int
    let gridHeight: Int
    let metersFloat32LE: Data
    let confidenceUInt8: Data?
}

/// Only these retained buffers cross to the writer. The writer locks them for read-only access.
private struct DepthBuffers: @unchecked Sendable {
    let depth: CVPixelBuffer
    let confidence: CVPixelBuffer?

    func sample() -> DepthSample? {
        let width = CVPixelBufferGetWidth(depth)
        let height = CVPixelBufferGetHeight(depth)
        let format = CVPixelBufferGetPixelFormatType(depth)
        guard (1...16384).contains(width), (1...16384).contains(height),
              format == kCVPixelFormatType_DepthFloat32 || format == kCVPixelFormatType_OneComponent32Float,
              CVPixelBufferLockBaseAddress(depth, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(depth, .readOnly) }
        let depthStride = CVPixelBufferGetBytesPerRow(depth)
        guard let depthBase = CVPixelBufferGetBaseAddress(depth),
              depthStride >= width * MemoryLayout<Float>.stride else { return nil }

        let confidenceBuffer = lockConfidence(width: width, height: height)
        defer {
            if let confidenceBuffer { CVPixelBufferUnlockBaseAddress(confidenceBuffer, .readOnly) }
        }
        let confidenceBase = confidenceBuffer.flatMap { CVPixelBufferGetBaseAddress($0) }
        let confidenceStride = confidenceBuffer.map { CVPixelBufferGetBytesPerRow($0) } ?? 0
        let gridWidth = min(width, 64)
        let gridHeight = min(height, 48)
        var depthBits = [UInt32]()
        depthBits.reserveCapacity(gridWidth * gridHeight)
        var confidenceBytes = [UInt8]()
        if confidenceBase != nil { confidenceBytes.reserveCapacity(gridWidth * gridHeight) }

        for row in 0..<gridHeight {
            let y = (2 * row + 1) * height / (2 * gridHeight)
            let depthRow = depthBase.advanced(by: y * depthStride)
            for column in 0..<gridWidth {
                let x = (2 * column + 1) * width / (2 * gridWidth)
                let meters = depthRow.loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
                depthBits.append(meters.isFinite && meters > 0 ? meters.bitPattern.littleEndian : 0)
                if let confidenceBase {
                    let level = confidenceBase.load(fromByteOffset: y * confidenceStride + x, as: UInt8.self)
                    confidenceBytes.append(level <= 2 ? level : 255)
                }
            }
        }
        return DepthSample(sourceWidth: width, sourceHeight: height, gridWidth: gridWidth, gridHeight: gridHeight,
                           metersFloat32LE: depthBits.withUnsafeBytes { Data($0) },
                           confidenceUInt8: confidenceBase == nil ? nil : Data(confidenceBytes))
    }

    private func lockConfidence(width: Int, height: Int) -> CVPixelBuffer? {
        guard let confidence,
              CVPixelBufferGetPixelFormatType(confidence) == kCVPixelFormatType_OneComponent8,
              CVPixelBufferGetWidth(confidence) == width,
              CVPixelBufferGetHeight(confidence) == height,
              CVPixelBufferGetBytesPerRow(confidence) >= width,
              CVPixelBufferLockBaseAddress(confidence, .readOnly) == kCVReturnSuccess else { return nil }
        return confidence
    }
}

private struct ConfidenceCounts: Encodable, Sendable {
    let count: Int
    var low = 0
    var medium = 0
    var high = 0
    var unknown = 0

    init<Element>(_ elements: [Element], confidence: KeyPath<Element, CapturedRoom.Confidence>) {
        count = elements.count
        for element in elements {
            switch element[keyPath: confidence] {
            case .low: low += 1
            case .medium: medium += 1
            case .high: high += 1
            @unknown default: unknown += 1
            }
        }
    }
}

private struct RoomPayload: Encodable, Sendable {
    let update: ScanDiagnostics.RoomUpdate
    let walls: ConfidenceCounts
    let floors: ConfidenceCounts
    let doors: ConfidenceCounts
    let openings: ConfidenceCounts
    let windows: ConfidenceCounts
    let objects: ConfidenceCounts
}

private struct ProducerCounts: Encodable, Sendable {
    var framesDroppedByQueue = 0
    var roomUpdatesReceived = 0
    var roomUpdatesCoalesced = 0
    var roomUpdatesDroppedByQueue = 0
    var controlsDroppedByQueue = 0
}

private struct TerminalPayload: Encodable {
    let outcome: ScanDiagnostics.Outcome
    let producer: ProducerCounts
    let recordsWrittenBeforeTerminal: Int
    let sampleRecordsDroppedBySize: Int
    let controlRecordsDroppedBySize: Int
}

private struct Record<Payload: Encodable>: Encodable {
    let kind: String
    let elapsedSeconds: Double
    let payload: Payload
}

/// The writer queue owns the handle, encoder, byte count, and error state after initialization.
private final class ScanDiagnosticsWriter: @unchecked Sendable {
    enum Lane: Sendable { case frame, roomUpdate, control }

    private static let fileLimit = 8 * 1024 * 1024
    private static let controlReserve = 64 * 1024
    private static let terminalReserve = 4 * 1024
    private let queue = DispatchQueue(label: "scan.diagnostics.writer", qos: .utility)
    private let frameSlots = DispatchSemaphore(value: 1)
    private let roomSlots = DispatchSemaphore(value: 4)
    private let controlSlots = DispatchSemaphore(value: 8)
    private let file: FileHandle
    private let encoder = JSONEncoder()
    private var bytes = 0
    private var records = 0
    private var sampleSizeDrops = 0
    private var controlSizeDrops = 0
    private var firstError: (any Error)?
    private var lastSync = ProcessInfo.processInfo.systemUptime

    init(url: URL, header: Header) throws {
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        }
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                  ofItemAtPath: url.path)
            let line = try encode("header", elapsed: 0, payload: header)
            try append(line)
            try file.synchronize()
        } catch {
            try? file.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    func reserve(_ lane: Lane) -> Bool {
        slots(for: lane).wait(timeout: .now()) == .success
    }

    func submit<Payload: Encodable & Sendable>(_ kind: String, lane: Lane, elapsed: Double,
                                              payload: @escaping @Sendable () -> Payload) {
        queue.async {
            defer { self.slots(for: lane).signal() }
            guard self.firstError == nil else { return }
            let reserved = lane == .control ? Self.terminalReserve : Self.controlReserve
            let budget = Self.fileLimit - reserved
            do {
                if self.bytes < budget {
                    let line = try self.encode(kind, elapsed: elapsed, payload: payload())
                    if line.count <= budget - self.bytes {
                        try self.append(line)
                        let now = ProcessInfo.processInfo.systemUptime
                        if now - self.lastSync >= 2 {
                            try self.file.synchronize()
                            self.lastSync = now
                        }
                        return
                    }
                }
                if lane == .control { self.controlSizeDrops += 1 }
                else { self.sampleSizeDrops += 1 }
            } catch {
                self.firstError = error
            }
        }
    }

    func finish(_ outcome: ScanDiagnostics.Outcome, elapsed: Double, counts: ProducerCounts,
                completion: (@Sendable (Result<Void, Error>) -> Void)? = nil) {
        queue.async {
            var failure = self.firstError
            do {
                if failure == nil {
                    let terminal = TerminalPayload(outcome: outcome, producer: counts,
                                                   recordsWrittenBeforeTerminal: self.records,
                                                   sampleRecordsDroppedBySize: self.sampleSizeDrops,
                                                   controlRecordsDroppedBySize: self.controlSizeDrops)
                    let line = try self.encode("terminal", elapsed: elapsed, payload: terminal)
                    guard line.count <= Self.fileLimit - self.bytes else { throw CocoaError(.fileWriteOutOfSpace) }
                    try self.append(line)
                }
            } catch {
                if failure == nil { failure = error }
            }
            do { try self.file.synchronize() }
            catch { if failure == nil { failure = error } }
            do { try self.file.close() }
            catch { if failure == nil { failure = error } }
            if let completion {
                completion(Result {
                    if let failure { throw failure }
                })
            }
        }
    }

    private func slots(for lane: Lane) -> DispatchSemaphore {
        switch lane {
        case .frame: return frameSlots
        case .roomUpdate: return roomSlots
        case .control: return controlSlots
        }
    }

    private func encode<Payload: Encodable>(_ kind: String, elapsed: Double, payload: Payload) throws -> Data {
        var line = try encoder.encode(Record(kind: kind, elapsedSeconds: elapsed, payload: payload))
        line.append(0x0A)
        return line
    }

    private func append(_ line: Data) throws {
        do {
            try file.write(contentsOf: line)
            bytes += line.count
            records += 1
        } catch {
            // A short write can leave half a JSON line on disk.
            try? file.truncate(atOffset: UInt64(bytes))
            throw error
        }
    }
}
