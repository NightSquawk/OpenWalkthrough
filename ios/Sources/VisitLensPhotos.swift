import AVFoundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// Originals live outside raw/. The note ID links one confirmed inspection preview to its original.
struct VisitReferenceDraft {
    let original: Data
    let note: InspectionNote

    init(original: Data, lens: String, zoom: CGFloat, date: Date, visitID: UUID?) throws {
        guard let source = CGImageSourceCreateWithData(original as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1_400
              ] as CFDictionary) else { throw InspectionFailure.photo }
        let evidence = try InspectionPhoto.make(UIImage(cgImage: thumbnail), source: "Inspection camera", capturedAt: date)
        self.original = original
        self.note = InspectionNote(visitID: visitID, pin: .room,
            text: "Reference photo · \(lens) · \(visitZoomLabel(zoom)) lens zoom", photo: evidence, baseline: nil, date: date)
    }
}

private func visitZoomLabel(_ zoom: CGFloat) -> String {
    Double(zoom).formatted(.number.precision(.fractionLength(0...2))) + "×"
}

@MainActor struct VisitReferenceLibrary {
    let scan: InspectionScan
    let scanDirectory: URL
    let inspections: InspectionStore
    private var folder: URL { scanDirectory.appending(path: "ReferencePhotos", directoryHint: .isDirectory) }
    func original(_ id: UUID) -> URL { folder.appending(path: "\(id.uuidString).jpg") }
    private func pending(_ id: UUID) -> URL { folder.appending(path: "\(id.uuidString).pending") }

    // Write the full JPEG before its note. If the app exits after the note commits, the
    // next gallery read finishes the rename. Published originals never need cleanup.
    func save(_ draft: VisitReferenceDraft) throws {
        let files = FileManager.default
        let url = original(draft.note.id)
        if files.fileExists(atPath: url.path) {
            try inspections.addNote(draft.note, scan: scan)
            return
        }
        var folder = self.folder
        if !files.fileExists(atPath: folder.path) {
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        let staged = pending(draft.note.id)
        try draft.original.write(to: staged, options: [.atomic, .completeFileProtection])
        do { try inspections.addNote(draft.note, scan: scan) }
        catch {
            try? files.removeItem(at: staged)
            throw error
        }
        if !files.fileExists(atPath: url.path) { try files.moveItem(at: staged, to: url) }
    }

    func photos(visitID: UUID?) throws -> [InspectionNote] {
        let notes = try inspections.load(scan.id).notes
        let files = FileManager.default
        let urls: [URL]
        do { urls = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return [] }
        let committed = Set(notes.map(\.id))
        var present = Set<UUID>()
        for url in urls {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { continue }
            if url.lastPathComponent == original(id).lastPathComponent {
                present.insert(id)
            } else if url.lastPathComponent == pending(id).lastPathComponent {
                if committed.contains(id) && !files.fileExists(atPath: original(id).path) {
                    try files.moveItem(at: url, to: original(id))
                    present.insert(id)
                } else {
                    try files.removeItem(at: url)
                }
            }
        }
        return notes.filter { present.contains($0.id) && (visitID == nil || $0.visitID == visitID) }
            .sorted { $0.date > $1.date }
    }
}

struct VisitLensPhotosView: View {
    let scan: SavedScan
    var visitID: UUID? = nil
    @State private var cameraOpen = false
    @State private var draft: VisitReferenceDraft?
    @State private var photos: [InspectionNote] = []
    @State private var issue: String?
    @State private var readable = false
    private var library: VisitReferenceLibrary {
        VisitReferenceLibrary(scan: InspectionScan(scan), scanDirectory: scan.directory, inspections: InspectionStore())
    }

