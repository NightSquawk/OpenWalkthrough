import Foundation

struct PropertyLibrary {
    struct Scan: Identifiable, Equatable {
        let id: UUID
        let date: Date
        let labels: PropertyLabels
        var areaNames: [String] = []
        var walkthroughID: UUID? = nil
        var partNumber: Int? = nil

        var propertyTitle: String { labels.propertyName ?? labels.streetAddress ?? "Unassigned" }
        var unitTitle: String { labels.unit ?? "No unit" }
        var dateTitle: String { date.formatted(date: .abbreviated, time: .standard) }
    }

    struct Property: Identifiable {
        let id: String?
        let title: String
        let address: String?
        let units: [Unit]
        let scanCount: Int

        var latestScan: Scan? { units.first?.visits.first?.opening }
    }

    struct Unit: Identifiable {
        let id: String?
        let title: String
        let scans: [Scan]

        var visits: [Visit] {
            let groups = Dictionary(grouping: scans) { $0.walkthroughID ?? $0.id }
            var seen = Set<UUID>()
            return scans.compactMap { scan in
                let id = scan.walkthroughID ?? scan.id
                guard seen.insert(id).inserted, let parts = groups[id],
                      let opening = parts.min(by: { first, second in
                          if first.partNumber != second.partNumber { return (first.partNumber ?? .max) < (second.partNumber ?? .max) }
                          if first.date == second.date { return first.id.uuidString < second.id.uuidString }
                          return first.date < second.date
                      }) else { return nil }
                return Visit(id: id, opening: opening, parts: parts)
            }
        }
    }

    struct Visit: Identifiable {
        let id: UUID
        let opening: Scan
        let parts: [Scan]
    }

    let scans: [Scan]

    init(scans: [Scan]) {
        var seen = Set<UUID>()
        self.scans = scans.sorted(by: Self.isNewer).filter { seen.insert($0.id).inserted }
    }

    var properties: [Property] {
        let groups = Dictionary(grouping: scans) { scan -> String? in
            if let address = Self.groupKey(scan.labels.streetAddress) { return "address/" + address }
            return Self.groupKey(scan.labels.propertyName).map { "name/" + $0 }
        }
        return groups.compactMap { propertyID, propertyScans -> (property: Property, latest: Scan)? in
            guard let newest = propertyScans.first else { return nil }
            let unitGroups = Dictionary(grouping: propertyScans) { Self.groupKey($0.labels.unit) }
            let units = unitGroups.compactMap { unitID, unitScans -> Unit? in
                guard let newest = unitScans.first else { return nil }
                return Unit(id: unitID, title: newest.unitTitle, scans: unitScans)
            }.sorted { Self.isNewer($0.scans[0], than: $1.scans[0]) }
            return (Property(id: propertyID, title: newest.propertyTitle, address: newest.labels.streetAddress, units: units, scanCount: propertyScans.count), newest)
        }.sorted { Self.isNewer($0.latest, than: $1.latest) }.map(\.property)
    }

    func matching(_ query: String) -> [Scan] {
        let terms = Self.searchKey(query).split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return scans }
        return scans.filter { scan in
            let fields = ([scan.propertyTitle, scan.unitTitle, scan.labels.streetAddress ?? ""] + scan.areaNames).map(Self.searchKey)
            return terms.allSatisfy { term in fields.contains { $0.contains(term) } }
        }
    }

    private static func isNewer(_ first: Scan, than second: Scan) -> Bool {
        if first.date == second.date { return first.id.uuidString < second.id.uuidString }
        return first.date > second.date
    }

    private static func groupKey(_ label: String?) -> String? {
        label?.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func searchKey(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
    }
}

#if os(iOS)
import SwiftUI

struct PropertyLibraryView: View {
    let scans: [SavedScan]
    let openScan: (UUID) -> Void

    @State private var library: PropertyLibrary?
    @State private var query = ""
    @State private var revision = 0
    private struct LibraryInput: Equatable { let ids: [UUID]; let revision: Int }

    @State private var selectedProperty: PropertyLibrary.Property?
    @State private var selectedVisitID: UUID?

    private let ink = Color(red: 0.055, green: 0.063, blue: 0.075)
    private let card = Color(red: 0.105, green: 0.115, blue: 0.13)

