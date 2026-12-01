import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct PropertyTourView: View {
    private enum ExportRequest: Equatable {
        case anonymous
        case labeled(String)

        var title: String? {
            if case let .labeled(title) = self { return title }
            return nil
        }
    }

    let scan: SavedScan
    var displayedPlan: FloorPlan? = nil
    var includeManualEdits = true
    @State private var revision = 0
    @State private var registration: RegistrationLocation.Snapshot?
    @State private var tour: PropertyTour?
    @State private var layout: PropertyTourLayout?
    @State private var preview: PropertyTour?
    @State private var loadIssue: String?
    @State private var editing = false
    @State private var selection = 0
    @State private var propertyTitle: String?
    @State private var exportRequest: ExportRequest?
    @State private var exportDocument: PropertyTourDocument?
    @State private var showingExporter = false
    @State private var exportIssue: String?

    var body: some View {
        Group {
            if let preview, preview.viewpoints.indices.contains(selection) {
                walkthrough(preview)
            } else if let loadIssue {
                ContentUnavailableView("Tour unavailable", systemImage: "photo.on.rectangle",
                                       description: Text(loadIssue))
            } else if tour != nil {
                ContentUnavailableView("No visible viewpoints", systemImage: "photo.on.rectangle",
                                       description: Text("Open Edit Tour to show a readable viewpoint."))
            } else {
                ProgressView("Finding viewpoints…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Renter preview")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let tour, !tour.viewpoints.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Edit Tour", systemImage: "pencil") { editing = true }
                        .disabled(exportRequest != nil)
                }
            }
            if let preview, !preview.viewpoints.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    if exportRequest != nil {
                        ProgressView().accessibilityLabel("Preparing HTML tour")
                    } else if let propertyTitle {
                        Menu {
                            Button("Export HTML") { exportRequest = .anonymous }
                            Button("Export HTML with property label") { exportRequest = .labeled(propertyTitle) }
                        } label: {
                            Label("Export walkthrough", systemImage: "square.and.arrow.up")
                        }
                    } else {
                        Button("Export HTML", systemImage: "square.and.arrow.up") { exportRequest = .anonymous }
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: RegistrationLocation.didPublish).receive(on: RunLoop.main)) { notification in
            if notification.object as? URL == scan.directory.standardizedFileURL {
                editing = false
                showingExporter = false
                exportDocument = nil
                exportRequest = nil
                revision += 1
            }
        }
        .task(id: "\(scan.id)-\(revision)") {
            let scan = scan
            let displayedPlan = displayedPlan
            let includeEdits = includeManualEdits
            tour = nil
            layout = nil
            preview = nil
            propertyTitle = nil
            selection = 0
            registration = nil
            loadIssue = nil
            do {
                let loaded = try await propertyTourWork {
                    let source = try RegistrationLocation.Snapshot(in: scan.directory)
                    let layout = try PropertyTourLayout.load(in: scan.directory)
                    let tour = try PropertyTour.load(scan: scan, layout: layout, displayedPlan: displayedPlan, includeManualEdits: includeEdits)
                    guard !tour.viewpoints.isEmpty else { throw PropertyTour.Failure.photos }
                    return (tour, layout, PropertyTour.propertyLabel(in: scan.directory), source)
                }
                try loaded.3.requireCurrent()
                (tour, layout, propertyTitle, registration) = loaded
                showPreview(loaded.0.applying(loaded.1))
            } catch {
                if !Task.isCancelled { loadIssue = error.localizedDescription }
            }
        }
        .sheet(isPresented: $editing) {
            if let tour, let registration {
                PropertyTourEditor(tour: tour, savedLayout: layout, registration: registration) { saved in
                    layout = saved
                    showPreview(tour.applying(saved))
                }
            }
        }
        .task(id: exportRequest) {
            guard let exportRequest, let preview, let registration else { return }
            defer { self.exportRequest = nil }
            exportDocument = nil
            let displayTitle = exportRequest.title
            do {
                try registration.requireCurrent()
                let html = try await propertyTourWork { try preview.html(displayTitle: displayTitle) }
                try registration.requireCurrent()
                exportDocument = PropertyTourDocument(data: html, registration: registration)
                showingExporter = true
            } catch {
                if !Task.isCancelled { exportIssue = error.localizedDescription }
            }
        }
        .fileExporter(isPresented: $showingExporter, document: exportDocument,
                      contentType: .html, defaultFilename: "Photo walkthrough") { result in
            exportDocument = nil
            if case let .failure(error) = result { exportIssue = error.localizedDescription }
        }
        .alert("Couldn’t export the tour", isPresented: Binding(get: { exportIssue != nil }, set: {
            if !$0 { exportIssue = nil }
        })) {
            Button("OK", role: .cancel) { exportIssue = nil }
        } message: {
            Text(exportIssue ?? "")
        }
    }

    private func showPreview(_ updated: PropertyTour) {
        selection = updated.openingIndex
        preview = updated
    }

    private func walkthrough(_ tour: PropertyTour) -> some View {
        VStack(spacing: 8) {
            if let propertyTitle {
                Text(propertyTitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            PropertyTourPhoto(viewpoint: tour.viewpoints[selection], number: selection + 1)
                .id(tour.viewpoints[selection].imageURL)
                .gesture(DragGesture(minimumDistance: 28).onEnded { drag in
                    let x = drag.translation.width
                    guard abs(x) > abs(drag.translation.height) else { return }
                    selection = min(tour.viewpoints.count - 1, max(0, selection + (x < 0 ? 1 : -1)))
                })
            HStack {
                navigationButton("Previous viewpoint", symbol: "chevron.left", step: -1, count: tour.viewpoints.count)
                Spacer()
                Text("Viewpoint \(selection + 1) of \(tour.viewpoints.count)").monospacedDigit()
                    .accessibilityAddTraits(.updatesFrequently)
                Spacer()
                navigationButton("Next viewpoint", symbol: "chevron.right", step: 1, count: tour.viewpoints.count)
            }
            PropertyTourMap(map: tour.map, selection: $selection)
                .frame(height: 142)
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private func navigationButton(_ title: String, symbol: String, step: Int, count: Int) -> some View {
        Button {
            selection += step
        } label: {
            Label(title, systemImage: symbol).labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
        }
        .disabled(!(0..<count).contains(selection + step))
    }
}

private struct PropertyTourEditor: View {
    let tour: PropertyTour
    let savedLayout: PropertyTourLayout?
    let registration: RegistrationLocation.Snapshot
    let onSave: (PropertyTourLayout) -> Void
    private let initialDraft: PropertyTourLayout

    @Environment(\.dismiss) private var dismiss
    @State private var draft: PropertyTourLayout
    @State private var issue: String?

    init(tour: PropertyTour, savedLayout: PropertyTourLayout?, registration: RegistrationLocation.Snapshot,
         onSave: @escaping (PropertyTourLayout) -> Void) {
        self.tour = tour
        self.savedLayout = savedLayout
        self.registration = registration
        self.onSave = onSave
        let initial = (savedLayout ?? .automatic(tour.viewpoints)).reconciled(with: tour.viewpoints)
        initialDraft = initial
        _draft = State(initialValue: initial)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(draft.stopOrder, id: \.self) { id in
                        if let index = tour.viewpoints.firstIndex(where: { $0.id == id }) {
                            row(tour.viewpoints[index], number: index + 1)
                        }
                    }
                    .onMove { draft.stopOrder.move(fromOffsets: $0, toOffset: $1) }
                } header: {
                    Text("Viewpoints")
                } footer: {
                    Text("Tap Edit to change the route. The opening viewpoint sets where the preview and shared tour start.")
                }
            }
            .navigationTitle("Edit Tour")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                ToolbarItemGroup(placement: .confirmationAction) {
                    EditButton()
                    Button("Save", action: save).disabled(draft.visibleStops.isEmpty || draft == initialDraft)
                }
            }
            .alert("Couldn’t save the tour", isPresented: Binding(get: { issue != nil }, set: {
                if !$0 { issue = nil }
            })) {
                Button("OK", role: .cancel) { issue = nil }
            } message: {
                Text(issue ?? "")
            }
        }
    }

    private func row(_ viewpoint: PropertyTour.Viewpoint, number: Int) -> some View {
        let id = viewpoint.id
        let visible = draft.visibleStops.contains(id)
        let opens = draft.openingStop == id
        return HStack {
            NavigationLink {
                PropertyTourPhoto(viewpoint: viewpoint, number: number)
                    .padding()
                    .navigationTitle("Viewpoint \(number)")
                    .navigationBarTitleDisplayMode(.inline)
            } label: {
                HStack {
                    PropertyTourPhoto(viewpoint: viewpoint, number: number, maxPixels: 160)
                        .frame(width: 72, height: 54)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading) {
                        Text("Viewpoint \(number)")
                        if !visible || opens {
                            Text(visible ? "Opening viewpoint" : "Hidden")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Menu {
                if visible {
                    Button("Use as opening", systemImage: "play.circle") { draft.openingStop = id }
                        .disabled(opens)
                    Button("Hide viewpoint", systemImage: "eye.slash") { draft.setVisible(false, id: id) }
                        .disabled(draft.visibleStops.count == 1)
                } else {
                    Button("Show viewpoint", systemImage: "eye") { draft.setVisible(true, id: id) }
                }
            } label: {
                Label("Viewpoint \(number) options", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
        }
    }

    private func save() {
        do {
            try registration.requireCurrent()
            try draft.save(in: registration.directory, expected: savedLayout)
            onSave(draft)
            dismiss()
        } catch {
            issue = error.localizedDescription
        }
    }
}

private struct PropertyTourPhoto: View {
    let viewpoint: PropertyTour.Viewpoint
    let number: Int
    var maxPixels = 2048
    @State private var photo: PropertyTour.Photo?
    @State private var failed = false

    var body: some View {
        GeometryReader { geometry in
            Group {
                if let photo {
                    Image(uiImage: UIImage(cgImage: photo.pixels, scale: 1,
                                           orientation: photo.turnClockwise ? .right : .up))
                        .resizable().scaledToFit()
                        .accessibilityLabel("Photo from viewpoint \(number)")
                } else if failed {
                    ContentUnavailableView("Photo unavailable", systemImage: "photo")
                } else {
                    ProgressView().tint(.white).accessibilityLabel("Loading viewpoint \(number)")
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .background(.black, in: .rect(cornerRadius: 12))
        .task {
            let url = viewpoint.imageURL
            let maxPixels = maxPixels
            do {
                photo = try await propertyTourWork {
                    guard let photo = PropertyTour.Photo(url: url, maxPixels: maxPixels) else { throw PropertyTour.Failure.photos }
                    return photo
                }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

private struct PropertyTourMap: View {
    let map: PropertyTour.Map
    @Binding var selection: Int

    var body: some View {
        GeometryReader { geometry in
            let scale = min(geometry.size.width / PropertyTour.Map.width, geometry.size.height / PropertyTour.Map.height)
            let offset = CGPoint(x: (geometry.size.width - PropertyTour.Map.width * scale) / 2,
                                 y: (geometry.size.height - PropertyTour.Map.height * scale) / 2)
            let positions = map.nodes.map { CGPoint(x: $0.x * scale + offset.x, y: $0.y * scale + offset.y) }
            Canvas { context, _ in
                for outline in map.outlines {
                    let points = outline.map { CGPoint(x: $0.x * scale + offset.x, y: $0.y * scale + offset.y) }
                    context.stroke(Path { $0.addLines(points) }, with: .color(.secondary), lineWidth: 1.5)
                }
                context.stroke(Path { $0.addLines(positions) }, with: .color(.accentColor.opacity(0.55)),
                               style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                for (index, point) in positions.enumerated() where index != selection {
                    context.fill(Path(ellipseIn: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6)),
                                 with: .color(.accentColor))
                }
                guard positions.indices.contains(selection) else { return }
                let center = positions[selection]
                let node = map.nodes[selection]
                context.fill(Path(ellipseIn: CGRect(x: center.x - 6, y: center.y - 6, width: 12, height: 12)),
                             with: .color(.primary))
                if let dx = node.dx, let dy = node.dy {
                    let tip = CGPoint(x: center.x + dx * 17, y: center.y + dy * 17)
                    let left = CGPoint(x: tip.x - dx * 7 - dy * 4, y: tip.y - dy * 7 + dx * 4)
                    let right = CGPoint(x: tip.x - dx * 7 + dy * 4, y: tip.y - dy * 7 - dx * 4)
                    context.stroke(Path { $0.addLines([center, tip, left]); $0.move(to: tip); $0.addLine(to: right) },
                                   with: .color(.primary), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
            }
            .accessibilityHidden(true)
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture().onEnded { tap in
                let closest = positions.enumerated().min { lhs, rhs in
                    distance(lhs.element, tap.location) < distance(rhs.element, tap.location)
                }
                if let closest, distance(closest.element, tap.location) <= 24 { selection = closest.offset }
            })
        }
        .background(.quaternary, in: .rect(cornerRadius: 12))
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
}

struct PropertyTourDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.html]
    let data: Data
    let registration: RegistrationLocation.Snapshot?

    init(data: Data, registration: RegistrationLocation.Snapshot) { self.data = data; self.registration = registration }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
        self.registration = nil
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try registration?.requireCurrent()
        return FileWrapper(regularFileWithContents: data)
    }
}

func propertyTourWork<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
    let work = Task.detached(priority: .userInitiated, operation: operation)
    let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    try Task.checkCancellation()
    return result
}

struct PropertyTourLayout: Codable, Equatable, Sendable {
    private var version = 1
    var stopOrder: [Int]
    var visibleStops: Set<Int>
    var openingStop: Int?

    enum Failure: LocalizedError {
        case invalid, stale

        var errorDescription: String? {
            switch self {
            case .invalid: "The saved tour settings could not be read or use an unsupported format."
            case .stale: "The tour changed while this editor was open. Go back and reopen the tour to load the saved settings."
            }
        }
    }

    static func automatic(_ viewpoints: [PropertyTour.Viewpoint]) -> Self {
        let ids = viewpoints.map(\.id)
        return Self(stopOrder: ids, visibleStops: Set(ids), openingStop: ids.first)
    }

    func reconciled(with viewpoints: [PropertyTour.Viewpoint]) -> Self {
        let catalog = viewpoints.map(\.id)
        let available = Set(catalog)
        let saved = Set(stopOrder)
        let order = stopOrder.filter(available.contains) + catalog.filter { !saved.contains($0) }
        let visible = visibleStops.intersection(available)
        let opening = openingStop.flatMap { visible.contains($0) ? $0 : nil } ?? order.first(where: visible.contains)
        return Self(stopOrder: order, visibleStops: visible, openingStop: opening)
    }

    mutating func setVisible(_ visible: Bool, id: Int) {
        if visible {
            visibleStops.insert(id)
            if openingStop == nil { openingStop = id }
        } else {
            visibleStops.remove(id)
            if openingStop == id { openingStop = stopOrder.first(where: visibleStops.contains) }
        }
    }

    private var isValid: Bool {
        let order = Set(stopOrder)
        return version == 1 && order.count <= PropertyTour.maxViewpoints
            && order.count == stopOrder.count && order.allSatisfy { $0 >= 0 }
            && !visibleStops.isEmpty && visibleStops.isSubset(of: order)
            && openingStop.map(visibleStops.contains) == true
    }

    static func sidecarURL(in directory: URL) -> URL {
        directory.appending(path: "RenterTour.json")
    }

    static func load(in directory: URL) throws -> Self? {
        let file = sidecarURL(in: directory)
        let data: Data
        do {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, (1...16_384).contains(size) else { throw Failure.invalid }
            data = try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        } catch {
            throw Failure.invalid
        }
        guard data.count <= 16_384, let layout = try? JSONDecoder().decode(Self.self, from: data),
              layout.isValid else { throw Failure.invalid }
        return layout
    }

    @MainActor func save(in directory: URL, expected: Self?) throws {
        guard isValid else { throw Failure.invalid }
        guard try Self.load(in: directory) == expected else { throw Failure.stale }
        guard self != expected else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(self).write(to: Self.sidecarURL(in: directory), options: .atomic)
    }
}

struct PropertyTour: Sendable {
    static let maxViewpoints = 30

    private enum Limits {
        static let metadata = 6000
        static let imageProbes = 120
        static let jpeg = 400 * 1024
    }

    enum Failure: LocalizedError {
        case photos

        var errorDescription: String? { "No readable tour photos are available." }
    }

    struct Viewpoint: Sendable {
        let id: Int
        let imageURL: URL
        let x: Double
        let z: Double
        let dx: Double?
        let dz: Double?
        let progress: Double

        init?(frame: RGBDKeyframe, raw: URL, progress: Double) {
            let pose = frame.cameraToWorld
            let name = frame.imageFile
            guard pose.count == 16, pose.allSatisfy(\.isFinite), abs(pose[15] - 1) < 0.01,
                  abs(pose[12]) <= 10_000, abs(pose[14]) <= 10_000,
                  !name.isEmpty, !name.contains("/"), !name.contains("\\"),
                  ["jpg", "jpeg"].contains((name as NSString).pathExtension.lowercased()) else { return nil }
            id = frame.id
            imageURL = raw.appendingPathComponent(name)
            x = Double(pose[12])
            z = Double(pose[14])
            // ARKit looks along the negative Z axis of the camera transform.
            let forwardX = -Double(pose[8]), forwardZ = -Double(pose[10])
            let length = hypot(forwardX, forwardZ)
            dx = length > 0.01 ? forwardX / length : nil
            dz = length > 0.01 ? forwardZ / length : nil
            self.progress = progress
        }

        func distanceSquared(to other: Self) -> Double {
            let x = x - other.x, z = z - other.z
            let dx = (dx ?? 0) - (other.dx ?? 0), dz = (dz ?? 0) - (other.dz ?? 0)
            let time = progress - other.progress
            // A half-meter heading weight retains turns. Timeline weight breaks ties on revisits.
            return x * x + z * z + 0.25 * (dx * dx + dz * dz) + 0.25 * time * time
        }
    }

    struct Map: Encodable, Sendable {
        struct Node: Encodable, Sendable {
            let x: Double
            let y: Double
            let dx: Double?
            let dy: Double?
        }

        static let width = 300.0
        static let height = 180.0
        let nodes: [Node]
        let outlines: [[CGPoint]]

        init(viewpoints: [Viewpoint], plan: FloorPlan?) {
            let positions = viewpoints.map { CGPoint(x: $0.x, y: $0.z) }
            var structure = Array((plan?.features ?? []).lazy.filter { $0.kind != .object }
                .prefix(256).map { Array($0.outline.prefix(128)) })
            let floors = (plan?.floorPolygons ?? []).prefix(16).compactMap { floor -> [CGPoint]? in
                var points = Array(floor.outline.prefix(128))
                guard let first = points.first else { return nil }
                points.append(first)
                return points
            }
            structure.append(contentsOf: floors)
            structure = structure.filter { line in
                line.count >= 2 && line.allSatisfy { abs($0.x) <= 10_000 && abs($0.y) <= 10_000 }
            }
            let points = positions + structure.flatMap { $0 }
            let minX = points.map(\.x).min() ?? 0, maxX = points.map(\.x).max() ?? 0
            let minY = points.map(\.y).min() ?? 0, maxY = points.map(\.y).max() ?? 0
            let scale = min((Self.width - 44) / max(0.5, maxX - minX), (Self.height - 44) / max(0.5, maxY - minY))
            func project(_ point: CGPoint) -> CGPoint {
                CGPoint(x: (point.x - (minX + maxX) / 2) * scale + Self.width / 2,
                        y: (point.y - (minY + maxY) / 2) * scale + Self.height / 2)
            }
            nodes = zip(viewpoints, positions).map { viewpoint, position in
                let point = project(position)
                return Node(x: point.x, y: point.y, dx: viewpoint.dx, dy: viewpoint.dz)
            }
            outlines = structure.map { $0.map(project) }
        }
    }

    let viewpoints: [Viewpoint]
    let map: Map
    let openingIndex: Int
    private let plan: FloorPlan?

    init(raw: URL, plan: FloorPlan?, retaining retainedIDs: [Int] = []) throws {
        let retained = Set(retainedIDs)
        let candidates = try Self.candidates(in: raw, retaining: retained)
        let viewpoints = try Self.select(candidates, limit: Self.maxViewpoints, retaining: retained)
        self.init(viewpoints: viewpoints, plan: plan, openingID: nil)
    }

    private init(viewpoints: [Viewpoint], plan: FloorPlan?, openingID: Int?) {
        self.viewpoints = viewpoints
        self.plan = plan
        self.map = Map(viewpoints: viewpoints, plan: plan)
        self.openingIndex = viewpoints.firstIndex { $0.id == openingID } ?? 0
    }

    func applying(_ layout: PropertyTourLayout?) -> Self {
        guard let layout else { return self }
        let resolved = layout.reconciled(with: viewpoints)
        let byID = Dictionary(uniqueKeysWithValues: viewpoints.map { ($0.id, $0) })
        let visible = resolved.stopOrder.filter(resolved.visibleStops.contains).compactMap { byID[$0] }
        return Self(viewpoints: visible, plan: plan, openingID: resolved.openingStop)
    }

    static func load(scan: SavedScan, layout: PropertyTourLayout?, displayedPlan: FloorPlan? = nil, includeManualEdits: Bool = true) throws -> Self {
        let plan: FloorPlan?
        let edits = includeManualEdits ? scan.floorPlan.map { PlanEditStore.load(original: $0, directory: scan.directory) } : nil
        if let edits, edits.hasEdits { plan = edits.effectivePlan }
        else if let alignment = try SavedAlignmentPlan.read(for: scan) { plan = alignment.plan }
        else { plan = displayedPlan ?? scan.floorPlan }
        return try Self(raw: scan.rawURL, plan: plan, retaining: layout?.stopOrder ?? [])
    }

    static func propertyLabel(in directory: URL) -> String? {
        let labels = PropertyLabels.read(from: directory)
        let parts = [labels.propertyName, labels.unit].compactMap { $0 }
        guard !parts.isEmpty else { return nil }
        let label = parts.joined(separator: " · ")
        return label.count > 80 ? String(label.prefix(79)) + "…" : label
    }

    static func hasViewpoints(raw: URL) throws -> Bool {
        try !select(candidates(in: raw), limit: 1).isEmpty
    }

    private static func candidates(in raw: URL, retaining retained: Set<Int> = []) throws -> [Viewpoint] {
        let poses = try SavedRegistrationPoses.load(raw: raw)
        let files = try FileManager.default.contentsOfDirectory(at: raw, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        let numbered = files.compactMap { url -> (Int, URL)? in
            guard url.pathExtension == "json", let id = Int(url.deletingPathExtension().lastPathComponent), id >= 0,
                  poses.mayAdmit(id: id) else { return nil }
            return (id, url)
        }.sorted { ($0.0, $0.1.lastPathComponent) < ($1.0, $1.1.lastPathComponent) }
        let sampleCount = min(numbered.count, Limits.metadata)
        let denominator = max(1, numbered.count - 1)
        let sampled = Set((0..<sampleCount).map { $0 * (numbered.count - 1) / max(1, sampleCount - 1) })
        let decoder = JSONDecoder()
        var candidates: [Viewpoint] = []
        for (index, entry) in numbered.enumerated() where sampled.contains(index) || retained.contains(entry.0) {
            try Task.checkCancellation()
            let (id, url) = entry
            guard Self.isRegularFile(url, maxBytes: 16 * 1024),
                  let data = try? Data(contentsOf: url), data.count <= 16 * 1024,
                  let original = try? decoder.decode(RGBDKeyframe.self, from: data), original.id == id,
                  let frame = poses.admittedRecord(original),
                  let viewpoint = Viewpoint(frame: frame, raw: raw, progress: Double(index) / Double(denominator)),
                  Self.isRegularFile(viewpoint.imageURL, maxBytes: 24 * 1024 * 1024) else { continue }
            candidates.append(viewpoint)
        }
        return candidates
    }

    private static func select(_ candidates: [Viewpoint], limit: Int, retaining retained: Set<Int> = []) throws -> [Viewpoint] {
        var selected: [Int] = []
        var attempted = Set<Int>()
        var usedImages = Set<URL>()
        var usedIDs = Set<Int>()
        var distances = [Double](repeating: .infinity, count: candidates.count)
        let count = candidates.count
        func tryCandidate(_ index: Int) throws {
            try Task.checkCancellation()
            guard selected.count < limit, attempted.count < Limits.imageProbes,
                  attempted.insert(index).inserted else { return }
            let candidate = candidates[index]
            guard !usedIDs.contains(candidate.id), usedImages.insert(candidate.imageURL).inserted,
                  autoreleasepool(invoking: { Photo(url: candidate.imageURL, maxPixels: 96) != nil }) else { return }
            usedIDs.insert(candidate.id)
            selected.append(index)
            for i in candidates.indices {
                distances[i] = min(distances[i], candidates[i].distanceSquared(to: candidate))
            }
        }
        // Keep saved stops in the catalog even when automatic sampling would choose a different route.
        for index in candidates.indices where retained.contains(candidates[index].id) {
            try tryCandidate(index)
        }
        // Reserve attempts for both ends even when a run of committed images is corrupt.
        if selected.count < limit {
            for index in 0..<min(count, Limits.imageProbes / 4) {
                let previousCount = selected.count
                try tryCandidate(index)
                if selected.count > previousCount || selected.contains(index) { break }
            }
        }
        if selected.count < limit {
            for index in candidates.indices.reversed().prefix(Limits.imageProbes / 4) {
                let previousCount = selected.count
                try tryCandidate(index)
                if selected.count > previousCount || selected.contains(index) { break }
            }
        }
        while selected.count < limit, attempted.count < Limits.imageProbes {
            let best = candidates.indices.lazy.filter { !attempted.contains($0) }.max { distances[$0] < distances[$1] }
            guard let best else { break }
            try tryCandidate(best)
        }
        return selected.sorted().map { candidates[$0] }
    }

    private static func isRegularFile(_ url: URL, maxBytes: Int) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize else { return false }
        return size > 0 && size <= maxBytes
    }

    struct Photo: Sendable {
        let pixels: CGImage
        let turnClockwise: Bool

        init?(url: URL, maxPixels: Int) {
            guard PropertyTour.isRegularFile(url, maxBytes: 24 * 1024 * 1024),
                  let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...8192).contains(width),
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...8192).contains(height) else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceShouldCacheImmediately: true,
                                            kCGImageSourceThumbnailMaxPixelSize: maxPixels]
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
            pixels = thumbnail
            turnClockwise = width > height && (properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1
        }

        func jpeg() -> Data? {
            let raster: CGImage
            if turnClockwise {
                guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                      let context = CGContext(data: nil, width: pixels.height, height: pixels.width,
                                              bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
                context.translateBy(x: 0, y: CGFloat(pixels.width))
                context.rotate(by: -.pi / 2)
                context.draw(pixels, in: CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
                guard let rotated = context.makeImage() else { return nil }
                raster = rotated
            } else {
                raster = pixels
            }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, raster, [kCGImageDestinationLossyCompressionQuality: 0.76] as CFDictionary)
            guard CGImageDestinationFinalize(destination), data.length <= Limits.jpeg else { return nil }
            return data as Data
        }
    }

    private struct WebTour: Encodable {
        let title: String?
        let map: Map
        let openingIndex: Int
    }

    func html(displayTitle: String? = nil) throws -> Data {
        var exported: [Int] = []
        var html = Data(Self.htmlStart.utf8)
        for (index, viewpoint) in viewpoints.enumerated() {
            try Task.checkCancellation()
            let jpeg = autoreleasepool { () -> Data? in
                for size in [1440, 1080, 800] {
                    if let photo = Photo(url: viewpoint.imageURL, maxPixels: size), let jpeg = photo.jpeg() { return jpeg }
                }
                return nil
            }
            guard let jpeg else { continue }
            exported.append(index)
            // Base64 can appear directly in the JSON string. A fresh raster JPEG carries no source EXIF or GPS.
            if exported.count > 1 { html.append(contentsOf: ",".utf8) }
            html.append(contentsOf: "\"data:image/jpeg;base64,".utf8)
            html.append(jpeg.base64EncodedData())
            html.append(contentsOf: "\"".utf8)
        }
        guard !exported.isEmpty else { throw Failure.photos }
        let exportMap = Map(nodes: exported.map { map.nodes[$0] }, outlines: map.outlines)
        let title = displayTitle.map { String($0.prefix(200)).trimmingCharacters(in: .whitespacesAndNewlines) }
        let exportedOpening = exported.firstIndex(of: openingIndex) ?? 0
        let payload = try JSONEncoder().encode(WebTour(title: title, map: exportMap, openingIndex: exportedOpening))
        let escaped = String(decoding: payload, as: UTF8.self)
            .replacingOccurrences(of: "&", with: "\\u0026")
            .replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: ">", with: "\\u003e")
        html.append(contentsOf: "]</script>\n<script id=\"tour-data\" type=\"application/json\">".utf8)
        html.append(contentsOf: escaped.utf8)
        html.append(contentsOf: Self.htmlEnd.utf8)
        return html
    }

    private static let htmlStart = #"""
    <!doctype html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; script-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
    <title>Photo walkthrough</title>
    <style>
    :root { color-scheme: dark; font: 16px system-ui, sans-serif; background: #11151b; color: #f0f4fa; }
    body { margin: 0; }
    main { max-width: 58rem; margin: auto; padding: 1rem; }
    h1 { font-size: 1.3rem; margin: 0 0 .75rem; overflow-wrap: anywhere; }
    #photo { display: block; width: 100%; height: clamp(15rem, 65vh, 44rem); object-fit: contain; background: #050608; border-radius: .75rem; }
    nav { display: flex; justify-content: space-between; align-items: center; gap: .5rem; padding: .7rem 0; }
    button { min-height: 44px; color: inherit; background: #262f3b; border: 1px solid #566578; border-radius: .5rem; padding: .4rem .7rem; font: inherit; cursor: pointer; }
    button:disabled { opacity: .45; cursor: default; }
    :focus-visible { outline: 2px solid #fff; outline-offset: 2px; }
    #position { text-align: center; font-variant-numeric: tabular-nums; }
    #map { display: block; width: min(100%, 23rem); max-height: 12rem; margin: auto; background: #1b222c; border-radius: .75rem; }
    #map .wall, #map .route, #heading { fill: none; stroke-linecap: round; stroke-linejoin: round; }
    #map .wall { stroke: #7c8b9c; stroke-width: 1.5; }
    #map .route { stroke: #6dbbff; stroke-width: 2; opacity: .6; }
    #map .dot { fill: #6dbbff; }
    #map .selected { fill: #fff; stroke: #1b222c; stroke-width: 1.5; }
    #heading { stroke: #fff; stroke-width: 2; pointer-events: none; }
    </style>
    </head>
    <body>
    <main>
    <h1 id="title">Photo walkthrough</h1>
    <img id="photo" alt="" draggable="false">
    <nav aria-label="Viewpoints">
    <button type="button" id="previous">Previous</button>
    <output id="position" aria-live="polite"></output>
    <button type="button" id="next">Next</button>
    </nav>
    <svg id="map" viewBox="0 0 300 180" aria-label="Viewpoint map" role="group"></svg>
    <noscript>Enable JavaScript to move through the viewpoints.</noscript>
    </main>
    <script id="photos" type="application/json">[
    """#

    private static let htmlEnd = #"""
    </script>
    <script>
    'use strict';
    const photos = JSON.parse(document.getElementById('photos').textContent);
    const {title, map, openingIndex} = JSON.parse(document.getElementById('tour-data').textContent);
    const photo = document.getElementById('photo');
    const position = document.getElementById('position');
    const previous = document.getElementById('previous');
    const next = document.getElementById('next');
    const svg = document.getElementById('map');
    const heading = element('path', {id: 'heading'});
    let active = 0;
    if (title) document.getElementById('title').textContent = title;

    function element(tag, attributes) {
      const node = document.createElementNS('http://www.w3.org/2000/svg', tag);
      for (const [key, value] of Object.entries(attributes)) node.setAttribute(key, value);
      return node;
    }
    function line(points, style) {
      svg.append(element('polyline', {class: style, points: points.map(pair => pair.join(',')).join(' ')}));
    }
    for (const outline of map.outlines) line(outline, 'wall');
    line(map.nodes.map(({x, y}) => [x, y]), 'route');
    const markers = map.nodes.map(({x, y}) => {
      const dot = element('circle', {class: 'dot', cx: x, cy: y, r: 3, 'aria-hidden': 'true'});
      svg.append(dot);
      return dot;
    });
    svg.append(heading);
    svg.addEventListener('click', event => {
      const matrix = svg.getScreenCTM();
      if (!matrix) return;
      const point = new DOMPoint(event.clientX, event.clientY).matrixTransform(matrix.inverse());
      let bestDistance = 15, bestIndex = -1;
      map.nodes.forEach(({x, y}, index) => {
        const distance = Math.hypot(x - point.x, y - point.y);
        if (distance < bestDistance) { bestDistance = distance; bestIndex = index; }
      });
      if (bestIndex >= 0) show(bestIndex);
    });

    function show(index) {
      active = Math.max(0, Math.min(photos.length - 1, index));
      photo.src = photos[active];
      photo.alt = `Photo from viewpoint ${active + 1}`;
      position.value = `Viewpoint ${active + 1} of ${photos.length}`;
      previous.disabled = active === 0;
      next.disabled = active === photos.length - 1;
      markers.forEach((marker, i) => {
        marker.classList.toggle('selected', active === i);
        marker.setAttribute('r', active === i ? 6 : 3);
      });
      svg.append(markers[active], heading);
      const {x, y, dx, dy} = map.nodes[active];
      if (dx == null || dy == null) { heading.removeAttribute('d'); return; }
      const tx = x + 17 * dx, ty = y + 17 * dy;
      const bx = tx - 7 * dx, by = ty - 7 * dy;
      heading.setAttribute('d', `M ${x} ${y} L ${tx} ${ty} L ${bx - 4 * dy} ${by + 4 * dx} M ${tx} ${ty} L ${bx + 4 * dy} ${by - 4 * dx}`);
    }
    previous.addEventListener('click', () => show(active - 1));
    next.addEventListener('click', () => show(active + 1));
    document.addEventListener('keydown', event => {
      if (event.key === 'ArrowLeft') show(active - 1);
      if (event.key === 'ArrowRight') show(active + 1);
    });
    let touchStart;
    photo.addEventListener('touchstart', event => {
      touchStart = event.touches.length === 1 ? event.touches[0] : null;
    }, {passive: true});
    photo.addEventListener('touchcancel', () => { touchStart = null; });
    photo.addEventListener('touchend', event => {
      if (!touchStart) return;
      const x = event.changedTouches[0].clientX - touchStart.clientX;
      const y = event.changedTouches[0].clientY - touchStart.clientY;
      touchStart = null;
      if (Math.abs(x) > Math.max(40, Math.abs(y))) show(active + (x < 0 ? 1 : -1));
    }, {passive: true});
    show(openingIndex);
    </script>
    </body>
    </html>
    """#
}

enum PropertyTourExport {
    /// Builds the current renter tour for Files without attaching scan metadata or raw media.
    static func makeHTML(for scan: SavedScan, includePropertyLabel: Bool = false) async throws -> PropertyTourDocument {
        try await propertyTourWork {
            let registration = try RegistrationLocation.Snapshot(in: scan.directory)
            let layout = try PropertyTourLayout.load(in: scan.directory)
            let tour = try PropertyTour.load(scan: scan, layout: layout).applying(layout)
            let title = includePropertyLabel ? PropertyTour.propertyLabel(in: scan.directory) : nil
            let data = try tour.html(displayTitle: title)
            try registration.requireCurrent()
            return PropertyTourDocument(data: data, registration: registration)
        }
    }
}

extension PropertyTour.Map {
    fileprivate init(nodes: [Node], outlines: [[CGPoint]]) {
        self.nodes = nodes
        self.outlines = outlines
    }
}
