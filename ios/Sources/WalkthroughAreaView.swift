import SwiftUI

private struct AreaFields: View {
    @Binding var area: WalkthroughArea
    let fixedStructure: Bool

    var body: some View {
        if fixedStructure && !area.structure.isEmpty {
            LabeledContent("Building", value: area.structure)
        } else {
            LabeledContent("Building") {
                TextField("Building", text: $area.structure, prompt: Text("Main house"))
            }
        }
        LabeledContent("Floor") {
            TextField("Floor", text: $area.level, prompt: Text("Downstairs"))
        }
        LabeledContent("Room") {
            TextField("Room", text: $area.room, prompt: Text("Bathroom 1"))
        }
    }
}

/// Edits stay in this sheet until the operator starts the walkthrough.
struct WalkthroughStartView: View {
    @ObservedObject var survey: PropertySurvey
    @ObservedObject var preferences: ScanPreferences
    let start: (WalkthroughArea) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var area: WalkthroughArea
    @State private var propertyName: String
    @State private var address: String
    @State private var unit: String
    @State private var includeLocation: Bool
    @State private var issue: String?

    init(area: WalkthroughArea, survey: PropertySurvey, preferences: ScanPreferences,
         start: @escaping (WalkthroughArea) -> Void) {
        self.survey = survey
        self.preferences = preferences
        self.start = start
        _area = State(initialValue: area)
        _propertyName = State(initialValue: survey.propertyName)
        _address = State(initialValue: survey.streetAddress)
        _unit = State(initialValue: survey.unit)
        _includeLocation = State(initialValue: survey.locationOverride ?? preferences.locationDefault ?? false)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Start in") {
                    AreaFields(area: $area, fixedStructure: false).multilineTextAlignment(.trailing)
                }
                Section("Property and unit") {
                    TextField("Property name", text: $propertyName)
                    TextField("Street address", text: $address).textContentType(.fullStreetAddress)
                    TextField("Unit", text: $unit)
                }
                Section {
                    Toggle("Include site location", isOn: $includeLocation)
                } footer: {
                    Text(preferences.locationDefault == nil && survey.locationOverride == nil
                         ? "Your first choice sets the default in Settings. Starting the scan requests camera access and, if enabled, location access."
                         : "This choice applies to this walkthrough. Site location is saved in the scan files when available.")
                }
                if let issue { Text(issue).foregroundStyle(.red) }
            }
            .navigationTitle("Start walkthrough")
            .safeAreaInset(edge: .bottom) {
                Button {
                    do {
                        let normalized = area.normalized
                        _ = try WalkthroughAreaTimeline().setting(normalized, at: 0)
                        survey.propertyName = propertyName
                        survey.streetAddress = address
                        survey.unit = unit
                        if preferences.locationDefault == nil && survey.locationOverride == nil {
                            preferences.locationDefault = includeLocation
                        }
                        survey.locationOverride = includeLocation
                        start(normalized)
                    } catch { issue = error.localizedDescription }
                } label: { Label("Start scan", systemImage: "viewfinder").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large).padding(.horizontal).padding(.vertical, 8)
                .background(.bar)
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

struct PausedVisitView: View {
    let visit: PausedWalkthrough
    let resume: (WalkthroughArea) -> Void
    let end: () -> Void
    @State private var area: WalkthroughArea
    @State private var lastPart = "Saved part"
    @State private var alignmentPause: String?
    @State private var confirmEnd = false
    @State private var issue: String?
    @Environment(\.dismiss) private var dismiss

    init(visit: PausedWalkthrough, area: WalkthroughArea, resume: @escaping (WalkthroughArea) -> Void, end: @escaping () -> Void) {
        self.visit = visit
        self.resume = resume
        self.end = end
        _area = State(initialValue: area)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let last = visit.segmentIDs.last {
                    Section("Saved") {
                        if let alignmentPause {
                            Label(alignmentPause, systemImage: "viewfinder")
                        }
                        HStack(spacing: 12) {
                            VisitScanThumbnail(scanID: last, width: 80, height: 58)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(lastPart).font(.headline)
                                Text("Part \(visit.segmentIDs.count)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section {
                    AreaFields(area: $area, fixedStructure: false).multilineTextAlignment(.trailing)
                    Button("Use detached garage", systemImage: "door.garage.closed") {
                        area = WalkthroughArea(structure: "Detached garage")
                    }
                } header: { Text("Next part") } footer: {
                    Text("Capture is paused. Walk to the next space and resume when you arrive.")
                }
                if let issue { Text(issue).foregroundStyle(.red) }
            }
            .navigationTitle("Walkthrough paused")
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 4) {
                    Button {
                        do {
                            let normalized = area.normalized
                            _ = try WalkthroughAreaTimeline().setting(normalized, at: 0)
                            resume(normalized)
                        } catch { issue = error.localizedDescription }
                    } label: {
                        let building = area.normalized.structure
                        Label(building.isEmpty ? "Resume walkthrough" : "Resume in \(building)", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }.controlSize(.large).buttonStyle(.borderedProminent)
                    Button("End visit") { confirmEnd = true }.frame(minHeight: 44)
                }.padding(.horizontal).padding(.top, 8).background(.bar)
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .confirmationDialog("End this visit?", isPresented: $confirmEnd, titleVisibility: .visible) {
                Button("End visit", action: end)
                Button("Keep paused", role: .cancel) {}
            } message: { Text("Your saved parts will stay together in this visit.") }
            .task(id: visit.id) {
                guard let id = visit.segmentIDs.last else { return }
                let directory = SavedScan.directory.appending(path: id.uuidString)
                if let boundary = try? LiveRegistrationBoundary.read(in: directory) {
                    alignmentPause = boundary.pendingVerification == true
                        ? "Alignment verification was interrupted. Resume from a familiar doorway or corner to start a separately mapped part."
                        : "Camera tracking jumped. Resume from a familiar doorway or corner to start a separately mapped part of this visit."
                } else { alignmentPause = nil }
                if let saved = try? WalkthroughAreaTimeline.load(in: directory).markers.last?.area, !saved.displayName.isEmpty {
                    lastPart = saved.displayName
                }
            }
        }
    }
}

struct CaptureAreaForm: View {
    let title: String
    let actionTitle: String
    let explanation: String
    let fixedStructure: Bool
    let commit: (WalkthroughArea) throws -> Void
    @State private var area: WalkthroughArea
    @State private var issue: String?
    @Environment(\.dismiss) private var dismiss

    init(area: WalkthroughArea, title: String, actionTitle: String, explanation: String,
         fixedStructure: Bool = false, commit: @escaping (WalkthroughArea) throws -> Void) {
        _area = State(initialValue: area)
        self.title = title
        self.actionTitle = actionTitle
        self.explanation = explanation
        self.fixedStructure = fixedStructure
        self.commit = commit
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    AreaFields(area: $area, fixedStructure: fixedStructure)
                } header: { Text("Location in the property") } footer: { Text(explanation) }
                if let issue { Text(issue).foregroundStyle(.secondary) }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(actionTitle) {
                        do {
                            let value = area.normalized
                            _ = try WalkthroughAreaTimeline().setting(value, at: 0)
                            try commit(value)
                            dismiss()
                        } catch { issue = error.localizedDescription }
                    }
                }
            }
        }
    }
}

