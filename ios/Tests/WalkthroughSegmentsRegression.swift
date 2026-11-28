import Foundation

@main
struct WalkthroughSegmentsRegression {
    static let files = FileManager.default

    static func main() throws {
        guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
              SavedScan.directory.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(
                URL(fileURLWithPath: home).resolvingSymlinksInPath().standardizedFileURL.path + "/"
              ) else { throw CocoaError(.fileWriteNoPermission) }
        let journal = WalkthroughJournal(directory: SavedScan.directory)
        func recovered() throws -> PausedWalkthrough? {
            try journal.restore(savedIDs: Set(SavedScan.load().map(\.id)))
        }
        func begin(_ id: UUID, resuming: PausedWalkthrough? = nil, name: String = "Main property") throws -> PausedWalkthrough {
            let raw = try SavedScan.beginRecording(id: id)
            try files.createDirectory(at: raw, withIntermediateDirectories: true)
            return try journal.begin(segment: id, resuming: resuming, propertyName: name, streetAddress: "Test address",
                                     unit: "A", locationOverride: resuming == nil ? false : true)
        }
        func package(_ id: UUID) -> URL { SavedScan.directory.appending(path: id.uuidString) }
        func makeScan(_ id: UUID) throws {
            let scan = SavedScan(id: id, date: .now, triangles: 1, floorPlan: nil, issue: nil, recordedFrames: 0)
            try JSONEncoder().encode(scan).write(to: package(id).appending(path: "Scan.json"))
        }
        func expectFailure(_ work: () throws -> Void) {
            do { try work(); preconditionFailure("Unexpected journal mutation") } catch {}
        }

        let first = UUID(), discarded = UUID(), interrupted = UUID(), detached = UUID()
        let initial = try begin(first)
        try Data("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\nf 3 2 1\n".utf8).write(to: package(first).appending(path: "Room.obj"))
        let afterMesh = try recovered()
        precondition(afterMesh?.segmentIDs == [first] && SavedScan.load().first?.triangles == 2)
        expectFailure { _ = try begin(UUID(), name: "Another property") }
        let second = try begin(discarded, resuming: afterMesh)
        try Data().write(to: package(discarded).appending(path: ".discard"))
        try Data("{}".utf8).write(to: package(discarded).appending(path: "raw/00000000.json"))
        let afterDiscard = try recovered()
        precondition(afterDiscard?.segmentIDs == [first])
        SavedScan.finishInterruptedDiscards()
        precondition(!files.fileExists(atPath: package(discarded).path) && files.fileExists(atPath: package(first).path))
        expectFailure { try journal.end(initial) } // A stale screen must not close a newer segment.
        let interruptedVisit = try begin(interrupted, resuming: afterDiscard)
        precondition(interruptedVisit.id == second.id)
        try Data("{}".utf8).write(to: package(interrupted).appending(path: "raw/00000000.json"))
        try journal.requestFinish(interruptedVisit, segment: interrupted)
        let afterRaw = try recovered()
        precondition(afterRaw?.segmentIDs == [first, interrupted] && afterRaw?.id == initial.id)
        let resumed = try begin(detached, resuming: afterRaw, name: "Stale setup property")
        precondition(resumed.id == initial.id && resumed.propertyName == "Main property")
        precondition(resumed.streetAddress == "Test address" && resumed.unit == "A" && resumed.locationOverride == false)
        try makeScan(detached)
        let scans = SavedScan.load()
        let detachedScan = scans.first { $0.id == detached }!
        precondition(WalkthroughSegment.read(in: package(detached))?.number == 3)
        precondition(WalkthroughSegment.siblings(of: detachedScan, in: scans).map(\.id) == [first, interrupted, detached])
        try journal.requestFinish(resumed, segment: detached)
        let closed = try recovered() // Crash between Scan.json's commit and removing the open journal.
        precondition(closed == nil)
        let next = UUID()
        let newVisit = try begin(next)
        try makeScan(next)
        precondition(newVisit.id != initial.id && WalkthroughSegment.read(in: package(next))?.number == 1)
        try journal.end(newVisit)
        let endWhilePaused = try recovered()
        precondition(endWhilePaused == nil && Set(SavedScan.load().map(\.id)) == [first, interrupted, detached, next])
        let legacy = UUID()
        _ = try SavedScan.beginRecording(id: legacy)
        try makeScan(legacy)
        let library = SavedScan.load()
        precondition(WalkthroughSegment.siblings(of: library.first { $0.id == legacy }!, in: library).map(\.id) == [legacy])

        let legacyScan = library.first { $0.id == legacy }!
        precondition(VisitBuilding.load(legacyScan, in: library).isEmpty, "Legacy scans open their own tools directly")
        try WalkthroughArea(structure: "Main house", level: "Downstairs", room: "Bedroom").save(in: package(first))
        try WalkthroughArea(structure: "MAIN HOUSE", level: "Upstairs", room: "Hall").save(in: package(interrupted))
        try WalkthroughArea(structure: "Detached garage", room: "Workshop").save(in: package(detached))
        let garage = library.first { $0.id == detached }!
        let buildings = VisitBuilding.load(garage, in: library)
        precondition(buildings.map(\.title) == ["Main house", "Detached garage"])
        precondition(buildings[0].parts.map(\.id) == [first, interrupted])
        precondition(buildings[0].parts.map(\.rooms) == ["Downstairs · Bedroom", "Upstairs · Hall"])
        precondition(buildings[1].parts.map(\.id) == [detached] && buildings[1].parts[0].rooms == "Workshop")

        // If the open journal is unreadable, a new visit cannot overwrite it.
        let file = SavedScan.directory.appending(path: "OpenWalkthrough.json")
        try Data("broken".utf8).write(to: file)
        expectFailure { _ = try begin(UUID()) }
        let retained = try Data(contentsOf: file)
        precondition(retained == Data("broken".utf8))
        expectFailure { _ = try recovered() }
        let backup = try files.contentsOfDirectory(at: SavedScan.directory, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("DamagedWalkthrough-") }!
        let preserved = try Data(contentsOf: backup)
        precondition(preserved == retained)
        let replacement = try begin(UUID())
        try journal.end(replacement)
        print("Walkthrough pause, reboot, discard, property scope, finish, sibling order and interrupted raw/mesh saves passed")
    }
}
