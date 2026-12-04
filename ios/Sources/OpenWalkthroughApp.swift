import RealityKit
import SwiftUI

@main
struct OpenWalkthroughApp: App {
    init() {
        if ProcessInfo.processInfo.arguments.contains("--report-capture-optics") {
            CaptureOptics.writeCapabilityReport()
        }
    }

    private let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 0.41, green: 0.88, blue: 0.78, alpha: 1)
            : UIColor(red: 0.03, green: 0.38, blue: 0.32, alpha: 1)
    })

    var body: some SwiftUI.Scene {
        WindowGroup { ScanLibrary().tint(accent) }
    }
}

private struct ScanLibrary: View {
    private enum Page { case properties, inspections, tours, settings }
    private enum SetupSheet: Int, Identifiable {
        case startArea, resumeArea
        var id: Int { rawValue }
    }
    @StateObject private var scanner = ScanController()
    @State private var page = Page.properties
    @State private var propertyPath: [UUID] = []
    @State private var setupSheet: SetupSheet?
    private enum AfterSetup { case start, resume, end }
    @State private var afterSetup: AfterSetup?
    @State private var editingLiveArea = false
    @State private var showingSessionDetails = false
    @State private var handledRebuildRequest = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    var body: some View {
        TabView(selection: $page) {
            NavigationStack(path: $propertyPath) {
                PropertyLibraryView(scans: scanner.scans) { propertyPath.append($0) }
                    .navigationDestination(for: UUID.self) { id in
                        if let scan = scanner.scans.first(where: { $0.id == id }) {
                            VisitWorkspace(scan: scan, scans: scanner.scans, processing: scanner.photoProcessing)
                        }
                    }
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            PropertyScanAction(scanner: scanner, processing: scanner.photoProcessing) { beginSetup() }
                        }
                    }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { captureStatusBar }
            .tabItem { Label("Properties", systemImage: "building.2") }.tag(Page.properties)
            NavigationStack { InspectionsTab(scans: scanner.scans) }
                .safeAreaInset(edge: .bottom, spacing: 0) { captureStatusBar }
                .tabItem { Label("Inspections", systemImage: "checklist") }.tag(Page.inspections)
            NavigationStack { ToursTab(scans: scanner.scans) }
                .safeAreaInset(edge: .bottom, spacing: 0) { captureStatusBar }
                .tabItem { Label("Tours", systemImage: "figure.walk") }.tag(Page.tours)
            NavigationStack {
                ScanSettingsView(preferences: scanner.preferences, diagnostics: { diagnosticLogs }) {
                    Section {
                        Picker("Scan lens", selection: Binding(get: { scanner.captureLens }, set: scanner.setCaptureLens)) {
                            ForEach(scanner.captureLensChoices) { lens in
                                Text(lens.title).tag(lens)
                            }
                        }
                    } header: {
                        Text("Scan camera")
                    } footer: {
                        Text("Choose a LiDAR-compatible lens before scanning. Additional lenses are available for saved visits under Photos & Notes → Reference photos.")
                    }
                }
            }
                .safeAreaInset(edge: .bottom, spacing: 0) { captureStatusBar }
                .tabItem { Label("Settings", systemImage: "gearshape") }.tag(Page.settings)
        }
        .sheet(item: $setupSheet, onDismiss: {
            let action = afterSetup
            afterSetup = nil
            guard scenePhase == .active else { return }
            switch action {
            case .start: Task { await scanner.start() }
            case .resume: Task { await scanner.resumeWalkthrough() }
            case .end: scanner.endWalkthrough()
            case nil: break
            }
        }) { sheet in
            switch sheet {
            case .startArea:
                WalkthroughStartView(area: scanner.area, survey: scanner.propertySurvey, preferences: scanner.preferences) { area in
                    scanner.area = area
                    afterSetup = .start
                    setupSheet = nil
                }
            case .resumeArea:
                if let visit = scanner.pausedWalkthrough {
                    PausedVisitView(visit: visit, area: scanner.area, resume: { area in
                        scanner.area = area
                        afterSetup = .resume
                        setupSheet = nil
                    }, end: {
                        afterSetup = .end
                        setupSheet = nil
                    })
                }
            }
        }
        .fullScreenCover(isPresented: Binding(get: { scanner.state == .scanning || scanner.state == .processing }, set: { _ in }), onDismiss: {
            if scanner.pausedWalkthrough != nil && setupSheet == nil && scenePhase == .active { setupSheet = .resumeArea }
        }) {
            NavigationStack {
                if scanner.state == .scanning { liveCapture }
                else { ProgressView("Saving your scan…").navigationTitle("Room scan") }
            }.interactiveDismissDisabled()
        }
        .onChange(of: scanner.savedID) { _, id in
            if let id { page = .properties; propertyPath = [id] }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in scanner.scenePhaseChanged(phase) }
        .task {
            // A paired development host can exercise the same rebuild action as the saved scan screen.
            let args = ProcessInfo.processInfo.arguments
            guard !handledRebuildRequest, let index = args.firstIndex(of: "--rebuild-photo-model"),
                  args.indices.contains(index + 1), let id = UUID(uuidString: args[index + 1]),
                  let scan = scanner.scans.first(where: { $0.id == id }), scan.hasRecording,
                  scan.triangles > 0, scanner.state == .ready else { return }
            handledRebuildRequest = true
            propertyPath = [id]
            scanner.photoProcessing.start(scan)
        }
        .alert("Scan unavailable", isPresented: Binding(
            get: { scanner.errorMessage != nil }, set: { if !$0 { scanner.errorMessage = nil } }
        )) {
            if scanner.offerCameraSettings {
                Button("Open iPhone Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
            Button("OK", role: .cancel) {}
        } message: { Text(scanner.errorMessage ?? "") }
    }

    private func beginSetup() {
        guard scanner.state == .ready, setupSheet == nil else { return }
        setupSheet = scanner.pausedWalkthrough == nil ? .startArea : .resumeArea
    }

    private var captureStatusBar: some View {
        WalkthroughStatusBar(scanner: scanner, processing: scanner.photoProcessing, showStart: page != .properties, setup: beginSetup)
    }

    private var diagnosticLogs: some View {
        List {
            Section {
                if scanner.logs.isEmpty { Text("No scan logs yet").foregroundStyle(.secondary) }
                if let issue = scanner.logIssue { Text(issue) }
                ForEach(scanner.logs) { log in
                    ShareLink(item: log.url) {
                        Label(log.date.formatted(date: .abbreviated, time: .standard), systemImage: "square.and.arrow.up")
                    }
                }
            } footer: { Text("Each attempt has a local log, including cancelled scans. Logs contain tracking, room estimates and sampled LiDAR depth in meters.") }
        }.navigationTitle("Scan diagnostics")
    }

    private var liveCapture: some View {
        VStack(spacing: 0) {
            Picker("Scan preview", selection: Binding(get: { scanner.mode }, set: scanner.setMode)) {
                ForEach(ScanController.Mode.allCases, id: \.self) { Text($0.previewTitle).tag($0) }
            }.pickerStyle(.segmented).padding(.horizontal).padding(.vertical, 8)
            ZStack {
                CameraPreview(view: scanner.cameraView())
                    .scaleEffect(scanner.mode == .mesh ? scanner.previewZoom : 1)
                    .clipped()
                    .accessibilityHidden(scanner.mode != .mesh)
                switch scanner.mode {
                case .mesh:
                    VStack(alignment: .leading) {
                        HStack(alignment: .top) {
                            Menu {
                                Toggle("Show photo gaps", isOn: Binding(get: { scanner.liveCoverageEnabled }, set: scanner.setLiveCoverageEnabled))
                                Toggle("Show photo samples", isOn: Binding(get: { scanner.showsPhotoSamples }, set: scanner.setPhotoSamplesVisible))
                                    .disabled(!scanner.liveCoverageEnabled)
                            } label: {
                                Label("Coverage", systemImage: "square.3.layers.3d")
                                    .font(.subheadline.bold()).padding(9).background(.black.opacity(0.76), in: .capsule)
                            }
                            Spacer()
                            WalkthroughMiniMap(map: scanner.walkthroughMiniMap)
                        }
                        Spacer()
                        Menu {
                            Picker("View zoom", selection: Binding(get: { scanner.previewZoom }, set: scanner.setPreviewZoom)) {
                                ForEach([CGFloat(1), 1.5, 2], id: \.self) { zoom in
                                    Text("\(Double(zoom).formatted())×").tag(zoom)
                                }
                            }
                        } label: {
                            Label("\(Double(scanner.previewZoom).formatted())× view", systemImage: "plus.magnifyingglass")
                                .font(.callout.bold()).padding(8).background(.black.opacity(0.75), in: .capsule)
                        }
                        .accessibilityHint("Magnifies the preview. Scan photos keep the full camera view.")
                        if scanner.liveCoverageEnabled {
                            LiveCoverageLegend(guidance: scanner.gapGuidance, showSamples: scanner.showsPhotoSamples,
                                               showMesh: scanner.preferences.measuredMeshEnabled)
                        }
                        else if scanner.preferences.measuredMeshEnabled { Label("Teal · measured mesh", systemImage: "square.grid.3x3")
                                .font(.caption.bold()).padding(6).background(.black.opacity(0.7), in: .capsule) }
                    }.foregroundStyle(.white).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                case .room:
                    if let plan = scanner.livePlan, plan.features.contains(where: { $0.kind == .wall }) {
                        RoomShellView(plan: plan)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.background)
                    } else {
                        ContentUnavailableView("Looking for walls", systemImage: "viewfinder", description: Text("Sweep along a wall and its corners to start the room model."))
                            .frame(maxWidth: .infinity, maxHeight: .infinity).background(.background)
                    }
                case .depth:
                    if let issue = scanner.depthIssue, scanner.depthSample == nil {
                        ContentUnavailableView("Depth unavailable", systemImage: "scope", description: Text(issue))
                            .frame(maxWidth: .infinity, maxHeight: .infinity).background(.background)
                    } else {
                        DepthInspectionView(sample: scanner.depthSample).background(.black)
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .center) {
                    Button { editingLiveArea = true } label: {
                        Label(scanner.area.displayName.isEmpty ? "Mark room or floor" : scanner.area.displayName,
                              systemImage: "mappin.and.ellipse").font(.subheadline.bold()).lineLimit(2)
                    }.accessibilityHint("Set the room and floor for the next photos")
                    Spacer()
                    Button { showingSessionDetails = true } label: {
                        Label("\(scanner.pairsWritten.formatted())", systemImage: "camera.fill").font(.caption.bold()).monospacedDigit()
                    }.accessibilityLabel("\(scanner.pairsWritten) photos saved. Show capture details")
                }
                if let issue = scanner.recordingIssue { Text(issue).font(.caption).foregroundStyle(.orange) }
                if let guidance = trackingGuidance ?? scanner.registrationGuidance {
                    Label(guidance, systemImage: "viewfinder").font(.subheadline.bold()).accessibilityLabel(guidance)
                } else {
                    Text(scanner.instruction).font(.subheadline)
                }
                if let guidance = levelGuidance {
                    Label(guidance, systemImage: "stairs").font(.caption)
                }
                if let issue = scanner.flashlightIssue { Text(issue).font(.caption).foregroundStyle(.secondary) }
                HStack {
                    Button("Cancel", role: .cancel) { scanner.cancelCapture() }.buttonStyle(.bordered)
                    Spacer()
                    Button("Pause", systemImage: "pause.fill") { scanner.pauseWalkthrough() }.buttonStyle(.bordered)
                        .accessibilityHint("Save this part and stop capture until you resume")
                    Button("Finish", systemImage: "checkmark") { scanner.finish() }.buttonStyle(.borderedProminent)
                }
            }.padding().background(.regularMaterial)
        }
        .navigationTitle("Walkthrough").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: scanner.toggleFlashlight) {
                    Label("Flashlight", systemImage: scanner.flashlightStatus == .on ? "flashlight.on.fill" : "flashlight.off.fill")
                }
                .accessibilityLabel("Flashlight")
                .accessibilityValue(flashlightAccessibilityValue)
                .disabled(!scanner.flashlightStatus.canToggle)
            }
        }
        .onAppear { scanner.captureVisibilityChanged(true) }
        .onDisappear { scanner.captureVisibilityChanged(false) }
        .sheet(isPresented: $showingSessionDetails) {
            NavigationStack {
                List {
                    LabeledContent("Tracking", value: scanner.tracking)
                    LabeledContent("Scan camera", value: scanner.activeCaptureLens)
                    LabeledContent("Photo/depth pairs saved", value: scanner.pairsWritten.formatted())
                    LabeledContent("Measured triangles", value: scanner.triangleCount.formatted())
                    if let plan = scanner.livePlan {
                        LabeledContent("Walls", value: plan.features.filter { $0.kind == .wall }.count.formatted())
                        LabeledContent("Doors, windows and openings", value: plan.features.filter { [.door, .window, .opening].contains($0.kind) }.count.formatted())
                    }
                    if let message = flashlightMessage { Text(message) }
                    if let issue = scanner.logIssue { Text(issue) }
                }.navigationTitle("Capture details").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showingSessionDetails = false } } }
            }.presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $editingLiveArea) {
            CaptureAreaForm(area: scanner.area, title: "Mark room or floor", actionTitle: "Apply",
                            explanation: "Applies from the next photo. To walk to a different building, pause and resume when you arrive.",
                            fixedStructure: true) { try scanner.markArea($0) }
        }
    }

    private var trackingGuidance: String? {
        switch scanner.tracking {
        case "Relocating · revisit a known area": return "Tracking lost. Point at a doorway or corner you already scanned."
        case "Waiting for camera frames", "Tracking unavailable": return "Tracking paused. Hold position until the camera recovers."
        case "Limited · aim at more detail": return "Tracking limited. Aim at a well-lit edge or a surface with detail."
        case "Limited · slow down": return "Tracking limited. Steady the phone before continuing."
        case "Limited tracking", "Tracking status unknown": return "Tracking uncertain. Revisit a recognizable corner."
        default: return nil
        }
    }

    private var levelGuidance: String? {
        guard let map = scanner.liveStairSnapshot?.evidence else { return nil }
        let observed = map.levels.filter { $0.status != .suggested }.count
        if !map.links.isEmpty {
            if map.levels.contains(where: { $0.status == .suggested }) { return "Stairs detected. Capture the step tops, front edges and adjoining landing." }
            if observed > 1 { return "\(observed) levels mapped. Capture the step fronts and tops from two positions for measurements." }
            return "Stairs detected. Capture the step fronts and the landing to establish its level."
        }
        return observed > 1 ? "\(observed) floor elevations detected" : nil
    }

    private var flashlightMessage: String? {
        if let issue = scanner.flashlightIssue { return issue }
        switch scanner.flashlightStatus {
        case .unsupported: return "The scan camera doesn’t support flashlight control."
        case .unavailable: return "The flashlight is temporarily unavailable."
        default: return nil
        }
    }

    private var flashlightAccessibilityValue: Text {
        switch scanner.flashlightStatus {
        case .waiting: Text("Waiting for the camera")
        case .unsupported: Text("Unsupported")
        case .unavailable: Text("Temporarily unavailable")
        case .off: Text("Off")
        case .turningOn: Text("Turning on")
        case .on: Text("On")
        }
    }
}