    var body: some View {
        List {
            if let draft {
                Section("Review photo") {
                    if let photo = draft.note.photo, let image = UIImage(data: photo.jpeg) {
                        Image(uiImage: image).resizable().scaledToFit().accessibilityLabel("New reference photo")
                    }
                    Text(draft.note.text)
                    Button("Save to Photos & Notes", systemImage: "checkmark") {
                        do { try library.save(draft); self.draft = nil; reload() }
                        catch { issue = error.localizedDescription }
                    }
                    Button("Discard photo", role: .destructive) { self.draft = nil }
                }
            } else {
                Section {
                    Button("Open reference camera", systemImage: "camera") { cameraOpen = true }
                        .disabled(!readable)
                } footer: {
                    Text("Reference photos stay on this iPhone with the visit, separate from the 3D scan.")
                }
            }
            Section("Saved originals") {
                if photos.isEmpty && readable { Text("No reference photos yet").foregroundStyle(.secondary) }
                ForEach(photos) { photo in
                    NavigationLink {
                        VisitReferenceOriginal(url: library.original(photo.id))
                    } label: {
                        VStack(alignment: .leading) {
                            Text(photo.text)
                            Text(photo.date.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                        }
                    }
                }
                if !readable { Button("Reload saved photos", action: reload) }
            }
        }
        .navigationTitle("Reference photos")
        .task(id: scan.id) { reload() }
        .sheet(isPresented: $cameraOpen) {
            VisitReferenceCamera(visitID: visitID) { newPhoto in draft = newPhoto; cameraOpen = false }
        }
        .alert("Reference photos", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
            Button("OK") { issue = nil }
        } message: { Text(issue ?? "") }
    }

    private func reload() {
        do { photos = try library.photos(visitID: visitID); readable = true }
        catch { readable = false; issue = error.localizedDescription }
    }
}

private struct VisitReferenceOriginal: View {
    let url: URL
    @State private var image: UIImage?
    @State private var loaded = false
    var body: some View {
        Group {
            if let image { VisitZoomableImage(image: image) }
            else if loaded { ContentUnavailableView("Original unavailable", systemImage: "photo.badge.exclamationmark") }
            else { ProgressView() }
        }
        .navigationTitle("Reference photo").navigationBarTitleDisplayMode(.inline)
        .task(id: url) {
            let file = url
            image = await Task.detached(priority: .userInitiated) { UIImage(contentsOfFile: file.path) }.value
            loaded = true
        }
    }
}

private struct VisitZoomableImage: UIViewRepresentable {
    let image: UIImage
    func makeUIView(context: Context) -> PhotoScrollView { PhotoScrollView(image: image) }
    func updateUIView(_ view: PhotoScrollView, context: Context) {}

    final class PhotoScrollView: UIScrollView, UIScrollViewDelegate {
        private let photo: UIImageView
        private var viewport = CGSize.zero
        init(image: UIImage) {
            photo = UIImageView(image: image)
            super.init(frame: .zero)
            photo.frame = CGRect(origin: .zero, size: image.size)
            contentSize = image.size
            addSubview(photo)
            delegate = self
            contentInsetAdjustmentBehavior = .never
            isAccessibilityElement = true
            accessibilityLabel = "Full-resolution reference photo"
            accessibilityTraits = [.image, .adjustable]
        }
        required init?(coder: NSCoder) { nil }
        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.size != viewport, bounds.width > 0, bounds.height > 0, let size = photo.image?.size else { return }
            viewport = bounds.size
            let fit = min(viewport.width / size.width, viewport.height / size.height)
            minimumZoomScale = fit
            maximumZoomScale = max(1, fit * 4)
            zoomScale = fit
            scrollViewDidZoom(self)
        }
        func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }
        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            let horizontal = max(0, (viewport.width - contentSize.width) / 2)
            let vertical = max(0, (viewport.height - contentSize.height) / 2)
            contentInset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
        }
        override func accessibilityIncrement() { setZoomScale(min(maximumZoomScale, zoomScale * 2), animated: false) }
        override func accessibilityDecrement() { setZoomScale(max(minimumZoomScale, zoomScale / 2), animated: false) }
    }
}

private struct VisitCameraIssue: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private func visitLensName(_ device: AVCaptureDevice) -> String {
    switch device.deviceType {
    case .builtInUltraWideCamera: return "Ultra Wide"
    case .builtInWideAngleCamera: return "Wide (standard)"
    case .builtInTelephotoCamera: return "Telephoto"
    default: return device.localizedName
    }
}

