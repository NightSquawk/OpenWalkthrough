import Foundation

struct WalkthroughArea: Codable, Equatable, Hashable, Sendable {
    var structure: String
    var level: String
    var room: String

    init(structure: String = "", level: String = "", room: String = "") {
        self.structure = structure
        self.level = level
        self.room = room
    }

    var normalized: Self {
        func label(_ value: String) -> String {
            value.components(separatedBy: CharacterSet.controlCharacters.union(.whitespacesAndNewlines))
                .filter { !$0.isEmpty }.joined(separator: " ")
        }
        return Self(structure: label(structure), level: label(level), room: label(room))
    }

    var displayName: String {
        let area = normalized
        return [area.structure, area.level, area.room].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    fileprivate var valid: Bool {
        [structure, level, room].allSatisfy { $0.count <= 64 && $0.utf8.count <= 256 }
    }

    static func load(in directory: URL) -> Self {
        (try? WalkthroughAreaTimeline.load(in: directory).area(at: 0)) ?? Self()
    }

    func save(in directory: URL, startingAt frame: Int = 0) throws {
        let saved = try WalkthroughAreaTimeline.load(in: directory)
        try saved.setting(self, at: frame).save(in: directory, replacing: saved)
    }
}

struct WalkthroughAreaTimeline: Equatable, Sendable {
    struct Marker: Codable, Equatable, Identifiable, Sendable {
        let firstFrame: Int
        let area: WalkthroughArea
        var id: Int { firstFrame }
    }

    enum Problem: LocalizedError {
        case unreadable, stale, invalidLabel
        var errorDescription: String? {
            switch self {
            case .unreadable: return "The saved room labels couldn’t be read. The original recording is available."
            case .stale: return "The room labels changed. Reopen this screen to edit the current labels."
            case .invalidLabel: return "Use up to 64 characters for each building, floor or room."
            }
        }
    }

    static let didSave = Notification.Name("WalkthroughAreaTimeline.didSave")
    private struct Document: Codable {
        let version: Int
        let markers: [Marker]
    }
    private(set) var markers: [Marker] = []

    func area(at frame: Int) -> WalkthroughArea {
        markers.last { $0.firstFrame <= frame }?.area ?? WalkthroughArea()
    }

    var areas: [WalkthroughArea] {
        var seen = Set<WalkthroughArea>()
        return markers.map(\.area).filter { !$0.displayName.isEmpty && seen.insert($0).inserted }
    }

    func setting(_ area: WalkthroughArea, at frame: Int) throws -> Self {
        guard frame >= 0 else { throw Problem.unreadable }
        let value = area.normalized
        guard value.valid else { throw Problem.invalidLabel }
        var updated = removingMarker(at: frame)
        updated.markers.append(.init(firstFrame: frame, area: value))
        updated.markers.sort { $0.firstFrame < $1.firstFrame }
        return updated
    }

    func removingMarker(at frame: Int) -> Self {
        var updated = self
        updated.markers.removeAll { $0.firstFrame == frame }
        return updated
    }

    private static func file(in directory: URL) -> URL { directory.appending(path: "WalkthroughAreas.json") }

    static func load(in directory: URL) throws -> Self {
        let file = file(in: directory)
        do {
            let info = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink == false,
                  let size = info.fileSize, (1...8_388_608).contains(size) else { throw Problem.unreadable }
            let doc = try JSONDecoder().decode(Document.self, from: Data(contentsOf: file))
            guard doc.version == 1 else { throw Problem.unreadable }
            var previous = -1
            for marker in doc.markers {
                guard marker.firstFrame > previous, marker.area.valid, marker.area == marker.area.normalized else {
                    throw Problem.unreadable
                }
                previous = marker.firstFrame
            }
            return Self(markers: doc.markers)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return Self()
        } catch { throw Problem.unreadable }
    }

    // Writers run on the UI/capture actor. Readers can take a snapshot offline while a scan is being saved.
    func save(in directory: URL, replacing previous: Self) throws {
        guard try Self.load(in: directory) == previous else { throw Problem.stale }
        guard self != previous else { return }
        let data = try JSONEncoder().encode(Document(version: 1, markers: markers))
        guard data.count <= 8_388_608 else { throw Problem.unreadable }
        try data.write(to: Self.file(in: directory), options: [.atomic])
        NotificationCenter.default.post(name: Self.didSave, object: directory)
    }
}
