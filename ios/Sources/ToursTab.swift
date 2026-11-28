import SwiftUI

struct ToursTab: View {
    let scans: [SavedScan]

    private struct Entry: Identifiable, Sendable {
        let scan: SavedScan
        let propertyName: String?
        let unit: String?
        var id: UUID { scan.id }

        init(scan: SavedScan) {
            self.scan = scan
            let labels = PropertyLabels.read(from: scan.directory)
            propertyName = labels.propertyName ?? labels.streetAddress
            unit = labels.unit
        }
    }

    @State private var entries: [Entry]?

    var body: some View {
        Group {
            if let entries {
                if entries.isEmpty {
                    ContentUnavailableView("No recorded tours", systemImage: "photo.on.rectangle",
                                           description: Text("Record a scan with photos to create a tour."))
                } else {
                    List(entries) { entry in
                        NavigationLink {
                            PropertyTourView(scan: entry.scan)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.propertyName ?? "Unassigned property")
                                if let unit = entry.unit {
                                    Text(unit).font(.subheadline).foregroundStyle(.secondary)
                                }
                                Text(entry.scan.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } else {
                ProgressView("Finding recorded tours…")
            }
        }
        .navigationTitle("Tours")
        .task(id: scans.map(\.id)) {
            let scans = scans
            let updated = try? await propertyTourWork {
                var seen = Set<UUID>()
                var entries: [Entry] = []
                for scan in scans.sorted(by: { $0.date > $1.date }) where seen.insert(scan.id).inserted {
                    try Task.checkCancellation()
                    if (try? PropertyTour.hasViewpoints(raw: scan.rawURL)) == true {
                        entries.append(Entry(scan: scan))
                    }
                }
                return entries
            }
            if let updated { entries = updated }
        }
        .onReceive(NotificationCenter.default.publisher(for: PropertyLabels.didSave)) { notification in
            guard let directory = notification.object as? URL,
                  let index = entries?.firstIndex(where: { $0.scan.directory == directory }),
                  let scan = entries?[index].scan else { return }
            entries?[index] = Entry(scan: scan)
        }
    }
}