private struct PropertyScanAction: View {
    @ObservedObject var scanner: ScanController
    @ObservedObject var processing: PhotoProcessing
    let start: () -> Void

    var body: some View {
        Button(action: start) {
            Label(scanner.pausedWalkthrough == nil ? "Scan" : "Resume", systemImage: scanner.pausedWalkthrough == nil ? "plus" : "play.fill")
                .labelStyle(.titleAndIcon).font(.subheadline.bold())
        }
        .tint(.white)
        .disabled(!scanner.supported || scanner.state != .ready || (processing.activeID != nil && scanner.pausedWalkthrough == nil))
    }
}

private struct WalkthroughStatusBar: View {
    @ObservedObject var scanner: ScanController
    @ObservedObject var processing: PhotoProcessing
    let showStart: Bool
    let setup: () -> Void

    var body: some View {
        if scanner.pausedWalkthrough != nil {
            HStack {
                Label("Walkthrough paused", systemImage: "pause.circle.fill").font(.subheadline.bold())
                Spacer()
                Button("Open", action: setup).buttonStyle(.borderedProminent).disabled(scanner.state != .ready)
            }.padding(.horizontal).padding(.vertical, 5).background(.regularMaterial)
        } else if processing.activeID != nil {
            HStack {
                ProgressView(value: processing.fraction) { Text(processing.stage).font(.caption) }
                Button("Pause processing", action: processing.pause)
            }.padding(.horizontal).padding(.vertical, 5).background(.regularMaterial)
        } else if showStart {
            HStack {
                Spacer()
                Button("Scan", systemImage: "plus", action: setup).buttonStyle(.borderedProminent)
                    .disabled(!scanner.supported || scanner.state != .ready)
            }.padding(.horizontal).padding(.vertical, 5).background(.regularMaterial)
        }
    }
}

