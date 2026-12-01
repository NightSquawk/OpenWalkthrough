import SwiftUI

struct VisitWorkspace: View {
    let scan: SavedScan
    let scans: [SavedScan]
    @ObservedObject var processing: PhotoProcessing
    @State private var labels = PropertyLabels()
    @State private var buildings: [VisitBuilding] = []

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    VisitScanThumbnail(scanID: buildings.first?.parts.first?.scan.id ?? scan.id, width: 82, height: 74)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(labels.propertyName ?? labels.streetAddress ?? "Unit visit").font(.title.bold())
                        if let unit = labels.unit { Text(visitUnitTitle(unit)).foregroundStyle(.secondary) }
                        if let address = labels.streetAddress, address != labels.propertyName, labels.propertyName != nil {
                            Text(address).font(.subheadline).foregroundStyle(.secondary)
                        }
                        Text(visitDate.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .listRowSeparator(.hidden)
                .accessibilityElement(children: .combine)
            }
            if !buildings.isEmpty {
                Section("Walkthrough parts") {
                    ForEach(buildings) { building in
                        NavigationLink {
                            if building.parts.count == 1, let part = building.parts.first {
                                partWorkspace(part, building: building.title)
                            } else {
                                List(building.parts) { part in
                                    NavigationLink { partWorkspace(part, building: building.title) } label: {
                                        partRow(scanID: part.scan.id, title: "Part \(part.number)", subtitle: part.rooms)
                                    }
                                }
                                .listStyle(.plain)
                                .navigationTitle(building.title)
                            }
                        } label: {
                            partRow(scanID: building.parts.first?.scan.id, title: building.title,
                                    subtitle: building.parts.count > 1 ? "\(building.parts.count) parts" : building.parts.first?.rooms ?? "")
                        }
                    }
                }
            }
            VisitToolLinks(scan: scan, scans: scans, processing: processing, sectionTitle: currentBuilding)
        }
        .listStyle(.plain)
        .navigationTitle("Visit")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                NavigationLink { SavedPropertyView(scanDirectory: scan.directory) } label: {
                    Image(systemName: "building.2").accessibilityLabel("Property details")
                }
            }
        }
        .onAppear(perform: load)
        .onChange(of: scans.map(\.id)) { _, _ in load() }
        .onReceive(NotificationCenter.default.publisher(for: WalkthroughAreaTimeline.didSave)) { _ in load() }
        .onReceive(NotificationCenter.default.publisher(for: PropertyLabels.didSave)) { _ in load() }
    }

    private var visitDate: Date { buildings.flatMap(\.parts).map(\.scan.date).min() ?? scan.date }

    private var currentBuilding: String? {
        guard buildings.flatMap(\.parts).count > 1,
              let building = buildings.first(where: { $0.parts.contains(where: { $0.scan.id == scan.id }) }),
              let part = building.parts.first(where: { $0.scan.id == scan.id }) else { return nil }
        if building.parts.count > 1 { return "\(building.title) · Part \(part.number)" }
        return building.title
    }

    private func partRow(scanID: UUID?, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            VisitScanThumbnail(scanID: scanID, width: 74, height: 52)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                if !subtitle.isEmpty { Text(subtitle).lineLimit(2).font(.caption).foregroundStyle(.secondary) }
            }
        }.accessibilityElement(children: .combine)
    }

    private func partWorkspace(_ part: VisitBuilding.Part, building: String) -> some View {
        List {
            Section {
                partRow(scanID: part.scan.id, title: "Part \(part.number)", subtitle: part.rooms)
            }
            VisitToolLinks(scan: part.scan, scans: scans, processing: processing, sectionTitle: nil)
            NavigationLink("Property details") { SavedPropertyView(scanDirectory: part.scan.directory) }
        }
        .listStyle(.plain)
        .navigationTitle(building)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func load() {
        labels = PropertyLabels.read(from: scan.directory)
        buildings = VisitBuilding.load(scan, in: scans)
    }
}

private struct VisitToolLinks: View {
    let scan: SavedScan
    let scans: [SavedScan]
    @ObservedObject var processing: PhotoProcessing
    let sectionTitle: String?
    @State private var hasTour = false

    var body: some View {
        Section {
            NavigationLink { SavedAreaLabelsView(scan: scan) } label: { Label("Rooms and floors", systemImage: "square.3.layers.3d") }
            if SavedFloorMaps.hasStoredPlan(for: scan) {
                NavigationLink { ScanDetail(scan: scan, processing: processing, preferredPlan: true) } label: {
                    Label("Floor plan", systemImage: "ruler")
                }
            }
            NavigationLink { ScanDetail(scan: scan, processing: processing) } label: {
                Label(FileManager.default.fileExists(atPath: scan.photoModelURL.path) ? "Photo 3D" : "Scan and 3D models", systemImage: "cube")
            }
            NavigationLink { UnitNotesView(scan: scan) } label: { Label("Photos & Notes", systemImage: "photo.on.rectangle.angled") }
            NavigationLink { InspectionVisitsView(scan: scan, scans: scans) } label: { Label("Inspections", systemImage: "checklist") }
            NavigationLink { UnitFilesView(scan: scan, scans: scans, processing: processing) } label: { Label("Files", systemImage: "folder") }
            if hasTour {
                NavigationLink { PropertyTourView(scan: scan) } label: { Label("Walkthrough tour", systemImage: "figure.walk") }
            }
            if processing.activeID == scan.id { ProgressView(value: processing.fraction) { Text(processing.stage) } }
        } header: {
            if let sectionTitle { Text(sectionTitle) }
        }
        .task(id: scan.id) {
            let raw = scan.rawURL
            hasTour = (try? await propertyTourWork { try PropertyTour.hasViewpoints(raw: raw) }) ?? false
        }
    }
}
