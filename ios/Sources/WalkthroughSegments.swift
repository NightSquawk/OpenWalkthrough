import Foundation

/// Each linked scan has its own ARKit coordinate system. `number` is capture order only.
struct WalkthroughSegment: Codable, Equatable {
    let walkthroughID: UUID
    let number: Int

    private static func file(in directory: URL) -> URL {
        directory.appending(path: "WalkthroughSegment.json")
    }

    static func read(in directory: URL) -> Self? {
        guard let data = try? Data(contentsOf: file(in: directory)) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    fileprivate func write(in directory: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.file(in: directory), options: .atomic)
    }

    #if os(iOS)
    static func siblings(of scan: SavedScan, in scans: [SavedScan]) -> [SavedScan] {
        guard let segment = read(in: scan.directory) else { return [scan] }
        return scans.compactMap { other -> (Int, SavedScan)? in
            guard let link = read(in: other.directory), link.walkthroughID == segment.walkthroughID else { return nil }
            return (link.number, other)
        }.sorted { $0.0 < $1.0 }.map(\.1)
    }
    #endif
}

struct PausedWalkthrough: Codable, Equatable, Identifiable {
    let id: UUID
    let propertyName: String
    let streetAddress: String
    let unit: String
    let locationOverride: Bool?
    fileprivate var revision = UUID()
    fileprivate(set) var segmentIDs: [UUID] = []
    fileprivate var finishingSegment: UUID?

    func retainingSavedSegments(_ savedIDs: Set<UUID>) -> Self {
        var visit = self
        visit.segmentIDs.removeAll { !savedIDs.contains($0) }
        visit.finishingSegment = nil
        return visit
    }
}

/// The open visit is journaled before a segment accepts frames. Closing removes only the
/// journal. The per-package links survive closing, interrupted exports and app restarts.
struct WalkthroughJournal {
    let directory: URL
    private var file: URL { directory.appending(path: "OpenWalkthrough.json") }

    private func read() throws -> PausedWalkthrough? {
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        return try JSONDecoder().decode(PausedWalkthrough.self, from: data)
    }

    private func write(_ visit: PausedWalkthrough) throws {
        try JSONEncoder().encode(visit).write(to: file, options: .atomic)
    }

    private func package(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    /// The saved library includes raw-only recordings recovered by SavedScan.load().
    /// A requested finish counts as complete only after its ordinary Scan.json commit.
    func restore(savedIDs: Set<UUID>) throws -> PausedWalkthrough? {
        let visit: PausedWalkthrough
        do {
            guard let open = try read() else { return nil }
            visit = open
        } catch is DecodingError {
            // Preserve the damaged marker and all segment packages. A fresh visit can start
            // without guessing which of the historical visits was open.
            let backup = directory.appending(path: "DamagedWalkthrough-\(UUID().uuidString).json")
            try FileManager.default.moveItem(at: file, to: backup)
            throw JournalError.unreadableVisit
        }
        if let final = visit.finishingSegment, savedIDs.contains(final),
           FileManager.default.fileExists(atPath: package(final).appending(path: "Scan.json").path) {
            try end(visit)
            return nil
        }
        return visit.retainingSavedSegments(savedIDs)
    }

    func begin(segment id: UUID, resuming: PausedWalkthrough?, propertyName: String,
               streetAddress: String, unit: String, locationOverride: Bool?) throws -> PausedWalkthrough {
        let open = try read()
        guard open?.id == resuming?.id, open?.revision == resuming?.revision else { throw JournalError.visitChanged }
        var visit = resuming ?? PausedWalkthrough(id: UUID(), propertyName: propertyName,
                                                   streetAddress: streetAddress, unit: unit, locationOverride: locationOverride)
        let last = visit.segmentIDs.last.flatMap { WalkthroughSegment.read(in: package($0)) }
        let link = WalkthroughSegment(walkthroughID: visit.id, number: (last?.number ?? visit.segmentIDs.count) + 1)
        try link.write(in: package(id))
        visit.segmentIDs.append(id)
        visit.revision = UUID()
        try write(visit)
        return visit
    }

    func requestFinish(_ visit: PausedWalkthrough, segment: UUID) throws {
        guard var current = try read(), current.id == visit.id, current.revision == visit.revision,
              current.segmentIDs.last == segment else { throw JournalError.visitChanged }
        current.finishingSegment = segment
        try write(current)
    }

    func end(_ visit: PausedWalkthrough) throws {
        guard let current = try read() else { return }
        guard current.id == visit.id, current.revision == visit.revision else {
            throw JournalError.visitChanged
        }
        try FileManager.default.removeItem(at: file)
    }

    private enum JournalError: LocalizedError {
        case visitChanged, unreadableVisit
        var errorDescription: String? {
            switch self {
            case .visitChanged: "The open walkthrough has changed. Reopen the app to load it."
            case .unreadableVisit: "The open visit record was damaged. Saved segments are available in Properties. You can start a new walkthrough."
            }
        }
    }
}