private struct CameraPreview: UIViewRepresentable {
    let view: ARView
    func makeUIView(context: Context) -> ARView { view }
    func updateUIView(_ uiView: ARView, context: Context) {}
}

struct ScanDetail: View {
    enum Mode: String, CaseIterable { case plan = "2D Plan", room = "3D Plan", photo = "Photo 3D" }
    let scan: SavedScan
    @ObservedObject var processing: PhotoProcessing
    @State private var mode: Mode
    @State private var pdfURL: URL?
    @State private var exportIssue: String?
    @State private var showFurniture = false
    @State private var exportingRaw = false
    @State private var rawExport: ScanArchive?
    @State private var rawExportIssue: String?
    @State private var photoReport: PhotoSummary?
    @State private var edits: PlanEditSnapshot?
    @State private var measurement: DimensionFeature?
    @State private var editingPlan = false
    private enum PlanVersion { case current, aligned, captured }
    @State private var planVersion = PlanVersion.current
    @State private var expandedModel = false
    @State private var floorMaps = SavedFloorMaps()
    @State private var hasLoadedMaps = false
    @State private var drawing: SavedPlanDrawing?
    @State private var measuredDrawing: SavedPlanDrawing?
    @State private var selectedLevel = 0
    @State private var measuringStairs = false
    @State private var selectedStair: UUID?