struct SavedAreaLabelsView: View {
    let scan: SavedScan
    @State private var timeline: WalkthroughAreaTimeline?
    @State private var files: [URL] = []
    @State private var selected = 0
    @State private var draft = WalkthroughArea()
    @State private var issue: String?
    @State private var decoder = RecordedPhotoDecoder()

    private var frame: Int {
        guard files.indices.contains(selected) else { return 0 }
        return Int(files[selected].deletingPathExtension().lastPathComponent) ?? 0
    }

    var body: some View {
        Form {
            if let timeline {
                if files.indices.contains(selected) {
                    Section {
                        RecordedPhotoViewport(file: files[selected], firstTimestamp: nil, decoder: decoder)
                            .frame(height: 240)
                        if files.count > 1 {
                            Slider(value: Binding(get: { Double(selected) }, set: { selected = Int($0.rounded()) }),
                                   in: 0...Double(files.count - 1), step: 1) { Text("Photo") }
                            Stepper("Photo \(selected + 1) of \(files.count)", value: $selected, in: 0...(files.count - 1))
                        }
                    }
                }
                Section {
                    AreaFields(area: $draft, fixedStructure: false)
                    Button(files.isEmpty ? "Save area" : "Apply from this photo") {
                        do { try update(timeline.setting(draft, at: frame), previous: timeline) }
                        catch { issue = error.localizedDescription }
                    }.disabled(draft.normalized == timeline.area(at: frame))
                } footer: {
                    Text("Labels apply through the next room change. Use names that distinguish rooms, such as Bathroom 1 and Bathroom 2.")
                }
                if !timeline.markers.isEmpty {
                    Section("Room changes") {
                        ForEach(timeline.markers) { marker in
                            Button {
                                selected = files.firstIndex {
                                    (Int($0.deletingPathExtension().lastPathComponent) ?? -1) >= marker.firstFrame
                                } ?? selected
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(marker.area.displayName.isEmpty ? "Unlabeled area" : marker.area.displayName)
                                    if let index = files.firstIndex(where: {
                                        Int($0.deletingPathExtension().lastPathComponent) == marker.firstFrame
                                    }) {
                                        Text("From photo \(index + 1)").font(.caption).foregroundStyle(.secondary)
                                    } else if files.isEmpty {
                                        Text("Part label").font(.caption).foregroundStyle(.secondary)
                                    } else {
                                        Text("From recorded frame \(marker.firstFrame)").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }.onDelete { offsets in
                            let result = offsets.reduce(timeline) { $0.removingMarker(at: timeline.markers[$1].firstFrame) }
                            do { try update(result, previous: timeline) } catch { issue = error.localizedDescription }
                        }
                    }
                }
            } else if issue == nil { ProgressView("Loading room labels…") }
            if let issue { Text(issue).foregroundStyle(.secondary) }
        }
        .navigationTitle("Rooms and floors")
        .onChange(of: selected) { _, _ in draft = timeline?.area(at: frame) ?? WalkthroughArea() }
        .task(id: scan.id) {
            do {
                let directory = scan.directory, raw = scan.rawURL
                let (labels, frames) = try await Task.detached(priority: .userInitiated) {
                    let labels = try WalkthroughAreaTimeline.load(in: directory)
                    let frames = FileManager.default.fileExists(atPath: raw.path) ? try RecordedPhotoCatalog(raw: raw).files : []
                    return (labels, frames)
                }.value
                try Task.checkCancellation()
                files = frames
                timeline = labels
                draft = labels.area(at: frame)
            } catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
    }

    private func update(_ result: WalkthroughAreaTimeline, previous: WalkthroughAreaTimeline) throws {
        try result.save(in: scan.directory, replacing: previous)
        timeline = result
        draft = result.area(at: frame)
        issue = nil
    }
}
