import Foundation

@main
struct WalkthroughAreaRegression {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let before = try WalkthroughAreaTimeline.load(in: directory)
        precondition(before.area(at: 35).displayName.isEmpty)
        let upstairs = WalkthroughArea(structure: "House", level: "Upstairs", room: "Bathroom 2")
        let downstairs = WalkthroughArea(structure: "House", level: "Downstairs", room: "Bathroom 1")
        try WalkthroughArea(structure: "House", level: "Downstairs", room: "Bathroom  \n1").save(in: directory)
        try upstairs.save(in: directory, startingAt: 12)
        try downstairs.save(in: directory, startingAt: 20)
        var saved = try WalkthroughAreaTimeline.load(in: directory)
        precondition(saved.area(at: 11) == downstairs && saved.area(at: 12) == upstairs)
        precondition(saved.area(at: 19) == upstairs && saved.area(at: 20) == downstairs)
        precondition(saved.areas == [downstairs, upstairs])
        let detached = WalkthroughArea(structure: "Detached garage")
        do {
            try before.setting(detached, at: 0).save(in: directory, replacing: before)
            preconditionFailure("An older editor cannot overwrite current room changes")
        } catch WalkthroughAreaTimeline.Problem.stale {}
        let cleared = try saved.setting(WalkthroughArea(), at: 14)
        try cleared.save(in: directory, replacing: saved)
        precondition(cleared.area(at: 15).displayName.isEmpty && cleared.area(at: 20) == downstairs)
        try cleared.removingMarker(at: 14).save(in: directory, replacing: cleared)
        saved = try WalkthroughAreaTimeline.load(in: directory)
        precondition(saved.area(at: 14) == upstairs)
        let file = directory.appending(path: "WalkthroughAreas.json")
        let invalid = Data(#"{"version":99,"markers":[]}"#.utf8)
        try invalid.write(to: file)
        do { try detached.save(in: directory); preconditionFailure("Unknown revision overwritten") }
        catch WalkthroughAreaTimeline.Problem.unreadable {}
        let remaining = try Data(contentsOf: file)
        precondition(remaining == invalid)
        print("Per-frame room labels, historical corrections, ambiguous legacy data and stale edits passed")
    }
}