    private var showingEdits: Bool { edits?.hasEdits == true && planVersion == .current }
    private var displayedPlan: FloorPlan? { drawing?.plan }
    private var levelPage: StoreyPlanPage? { drawing?.pages.first { $0.index == selectedLevel } ?? drawing?.pages.first }
    private var visiblePlan: FloorPlan? { levelPage?.plan ?? displayedPlan }

    private struct PhotoSummary: Decodable {
        let texturedTriangles: Int
        let meshTriangles: Int
        let pointCount: Int
        let usableKeyframes: Int
        let compilerVersion: Int?
        let texturedAreaFraction: Double?
        let availableKeyframes: Int?
        let embeddedTextures: Int?
        let depthSupportedTriangles: Int?
        let suppressedTriangles: Int?
    }

    init(scan: SavedScan, processing: PhotoProcessing, preferredPlan: Bool = false) {
        self.scan = scan
        self.processing = processing
        _mode = State(initialValue: preferredPlan && SavedFloorMaps.hasStoredPlan(for: scan) ? .plan :
                        FileManager.default.fileExists(atPath: scan.photoModelURL.path) ? .photo : .room)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if scan.hasRecording { processingStatus }
                if let alignment = floorMaps.alignment {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Pass alignment").font(.headline)
                        Text("Confirmed jumps: \(alignment.confirmedJumps) · Conflicting return views: \(alignment.conflictingReturns)")
                        if alignment.allFramesExcluded { Text("Camera poses could not be verified. Recorded photos are available below.") }
                        if let total = alignment.reviewedFrameCount { Text("Camera frames retained: \(total - alignment.excludedFrames) of \(total)") }
                        Text("Camera frames realigned: \(alignment.correctedFrames) · Excluded: \(alignment.excludedFrames)")
                        if let returns = alignment.heldReturns, !returns.isEmpty {
                            DisclosureGroup("Frames excluded on return visits") {
                                ForEach(returns.indices, id: \.self) { index in
                                    let observation = returns[index]
                                    let separation = observation.separationSeconds.map { ", \($0.formatted(.number.precision(.fractionLength(0)))) seconds apart" } ?? ""
                                    Text("Views \(observation.earlierFrame) and \(observation.laterFrame)\(separation). Excluded frames: \(observation.heldFrames.map(String.init).joined(separator: ", ")).")
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        Text("Walls adjusted: \(alignment.correctedWalls.count) · Flagged for rescan: \(alignment.uncertainWalls.count)")
                        if let unseen = alignment.insufficientlyObservedWalls, !unseen.isEmpty {
                            DisclosureGroup("Limited repeat coverage (\(unseen.count) walls)") {
                                Text(unseen.joined(separator: ", ")).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        if let flagged = alignment.excludedPassWalls, !flagged.isEmpty {
                            Text("An excluded pass may overlap \(flagged.joined(separator: ", ")). Rescan these walls to place them reliably.")
                        }
                    }.font(.footnote)
                }
                if let issue = floorMaps.issue { Text(issue).font(.footnote) }
                if displayedPlan != nil || hasPhotoModel || (mode != .photo && SavedFloorMaps.hasStoredPlan(for: scan)) {
                    savedViewer
                } else if scan.triangles > 0 {
                    NavigationLink("View original LiDAR mesh") { SavedMeshView(url: scan.meshURL).navigationTitle(SavedMeshView.title) }
                    Text(SavedMeshView.detail).font(.footnote).foregroundStyle(.secondary)
                }
                if mode == .plan, displayedPlan != nil {
                    let flags = drawing?.flags ?? [:]
                    let visibleIDs = Set(visiblePlan?.referenceIDs.compactMap { $0 } ?? [])
                    WallRescanGuide(review: floorMaps.alignment != nil && planVersion != .captured ? .reviewed(flags) : floorMaps.walls,
                                    flags: flags.filter { visibleIDs.contains($0.key) }, visibleInVersion: flags.count)
                }
                if SavedFloorMaps.hasStoredPlan(for: scan) && (mode == .plan || mode == .room) {
                    if edits?.hasEdits == true || floorMaps.alignment != nil || floorMaps.alignmentUnavailable {
                        Picker("Floor plan version", selection: $planVersion) {
                            Text(edits?.hasEdits == true ? "Edited" : "Alignment review").tag(PlanVersion.current)
                            if edits?.hasEdits == true && floorMaps.alignment != nil { Text("Alignment review").tag(PlanVersion.aligned) }
                            Text("Original scan").tag(PlanVersion.captured)
                        }.pickerStyle(.segmented)
                    }
                    if scan.floorPlan != nil {
                        Button("Edit floor plan", systemImage: "pencil.and.ruler") { editingPlan = true }
                    }
                    if let problem = edits?.problem { Text(problem).font(.caption).foregroundStyle(.secondary) }
                }
                if mode == .plan, visiblePlan?.features.contains(where: { $0.kind == .object }) == true {
                    Toggle("Show furniture and fixtures", isOn: $showFurniture)
                }
                if mode == .plan, let plan = visiblePlan { FloorFixtureInventory(plan: plan) }
                if let issue = scan.issue { Text(issue).font(.callout).foregroundStyle(.secondary) }
                if scan.hasRecording { recordingSection }
                NavigationLink { SavedPropertyView(scanDirectory: scan.directory) } label: {
                    Label("Property details", systemImage: "building.2")
                }
                if let measuredDrawing {
                    NavigationLink { DimensionChecksView(scan: scan, measuredPlan: measuredDrawing.plan, editedPlan: showingEdits ? edits?.effectivePlan : nil,
                                                         uncertainWalls: Set(measuredDrawing.flags.keys), aligned: measuredDrawing.aligned) } label: {
                        Label("Verify floor plan dimensions", systemImage: "ruler")
                    }
                }
                if let pdfURL { ShareLink(item: pdfURL) { Label(showingEdits ? "Export edited floor plan PDF" : "Export floor plan PDF", systemImage: "square.and.arrow.up") } }
                if let issue = exportIssue {
                    Text(issue).font(.callout).foregroundStyle(.secondary)
                    Button("Retry PDF export", action: preparePDF)
                }
                if hasPhotoModel { ShareLink(item: scan.photoModelURL) { Label("Export photographic model (GLB)", systemImage: "cube.transparent") } }
                if FileManager.default.fileExists(atPath: scan.pointCloudURL.path) {
                    ShareLink(item: scan.pointCloudURL) { Label("Export colored depth points (PLY)", systemImage: "point.3.connected.trianglepath.dotted") }
                }
                if scan.hasRecording {
                    Button { Task { await exportRecording() } } label: {
                        Label(exportingRaw ? "Preparing recording…" : "Export source recording (ZIP)", systemImage: "archivebox")
                    }.disabled(exportingRaw)
                    if floorMaps.alignment != nil {
                        Text("The ZIP contains the original frames and camera poses, including any frames excluded from the alignment review.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let rawExportIssue { Text(rawExportIssue).font(.caption).foregroundStyle(.secondary) }
                }
                if FileManager.default.fileExists(atPath: scan.diagnosticsURL.path) {
                    SavedTrackingSummaryView(log: scan.diagnosticsURL)
                    ShareLink(item: scan.diagnosticsURL) { Label("Export diagnostic log", systemImage: "waveform.path.ecg") }
                }
                if FileManager.default.fileExists(atPath: scan.roomDataURL.path) {
                    ShareLink(item: scan.roomDataURL) { Label("Export RoomPlan data", systemImage: "doc.text") }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding()
        }.navigationTitle("Room scan").navigationBarTitleDisplayMode(.inline)
        .onAppear {
            edits = scan.floorPlan.map { PlanEditStore.load(original: $0, directory: scan.directory) }
            preparePDF()
            readPhotoReport()
        }
        .task(id: "\(scan.id)-\(processing.revision)") {
            if let maps = try? await SavedFloorMaps.load(for: scan), !Task.isCancelled {
                floorMaps = maps
                preparePDF()
                readPhotoReport()
                if !hasLoadedMaps, mode == .room, hasPhotoModel { mode = .photo }
                hasLoadedMaps = true
            }
        }
        .onChange(of: showFurniture) { _, _ in preparePDF() }
        .onChange(of: planVersion) { _, _ in preparePDF() }
        .onChange(of: processing.revision) { _, _ in
            readPhotoReport()
            if hasPhotoModel && displayedPlan == nil { mode = .photo }
            else if !hasPhotoModel && mode == .photo { mode = SavedFloorMaps.hasStoredPlan(for: scan) ? .plan : .room }
        }
        .sheet(item: $rawExport) { archive in ScanArchiveShare(archive: archive) }
        .sheet(isPresented: $measuringStairs) {
            StairStepInspector(levelTitle: levelPage?.title, symbols: levelPage?.stairs ?? [],
                               measuredStairs: measuredDrawing?.evidence?.links.map(\.stair) ?? [],
                               raw: scan.hasRecording ? scan.rawURL : nil,
                               registration: floorMaps.registrationSnapshot,
                               capturedWithSeparateAlignment: planVersion == .captured && floorMaps.alignment != nil,
                               selection: $selectedStair)
        }
        .sheet(item: $measurement) { selected in
            if let measuredDrawing {
                NavigationStack {
                    DimensionChecksView(scan: scan, initialFeatureID: selected.id, measuredPlan: measuredDrawing.plan, editedPlan: showingEdits ? edits?.effectivePlan : nil,
                                        uncertainWalls: Set(measuredDrawing.flags.keys), aligned: measuredDrawing.aligned)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { measurement = nil } } }
                }
            }
        }
        .sheet(isPresented: $editingPlan) {
            if let original = scan.floorPlan {
                PlanEditor(original: original, directory: scan.directory) { updated in
                    edits = updated
                    planVersion = .current
                    preparePDF()
                }
            }
        }
        .fullScreenCover(isPresented: $expandedModel) {
            NavigationStack {
                modelView(expanded: true)
                    .navigationTitle(mode.rawValue).navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { expandedModel = false } } }
            }
        }
    }

    private var hasPhotoModel: Bool { FileManager.default.fileExists(atPath: scan.photoModelURL.path) }

    @ViewBuilder private var savedViewer: some View {
        Picker("Saved view", selection: $mode) {
            if displayedPlan != nil || mode != .photo {
                Text(Mode.plan.rawValue).tag(Mode.plan)
                Text(Mode.room.rawValue).tag(Mode.room)
            }
            if hasPhotoModel { Text(Mode.photo.rawValue).tag(Mode.photo) }
        }.pickerStyle(.segmented)
        if mode != .photo, let page = levelPage, let drawing {
            Picker("Floor level", selection: $selectedLevel) {
                ForEach(drawing.pages) { Text($0.title).tag($0.index) }
            }.pickerStyle(.menu)
            Text(page.detail).font(.footnote).foregroundStyle(.secondary)
        }
        Group {
            switch mode {
            case .plan:
                if case .checking = floorMaps.walls { ProgressView("Loading floor plan…") }
                else if let plan = visiblePlan, let drawing {
                    FloorDrawing(plan: plan, showFurniture: showFurniture, rescanWallIDs: Set(drawing.flags.keys),
                                 stairs: levelPage?.stairs ?? [], mapFrame: levelPage?.frame,
                                 onSelectMeasurement: { id in
                                     measurement = DimensionFeature.choices(in: measuredDrawing?.plan).first { $0.id == id }
                                 }, onSelectStair: { id in
                                     selectedStair = id
                                     measuringStairs = true
                                 })
                } else {
                    ContentUnavailableView("Floor plan unavailable", systemImage: "ruler",
                                           description: Text(floorMaps.issue ?? "No measured floor or wall geometry was saved."))
                }
            case .room, .photo:
                if !expandedModel { modelView(expanded: false) }
            }
        }.frame(maxWidth: .infinity).frame(height: mode == .room ? nil : 385).clipShape(.rect(cornerRadius: 12))
        if mode == .photo || (mode == .room && visiblePlan != nil) {
            Button("Full screen", systemImage: "arrow.up.left.and.arrow.down.right") { expandedModel = true }
        }
        if mode != .photo, visiblePlan != nil {
            Button("Measure stair treads and risers", systemImage: "stairs") {
                let symbols = levelPage?.stairs ?? []
                selectedStair = symbols.count == 1 ? symbols[0].id : nil
                measuringStairs = true
            }
        }
    }

    @ViewBuilder private func modelView(expanded: Bool) -> some View {
        if mode == .photo { PhotoRoomView(url: scan.photoModelURL, raw: scan.rawURL).id(scan.photoModelURL) }
        else if let plan = visiblePlan {
            let capturedWithSeparateAlignment = planVersion == .captured && floorMaps.alignment != nil
            let raw = scan.hasRecording && !capturedWithSeparateAlignment && !floorMaps.alignmentUnavailable ? scan.rawURL : nil
            let context = PlanHeightContext(visiblePlan: plan, measuredPlan: measuredDrawing?.plan, raw: raw,
                                            uncertainWalls: Set(drawing?.flags.keys.map { $0 } ?? []))
            RoomShellView(plan: plan, expanded: expanded, heights: context)
                .id("\(scan.id)-\(selectedLevel)-\(planVersion)-\(processing.revision)-\(drawing?.revision ?? "")")
        } else if case .checking = floorMaps.walls {
            ProgressView("Loading 3D plan…")
        } else {
            ContentUnavailableView("3D plan unavailable", systemImage: "cube",
                                   description: Text(floorMaps.issue ?? "No measured floor or wall geometry is available in this plan version."))
        }
    }

    @ViewBuilder private var processingStatus: some View {
        if processing.activeID == scan.id {
            ProgressView(value: processing.fraction) { Text(processing.stage) }
            Button("Pause processing") { processing.pause() }.font(.callout)
        } else {
            let status = processing.savedStatus(scan)
            if floorMaps.alignment?.allFramesExcluded != true && (floorMaps.alignment == nil || photoReport?.compilerVersion != RoomPhotoCompiler.version || status?.phase == "failed") {
                Button(floorMaps.alignment == nil ? "Check and repair alignment" : "Resume photo processing") { processing.start(scan) }
                    .disabled(processing.activeID != nil)
            }
            if let status {
                if status.phase == "completed" {
                    Text("Processed in \(Int(status.elapsedSeconds.rounded())) seconds.").font(.caption).foregroundStyle(.secondary)
                } else if status.phase == "failed" || status.phase == "paused" {
                    Text(status.detail ?? status.stage).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private var recordingSection: some View {
        if let report = photoReport {
            if let frames = report.availableKeyframes, let textures = report.embeddedTextures {
                Text("\(frames.formatted()) photos recorded · \(textures.formatted()) used to texture the model.")
                    .font(.callout)
            }
            if report.meshTriangles > 0 {
                if let area = report.texturedAreaFraction, area.isFinite {
                    Text("Photos cover \(area.formatted(.percent.precision(.fractionLength(1)))) of the measured surface area.")
                        .font(.callout)
                }
                if let supported = report.depthSupportedTriangles, let suppressed = report.suppressedTriangles {
                    Text("Kept \(supported.formatted()) triangles supported by retained depth views. Omitted \(suppressed.formatted()) without enough support.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("\(report.texturedTriangles.formatted()) of \(report.meshTriangles.formatted()) triangles have photo coverage. Uncovered surfaces appear gray.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !hasPhotoModel && report.pointCount > 0 { Text("Depth points are available to export. This scan did not produce a textured mesh.").font(.caption) }
            Text("\(report.pointCount.formatted()) colored depth points from \(report.usableKeyframes) views.")
                .font(.caption).foregroundStyle(.secondary)
        }
        NavigationLink { PropertyTourView(scan: scan, displayedPlan: planVersion == .captured && floorMaps.alignment != nil ? nil : displayedPlan,
                                          includeManualEdits: planVersion == .current) } label: {
            Label("Open walkthrough tour", systemImage: "figure.walk")
        }
        NavigationLink { RecordedPhotosView(raw: scan.rawURL) } label: {
            Label("Recorded photos (\(scan.recordedFrames ?? 0))", systemImage: "photo.on.rectangle")
        }
        let summary = FileManager.default.fileExists(atPath: scan.photoOutput.path)
            ? scan.photoOutput.appending(path: "summary.json") : scan.directory.appending(path: "LastPhotoAttempt.json")
        if FileManager.default.fileExists(atPath: summary.path) {
            ShareLink(item: summary) { Label("Export processing report", systemImage: "doc.text") }
        }
        let timeline = PhotoProcessing.statusURL(scan)
        if processing.activeID != scan.id && FileManager.default.fileExists(atPath: timeline.path) {
            ShareLink(item: timeline) { Label("Export processing timings", systemImage: "timer") }
        }
    }

    private func readPhotoReport() {
        let file = scan.photoOutput.appending(path: "summary.json")
        photoReport = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(PhotoSummary.self, from: $0) }
    }

    private func exportRecording() async {
        exportingRaw = true
        rawExportIssue = nil
        defer { exportingRaw = false }
        let raw = scan.rawURL
        do { rawExport = try await Task.detached { try ScanArchive.make(raw: raw) }.value }
        catch { rawExportIssue = error.localizedDescription }
    }

    private func preparePDF() {
        measuredDrawing = floorMaps.drawing(for: scan, edits: nil, captured: planVersion == .captured)
        drawing = showingEdits ? floorMaps.drawing(for: scan, edits: edits) : measuredDrawing
        if let pages = drawing?.pages, !pages.contains(where: { $0.index == selectedLevel }) { selectedLevel = pages.first?.index ?? 0 }
        do {
            pdfURL = try drawing?.pdf(for: scan, furnished: showFurniture)
            exportIssue = nil
        }
        catch {
            pdfURL = nil
            exportIssue = "Couldn’t prepare the floor plan PDF. \(error.localizedDescription)"
        }
    }
}