// UIImagePickerController exposes front/rear selection. Select a physical AVFoundation input
// to hold a specific rear lens through capture, including when the scene is dark or close.
private actor VisitCameraHardware {
    nonisolated let session = AVCaptureSession()
    private var output = AVCapturePhotoOutput()
    private var delegate: VisitPhotoDelegate?
    private var device: AVCaptureDevice? { (session.inputs.first as? AVCaptureDeviceInput)?.device }

    func start(_ lens: AVCaptureDevice) throws -> CGFloat {
        try Task.checkCancellation()
        guard lens.isConnected, !lens.isVirtualDevice, lens.position == .back else {
            throw VisitCameraIssue("This rear lens is unavailable.")
        }
        guard delegate == nil else { throw VisitCameraIssue("Wait for the current photo to finish.") }
        stop()
        do {
            session.beginConfiguration()
            do {
                defer { session.commitConfiguration() }
                let input = try AVCaptureDeviceInput(device: lens)
                guard session.canAddInput(input) else { throw VisitCameraIssue("This rear camera is in use.") }
                session.addInput(input)
                if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
                output = AVCapturePhotoOutput()
                guard session.canAddOutput(output) else { throw VisitCameraIssue("Still photo capture is unavailable.") }
                session.addOutput(output)
            }
            try configureStillFormat(on: lens)
            try Task.checkCancellation()
            session.startRunning()
            guard session.isRunning, !session.isInterrupted, output.availablePhotoCodecTypes.contains(.jpeg) else {
                throw VisitCameraIssue("The camera is unavailable. Close other camera use, then try again.")
            }
            return max(1, min(lens.maxAvailableVideoZoomFactor, lens.activeFormat.videoMaxZoomFactor))
        } catch { stop(); throw error }
    }

    private func configureStillFormat(on lens: AVCaptureDevice) throws {
        try lens.lockForConfiguration()
        defer { lens.unlockForConfiguration() }
        if lens.hasTorch, lens.isTorchActive || lens.torchMode == .on {
            throw VisitCameraIssue("Turn off the flashlight, then reopen the reference camera.")
        }
        func pixels(_ dimensions: CMVideoDimensions) -> Int64 { Int64(dimensions.width) * Int64(dimensions.height) }
        var selected = lens.activeFormat
        var maximum = selected.supportedMaxPhotoDimensions.map(pixels).max() ?? 0
        for format in lens.formats {
            guard !format.unsupportedCaptureOutputClasses.contains(where: { $0 == AVCapturePhotoOutput.self }),
                  let count = format.supportedMaxPhotoDimensions.map(pixels).max(), count > maximum else { continue }
            selected = format
            maximum = count
        }
        if lens.activeFormat !== selected { lens.activeFormat = selected }
        guard let largest = lens.activeFormat.supportedMaxPhotoDimensions.max(by: { pixels($0) < pixels($1) }) else {
            throw VisitCameraIssue("This lens has no supported still-photo resolution.")
        }
        output.maxPhotoDimensions = largest
        output.maxPhotoQualityPrioritization = .quality
        lens.videoZoomFactor = 1
        if lens.isFocusModeSupported(.continuousAutoFocus) { lens.focusMode = .continuousAutoFocus }
    }

    func stop() {
        delegate?.cancel()
        if session.isRunning { session.stopRunning() }
        session.beginConfiguration()
        session.outputs.forEach(session.removeOutput)
        session.inputs.forEach(session.removeInput)
        session.commitConfiguration()
    }

    func zoom(_ value: CGFloat, on lens: AVCaptureDevice) throws -> CGFloat {
        guard device?.uniqueID == lens.uniqueID, session.isRunning, !session.isInterrupted else {
            throw VisitCameraIssue("The camera was interrupted. Reopen it to take a photo.")
        }
        try lens.lockForConfiguration()
        defer { lens.unlockForConfiguration() }
        let maximum = min(lens.maxAvailableVideoZoomFactor, lens.activeFormat.videoMaxZoomFactor)
        lens.videoZoomFactor = min(max(lens.minAvailableVideoZoomFactor, value), maximum)
        return lens.videoZoomFactor
    }

    func capture(lens: AVCaptureDevice, zoom value: CGFloat, angle: CGFloat, visitID: UUID?) async throws -> VisitReferenceDraft {
        guard delegate == nil, let connection = output.connection(with: .video), connection.isActive,
              connection.isVideoRotationAngleSupported(angle) else { throw VisitCameraIssue("The camera is not ready yet.") }
        let factor = try zoom(value, on: lens)
        guard !lens.isTorchActive else { throw VisitCameraIssue("Turn off the flashlight before taking this photo.") }
        connection.videoRotationAngle = angle
        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
        settings.maxPhotoDimensions = output.maxPhotoDimensions
        settings.photoQualityPrioritization = .quality
        settings.flashMode = .off
        let date = Date.now
        let lensName = visitLensName(lens)
        defer { delegate = nil }
        let original: Data = try await withCheckedThrowingContinuation { continuation in
            let receiver = VisitPhotoDelegate(expectedLens: lens.deviceType) { continuation.resume(with: $0) }
            delegate = receiver
            output.capturePhoto(with: settings, delegate: receiver)
        }
        return try VisitReferenceDraft(original: original, lens: lensName, zoom: factor, date: date, visitID: visitID)
    }
}

