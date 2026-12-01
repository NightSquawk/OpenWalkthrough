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
    private let clock: @Sendable () -> Double
    private let started: Double
    private let includeDepth: Bool
    private var lastFrameAt = -Double.infinity
    private var lastFrameTimestamp = -Double.infinity
    private var lastDepthAt = -Double.infinity
    private var lastRoomAt = -Double.infinity
    private var counts = ProducerCounts()
    private var wallMonitor = DiagnosticWallMonitor()
    private var closeTask: Task<Void, Error>?

    init(runID: UUID, directory: URL, includeDepth: Bool = false,
         clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) throws {
        self.clock = clock
        started = clock()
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
            let now = clock() - started
            var finalCounts = counts
            finalCounts.trackingContinuity.end(at: now)
            writer.finish(.abandoned, elapsed: now, counts: finalCounts)
        }
    }

    func record(_ event: Event) {
        guard closeTask == nil else { return }
        let now = elapsed
        switch event {
        case .scanning: counts.trackingContinuity.begin(at: now)
        case .finishRequested, .captureEnded, .processing: counts.trackingContinuity.end(at: now)
        default: break
        }
        submitControl("lifecycle", EventPayload(event: event), at: now)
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
        recordFrame(timestamp: frame.timestamp, tracking: Self.tracking(frame.camera.trackingState),
                    camera: { Self.metadata(frame, tracking: $0) }, depthBuffers: {
            frame.sceneDepth.map { DepthBuffers(depth: $0.depthMap, confidence: $0.confidenceMap) }
        })
    }

    func recordFrame(timestamp: Double, tracking: @autoclosure () -> String,
                     camera: (String) -> FrameMetadata, depthBuffers: () -> DepthBuffers?) {
        let now = elapsed
        guard closeTask == nil, counts.trackingContinuity.windowEndSeconds == nil,
              now.isFinite, now - lastFrameAt >= 0.5, timestamp.isFinite, timestamp > lastFrameTimestamp else { return }
        lastFrameAt = now
        lastFrameTimestamp = timestamp
        let state = tracking()
        // Writer congestion and the diagnostic file cap can drop individual records. They cannot
        // turn an observed tracking problem into an apparent gap in the terminal summary.
        counts.trackingContinuity.observe(state, at: now)
        guard writer.reserve(.frame) else {
            counts.framesDroppedByQueue += 1
            return
        }
        let metadata = camera(state)
        let depth: FrameDepth
        if !includeDepth {
            depth = .disabled
        } else if counts.depthSamplesOffered >= Header.depthLimit {
            counts.framesWithoutDepthDueToBudget += 1
            depth = .budgetExhausted
        } else if now - lastDepthAt < 2 {
            depth = .throttled
        } else if let sample = depthBuffers() {
            depth = .available(sample)
            counts.depthSamplesOffered += 1
            lastDepthAt = now
        } else {
            depth = .unavailable
        }
        writer.submit("ar_frame", lane: .frame, elapsed: now) {
            FramePayload(camera: metadata, depth: depth)
        }
    }

    private static func metadata(_ frame: ARFrame, tracking: String) -> FrameMetadata {
        let camera = frame.camera
        let pose = camera.transform
        let k = camera.intrinsics
        var mesh = MeshCounts()
        for case let anchor as ARMeshAnchor in frame.anchors {
            mesh.anchors += 1
            mesh.vertices += anchor.geometry.vertices.count
            mesh.faces += anchor.geometry.faces.count
        }
        return FrameMetadata(
            arTimestampSeconds: frame.timestamp,
            cameraToWorldColumnMajor: [pose.columns.0, pose.columns.1, pose.columns.2, pose.columns.3]
                .flatMap { [$0.x, $0.y, $0.z, $0.w] }.map { $0.isFinite ? $0 : nil },
            imageIntrinsicsColumnMajor: [k.columns.0, k.columns.1, k.columns.2]
                .flatMap { [$0.x, $0.y, $0.z] }.map { $0.isFinite ? $0 : nil },
            imageWidthPixels: Int(camera.imageResolution.width),
            imageHeightPixels: Int(camera.imageResolution.height),
            tracking: tracking,
            worldMapping: Self.mapping(frame.worldMappingStatus),
            mesh: mesh
        )
    }

    /// RoomPlan updates are coalesced to one per second. Final rooms bypass the update interval.
    @discardableResult
    func recordRoom(_ room: CapturedRoom, update: RoomUpdate = .update) -> DiagnosticWallRevision? {
        guard closeTask == nil else { return nil }
        let now = elapsed
        let lane: ScanDiagnosticsWriter.Lane
        switch update {
        case .update:
            counts.roomUpdatesReceived += 1
            guard now - lastRoomAt >= 1 else {
                counts.roomUpdatesCoalesced += 1
                return nil
            }
            lastRoomAt = now
            lane = .roomUpdate
        case .final:
            lane = .control
        }
        let revision = recordWallFits(Self.wallFits(room), at: now)
        guard writer.reserve(lane) else {
            if update == .update { counts.roomUpdatesDroppedByQueue += 1 }
            else { counts.controlsDroppedByQueue += 1 }
            return revision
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
        return revision
    }

    @discardableResult
    func recordWallFits(_ walls: [DiagnosticWallFit], at now: Double) -> DiagnosticWallRevision? {
        guard closeTask == nil else { return nil }
        let revision = wallMonitor.inspect(walls, at: now)
        if let revision {
            submitControl("wall_fit_revision", revision, at: now)
        }
        counts.wallFits = wallMonitor.summary
        return wallMonitor.latestRevision
    }

    static func wallFits(_ room: CapturedRoom) -> [DiagnosticWallFit] {
        room.walls.prefix(DiagnosticWallMonitor.wallLimit).compactMap(Self.wallFit)
    }

    private static func wallFit(_ surface: CapturedRoom.Surface) -> DiagnosticWallFit? {
        guard surface.curve == nil else { return nil }
        let t = surface.transform, center = t.columns.3
        let width = surface.dimensions.x * 0.5
        let extent = t.columns.0 * width
        let halfHeight = abs(t.columns.1.y * surface.dimensions.y) * 0.5
        return DiagnosticWallFit(id: surface.identifier,
                                 start: SIMD2(Double(center.x - extent.x), Double(center.z - extent.z)),
                                 end: SIMD2(Double(center.x + extent.x), Double(center.z + extent.z)),
                                 bottom: Double(center.y - halfHeight), top: Double(center.y + halfHeight))
    }

    /// Stop accepting records immediately. Await .value to confirm the file was synchronized and closed.
    /// This unstructured task also runs when called from a cancelled scan task or synchronous defer.
    @discardableResult
    func close(_ outcome: Outcome) -> Task<Void, Error> {
        if let closeTask { return closeTask }
        let finalElapsed = elapsed
        let writer = writer
        counts.trackingContinuity.end(at: finalElapsed)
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

    private var elapsed: Double { clock() - started }

    private func submitControl<Payload: Encodable & Sendable>(_ kind: String, _ payload: Payload, at now: Double? = nil) {
        guard closeTask == nil else { return }
        guard writer.reserve(.control) else {
            counts.controlsDroppedByQueue += 1
            return
        }
        writer.submit(kind, lane: .control, elapsed: now ?? elapsed) { payload }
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
    static let depthLimit = 160
    let schemaVersion = 1
    let maxDepthSamples = Self.depthLimit
    let wallFitAccounting = "Changes to RoomPlan's estimate for the same straight wall UUID over a shared span. Neither cause nor physical wall movement is inferred."
    let wallFitAngleThresholdDegrees = DiagnosticWallMonitor.angleThresholdDegrees
    let wallFitPerpendicularThresholdMeters = DiagnosticWallMonitor.shiftThresholdMeters
    let wallFitReferenceLimit = DiagnosticWallMonitor.wallLimit
    let wallFitEventLimit = DiagnosticWallMonitor.eventLimit
    let trackingGapThresholdSeconds = DiagnosticTrackingContinuity.gapThreshold
    let trackingAccounting = "Polling elapsed time within active capture. Equal adjacent states accrue interval seconds. Changes accrue transition seconds. Intervals over the gap threshold are unobserved gaps. Short unsampled start/end intervals are unobserved edges. Normal tracking does not measure pose or geometry accuracy."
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

struct MeshCounts: Encodable, Sendable {
    var anchors = 0
    var vertices = 0
    var faces = 0
}

struct FrameMetadata: Encodable, Sendable {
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
        case .budgetExhausted: result = ("budget_exhausted", nil)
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
    case disabled, throttled, budgetExhausted, unavailable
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
struct DepthBuffers: @unchecked Sendable {
    let depth: CVPixelBuffer
    let confidence: CVPixelBuffer?

    fileprivate func sample() -> DepthSample? {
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

/// Only adjacent samples with the same ARKit state contribute to that state's observed duration.
/// The first and last sample bound an episode. Unseen time never adds to a tracking-loss interval.
private struct DiagnosticTrackingContinuity: Encodable, Sendable {
    static let gapThreshold = 2.0
    struct Totals: Encodable, Sendable {
        var polls = 0
        var intervalSeconds = 0.0

        mutating func record(_ seconds: Double) {
            polls += 1
            intervalSeconds += seconds
        }
    }
    private enum State { case normal, limited, unavailable, unknown }
    private var previous: State?
    private var previousWasRelocalizing = false
    var windowStartSeconds: Double?
    var windowEndSeconds: Double?
    var firstPollSeconds: Double?
    var lastPollSeconds: Double?
    var normal = Totals()
    var limited = Totals()
    var unavailable = Totals()
    var unknown = Totals()
    var relocalizingPolls = 0
    var relocalizingIntervalSeconds = 0.0
    var transitionIntervals = 0
    var transitionSeconds = 0.0
    var unobservedEdgeSeconds = 0.0
    var gapCount = 0
    var gapSeconds = 0.0
    var longestGapSeconds = 0.0
    var longestGapStartSeconds: Double?

    enum CodingKeys: String, CodingKey {
        case windowStartSeconds, windowEndSeconds, firstPollSeconds, lastPollSeconds
        case normal, limited, unavailable, unknown, relocalizingPolls, relocalizingIntervalSeconds, transitionIntervals, transitionSeconds
        case unobservedEdgeSeconds, gapCount, gapSeconds, longestGapSeconds, longestGapStartSeconds
    }

    mutating func begin(at time: Double) {
        if windowStartSeconds == nil { windowStartSeconds = time }
    }

    mutating func observe(_ tracking: String, at time: Double) {
        begin(at: time)
        let state: State
        if tracking == "normal" { state = .normal }
        else if tracking == "not_available" { state = .unavailable }
        else if tracking.hasPrefix("limited_") { state = .limited }
        else { state = .unknown }
        let relocalizing = tracking == "limited_relocalizing"
        if relocalizing { relocalizingPolls += 1 }
        var observedSeconds = 0.0
        if let last = lastPollSeconds, let previous {
            let delta = time - last
            if delta > Self.gapThreshold { addGap(from: last, seconds: delta) }
            else if previous == state { observedSeconds = delta }
            else {
                transitionIntervals += 1
                transitionSeconds += delta
            }
        } else if let start = windowStartSeconds {
            firstPollSeconds = time
            addEdge(from: start, to: time)
        }
        switch state {
        case .normal: normal.record(observedSeconds)
        case .limited: limited.record(observedSeconds)
        case .unavailable: unavailable.record(observedSeconds)
        case .unknown: unknown.record(observedSeconds)
        }
        if relocalizing && previousWasRelocalizing { relocalizingIntervalSeconds += observedSeconds }
        lastPollSeconds = time
        previous = state
        previousWasRelocalizing = relocalizing
    }

    mutating func end(at time: Double) {
        guard windowEndSeconds == nil, let last = lastPollSeconds ?? windowStartSeconds, time >= last else { return }
        addEdge(from: last, to: time)
        windowEndSeconds = time
    }

    private mutating func addEdge(from start: Double, to end: Double) {
        let delta = end - start
        if delta > Self.gapThreshold { addGap(from: start, seconds: delta) }
        else { unobservedEdgeSeconds += delta }
    }

    private mutating func addGap(from start: Double, seconds: Double) {
        gapCount += 1
        gapSeconds += seconds
        if seconds > longestGapSeconds {
            longestGapStartSeconds = start
            longestGapSeconds = seconds
        }
    }
}

private struct ProducerCounts: Encodable, Sendable {
    var trackingContinuity = DiagnosticTrackingContinuity()
    var wallFits = DiagnosticWallMonitor.Summary()
    var depthSamplesOffered = 0
    var framesWithoutDepthDueToBudget = 0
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
        // A pair of 64×48 grids uses at most 20,480 base64 bytes per depth offer (3.125 MiB
        // for 160 offers). Suppress optional JSON slash escaping to keep that bound exact.
        encoder.outputFormatting = [.withoutEscapingSlashes]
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
