import Foundation

struct VisitBuilding: Identifiable {
    struct Part: Identifiable {
        let scan: SavedScan
        let number: Int
        let rooms: String
        var id: UUID { scan.id }
    }

    let id: String
    let title: String
    var parts: [Part]

    static func load(_ scan: SavedScan, in scans: [SavedScan]) -> [VisitBuilding] {
        let siblings = WalkthroughSegment.siblings(of: scan, in: scans)
        var sections = [VisitBuilding]()
        for (offset, part) in siblings.enumerated() {
            let areas = (try? WalkthroughAreaTimeline.load(in: part.directory).areas) ?? []
            let segment = WalkthroughSegment.read(in: part.directory)
            let number = segment?.number ?? offset + 1
            guard segment != nil || !areas.isEmpty || siblings.count > 1 else { continue }
            let names = VisitBuilding.distinct(areas.map(\.structure))
            let title = names.isEmpty ? "Part \(number)" : names.joined(separator: " / ")
            // Unlabeled segments have their own identities even when a building is literally named “Part 1”.
            let id = names.isEmpty ? "part/\(part.id)" : "building/" + names.map { $0.lowercased() }.joined(separator: "\n")
            let rooms = VisitBuilding.distinct(areas.map { [$0.level, $0.room].filter { !$0.isEmpty }.joined(separator: " · ") })
            let item = VisitBuilding.Part(scan: part, number: number, rooms: rooms.joined(separator: " / "))
            if let index = sections.firstIndex(where: { $0.id == id }) { sections[index].parts.append(item) }
            else { sections.append(VisitBuilding(id: id, title: title, parts: [item])) }
        }
        return sections
    }

    private static func distinct(_ labels: [String]) -> [String] {
        var seen = Set<String>()
        return labels.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }
}