private final class VisitPhotoDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let lock = NSLock()
    private let expectedLens: AVCaptureDevice.DeviceType
    private var finish: ((Result<Data, Error>) -> Void)?
    private var result: Result<Data, Error> = .failure(InspectionFailure.photo)
    init(expectedLens: AVCaptureDevice.DeviceType, finish: @escaping (Result<Data, Error>) -> Void) {
        self.expectedLens = expectedLens
        self.finish = finish
    }
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        guard finish != nil else { return }
        if let error { result = .failure(error) }
        else if photo.sourceDeviceType != expectedLens { result = .failure(VisitCameraIssue("The camera could not verify the lens used for this photo.")) }
        else if let original = photo.fileDataRepresentation() { result = .success(original) }
    }
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        complete(error)
    }
    func cancel() { complete(CancellationError()) }
    private func complete(_ error: Error?) {
        lock.lock()
        let callback = finish
        finish = nil
        let response = error.map { .failure($0) } ?? result
        lock.unlock()
        callback?(response)
    }
}

private struct VisitCameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let device: AVCaptureDevice?

    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        var rotation: AVCaptureDevice.RotationCoordinator?
        var observation: NSKeyValueObservation?
        func attach(_ device: AVCaptureDevice?) {
            guard rotation?.device?.uniqueID != device?.uniqueID else { return }
            observation = nil
            rotation = nil
            guard let device else { return }
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: preview)
            rotation = coordinator
            observation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] coordinator, _ in
                let angle = coordinator.videoRotationAngleForHorizonLevelPreview
                guard let connection = self?.preview.connection, connection.isVideoRotationAngleSupported(angle) else { return }
                connection.videoRotationAngle = angle
            }
        }
    }
    func makeUIView(context: Context) -> Preview {
        let view = Preview()
        view.preview.videoGravity = .resizeAspect
        view.preview.session = session
        return view
    }
    func updateUIView(_ view: Preview, context: Context) { view.attach(device) }
    static func dismantleUIView(_ view: Preview, coordinator: Void) { view.attach(nil); view.preview.session = nil }
}

