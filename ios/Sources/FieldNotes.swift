import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct InspectionsTab: View {
    let scans: [SavedScan]
    @State private var labels: [UUID: PropertyLabels] = [:]

    var body: some View {
        Group {
            if scans.isEmpty {
                ContentUnavailableView("No saved scans", systemImage: "checklist",
                                       description: Text("Scan a room to start an inspection."))
            } else {
                List {
                    ForEach(library.properties) { property in
                        Section {
                            ForEach(property.units) { unit in
                                DisclosureGroup(unit.title) {
                                    ForEach(unit.scans) { row in
                                        if let scan = scans.first(where: { $0.id == row.id }) {
                                            NavigationLink(row.dateTitle) { InspectionVisitsView(scan: scan, scans: scans) }
                                        }
                                    }
                                }
                            }
                        } header: {
                            if let address = property.address, address != property.title {
                                Text("\(property.title) · \(address)")
                            } else { Text(property.title) }
                        }
                    }
                }
            }
        }
        .navigationTitle("Inspections")
        .task(id: scans.map(\.id)) { reload() }
        .onReceive(NotificationCenter.default.publisher(for: PropertyLabels.didSave)) { _ in reload() }
    }

    private var library: PropertyLibrary {
        PropertyLibrary(scans: scans.map {
            PropertyLibrary.Scan(id: $0.id, date: $0.date, labels: labels[$0.id] ?? PropertyLabels())
        })
    }

    private func reload() {
        for scan in scans { labels[scan.id] = PropertyLabels.read(from: scan.directory) }
    }
}

struct InspectionVisitsView: View {
    let scan: SavedScan
    let scans: [SavedScan]
    @State private var visits: [InspectionVisit] = []
    @State private var readable = false
    @State private var error: String?
    @State private var path: InspectionVisit?