    var body: some View {
        ZStack {
            ink.ignoresSafeArea()
            if scans.isEmpty {
                ContentUnavailableView("No properties yet", systemImage: "building.2",
                                       description: Text("Tap Scan to record your first visit."))
            } else if let library {
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(library.properties) { property in propertyRow(property) }
                        }.padding(.horizontal, 16).padding(.vertical, 8)
                    }
                } else {
                    searchResults(library.matching(query))
                }
            } else { ProgressView() }
        }
        .environment(\.colorScheme, .dark)
        .navigationTitle("Properties")
        .toolbarBackground(ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search properties")
        .sheet(item: $selectedProperty, onDismiss: {
            if let id = selectedVisitID {
                selectedVisitID = nil
                openScan(id)
            }
        }) { property in
            NavigationStack {
                List {
                    ForEach(property.units) { unit in
                        Section(unit.scans.first?.labels.unit.map(visitUnitTitle) ?? unit.title) {
                            ForEach(unit.visits) { visit in
                                Button {
                                    selectedVisitID = visit.opening.id
                                    selectedProperty = nil
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(visit.opening.dateTitle).foregroundStyle(.primary)
                                            if visit.parts.count > 1 {
                                                Text("\(visit.parts.count) walkthrough parts").font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
                .navigationTitle(property.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { selectedProperty = nil } } }
            }
        }
        .task(id: LibraryInput(ids: scans.map(\.id), revision: revision)) {
            let saved = scans
            let updated = try? await propertyTourWork {
                try PropertyLibrary(scans: saved.map { scan in
                    try Task.checkCancellation()
                    let link = WalkthroughSegment.read(in: scan.directory)
                    let names = (try? WalkthroughAreaTimeline.load(in: scan.directory).areas.map(\.displayName)) ?? []
                    return .init(id: scan.id, date: scan.date, labels: PropertyLabels.read(from: scan.directory),
                                 areaNames: names, walkthroughID: link?.walkthroughID, partNumber: link?.number)
                })
            }
            if !Task.isCancelled { library = updated }
        }
        .onReceive(NotificationCenter.default.publisher(for: PropertyLabels.didSave)) { _ in revision += 1 }
        .onReceive(NotificationCenter.default.publisher(for: WalkthroughAreaTimeline.didSave)) { _ in revision += 1 }
    }

    private func propertyRow(_ property: PropertyLibrary.Property) -> some View {
        let opening = property.latestScan
        let subtitle = property.units.count > 1 ? "\(property.units.count) units" : opening?.labels.unit.map(visitUnitTitle)
        let visits = property.units.first?.visits.count ?? 0
        return HStack(spacing: 0) {
            Button {
                if property.units.count == 1, let opening { openScan(opening.id) }
                else { selectedProperty = property }
            } label: {
                rowContent(title: property.title, subtitle: subtitle ?? (visits == 1 ? "1 visit" : "\(visits) visits"),
                           address: property.address, scanID: opening?.id)
            }
            if property.units.count == 1 && visits > 1 {
                Button { selectedProperty = property } label: {
                    Image(systemName: "clock.arrow.circlepath").frame(width: 44, height: 50)
                }
                .accessibilityLabel("Visit history for \(property.title)")
            }
        }
        .buttonStyle(.plain)
        .background(card, in: RoundedRectangle(cornerRadius: 9))
    }

    @ViewBuilder private func searchResults(_ matches: [PropertyLibrary.Scan]) -> some View {
        if matches.isEmpty { ContentUnavailableView.search(text: query) }
        else {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(matches) { scan in
                        Button { openScan(scan.id) } label: {
                            rowContent(title: scan.propertyTitle, subtitle: [scan.labels.unit.map(visitUnitTitle), scan.dateTitle]
                                .compactMap { $0 }.joined(separator: " · "),
                                       address: scan.areaNames.joined(separator: " / "), scanID: scan.id)
                        }
                        .buttonStyle(.plain)
                        .background(card, in: RoundedRectangle(cornerRadius: 9))
                    }
                }.padding(.horizontal, 16).padding(.vertical, 8)
            }
        }
    }

    private func rowContent(title: String, subtitle: String, address: String?, scanID: UUID?) -> some View {
        HStack(spacing: 14) {
            VisitScanThumbnail(scanID: scanID, width: 84, height: 64)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                if let address, !address.isEmpty, address != title {
                    Text(address).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        }
        .padding(8)
        .padding(.trailing, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

func visitUnitTitle(_ unit: String) -> String {
    if unit.first?.isNumber == true || (unit.count == 1 && unit.first?.isLetter == true) { return "Unit \(unit)" }
    return unit
}

struct VisitScanThumbnail: View {
    let scanID: UUID?
    let width: CGFloat
    let height: CGFloat
    @State private var photo: UIImage?
    private static let cache: NSCache<NSUUID, UIImage> = {
        let cache = NSCache<NSUUID, UIImage>()
        cache.countLimit = 80
        return cache
    }()

    var body: some View {
        ZStack {
            Color.teal.opacity(0.13)
            if let photo { Image(uiImage: photo).resizable().scaledToFill() }
            else { Image(systemName: "building.2").font(.title3).foregroundStyle(.secondary) }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
        .task(id: scanID) {
            photo = nil
            guard let scanID else { return }
            if let cached = Self.cache.object(forKey: scanID as NSUUID) { photo = cached; return }
            let raw = SavedScan.directory.appending(path: scanID.uuidString).appending(path: "raw")
            let image = try? await propertyTourWork {
                // New captures start at zero. Older or recovered recordings may have a different first frame.
                let first = raw.appending(path: "00000000.json")
                func thumbnail(_ file: URL) -> UIImage? {
                    guard let frame = try? RecordedPhoto(file: file, maxPixels: 240) else { return nil }
                    return UIImage(cgImage: frame.image, scale: 1, orientation: frame.orientation)
                }
                if let image = thumbnail(first) { return image }
                let catalog = try RecordedPhotoCatalog(raw: raw)
                for file in catalog.files where file != first {
                    try Task.checkCancellation()
                    if let image = thumbnail(file) { return image }
                }
                return nil
            } as UIImage?
            guard !Task.isCancelled, let image else { return }
            Self.cache.setObject(image, forKey: scanID as NSUUID)
            photo = image
        }
    }
}
#endif