private struct VisitReferenceCamera: View {
    let visitID: UUID?
    let finish: (VisitReferenceDraft) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @StateObject private var permissions = ScanPreferences()
    @State private var hardware = VisitCameraHardware()
    @State private var lenses: [AVCaptureDevice] = []
    @State private var selected: AVCaptureDevice?
    @State private var rotation: AVCaptureDevice.RotationCoordinator?
    @State private var maxZoom: CGFloat = 1
    @State private var zoom: CGFloat = 1
    @State private var busy = false
    @State private var closed = false
    @State private var issue: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if let issue {
                    ContentUnavailableView("Reference camera unavailable", systemImage: "camera", description: Text(issue))
                    if permissions.cameraAuthorization == .denied, let settings = URL(string: UIApplication.openSettingsURLString) {
                        Button("Open app settings") { openURL(settings) }
                    }
                } else {
                    VisitCameraPreview(session: hardware.session, device: rotation?.device)
                        .background(.black).accessibilityHidden(true)
                    if let selected {
                        Picker("Rear lens", selection: Binding(get: { selected.uniqueID }, set: { id in
                            self.selected = lenses.first { $0.uniqueID == id }
                            rotation = nil
                        })) {
                            ForEach(lenses, id: \.uniqueID) { Text(visitLensName($0)).tag($0.uniqueID) }
                        }.pickerStyle(.menu).disabled(busy || rotation == nil)
                        if maxZoom > 1 {
                            Picker("Lens zoom", selection: Binding(get: { zoom }, set: { value in
                                busy = true
                                Task {
                                    defer { busy = false }
                                    do { zoom = try await hardware.zoom(value, on: selected) }
                                    catch { await unavailable(error.localizedDescription) }
                                }
                            })) {
                                ForEach(zoomChoices, id: \.self) { Text("\(visitZoomLabel($0)) lens zoom").tag($0) }
                            }.pickerStyle(.menu).disabled(busy || rotation == nil)
                            .accessibilityHint("Zoom relative to the selected physical lens")
                        }
                    }
                    if let selected, let rotation {
                        Button(busy ? "Please wait…" : "Take reference photo", systemImage: "camera") {
                            busy = true
                            let angle = rotation.videoRotationAngleForHorizonLevelCapture
                            Task {
                                do {
                                    let draft = try await hardware.capture(lens: selected, zoom: zoom, angle: angle, visitID: visitID)
                                    guard !closed else { return }
                                    closed = true
                                    await hardware.stop()
                                    finish(draft)
                                } catch { await unavailable(error.localizedDescription) }
                            }
                        }.buttonStyle(.borderedProminent).disabled(busy)
                    } else { ProgressView("Opening camera…") }
                }
            }
            .padding(.bottom)
            .navigationTitle("Reference camera").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { close() } } }
        }
        .task {
            let allowed = await permissions.requestCameraIfNeeded()
            guard !closed, !Task.isCancelled else { return }
            guard allowed else {
                issue = "Camera access is required. Check the camera permission for this app in Settings."
                return
            }
            lenses = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera],
                mediaType: .video, position: .back).devices.filter { !$0.isVirtualDevice && $0.isConnected }
            selected = lenses.first { $0.deviceType == .builtInWideAngleCamera } ?? lenses.first
            if selected == nil { issue = "This iPhone has no available rear photo camera." }
        }
        .task(id: selected?.uniqueID) {
            guard let selected, !closed else { return }
            do {
                let limit = try await hardware.start(selected)
                guard !closed, !Task.isCancelled else { return }
                maxZoom = limit
                zoom = 1
                rotation = .init(device: selected, previewLayer: nil)
            } catch { if !Task.isCancelled { await unavailable(error.localizedDescription) } }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.wasInterruptedNotification, object: hardware.session)) { _ in
            Task { await unavailable("Camera use was interrupted. Close and reopen the reference camera to continue.") }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.runtimeErrorNotification, object: hardware.session)) { _ in
            Task { await unavailable("The camera stopped. Close and reopen the reference camera to try again.") }
        }
        .onChange(of: phase) { _, phase in if phase == .background { close() } }
        .onDisappear { closed = true; Task { await hardware.stop() } }
    }

    private var zoomChoices: [CGFloat] {
        [1, 1.25, 1.5, 2, 3, 4, 6, 8, 12, 16, 24, 32].filter { $0 < maxZoom } + [maxZoom]
    }

    private func unavailable(_ message: String) async {
        guard !closed else { return }
        closed = true
        issue = message
        rotation = nil
        await hardware.stop()
    }

    private func close() {
        closed = true
        Task { await hardware.stop(); dismiss() }
    }
}