    var body: some View {
        List {
            Section {
                Menu("Start inspection", systemImage: "plus") {
                    ForEach(InspectionKind.allCases) { kind in
                        Button(kind.rawValue) { create(kind) }
                    }
                }
                .disabled(!readable)
            }
            Section("Inspections for this scan") {
                if visits.isEmpty && readable { Text("No inspections yet").foregroundStyle(.secondary) }
                ForEach(visits) { visit in
                    NavigationLink { InspectionDetailView(scan: scan, scans: scans, visit: visit) } label: {
                        VStack(alignment: .leading) {
                            Text(visit.kind.rawValue)
                            Text(inspectionDisplayDate(visit.date)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Scan inspections")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $path) { visit in
            InspectionDetailView(scan: scan, scans: scans, visit: visit)
        }
        .task(id: scan.id) { reload() }
        .inspectionAlert($error)
    }

    private func create(_ kind: InspectionKind) {
        let visit = InspectionVisit(scan: InspectionScan(scan), kind: kind)
        do {
            try InspectionStore().addVisit(visit)
            reload()
            path = visit
        } catch { self.error = error.localizedDescription }
    }

    private func reload() {
        do {
            visits = try InspectionStore().load(scan.id).visits.sorted { $0.date > $1.date }
            readable = true
        } catch {
            readable = false
            self.error = error.localizedDescription
        }
    }
}

struct UnitNotesView: View {
    let scan: SavedScan

    var body: some View {
        List { InspectionNotesSection(scan: scan, scans: [], visit: nil) }
            .navigationTitle("Photos & Notes")
            .navigationBarTitleDisplayMode(.inline)
    }
}

private struct InspectionDetailView: View {
    let scan: SavedScan
    let scans: [SavedScan]
    let visit: InspectionVisit

    var body: some View {
        List {
            Section {
                Text([visit.kind.rawValue, visit.scan.assignment.title].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.headline)
            }
            InspectionNotesSection(scan: scan, scans: scans, visit: visit)
            Section {
                LabeledContent("Inspection", value: inspectionDisplayDate(visit.date))
                LabeledContent("Scan", value: inspectionDisplayDate(visit.scan.date))
                InspectionReportButton(scan: scan, scans: [], visit: visit)
            }
        }
        .navigationTitle("Inspection")
    }
}

private struct InspectionNotesSection: View {
    let scan: SavedScan
    let scans: [SavedScan]
    let visit: InspectionVisit?

    @State private var notes: [InspectionNote] = []
    @State private var readable = false
    @State private var adding = false
    @State private var error: String?

    var body: some View {
        Section("Field notes") {
            ForEach(notes) { note in InspectionNoteRow(note: note) }
            Button(visit == nil ? "Add pinned note" : "Add note or compare photos", systemImage: "pin") { adding = true }
                .disabled(!readable)
        }
        .sheet(isPresented: $adding, onDismiss: reload) {
            NavigationStack { InspectionNoteEditor(scan: scan, scans: scans, visit: visit) }
        }
        .task(id: scan.id) { reload() }
        .onReceive(NotificationCenter.default.publisher(for: InspectionStore.didSave)) { event in
            if event.object as? UUID == scan.id { reload() }
        }
        .inspectionAlert($error)
        Section("Photo review") {
            NavigationLink {
                SavedAreaLabelsView(scan: scan)
            } label: {
                Label("Rooms and floors", systemImage: "tag")
            }
            NavigationLink {
                VisitLensPhotosView(scan: scan, visitID: visit?.id)
            } label: {
                Label("Reference photos", systemImage: "camera")
            }
            NavigationLink {
                AIInspectionReviewView(scan: scan, visitID: visit?.id)
            } label: {
                Label("Review photos with AI", systemImage: "sparkles")
            }
            .disabled(!readable)
            NavigationLink {
                ConditionReviewView(scan: scan, visitID: visit?.id)
            } label: {
                Label("Review floor and wall photos", systemImage: "viewfinder")
            }
            .disabled(!readable)
        }
    }

    private func reload() {
        do {
            notes = try InspectionStore().load(scan.id).notes
                .filter { visit == nil || $0.visitID == visit?.id }
                .sorted { $0.date > $1.date }
            readable = true
        } catch {
            readable = false
            self.error = error.localizedDescription
        }
    }
}

private struct InspectionNoteRow: View {
    let note: InspectionNote

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(note.pin.title, systemImage: "pin").font(.headline)
            Text(inspectionDisplayDate(note.date)).font(.caption).foregroundStyle(.secondary)
            InspectionPhotoPair(photo: note.photo, baseline: note.baseline)
            if !note.text.isEmpty { Text(note.text) }
        }
        .padding(.vertical, 4)
    }
}

private struct InspectionPhotoPair: View {
    let photo: InspectionPhoto?
    let baseline: InspectionBaseline?
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var expanded: Version?

    private enum Version: String, Identifiable {
        case previous = "Previous", current = "Current"
        var id: Self { self }
    }

    var body: some View {
        if let photo {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
            layout {
                if let baseline {
                    evidence(baseline.photo, version: .previous, detail: baseline.pin?.title)
                }
                evidence(photo, version: .current)
            }
            .sheet(item: $expanded) { version in
                NavigationStack {
                    if let selected = version == .current ? photo : baseline?.photo {
                        InspectionEvidencePhoto(photo: selected, heading: version.rawValue, detail: selected.source, expanded: true)
                            .padding()
                            .navigationTitle("\(version.rawValue) photo").navigationBarTitleDisplayMode(.inline)
                            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { expanded = nil } } }
                    }
                }
            }
        }
    }

    private func evidence(_ photo: InspectionPhoto, version: Version, detail: String? = nil) -> some View {
        Button { expanded = version } label: {
            InspectionEvidencePhoto(photo: photo, heading: version.rawValue, detail: detail)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Open the full photo")
    }
}

private struct InspectionEvidencePhoto: View {
    let photo: InspectionPhoto
    let heading: String
    let detail: String?
    var expanded = false

    var body: some View {
        VStack(alignment: .center, spacing: 4) {
            if expanded {
                picture
            } else {
                // Keep both images at the same display size and retain all four edges of each original.
                Color(uiColor: .secondarySystemFill)
                    .aspectRatio(1.15, contentMode: .fit)
                    .overlay { picture }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            Text(heading).font(.subheadline.weight(.semibold))
            Text(inspectionDisplayDate(photo.capturedAt)).font(.caption).foregroundStyle(.secondary)
            if let detail { Text(detail).font(.caption) }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var picture: some View {
        if let image = UIImage(data: photo.jpeg) {
            Image(uiImage: image).resizable().scaledToFit().accessibilityLabel("\(heading) evidence photo")
        } else {
            Label("Photo unavailable", systemImage: "photo.badge.exclamationmark")
        }
    }
}

private struct InspectionNoteEditor: View {
    private enum PickerTarget: String, Identifiable {
        case current, previous, camera
        var id: Self { self }
    }

    @Environment(\.dismiss) private var dismiss
    let scan: SavedScan
    let scans: [SavedScan]
    let visit: InspectionVisit?

    @State private var pin = InspectionPin.room
    @State private var text = ""
    @State private var photo: InspectionPhoto?
    @State private var baseline: InspectionBaseline?
    @State private var confirmed = false
    @State private var selecting: PickerTarget?
    @State private var error: String?
    @State private var rooms: [InspectionPin] = []

    var body: some View {
        Form {
            Section {
                if let visit {
                    Text([visit.kind.rawValue, visit.scan.assignment.title].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Text(pin.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                InspectionPhotoPair(photo: photo, baseline: baseline)
                Menu(photo == nil ? "Add current photo" : "Replace current photo", systemImage: "camera") {
                    Button("Choose scan photo") { selecting = .current }
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button("Take photo") { selecting = .camera }
                    }
                }
                if photo != nil {
                    Button("Remove current photo", role: .destructive) { photo = nil; baseline = nil; confirmed = false }
                    if !earlierScans.isEmpty {
                        Button(baseline == nil ? "Choose previous photo" : "Change previous photo") { selecting = .previous }
                    }
                }
                if let baseline {
                    Text("Previous scan: \(inspectionDisplayDate(baseline.scan.date))").font(.caption)
                    Toggle("I verified both photos show the same area", isOn: $confirmed)
                        .accessibilityHint("Required to save a previous and current comparison")
                    Button("Remove previous photo", role: .destructive) { self.baseline = nil; confirmed = false }
                } else if visit != nil && photo != nil && earlierScans.isEmpty {
                    Text("A comparison needs an earlier scan with the same property and unit labels.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Field note") {
                Picker(selection: $pin) {
                    ForEach(rooms + InspectionPin.choices(in: scan.floorPlan)) { choice in
                        Text(choice.title).tag(choice)
                    }
                } label: {
                    Label("Pin to", systemImage: "mappin.and.ellipse")
                }
                TextField("Condition, damage, or follow-up", text: $text, axis: .vertical)
                    .lineLimit(3...8)
            }
        }
        .navigationTitle(visit == nil ? "Pinned note" : "Inspection")
        .task(id: scan.id) {
            do {
                let areas = try WalkthroughAreaTimeline.load(in: scan.directory).areas
                rooms = areas.filter { !$0.room.isEmpty }.map { area in
                    // The timeline normalizes control characters out of each label.
                    let key = [area.structure, area.level, area.room].joined(separator: "\u{1F}")
                    return InspectionPin(id: "area-\(key)", title: area.displayName)
                }
            } catch { self.error = error.localizedDescription }
        }
        .onChange(of: pin) { confirmed = false }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
        .safeAreaInset(edge: .bottom) {
            Button(action: save) { Text("Save note").font(.headline).frame(maxWidth: .infinity, minHeight: 36) }
                .buttonStyle(.borderedProminent)
                .disabled((text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && photo == nil)
                          || text.trimmingCharacters(in: .whitespacesAndNewlines).count > 2_000
                          || (baseline != nil && !confirmed))
                .padding(.horizontal).padding(.vertical, 6)
                .background(.bar)
        }
        .sheet(item: $selecting) { target in
            if target == .camera {
                InspectionCamera { image in
                    selecting = nil
                    if let image {
                        do { setPhoto(try InspectionPhoto.camera(image)) }
                        catch { self.error = error.localizedDescription }
                    }
                }.ignoresSafeArea()
            } else {
                NavigationStack {
                    if target == .current {
                        InspectionFramePicker(scan: scan, cancel: closePicker) { selected in
                            setPhoto(selected)
                            closePicker()
                        }
                    } else if let photo {
                        List(earlierScans, id: \.scan.id) { candidate in
                            NavigationLink(inspectionDisplayDate(candidate.identity.date)) {
                                InspectionPreviousPicker(scan: candidate.scan, identity: candidate.identity,
                                                         before: photo.capturedAt, cancel: closePicker) { selected in
                                    baseline = selected
                                    confirmed = false
                                    closePicker()
                                }
                            }
                        }
                        .navigationTitle("Earlier scans")
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: closePicker) } }
                    }
                }
            }
        }
        .inspectionAlert($error)
    }

    private var earlierScans: [(scan: SavedScan, identity: InspectionScan)] {
        guard let visit else { return [] }
        let source = InspectionScan(scan)
        return scans.sorted { $0.date > $1.date }.compactMap { candidate in
            let identity = InspectionScan(candidate)
            return source.canUseBaseline(identity) && visit.scan.canUseBaseline(identity) ? (candidate, identity) : nil
        }
    }

    private func setPhoto(_ photo: InspectionPhoto) {
        self.photo = photo
        if let baseline, baseline.photo.capturedAt >= photo.capturedAt { self.baseline = nil }
        confirmed = false
    }

    private func closePicker() { selecting = nil }

    private func save() {
        let note = InspectionNote(visitID: visit?.id, pin: pin, text: text, photo: photo, baseline: baseline)
        do {
            if let baseline {
                guard confirmed, earlierScans.contains(where: { $0.identity == baseline.scan }) else {
                    throw InspectionFailure.invalidBaseline
                }
            }
            try InspectionStore().addNote(note, scan: InspectionScan(scan))
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

private struct InspectionPreviousPicker: View {
    let scan: SavedScan
    let identity: InspectionScan
    let before: Date
    let cancel: () -> Void
    let select: (InspectionBaseline) -> Void
    @State private var notes: [InspectionNote] = []
    @State private var error: String?

    var body: some View {
        List {
            if !notes.isEmpty {
                Section("Pinned evidence") {
                    ForEach(notes) { note in
                        if let photo = note.photo {
                            Button {
                                select(InspectionBaseline(scan: identity, pin: note.pin, photo: photo))
                            } label: {
                                InspectionEvidencePhoto(photo: photo, heading: note.pin.title,
                                                        detail: note.text.isEmpty ? nil : note.text)
                                    .foregroundStyle(.primary)
                            }
                        }
                    }
                }
            }
            Section {
                NavigationLink("Choose a scan photo") {
                    InspectionFramePicker(scan: scan, cancel: cancel) { photo in
                        select(InspectionBaseline(scan: identity, pin: nil, photo: photo))
                    }
                }
            }
        }
        .navigationTitle("Previous evidence")
        .task(id: scan.id) {
            do {
                let archive = try InspectionStore().load(scan.id)
                let matchingVisits = Set(archive.visits.filter { identity.assignment.matches($0.scan.assignment) }.map(\.id))
                notes = archive.notes.filter { note in
                    guard let photo = note.photo, photo.capturedAt < before else { return false }
                    return note.visitID.map(matchingVisits.contains) == true
                }
            } catch { self.error = error.localizedDescription }
        }
        .inspectionAlert($error)
    }
}

private struct InspectionFramePicker: View {
    let scan: SavedScan
    let cancel: () -> Void
    let select: (InspectionPhoto) -> Void
    @State private var frames: [InspectionFrame]?
    @State private var error: String?

    var body: some View {
        Group {
            if let frames {
                if frames.isEmpty {
                    ContentUnavailableView("No scan photos", systemImage: "photo.on.rectangle")
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120))], spacing: 12) {
                            ForEach(frames) { frame in
                                Button { choose(frame) } label: { InspectionFrameThumbnail(frame: frame) }
                                    .buttonStyle(.plain)
                            }
                        }
                        .padding()
                    }
                }
            } else { ProgressView() }
        }
        .navigationTitle("Scan photos")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) } }
        .task(id: scan.id) {
            let raw = scan.rawURL
            let found = await Task.detached(priority: .userInitiated) { InspectionFrame.load(from: raw) }.value
            if !Task.isCancelled { frames = found }
        }
        .inspectionAlert($error)
    }

    private func choose(_ frame: InspectionFrame) {
        do { select(try InspectionPhoto.recorded(frame, capturedAt: scan.date)) }
        catch { self.error = error.localizedDescription }
    }
}

private struct InspectionFrameThumbnail: View {
    let frame: InspectionFrame
    @State private var thumbnail: UIImage?

