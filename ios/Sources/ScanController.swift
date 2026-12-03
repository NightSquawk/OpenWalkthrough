import ARKit
import AVFoundation
import RealityKit
import RoomPlan
import SwiftUI

@MainActor
final class ScanController: NSObject, ObservableObject, RoomCaptureSessionDelegate {
    enum State: Equatable { case ready, starting, scanning, processing }
    enum Mode: String, CaseIterable {
        case mesh = "Mesh", room = "Room", depth = "Depth"

        var previewTitle: String {
            switch self {
            case .mesh: "Walkthrough"
            case .room: "Room layout"
            case .depth: "Depth"
            }
        }
    }
    enum FlashlightStatus: Equatable {
        case waiting, unsupported, unavailable, off, turningOn, on

        var canToggle: Bool { self == .off || self == .turningOn || self == .on }
    }

    @Published private(set) var state = State.ready
    @Published private(set) var instruction = "Move slowly and revisit areas from different angles."
    @Published private(set) var scans = SavedScan.load()
    @Published private(set) var logs = ScanRunLog.load()
    @Published private(set) var registrationGuidance: String?
    @Published private(set) var tracking = "Starting tracking"
    @Published private(set) var triangleCount = 0
    @Published private(set) var livePlan: FloorPlan?
    @Published private(set) var liveStairSnapshot: StairScanSnapshot?
    let walkthroughMiniMap = WalkthroughMiniMapState()
    @Published private(set) var depthSample: DepthPreview?
    @Published private(set) var depthIssue: String?
    @Published private(set) var logIssue: String?
    @Published private(set) var pairsWritten = 0
    @Published private(set) var recordingIssue: String?
    @Published private(set) var savedID: UUID?
    @Published private(set) var pausedWalkthrough: PausedWalkthrough?
    @Published var area = WalkthroughArea()
    @Published private(set) var flashlightStatus = FlashlightStatus.waiting
    @Published private(set) var flashlightIssue: String?
    let captureLensChoices = CaptureOptics.choices
    @Published private(set) var captureLens = CaptureOptics.Lens.automatic
    @Published private(set) var activeCaptureLens = "Waiting for camera"
    @Published private(set) var previewZoom: CGFloat = 1
    @Published private(set) var liveCoverageEnabled = false
    @Published private(set) var showsPhotoSamples = false
    @Published private(set) var liveCoverageSummary = LiveCoverageSummary()
    @Published private(set) var gapGuidance = GapGuidance.waitingForDepth
    enum GapGuidance: String {
        case waitingForDepth = "Hold steady while LiDAR checks the view."
        case waitingForPhoto = "Hold steady for the first usable photo sample."
        case revisit = "Aim at the crosses from a different angle."
        case sampled = "The checked spots in view have photo samples."
        case marksUnavailable = "This view has photo gaps. The markers could not be drawn."
    }
    let photoProcessing = PhotoProcessing()
    let propertySurvey = PropertySurvey()
    let preferences = ScanPreferences()
    @Published var mode = Mode.mesh
    @Published var errorMessage: String?
    private(set) var offerCameraSettings = false
    let supported = RoomCaptureSession.isSupported && ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)

    private var view: ARView?
    private var renderer: LiveMeshRenderer?
    private var coverageRenderer: LiveCoverageRenderer?
    private var coverageWorker: LiveCoverageWorker?
    private var coverageMap = LiveCoverageMap()
    private var gapOverlay: PhotoGapOverlay?
    private var photoEvidence = PhotoGapEvidence()
    private var committedViews = CommittedPhotoViews()
    private var lastGapCounts: PhotoGapCounts?
    private var nextGapCheck = 0.0
    private var gapPasses = 0
    private var peakGapMillis = 0.0
    private var samplesNeedRedraw = false
    private var roomSession: RoomCaptureSession?
    private var snapshot: [MeshChunk] = []
    private var latestRoom: CapturedRoom?
    private var stairCapture = StairScanCapture()
    private struct RoomCheckpoint {
        let room: CapturedRoom
        let stairs: StairScanCapture
    }
    private var checkpoints = LiveRegistrationCheckpoints<RoomCheckpoint>()
    private var registration: LiveRegistrationGuard?
    private var guidanceUntil = -Double.infinity
    private var fallbackWallMonitor = DiagnosticWallMonitor()
    private var nextFallbackWallCheck = -Double.infinity
    private var stairUpdate: Task<Void, Never>?
    private var nextStairUpdate = 0.0
    private var nextStairCheckpoint = 0.0
    private var attemptedStairCheckpoint = false
    private var nextRoomUpdate = 0.0
    private var lastFrameTime = -1.0
    private var lastFreshFrameAt = 0.0
    private var depthRequests = 0
    private var restoredMeshClassification = false
    private let supportsClassifiedMesh = ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification)
    private var nextDepthRequest = 0.0
    private var lastConfiguration = ""
    private var sawDepthFrame = false
    private var previousIdleSetting: Bool?
    private var backgroundSave = UIBackgroundTaskIdentifier.invalid
    private var samplingTask: Task<Void, Never>?
    private var stopTimeout: Task<Void, Never>?
    private var building = false
    private var runID = UUID()
    private let walkthroughs = WalkthroughJournal(directory: SavedScan.directory)
    private var activeWalkthrough: PausedWalkthrough?
    private var finishingWalkthrough = false
    private var diagnostics: ScanDiagnostics?
    private var recorder: RGBDRecorder?
    private var frameLink: CADisplayLink?
    private var offeredTimestamp = -Double.infinity
    private var captureFrameFloor = -Double.infinity
    private var displayTicks = 0
    private var lastStatsTime = 0.0
    private var lastCounterTime = 0.0
    private var frameDrain: Task<RGBDStats, Never>?
    private var captureVisible = false
    private var sceneActive = false
    private var flashlightHasFreshFrame = false
    private var torchDevice: AVCaptureDevice?
    private var torchDeviceResolved = false
    private var torchNeedsOff = false
    private var torchActivationDeadline: TimeInterval?
    private var initialAlternateFormat: ARConfiguration.VideoFormat?
    private var fallbackLensAt: TimeInterval?
    private var lastOpticsDescription = ""
    private static let lensPreferenceKey = "scan.captureLens"

    override init() {
        super.init()
        Task.detached(priority: .utility) { SavedScan.finishInterruptedDiscards() }
        if let value = UserDefaults.standard.string(forKey: Self.lensPreferenceKey),
           let lens = CaptureOptics.Lens(rawValue: value), captureLensChoices.contains(lens) {
            captureLens = lens
        }
        do {
            if let visit = try walkthroughs.restore(savedIDs: Set(scans.map(\.id))) { showPaused(visit) }
        } catch {
            errorMessage = "Couldn't restore the open walkthrough. \(error.localizedDescription)"
        }
    }

    func cameraView() -> ARView {
        if let view { return view }
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        self.view = view
        renderer = LiveMeshRenderer(view: view)
        coverageRenderer = LiveCoverageRenderer(view: view)
        gapOverlay = PhotoGapOverlay(view: view)
        return view
    }

    func start() async {
        guard pausedWalkthrough == nil, photoProcessing.activeID == nil else { return }
        await startSegment(resuming: nil)
    }

    func resumeWalkthrough() async {
        guard let visit = pausedWalkthrough else { return }
        await startSegment(resuming: visit)
    }

    private func useProperty(of visit: PausedWalkthrough) {
        propertySurvey.propertyName = visit.propertyName
        propertySurvey.streetAddress = visit.streetAddress
        propertySurvey.unit = visit.unit
    }

    private func showPaused(_ visit: PausedWalkthrough) {
        pausedWalkthrough = visit
        useProperty(of: visit)
        if let last = visit.segmentIDs.last {
            let directory = SavedScan.directory.appending(path: last.uuidString)
            let previous = (try? WalkthroughAreaTimeline.load(in: directory).markers.last?.area) ?? WalkthroughArea()
            area = WalkthroughArea(structure: previous.structure, level: previous.level)
        }
    }

    func markArea(_ newArea: WalkthroughArea) throws {
        guard state == .scanning, let recorder else { throw CocoaError(.userCancelled) }
        let stats = recorder.stats
        let package = SavedScan.directory.appending(path: runID.uuidString, directoryHint: .isDirectory)
        try newArea.save(in: package, startingAt: stats.written + stats.pending)
        area = newArea.normalized
    }

    private func startSegment(resuming visit: PausedWalkthrough?) async {
        guard state == .ready, pausedWalkthrough?.id == visit?.id, supported,
              UIApplication.shared.applicationState == .active else { return }
        resetLiveCoverage()
        walkthroughMiniMap.reset()
        state = .starting
        runID = UUID()
        finishingWalkthrough = false
        logIssue = nil
        offerCameraSettings = false
        do {
            diagnostics = try ScanDiagnostics(runID: runID, directory: ScanRunLog.directory, includeDepth: true)
            diagnostics?.record(.starting)
        } catch {
            logIssue = "Diagnostic log unavailable: \(error.localizedDescription)"
        }
        let requestedRun = runID
        let locationOverride = visit?.locationOverride ?? propertySurvey.locationOverride
        let wantsLocation = locationOverride ?? (preferences.locationDefault == true)
        let authorized = await preferences.requestCameraIfNeeded()
        guard state == .starting, requestedRun == runID else { return }
        guard authorized else {
            switch preferences.cameraAuthorization {
            case .denied:
                offerCameraSettings = true
                errorMessage = "Allow Camera access in iPhone Settings to scan a room."
                diagnostics?.record(.cameraPermissionDenied)
            case .restricted:
                errorMessage = "Camera access is restricted on this iPhone."
                diagnostics?.record(.cameraPermissionDenied)
            default:
                errorMessage = "Tap Scan again when you're ready to allow camera access."
                diagnostics?.note("camera_permission", "request_interrupted")
            }
            closeLog(.failed)
            state = .ready
            return
        }
        diagnostics?.record(.cameraPermissionGranted)
        if wantsLocation {
            await preferences.requestLocationIfNeeded()
            guard state == .starting, requestedRun == runID else { return }
        }
        await photoProcessing.yieldToCapture()
        guard state == .starting, requestedRun == runID else { return }
        guard UIApplication.shared.applicationState != .background else { cancelCapture(); return }
        diagnostics?.note("site_location", "requested=\(wantsLocation) authorization=\(preferences.locationAuthorization.rawValue)")
        var createdPackage: URL?
        do {
            let directory = try SavedScan.beginRecording(id: runID)
            let package = directory.deletingLastPathComponent()
            createdPackage = package
            let alignment = LiveRegistrationGuard(directory: package, verify: { previous, current in
                guard let fit = try? RegistrationMotion.estimate(previous: previous, current: current, raw: directory) else { return (.inconclusive, nil) }
                let evidence = LiveRegistrationBoundary.Evidence(inlierCount: fit.inlierCount, fittedResidualMeters: fit.medianResidual,
                                                                 savedResidualMeters: fit.savedMedianResidual)
                let verdict = LiveRegistrationGuard.classify(inliers: fit.inlierCount, fittedError: fit.medianResidual, savedError: fit.savedMedianResidual)
                return (verdict, evidence)
            }, notify: { [weak self] event in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.runID == requestedRun, self.state == .scanning || self.state == .processing else { return }
                    self.registrationEvent(event)
                }
            })
            let newRecorder = try RGBDRecorder(directory: directory, onCommit: { alignment.accept($0) })
            try area.save(in: package)
            if let visit { useProperty(of: visit) }
            propertySurvey.begin(scanDirectory: package, includeLocation: wantsLocation)
            if let issue = propertySurvey.saveIssue {
                throw NSError(domain: "RoomScan", code: 2, userInfo: [NSLocalizedDescriptionKey: issue])
            }
            activeWalkthrough = try walkthroughs.begin(segment: runID, resuming: visit,
                                                       propertyName: propertySurvey.propertyName,
                                                       streetAddress: propertySurvey.streetAddress, unit: propertySurvey.unit,
                                                       locationOverride: locationOverride)
            registration = alignment
            recorder = newRecorder
            pausedWalkthrough = nil
            savedID = nil
        } catch {
            propertySurvey.cancel()
            if visit == nil { propertySurvey.locationOverride = locationOverride }
            if let createdPackage { try? FileManager.default.removeItem(at: createdPackage) }
            errorMessage = "Couldn’t start the walkthrough segment. \(error.localizedDescription)"
            diagnostics?.recordError(error, phase: .startup)
            closeLog(.failed)
            state = .ready
            photoProcessing.captureEnded()
            return
        }
        pairsWritten = 0
        recordingIssue = nil
        displayTicks = 0
        lastStatsTime = ProcessInfo.processInfo.systemUptime
        lastCounterTime = 0
        let session = cameraView().session
        captureFrameFloor = session.currentFrame?.timestamp ?? -.infinity
        offeredTimestamp = captureFrameFloor
        let configuration = ARWorldTrackingConfiguration()
        configuration.sceneReconstruction = supportsClassifiedMesh ? .meshWithClassification : .mesh
        configuration.planeDetection = [.horizontal, .vertical]
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { configuration.frameSemantics.insert(.sceneDepth) }
        let withPeople = configuration.frameSemantics.union(.personSegmentation)
        if ARWorldTrackingConfiguration.supportsFrameSemantics(withPeople) {
            configuration.frameSemantics = withPeople
        }
        initialAlternateFormat = nil
        fallbackLensAt = nil
        let requested = CaptureOptics.format(for: captureLens, in: ARWorldTrackingConfiguration.supportedVideoFormats)
        if let requested {
            if requested.captureDeviceType != configuration.videoFormat.captureDeviceType {
                initialAlternateFormat = requested
                fallbackLensAt = ProcessInfo.processInfo.systemUptime + 4
            }
            configuration.videoFormat = requested
        }
        diagnostics?.note("scan_camera_start", "requested=\(captureLens.rawValue) configured=\(configuration.videoFormat.captureDeviceType.rawValue)")
        activeCaptureLens = "Waiting for camera"
        lastOpticsDescription = ""
        previewZoom = 1
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        let capture = RoomCaptureSession(arSession: session)
        capture.delegate = self
        roomSession = capture
        mode = .mesh
        triangleCount = 0
        tracking = "Starting tracking"
        nextRoomUpdate = 0
        lastFrameTime = captureFrameFloor
        lastFreshFrameAt = ProcessInfo.processInfo.systemUptime
        depthRequests = 0
        restoredMeshClassification = false
        nextDepthRequest = lastFreshFrameAt + 0.8
        lastConfiguration = ""
        sawDepthFrame = false
        depthIssue = nil
        previousIdleSetting = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        instruction = "Move slowly along the walls. Revisit gaps from another angle."
        state = .scanning
        coverageWorker = LiveCoverageWorker()
        liveCoverageEnabled = preferences.coverageEnabled
        showsPhotoSamples = preferences.photoSamplesEnabled
        diagnostics?.note("coverage_toggle", "enabled=\(liveCoverageEnabled) patches=0 reason=scan_start")
        updateCoverageVisibility()
        capture.run(configuration: RoomCaptureSession.Configuration())
        diagnostics?.record(.scanning)
        let link = CADisplayLink(target: self, selector: #selector(recordFrame))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        frameLink = link
        link.add(to: .main, forMode: .common)
        samplingTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.sampleFrame()
                try? await Task.sleep(for: .milliseconds(83))
            }
        }
    }

    @objc private func recordFrame() {
        guard state == .scanning, let recorder else { return }
        displayTicks += 1
        if let frame = view?.session.currentFrame, frame.timestamp > offeredTimestamp {
            offeredTimestamp = frame.timestamp
            if case .normal = frame.camera.trackingState {
                registration?.observe(timestamp: frame.timestamp, pose: frame.camera.transform)
            } else { registration?.observe(timestamp: frame.timestamp, pose: nil) }
            if captureVisible && sceneActive {
                let configuration = view?.session.configuration
                recorder.offer(frame, coverageWorker: coverageWorker,
                               coverageRequiresPeopleMask: configuration?.frameSemantics.contains(.personSegmentation) == true ||
                                   configuration?.frameSemantics.contains(.personSegmentationWithDepth) == true)
            } else {
                recorder.offer(frame)
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastCounterTime >= 0.2 else { return }
        lastCounterTime = now
        if registrationGuidance != nil, now >= guidanceUntil { registrationGuidance = nil }
        let stats = recorder.stats
        if pairsWritten != stats.written { pairsWritten = stats.written }
        if recordingIssue != stats.issue { recordingIssue = stats.issue }
        if let ready = coverageWorker?.takeReadyView() {
            if let view = ready.view { committedViews.insert(view) }
            let patches = ready.patches
            photoEvidence.record(patches)
            let added = coverageMap.add(patches)
            if !added.isEmpty {
                let summary = coverageMap.summary
                if showsLiveCoverage && showsPhotoSamples {
                    if summary.spacingMeters != liveCoverageSummary.spacingMeters {
                        coverageRenderer?.reset()
                        coverageRenderer?.setVisible(true)
                    }
                    coverageRenderer?.append(added)
                } else {
                    samplesNeedRedraw = true
                }
                liveCoverageSummary = summary
            }
        }
        guard now - lastStatsTime >= 1 else { return }
        let hz = Int((Double(displayTicks) / (now - lastStatsTime)).rounded())
        diagnostics?.note("rgbd_capture", "offered=\(stats.offered) written=\(stats.written) missingDepth=\(stats.missingDepth) limitedTracking=\(stats.limitedTracking) throttled=\(stats.throttled) backpressure=\(stats.backpressure) pending=\(stats.pending) dropped=\(stats.dropped) bytes=\(stats.bytes) displayTicksPerSecond=\(hz) thermal=\(ProcessInfo.processInfo.thermalState.rawValue) preview=\(mode.rawValue) meshBatches=\(renderer?.batchesStarted ?? 0) meshRevisions=\(renderer?.revisionsApplied ?? 0)")
        if showsLiveCoverage {
            diagnostics?.note("live_coverage", "patches=\(liveCoverageSummary.patchCount) spacingMeters=\(liveCoverageSummary.spacingMeters)")
            diagnostics?.note("photo_gaps", "checked=\(lastGapCounts?.checked ?? 0) missing=\(lastGapCounts?.missing ?? 0) drawn=\(lastGapCounts?.drawn ?? 0) usableDepth=\(lastGapCounts?.usableDepth ?? false) evidence=\(photoEvidence.count) passes=\(gapPasses) peakUpdateMillis=\(Int(peakGapMillis.rounded(.up))) showSamples=\(showsPhotoSamples)")
        }
        gapPasses = 0
        peakGapMillis = 0
        displayTicks = 0
        lastStatsTime = now
    }

    func setMode(_ newMode: Mode) {
        guard mode != newMode else { return }
        if mode == .mesh { renderer?.reset() }
        mode = newMode
        if newMode == .mesh, let livePlan {
            walkthroughMiniMap.setDrawing(MiniMapDrawing(plan: livePlan))
        } else {
            walkthroughMiniMap.clearCamera()
        }
        updateCoverageVisibility()
        diagnostics?.note("view_changed", newMode.rawValue)
        if newMode != .depth { depthSample = nil }
    }

    func setCaptureLens(_ lens: CaptureOptics.Lens) {
        guard state == .ready, captureLensChoices.contains(lens) else { return }
        captureLens = lens
        UserDefaults.standard.set(lens.rawValue, forKey: Self.lensPreferenceKey)
    }

    func setPreviewZoom(_ zoom: CGFloat) {
        guard state == .scanning, mode == .mesh, [1, 1.5, 2].contains(zoom), zoom != previewZoom else { return }
        previewZoom = zoom
        clearGapView()
    }

    func captureVisibilityChanged(_ visible: Bool) {
        captureVisible = visible
        updateCoverageVisibility()
        if !visible { walkthroughMiniMap.clearCamera() }
        if !visible { suspendFlashlight(reason: "capture_hidden") }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        sceneActive = phase == .active
        updateCoverageVisibility()
        if !sceneActive { walkthroughMiniMap.clearCamera() }
        if !sceneActive { suspendFlashlight(reason: "scene_inactive") }
        if phase == .background { enteredBackground() }
    }

    func setLiveCoverageEnabled(_ enabled: Bool) {
        guard state == .scanning, liveCoverageEnabled != enabled else { return }
        preferences.coverageEnabled = enabled
        liveCoverageEnabled = enabled
        diagnostics?.note("coverage_toggle", "enabled=\(enabled) patches=\(liveCoverageSummary.patchCount)")
        updateCoverageVisibility()
    }

    func setPhotoSamplesVisible(_ visible: Bool) {
        guard showsPhotoSamples != visible else { return }
        showsPhotoSamples = visible
        preferences.photoSamplesEnabled = visible
        updateCoverageVisibility()
    }

    private var showsLiveCoverage: Bool {
        liveCoverageEnabled && mode == .mesh && captureVisible && sceneActive
    }

    private func updateCoverageVisibility() {
        let drawSamples = showsLiveCoverage && showsPhotoSamples
        if drawSamples && samplesNeedRedraw {
            coverageRenderer?.reset()
            coverageRenderer?.append(coverageMap.representatives)
            samplesNeedRedraw = false
        }
        coverageRenderer?.setVisible(drawSamples)
        if !showsLiveCoverage { clearGapView() }
    }

    private func clearGapView() {
        if lastGapCounts != nil { gapOverlay?.reset() }
        lastGapCounts = nil
        nextGapCheck = 0
        if gapGuidance != .waitingForDepth { gapGuidance = .waitingForDepth }
    }

    private func checkPhotoGaps(frame: ARFrame, now: TimeInterval) {
        guard showsLiveCoverage, now >= nextGapCheck, let gapOverlay else { return }
        nextGapCheck = now + 0.3
        let start = ProcessInfo.processInfo.systemUptime
        let counts = gapOverlay.update(frame: frame, previewZoom: previewZoom, evidence: &photoEvidence, recent: committedViews)
        peakGapMillis = max(peakGapMillis, (ProcessInfo.processInfo.systemUptime - start) * 1000)
        gapPasses += 1
        lastGapCounts = counts
        let guidance: GapGuidance
        if !counts.usableDepth { guidance = .waitingForDepth }
        else if counts.missing > 0 && counts.drawn == 0 { guidance = .marksUnavailable }
        else if photoEvidence.count == 0 { guidance = .waitingForPhoto }
        else { guidance = counts.missing > 0 ? .revisit : .sampled }
        if guidance != gapGuidance { gapGuidance = guidance }
    }

    private func resetLiveCoverage() {
        clearGapView()
        photoEvidence = PhotoGapEvidence()
        committedViews = CommittedPhotoViews()
        gapPasses = 0
        peakGapMillis = 0
        samplesNeedRedraw = false
        coverageWorker?.stop()
        coverageWorker = nil
        coverageMap = LiveCoverageMap()
        coverageRenderer?.reset()
        if liveCoverageEnabled { liveCoverageEnabled = false }
        if liveCoverageSummary != LiveCoverageSummary() { liveCoverageSummary = LiveCoverageSummary() }
    }

    func toggleFlashlight() {
        if let torchDevice, torchDevice.torchMode == .on || torchDevice.isTorchActive {
            turnFlashlightOff(reason: "user")
            refreshFlashlight()
            return
        }
        guard state == .scanning, captureVisible, sceneActive, flashlightHasFreshFrame,
              !torchNeedsOff, let torchDevice, torchDevice.isTorchAvailable,
              torchDevice.isTorchModeSupported(.on) else {
            refreshFlashlight()
            return
        }
        do {
            try torchDevice.lockForConfiguration()
            defer { torchDevice.unlockForConfiguration() }
            try torchDevice.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel)
            torchActivationDeadline = ProcessInfo.processInfo.systemUptime + 1
            flashlightIssue = nil
            diagnostics?.note("flashlight_requested", "on")
        } catch {
            flashlightIssue = "The flashlight couldn’t turn on. Try again."
            diagnostics?.note("flashlight_error", "on: \(error.localizedDescription)")
        }
        refreshFlashlight()
    }

    private func suspendFlashlight(reason: String) {
        flashlightHasFreshFrame = false
        turnFlashlightOff(reason: reason)
        refreshFlashlight()
    }

    private func turnFlashlightOff(reason: String) {
        torchActivationDeadline = nil
        guard let torchDevice, torchDevice.torchMode == .on || torchDevice.isTorchActive else {
            if torchNeedsOff { flashlightIssue = nil }
            torchNeedsOff = false
            return
        }
        do {
            try torchDevice.lockForConfiguration()
            defer { torchDevice.unlockForConfiguration() }
            if torchDevice.isTorchModeSupported(.off) {
                torchDevice.torchMode = .off
                torchNeedsOff = false
                flashlightIssue = nil
                diagnostics?.note("flashlight_requested", "off reason=\(reason)")
            } else {
                if !torchNeedsOff {
                    diagnostics?.note("flashlight_error", "off reason=\(reason): camera rejected off mode")
                }
                torchNeedsOff = true
                flashlightIssue = "The flashlight couldn’t turn off. The app is retrying."
            }
        } catch {
            if !torchNeedsOff {
                diagnostics?.note("flashlight_error", "off reason=\(reason): \(error.localizedDescription)")
            }
            torchNeedsOff = true
            flashlightIssue = "The flashlight couldn’t turn off. The app is retrying."
        }
    }

    private func refreshFlashlight() {
        let ready = state == .scanning && captureVisible && sceneActive && flashlightHasFreshFrame
        if ready, !torchDeviceResolved {
            torchDevice = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera
            torchDeviceResolved = true
        }
        let status: FlashlightStatus
        if let torchDevice, torchDevice.isTorchActive {
            torchActivationDeadline = nil
            status = .on
        } else if !ready {
            status = .waiting
        } else if let torchDevice, torchDevice.hasTorch {
            if torchNeedsOff || !torchDevice.isTorchAvailable {
                status = .unavailable
            } else if !torchDevice.isTorchModeSupported(.on) {
                status = .unsupported
            } else {
                status = torchDevice.torchMode == .on ? .turningOn : .off
            }
        } else {
            status = .unsupported
        }
        if status != flashlightStatus {
            if status == .on { diagnostics?.note("flashlight_state", "on") }
            if flashlightStatus == .on { diagnostics?.note("flashlight_state", "off") }
            if status == .unavailable { diagnostics?.note("flashlight_state", "temporarily unavailable") }
            if status == .unsupported { diagnostics?.note("flashlight_state", "unsupported by ARKit camera") }
            flashlightStatus = status
        }
    }

    private func sampleFrame() {
        guard state == .scanning else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // RoomPlan shares this ARSession. Detect interruptions from the frame stream without
        // replacing the session delegate, and let hardware availability drive thermal shutdown.
        if flashlightHasFreshFrame, now - lastFreshFrameAt > 0.75 {
            suspendFlashlight(reason: "camera_frame_gap")
        } else if torchNeedsOff {
            turnFlashlightOff(reason: "retry")
        } else if let torchDevice, !torchDevice.isTorchAvailable ||
                    (flashlightStatus == .on && !torchDevice.isTorchActive) {
            turnFlashlightOff(reason: "camera_unavailable")
        } else if let deadline = torchActivationDeadline, now >= deadline, torchDevice?.isTorchActive == false {
            turnFlashlightOff(reason: "activation_timeout")
            if !torchNeedsOff { flashlightIssue = "The flashlight didn’t turn on. Try again." }
            diagnostics?.note("flashlight_error", "on: torch did not become active")
        }
        guard let frame = view?.session.currentFrame, frame.timestamp > lastFrameTime else {
            checkAlternateLens(frame: nil, now: now)
            refreshFlashlight()
            if now - lastFreshFrameAt > 0.6 {
                if lastGapCounts != nil { clearGapView() }
                walkthroughMiniMap.clearCamera()
            }
            if now - lastFreshFrameAt > 2 && tracking != "Waiting for camera frames" {
                tracking = "Waiting for camera frames"
                diagnostics?.note("frame_gap", tracking)
                depthSample = nil
            }
            return
        }
        lastFreshFrameAt = now
        lastFrameTime = frame.timestamp
        if case .normal = frame.camera.trackingState {
            let position = frame.camera.transform.columns.3
            stairCapture.append(.init(time: frame.timestamp, x: Double(position.x), y: Double(position.y), z: Double(position.z)))
        } else { stairCapture.interrupt() }
        updateLiveStairs(at: now)
        flashlightHasFreshFrame = captureVisible && sceneActive
        if mode == .mesh && captureVisible && sceneActive {
            if case .normal = frame.camera.trackingState {
                walkthroughMiniMap.updateCamera(frame.camera.transform, at: frame.timestamp)
            } else {
                walkthroughMiniMap.clearCamera()
            }
        }
        checkAlternateLens(frame: frame, now: now)
        checkDepthConfiguration(frame: frame, now: now)
        refreshFlashlight()
        if mode == .mesh, preferences.measuredMeshEnabled { renderer?.update(frame: frame) }
        checkPhotoGaps(frame: frame, now: now)
        if mode == .depth { depthSample = DepthPreview(frame: frame) }
        let triangles = frame.anchors.reduce(0) { $0 + (($1 as? ARMeshAnchor)?.geometry.faces.count ?? 0) }
        if triangles != triangleCount { triangleCount = triangles }
        let status: String
        switch frame.camera.trackingState {
        case .normal: status = "Tracking normally"
        case .notAvailable: status = "Tracking unavailable"
        case .limited(let reason):
            switch reason {
            case .initializing: status = "Initializing tracking"
            case .excessiveMotion: status = "Limited · slow down"
            case .insufficientFeatures: status = "Limited · aim at more detail"
            case .relocalizing: status = "Relocating · revisit a known area"
            @unknown default: status = "Limited tracking"
            }
        @unknown default: status = "Tracking status unknown"
        }
        if status != tracking { tracking = status; diagnostics?.note("tracking_changed", status) }
        diagnostics?.recordFrame(frame)
    }

    private func updateLiveStairs(at now: Double) {
        guard now >= nextStairUpdate, stairUpdate == nil else { return }
        nextStairUpdate = now + 1.25
        guard stairCapture.hasLevelEvidence, let livePlan else {
            if liveStairSnapshot != nil {
                liveStairSnapshot = nil
                walkthroughMiniMap.setLevels([])
            }
            return
        }
        let observations = stairCapture, id = runID
        let showMiniMap = mode == .mesh
        let folder = SavedScan.directory.appending(path: id.uuidString, directoryHint: .isDirectory)
        let checkpoint = now >= nextStairCheckpoint
        if checkpoint { nextStairCheckpoint = now + 15; attemptedStairCheckpoint = true }
        stairUpdate = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                let document = observations.document(base: livePlan)
                let snapshot = StairScanSnapshot(document: document)
                var writeIssue: String?
                if checkpoint {
                    do { try document.save(in: folder) }
                    catch { writeIssue = error.localizedDescription }
                }
                return (snapshot, writeIssue, showMiniMap ? MiniMapDrawing.levels(for: snapshot) : [])
            }.value
            guard !Task.isCancelled, let self, self.runID == id else { return }
            self.stairUpdate = nil
            guard self.state == .scanning else { return }
            self.liveStairSnapshot = result.0
            self.walkthroughMiniMap.setLevels(result.2)
            if let issue = result.1 { self.diagnostics?.note("stair_checkpoint", issue) }
        }
    }

    private func checkDepthConfiguration(frame: ARFrame, now: Double) {
        guard let session = view?.session, let active = session.configuration as? ARWorldTrackingConfiguration else { return }
        let format = active.videoFormat
        let resolution = frame.camera.imageResolution
        let type = format.captureDeviceType.rawValue
        let camera = "\(type) \(Int(resolution.width))x\(Int(resolution.height)) @\(format.framesPerSecond)"
        if lastOpticsDescription != camera {
            let intrinsics = frame.camera.intrinsics
            let fov = CaptureOptics.fieldOfViewDegrees(width: resolution.width, principalX: intrinsics.columns.2.x, focalX: intrinsics.columns.0.x)
            activeCaptureLens = "\(CaptureOptics.title(for: format)) · \(Int(resolution.width))×\(Int(resolution.height))"
            diagnostics?.note("scan_camera_active", "\(camera) horizontalFOVDegrees=\(fov.map { String(format: "%.1f", $0) } ?? "unknown")")
            lastOpticsDescription = camera
        }
        let flags = "sceneDepth=\(active.frameSemantics.contains(.sceneDepth)) peopleMask=\(active.frameSemantics.contains(.personSegmentation)) mesh=\(active.sceneReconstruction.contains(.mesh)) classifiedMesh=\(active.sceneReconstruction.contains(.meshWithClassification))"
        if flags != lastConfiguration {
            diagnostics?.note("ar_configuration", flags)
            lastConfiguration = flags
        }
        if frame.sceneDepth != nil {
            if !sawDepthFrame { diagnostics?.note("first_scene_depth", "Depth samples available") }
            sawDepthFrame = true
            if depthIssue != nil { depthIssue = nil }
        }
        guard now >= nextDepthRequest else { return }
        let needsDepth = frame.sceneDepth == nil && !active.frameSemantics.contains(.sceneDepth)
        let requested = active.frameSemantics.union(.sceneDepth)
        let addDepth = needsDepth && depthRequests < 2 && ARWorldTrackingConfiguration.supportsFrameSemantics(requested)
        let classifyMesh = supportsClassifiedMesh && !restoredMeshClassification && active.sceneReconstruction == .mesh
        if needsDepth && !addDepth && depthIssue == nil {
            depthIssue = "This capture configuration is not providing raw depth. Mesh and room capture can continue."
            diagnostics?.note("scene_depth_unavailable", flags)
        }
        guard addDepth || classifyMesh, let configuration = active.copy() as? ARWorldTrackingConfiguration else { return }
        // RoomPlan can replace the startup configuration. Extend its active settings without
        // resetting tracking, removing anchors, or creating a second camera session.
        if addDepth {
            depthRequests += 1
            let withPeople = requested.union(.personSegmentation)
            configuration.frameSemantics = ARWorldTrackingConfiguration.supportsFrameSemantics(withPeople) ? withPeople : requested
            diagnostics?.note("scene_depth_requested", "attempt=\(depthRequests)")
        }
        if classifyMesh {
            restoredMeshClassification = true
            configuration.sceneReconstruction = .meshWithClassification
            diagnostics?.note("classified_mesh_requested", "Restored face classification after RoomPlan configuration change")
        }
        nextDepthRequest = now + 2.5
        suspendFlashlight(reason: "camera_reconfigured")
        session.run(configuration, options: [])
    }

    private func checkAlternateLens(frame: ARFrame?, now: TimeInterval) {
        guard let requested = initialAlternateFormat, let deadline = fallbackLensAt, let session = view?.session,
              let active = session.configuration as? ARWorldTrackingConfiguration else { return }
        // RoomPlan may install its own world tracking configuration. Respect its selection.
        if active.videoFormat.captureDeviceType != requested.captureDeviceType || frame?.sceneDepth != nil {
            initialAlternateFormat = nil
            fallbackLensAt = nil
            return
        }
        guard now >= deadline, let updated = active.copy() as? ARWorldTrackingConfiguration,
              let automatic = ARWorldTrackingConfiguration.supportedVideoFormats.first else { return }
        initialAlternateFormat = nil
        fallbackLensAt = nil
        updated.videoFormat = automatic
        suspendFlashlight(reason: "capture_lens_fallback")
        session.run(updated, options: [])
        diagnostics?.note("scan_camera_fallback", "No depth with \(requested.captureDeviceType.rawValue); returning to \(automatic.captureDeviceType.rawValue)")
    }

    private func registrationEvent(_ event: LiveRegistrationGuard.Event) {
        switch event {
        case .checking(let candidate):
            checkpoints.pin(candidate)
            registrationGuidance = "Checking alignment. Hold the camera on a familiar corner."
            guidanceUntil = ProcessInfo.processInfo.systemUptime + 5
        case .checked(let candidate, .jump), .checked(let candidate, .checkpointUnavailable):
            diagnostics?.note(candidate.pendingVerification == true ? "registration_checkpoint_storage" : "registration_jump",
                              "lastTrustedFrame=\(candidate.lastTrustedFrameID) firstSuspectFrame=\(candidate.firstSuspectFrameID)")
            if state == .scanning { stopSegment(omitMesh: true) }
        case .checked(let candidate, let verdict):
            checkpoints.release(candidate)
            diagnostics?.note("registration_check", "frame=\(candidate.firstSuspectFrameID) verdict=\(verdict)")
            if case .consistent = verdict { break }
            fallthrough
        case .overloaded:
            registrationGuidance = "Alignment uncertain. Revisit a familiar corner, or pause to start a new part."
            guidanceUntil = ProcessInfo.processInfo.systemUptime + 8
        case .gap(let seconds):
            diagnostics?.note("registration_gap", "seconds=\(seconds)")
            registrationGuidance = "Photos and depth were interrupted. Check the previous corner before extending the plan."
            guidanceUntil = ProcessInfo.processInfo.systemUptime + 6
        }
    }

    private func beginProcessing(omitMesh: Bool = false) {
        state = .processing
        resetLiveCoverage()
        walkthroughMiniMap.reset()
        suspendFlashlight(reason: "capture_ended")
        propertySurvey.finish()
        frameLink?.invalidate()
        frameLink = nil
        if let recorder {
            frameDrain = Task { await recorder.finish() }
            self.recorder = nil
        }
        samplingTask?.cancel()
        samplingTask = nil
        if !omitMesh, let frame = view?.session.currentFrame, frame.timestamp > captureFrameFloor {
            snapshot = frame.anchors.compactMap { ($0 as? ARMeshAnchor).map(MeshChunk.init) }
        } else {
            snapshot = []
        }
        renderer?.reset()
        depthSample = nil
    }

    func finish() {
        guard state == .scanning, let visit = activeWalkthrough else { return }
        do {
            try walkthroughs.requestFinish(visit, segment: runID)
            finishingWalkthrough = true
        } catch {
            errorMessage = "Couldn't mark the walkthrough complete. The segment will be saved and paused. \(error.localizedDescription)"
        }
        stopSegment()
    }

    func pauseWalkthrough() { stopSegment() }

    private func stopSegment(omitMesh: Bool = false) {
        guard state == .scanning, let roomSession else { return }
        beginProcessing(omitMesh: omitMesh)
        diagnostics?.record(.finishRequested)
        roomSession.stop(pauseARSession: true)
        stopTimeout = Task { [weak self, weak roomSession] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self, let roomSession, self.roomSession === roomSession, !self.building else { return }
            await self.complete(data: nil, issue: "RoomPlan did not return a final result. The last available capture was used.")
        }
    }

    private func enteredBackground() {
        if state == .scanning || state == .processing, backgroundSave == .invalid {
            backgroundSave = UIApplication.shared.beginBackgroundTask(withName: "Save room scan") { [weak self] in
                Task { @MainActor in self?.endBackgroundSave() }
            }
        }
        if state == .scanning { diagnostics?.record(.interrupted); pauseWalkthrough() }
        if state == .starting { cancelCapture() }
    }

    func endWalkthrough() {
        guard state == .ready, let visit = pausedWalkthrough else { return }
        closeWalkthrough(visit, openLastScan: true)
    }

    private func closeWalkthrough(_ visit: PausedWalkthrough, openLastScan: Bool) {
        do {
            try walkthroughs.end(visit)
            pausedWalkthrough = nil
            area = WalkthroughArea()
            if openLastScan {
                savedID = visit.segmentIDs.last
                let members = Set(visit.segmentIDs)
                photoProcessing.enqueue(scans.filter { members.contains($0.id) })
            }
        } catch {
            showPaused(visit)
            errorMessage = "Couldn't close the walkthrough. Its saved segments are available. \(error.localizedDescription)"
        }
    }

    private func endBackgroundSave() {
        if backgroundSave != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundSave)
            backgroundSave = .invalid
        }
    }

    func cancelCapture() {
        guard state == .starting || state == .scanning else { return }
        let visit = activeWalkthrough
        let folder = SavedScan.directory.appending(path: runID.uuidString, directoryHint: .isDirectory)
        if recorder != nil {
            do { try Data().write(to: folder.appending(path: ".discard"), options: .atomic) }
            catch {
                errorMessage = "Couldn't discard this segment. \(error.localizedDescription)"
                return
            }
        }
        registration?.cancel()
        suspendFlashlight(reason: "capture_cancelled")
        propertySurvey.cancel()
        if let recorder {
            let alignment = registration
            Task {
                _ = await recorder.finish()
                _ = await alignment?.finish()
                try? FileManager.default.removeItem(at: folder)
            }
            self.recorder = nil
        }
        roomSession?.delegate = nil
        roomSession?.stop()
        resetSession()
        closeLog(.cancelled)
        state = .ready
        if let visit { settleWalkthrough(visit, finish: false) }
        photoProcessing.captureEnded()
    }

    private func resetSession() {
        suspendFlashlight(reason: "session_reset")
        resetLiveCoverage()
        walkthroughMiniMap.reset()
        frameLink?.invalidate()
        frameLink = nil
        frameDrain = nil
        samplingTask?.cancel()
        stopTimeout?.cancel()
        samplingTask = nil
        stopTimeout = nil
        renderer?.reset()
        pauseCamera()
        torchDevice = nil
        torchDeviceResolved = false
        torchNeedsOff = false
        flashlightIssue = nil
        refreshFlashlight()
        roomSession?.delegate = nil
        roomSession = nil
        // Release this segment's camera/session and renderers, including all local-world anchors.
        view = nil
        renderer = nil
        coverageRenderer = nil
        gapOverlay = nil
        activeWalkthrough = nil
        snapshot = []
        livePlan = nil
        registration = nil
        registrationGuidance = nil
        checkpoints = LiveRegistrationCheckpoints()
        fallbackWallMonitor = DiagnosticWallMonitor()
        nextFallbackWallCheck = -.infinity
        guidanceUntil = -.infinity
        latestRoom = nil
        stairUpdate?.cancel()
        stairUpdate = nil
        stairCapture = StairScanCapture()
        liveStairSnapshot = nil
        nextStairUpdate = 0
        nextStairCheckpoint = 0
        attemptedStairCheckpoint = false
        depthSample = nil
        building = false
        if let previousIdleSetting {
            UIApplication.shared.isIdleTimerDisabled = previousIdleSetting
            self.previousIdleSetting = nil
        }
        endBackgroundSave()
    }

    private func pauseCamera() {
        view?.session.pause()
        if torchNeedsOff {
            turnFlashlightOff(reason: "session_paused")
            refreshFlashlight()
        }
    }

    private func observeWallFits(_ room: CapturedRoom, at now: Double) -> DiagnosticWallRevision? {
        if let diagnostics { return diagnostics.recordRoom(room) }
        // Keep the live wall warning available even when the diagnostic stream could not be opened.
        guard now >= nextFallbackWallCheck else { return nil }
        nextFallbackWallCheck = now + 1
        _ = fallbackWallMonitor.inspect(ScanDiagnostics.wallFits(room), at: now)
        return fallbackWallMonitor.latestRevision
    }

    nonisolated func captureSession(_ session: RoomCaptureSession, didUpdate room: CapturedRoom) {
        let identifier = ObjectIdentifier(session)
        Task { @MainActor in
            guard self.state == .scanning, self.roomSession.map(ObjectIdentifier.init) == identifier else { return }
            self.latestRoom = room
            let now = ProcessInfo.processInfo.systemUptime
            if let revision = self.observeWallFits(room, at: now), now >= self.guidanceUntil,
               revision.elapsedSeconds - revision.referenceElapsedSeconds >= 6 || revision.score >= 2 {
                self.registrationGuidance = "A previously scanned wall shifted. Revisit its corner or pause to start a new part."
                self.guidanceUntil = now + 7
            }
            if now >= self.nextRoomUpdate {
                self.nextRoomUpdate = now + (self.mode == .room ? 0.2 : 0.45)
                let plan = FloorPlan(room: room)
                self.stairCapture.observe(room: room, plan: plan)
                if let timestamp = self.view?.session.currentFrame?.timestamp, timestamp > self.captureFrameFloor, !room.walls.isEmpty {
                    self.checkpoints.observe(at: timestamp, value: RoomCheckpoint(room: room, stairs: self.stairCapture))
                }
                self.livePlan = plan
                if self.mode == .mesh { self.walkthroughMiniMap.setDrawing(MiniMapDrawing(plan: plan)) }
            }
        }
    }

    nonisolated func captureSession(_ session: RoomCaptureSession, didProvide instruction: RoomCaptureSession.Instruction) {
        let message: String
        switch instruction {
        case .moveCloseToWall: message = "Move closer to the wall."
        case .moveAwayFromWall: message = "Move farther from the wall."
        case .slowDown: message = "Move the iPhone more slowly."
        case .turnOnLight: message = "Turn on more lights."
        case .lowTexture: message = "Point at a nearby area with more detail."
        case .normal: message = "Move slowly and revisit areas from different angles."
        @unknown default: return
        }
        let identifier = ObjectIdentifier(session)
        Task { @MainActor in
            guard self.state == .scanning, self.roomSession.map(ObjectIdentifier.init) == identifier,
                  self.instruction != message else { return }
            self.instruction = message
            self.diagnostics?.note("coaching", message)
        }
    }

    nonisolated func captureSession(_ session: RoomCaptureSession, didEndWith data: CapturedRoomData, error: (any Error)?) {
        let identifier = ObjectIdentifier(session)
        Task { @MainActor in
            guard self.roomSession.map(ObjectIdentifier.init) == identifier else { return }
            if self.state == .scanning { self.beginProcessing() }
            self.diagnostics?.record(.captureEnded)
            if let error { self.diagnostics?.recordError(error, phase: .roomCapture) }
            await self.complete(data: data, issue: error?.localizedDescription)
        }
    }

    private func complete(data: CapturedRoomData?, issue: String?) async {
        guard state == .processing, !building else { return }
        building = true
        stopTimeout?.cancel()
        stopTimeout = nil
        pauseCamera()
        let stats = await frameDrain?.value
        let boundary = await registration?.finish()
        let checkpoint = boundary.flatMap { checkpoints.preceding($0) }
        var room = boundary == nil ? latestRoom : checkpoint?.room
        var issue = issue
        if let boundary {
            snapshot = []
            stairCapture = checkpoint?.stairs ?? StairScanCapture()
            if boundary.pendingVerification == true {
                issue = "Alignment verification could not be saved. Only measurements from before the unchecked camera step can be mapped."
            } else { issue = checkpoint == nil
                ? "Tracking jumped before a room checkpoint was available. The original photos and depth are saved."
                : "Camera tracking jumped. The floor plan uses the last room checkpoint before the jump."
            }
        }
        diagnostics?.record(.processing)
        if issue != nil { diagnostics?.note("room_fallback", "Using available capture after RoomPlan stop or failure") }
        if boundary == nil, let data, issue == nil {
            do {
                let finalRoom = try await RoomBuilder(options: [.beautifyObjects]).capturedRoom(from: data)
                if finalRoom.walls.isEmpty && room?.walls.isEmpty == false {
                    stairCapture.observe(room: finalRoom, plan: FloorPlan(room: finalRoom))
                    issue = "The final room estimate had no walls. Showing the last live room estimate."
                } else { room = finalRoom }
            } catch {
                diagnostics?.recordError(error, phase: .roomBuild)
                issue = error.localizedDescription
            }
        }
        if let room { diagnostics?.recordRoom(room, update: .final) }
        let finalPlan = room.map(FloorPlan.init(room:))
        if let room, let finalPlan { stairCapture.observe(room: room, plan: finalPlan) }
        let hasFinalWalls = finalPlan?.features.contains(where: { $0.kind == .wall }) == true
        let hasLevelEvidence = stairCapture.hasLevelEvidence
        var plan = hasFinalWalls ? finalPlan : nil
        // The in-flight checkpoint must finish before the immutable final sidecar replaces it.
        await stairUpdate?.value
        var stairDocument: StairCaptureDocument?
        if hasLevelEvidence || attemptedStairCheckpoint || !hasFinalWalls {
            let observations = stairCapture, base = finalPlan ?? FloorPlan(features: [])
            let document = await Task.detached(priority: .userInitiated) {
                observations.document(base: base, lastTrustedFrameID: boundary?.lastTrustedFrameID)
            }.value
            if hasLevelEvidence || attemptedStairCheckpoint { stairDocument = document }
            if hasLevelEvidence || (!hasFinalWalls && document.plan.features.contains(where: { $0.kind == .wall })) {
                plan = document.plan
            }
        }
        if !hasFinalWalls && issue == nil { issue = "RoomPlan did not detect walls in the final room estimate." }
        if !hasFinalWalls { diagnostics?.record(.noWalls) }
        let chunks = snapshot
        snapshot = []
        if let stats {
            diagnostics?.note("rgbd_final", "offered=\(stats.offered) written=\(stats.written) dropped=\(stats.dropped) missingDepth=\(stats.missingDepth) bytes=\(stats.bytes)")
        }
        let paired = stats?.written ?? 0
        let captureIssue = stats?.issue ?? (paired == 0 ? "No paired photo and depth frames were saved." : nil)
        let combinedIssue = [issue, captureIssue, propertySurvey.saveIssue].compactMap { $0 }.joined(separator: " ")
        var recordedScan: SavedScan?
        do {
            diagnostics?.record(.saving)
            if let boundary { try boundary.write(in: SavedScan.directory.appending(path: runID.uuidString)) }
            let scan = try await save(chunks: chunks, plan: plan, stairDocument: stairDocument, room: room, issue: combinedIssue.isEmpty ? nil : combinedIssue, frames: paired)
            scans.insert(scan, at: 0)
            diagnostics?.record(.saved)
            diagnostics?.note("outputs", "triangles=\(scan.triangles) features=\(scan.floorPlan?.features.count ?? 0)")
            closeLog(scan.issue == nil && scan.triangles > 0 && scan.floorPlan != nil ? .completed : .partial)
            recordedScan = scan
        } catch {
            errorMessage = error.localizedDescription
            scans = SavedScan.load()
            diagnostics?.recordError(error, phase: .save)
            closeLog(.failed)
        }
        let visit = activeWalkthrough
        let finish = finishingWalkthrough && recordedScan != nil
        resetSession()
        state = .ready
        if let visit { settleWalkthrough(visit, finish: finish) }
        if let recordedScan { photoProcessing.enqueue([recordedScan]) }
        photoProcessing.captureEnded()
    }

    private func settleWalkthrough(_ visit: PausedWalkthrough, finish: Bool) {
        let saved = visit.retainingSavedSegments(Set(scans.map(\.id)))
        if finish || saved.segmentIDs.isEmpty {
            closeWalkthrough(saved, openLastScan: finish)
        } else { showPaused(saved) }
    }

    private func save(chunks: [MeshChunk], plan: FloorPlan?, stairDocument: StairCaptureDocument?, room: CapturedRoom?, issue: String?, frames: Int) async throws -> SavedScan {
        let files = FileManager.default
        let directory = SavedScan.directory.appending(path: runID.uuidString, directoryHint: .isDirectory)
        let meshURL = directory.appending(path: ".Room.tmp")
        defer { try? files.removeItem(at: meshURL) }
        var triangles = 0
        var issues = [issue].compactMap { $0 }
        do {
            let count = try await Task.detached(priority: .userInitiated) { try MeshExport.write(chunks, to: meshURL) }.value
            if count > 0 {
                try files.moveItem(at: meshURL, to: directory.appending(path: "Room.obj"))
                triangles = count
            }
        } catch {
            diagnostics?.recordError(error, phase: .meshExport)
            issues.append("Mesh export: \(error.localizedDescription)")
        }
        guard triangles > 0 || plan != nil || frames > 0 else {
            diagnostics?.record(.emptyScan)
            try? files.removeItem(at: directory)
            throw NSError(domain: "RoomScan", code: 1, userInfo: [NSLocalizedDescriptionKey: issues.first ?? "No room geometry was captured."])
        }
        if triangles > 0, frames > 0 {
            let scanID = runID
            do {
                try await Task.detached(priority: .utility) {
                    try MeshExport.writeClassifiedCeilings(chunks, scanID: scanID, in: directory)
                }.value
            } catch { issues.append("Ceiling classification export: \(error.localizedDescription)") }
        }
        if let room {
            do { try JSONEncoder().encode(room).write(to: directory.appending(path: "CapturedRoom.json"), options: .atomic) }
            catch { issues.append("Room data export: \(error.localizedDescription)") }
        }
        if let stairDocument {
            do { try await Task.detached(priority: .userInitiated) { try stairDocument.save(in: directory) }.value }
            catch { issues.append("Stair and level measurements: \(error.localizedDescription)") }
        }
        let scan = SavedScan(id: runID, date: .now, triangles: triangles, floorPlan: plan, issue: issues.isEmpty ? nil : issues.joined(separator: " "), recordedFrames: frames)
        try JSONEncoder().encode(scan).write(to: directory.appending(path: "Scan.json"), options: .atomic)
        return scan
    }

    private func closeLog(_ outcome: ScanDiagnostics.Outcome) {
        let closing = diagnostics?.close(outcome)
        diagnostics = nil
        Task {
            do { try await closing?.value }
            catch { logIssue = "Couldn’t finish the diagnostic log. \(error.localizedDescription)" }
            logs = ScanRunLog.load()
        }
    }
}