    var body: some View {
        VStack {
            Group {
                if let thumbnail { Image(uiImage: thumbnail).resizable().scaledToFit() }
                else { Image(systemName: "photo").foregroundStyle(.secondary) }
            }
            .frame(height: 90)
            Text(frame.title).font(.caption).foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .task(id: frame.id) {
            let image = await Task.detached(priority: .utility) { frame.image(maxPixels: 256) }.value
            if !Task.isCancelled { thumbnail = image }
        }
    }
}

private struct InspectionCamera: UIViewControllerRepresentable {
    let finish: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let controller = UIImagePickerController()
        controller.sourceType = .camera
        controller.cameraCaptureMode = .photo
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let finish: (UIImage?) -> Void
        init(finish: @escaping (UIImage?) -> Void) { self.finish = finish }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            finish(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { finish(nil) }
    }
}

private extension View {
    func inspectionAlert(_ error: Binding<String?>) -> some View {
        alert("Inspection", isPresented: Binding(get: { error.wrappedValue != nil }, set: {
            if !$0 { error.wrappedValue = nil }
        })) {
            Button("OK", role: .cancel) { error.wrappedValue = nil }
        } message: {
            Text(error.wrappedValue ?? "")
        }
    }
}

private func inspectionDisplayDate(_ date: Date) -> String {
    date.formatted(date: .abbreviated, time: .shortened)
}

struct InspectionFilesSection: View {
    let scan: SavedScan
    let scans: [SavedScan]

    var body: some View {
        Section("Inspection report") {
            InspectionReportButton(scan: scan, scans: scans, visit: nil)
        }
    }
}

private struct InspectionReportButton: View {
    let scan: SavedScan
    let scans: [SavedScan]
    let visit: InspectionVisit?

    @State private var available: InspectionVisit?
    @State private var loaded = false
    @State private var readError: String?
    @State private var document: InspectionPDFDocument?
    @State private var exporting = false
    @State private var error: String?

    var body: some View {
        Group {
            if let available {
                Button(visit == nil ? "Export latest inspection PDF" : "Export inspection PDF", systemImage: "square.and.arrow.up") {
                    export()
                }
                if visit == nil {
                    Text("\(available.kind.rawValue) · \(inspectionDisplayDate(available.date))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if let readError {
                Text(readError).font(.caption).foregroundStyle(.secondary)
            } else if loaded {
                Text("No inspection report yet").foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .task(id: scan.id) { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: InspectionStore.didSave)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: PropertyLabels.didSave)) { _ in refresh() }
        .fileExporter(isPresented: $exporting, document: document,
                      contentType: .pdf, defaultFilename: filename) { result in
            document = nil
            if case let .failure(error) = result { self.error = error.localizedDescription }
        }
        .inspectionAlert($error)
    }

    private var filename: String {
        guard let available else { return "Inspection" }
        return "\(available.kind.rawValue) inspection \(available.id.uuidString.prefix(8))"
    }

    private func report() throws -> InspectionStore.Report? {
        let store = InspectionStore()
        if let visit {
            let archive = try store.load(scan.id)
            guard let current = archive.visits.first(where: { $0.id == visit.id }) else { return nil }
            return InspectionStore.Report(visit: current, notes: archive.notes.filter { $0.visitID == current.id })
        }
        return try store.latestReport(for: InspectionScan(scan), among: scans.map(InspectionScan.init))
    }

    private func refresh() {
        defer { loaded = true }
        do {
            available = try report()?.visit
            readError = nil
        } catch {
            available = nil
            readError = error.localizedDescription
        }
    }

    private func export() {
        do {
            guard let report = try report() else { refresh(); return }
            document = InspectionPDFDocument(data: InspectionPDF.data(for: report))
            exporting = true
        } catch { self.error = error.localizedDescription }
    }
}

private struct InspectionPDFDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.pdf]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
