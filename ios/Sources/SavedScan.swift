import CryptoKit
import Foundation
import RoomPlan

struct SavedScan: Codable, Identifiable, Sendable {
    let id: UUID
    let date: Date
    let triangles: Int
    var floorPlan: FloorPlan?
    let issue: String?
    var recordedFrames: Int? = nil

    static var directory: URL { URL.applicationSupportDirectory.appending(path: "Scans", directoryHint: .isDirectory) }
    var directory: URL { Self.directory.appending(path: id.uuidString, directoryHint: .isDirectory) }
    var meshURL: URL { directory.appending(path: "Room.obj") }
    var roomDataURL: URL { directory.appending(path: "CapturedRoom.json") }
    var diagnosticsURL: URL { ScanRunLog.url(id) }
    var rawURL: URL { directory.appending(path: "raw", directoryHint: .isDirectory) }
    var rebuiltPhotoOutput: URL { directory.appending(path: "PhotoModel-Rebuilt", directoryHint: .isDirectory) }
    var coveragePhotoOutput: URL { directory.appending(path: "PhotoModel-Coverage-v2", directoryHint: .isDirectory) }
    var detailPhotoOutput: URL { directory.appending(path: "PhotoModel-Detail-v3", directoryHint: .isDirectory) }
    var multiViewPhotoOutput: URL { directory.appending(path: "PhotoModel-MultiView-v4", directoryHint: .isDirectory) }
    private var registeredPhotoOutput: URL? {
        do { return try RegistrationLocation.modelGeneration(in: directory)?.appending(path: "PhotoModel") }
        catch { return directory.appending(path: ".unavailable-registered-model") }
    }
    var photoOutput: URL {
        if let registeredPhotoOutput { return registeredPhotoOutput }
        if FileManager.default.fileExists(atPath: multiViewPhotoOutput.appending(path: "Room.glb").path) {
            return multiViewPhotoOutput
        }
        if FileManager.default.fileExists(atPath: detailPhotoOutput.appending(path: "Room.glb").path) {
            return detailPhotoOutput
        }
        if FileManager.default.fileExists(atPath: coveragePhotoOutput.appending(path: "Room.glb").path) {
            return coveragePhotoOutput
        }
        if FileManager.default.fileExists(atPath: rebuiltPhotoOutput.appending(path: "Room.glb").path) {
            return rebuiltPhotoOutput
        }
        return directory.appending(path: "PhotoModel", directoryHint: .isDirectory)
    }
    var photoModelURL: URL { photoOutput.appending(path: "Room.glb") }
    var pointCloudURL: URL { photoOutput.appending(path: "Depth.ply") }
    var hasRecording: Bool { (recordedFrames ?? 0) > 0 }

    static func beginRecording(id: UUID) throws -> URL {
        let files = FileManager.default
        var root = directory
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try root.setResourceValues(flags)
        let package = root.appending(path: id.uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: package, withIntermediateDirectories: false)
        return package.appending(path: "raw", directoryHint: .isDirectory)
    }

    @MainActor func preparePDF(showFurniture: Bool, rescanWallIDs: Set<String> = []) throws -> URL? {
        guard let floorPlan else { return nil }
        let floorURL = directory.appending(path: showFurniture ? "Room-layout-furnished-v3.pdf" : "Room-layout-structure-v2.pdf")
        return try renderPDF(floorPlan, at: floorURL, showFurniture: showFurniture, edited: false, rescanWallIDs: rescanWallIDs)
    }

    @MainActor func editedPDF(plan: FloorPlan, revision: String, showFurniture: Bool, rescanWallIDs: Set<String> = []) throws -> URL {
        let folder = URL.cachesDirectory.appending(path: "EditedPlans", directoryHint: .isDirectory)
            .appending(path: id.uuidString, directoryHint: .isDirectory)
            .appending(path: revision, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: showFurniture ? "Edited-floor-plan-furnished-v3.pdf" : "Edited-floor-plan-v3.pdf")
        return try renderPDF(plan, at: file, showFurniture: showFurniture, edited: true, rescanWallIDs: rescanWallIDs,
                             revision: revision)
    }

    @MainActor private func renderPDF(_ plan: FloorPlan, at original: URL, showFurniture: Bool, edited: Bool,
                                      rescanWallIDs: Set<String>, revision: String = "original") throws -> URL {
        var file = original
        if !rescanWallIDs.isEmpty {
            // A marked PDF is a derivative of this revision. Keep the captured PDF and unmarked exports available.
            let key = SHA256.hash(data: Data(("v2:" + rescanWallIDs.sorted().joined(separator: ",")).utf8))
                .map { String(format: "%02x", $0) }.joined()
            let folder = URL.cachesDirectory.appending(path: "WallRescanPlans", directoryHint: .isDirectory)
                .appending(path: id.uuidString).appending(path: revision).appending(path: key)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            file = folder.appending(path: "Rescan-\(original.lastPathComponent)")
        }
        if FileManager.default.fileExists(atPath: file.path) { return file }
        let temporary = file.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try writeFloorPDF(plan, to: temporary, showFurniture: showFurniture, edited: edited, rescanWallIDs: rescanWallIDs)
        try FileManager.default.moveItem(at: temporary, to: file)
        return file
    }

    private static func committedFrameCount(in package: URL) -> Int {
        let raw = package.appending(path: "raw", directoryHint: .isDirectory)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: raw.path)) ?? []
        return names.lazy.filter { name in
            guard name.hasSuffix(".json") else { return false }
            let stem = name.dropLast(5)
            return !stem.isEmpty && stem.utf8.allSatisfy { (48...57).contains($0) } && Int(stem) != nil
        }.count
    }

    /// A termination between confirming discard and draining the recorder can leave its
    /// package on disk. Only reap packages still bearing the explicit discard marker.
    static func finishInterruptedDiscards(in directory: URL = Self.directory) {
        let files = FileManager.default
        let packages = (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for package in packages where UUID(uuidString: package.lastPathComponent) != nil &&
            files.fileExists(atPath: package.appending(path: ".discard").path) &&
            !files.fileExists(atPath: package.appending(path: "Scan.json").path) {
            try? files.removeItem(at: package)
        }
    }

    static func load(from directory: URL = Self.directory) -> [Self] {
        let directories = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return directories.compactMap { url in
            guard let id = UUID(uuidString: url.lastPathComponent) else { return nil }
            if let data = try? Data(contentsOf: url.appending(path: "Scan.json")),
               var scan = try? JSONDecoder().decode(Self.self, from: data) {
                if scan.recordedFrames == nil {
                    scan.recordedFrames = committedFrameCount(in: url)
                }
                scan.floorPlan = scan.floorPlan?.enrichingStorage(from: url.appending(path: "CapturedRoom.json"))
                return scan
            }
            // Per-frame metadata is committed after all of its payloads. Recover a recording
            // that survived termination before the mesh and Scan.json were finalized.
            // Do not recover a deliberately discarded session.
            guard !FileManager.default.fileExists(atPath: url.appending(path: ".discard").path) else { return nil }
            let count = committedFrameCount(in: url)
            // Room.obj is atomically moved into place before Scan.json. Counting its face
            // lines avoids reporting a geometry-only segment as empty after an interruption.
            let mesh = try? Data(contentsOf: url.appending(path: "Room.obj"), options: .mappedIfSafe)
            let triangles = mesh?.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                var faces = 0
                for index in bytes.indices where bytes[index] == 102 && index + 1 < bytes.count &&
                    bytes[index + 1] == 32 && (index == 0 || bytes[index - 1] == 10) {
                    faces += 1
                }
                return faces
            } ?? 0
            let room = (try? Data(contentsOf: url.appending(path: "CapturedRoom.json")))
                .flatMap { try? JSONDecoder().decode(CapturedRoom.self, from: $0) }
            let roomPlan = room.flatMap { $0.walls.isEmpty ? nil : FloorPlan(room: $0) }
            let plan = roomPlan ?? (try? StairCaptureDocument.read(in: url))?.plan
            guard count > 0 || triangles > 0 || plan != nil else { return nil }
            let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return Self(id: id, date: date, triangles: triangles, floorPlan: plan,
                        issue: "Recovered the available recording after an interrupted save.", recordedFrames: count)
        }.sorted { $0.date > $1.date }
    }
}

struct ScanRunLog: Identifiable {
    let url: URL
    let date: Date
    var id: URL { url }
    static var directory: URL { URL.applicationSupportDirectory.appending(path: "ScanDiagnostics", directoryHint: .isDirectory) }
    static func url(_ id: UUID) -> URL { directory.appending(path: "\(id.uuidString).ndjson") }
    static func load() -> [Self] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return files.filter { $0.pathExtension == "ndjson" }.compactMap { url in
            guard let date = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate else { return nil }
            return ScanRunLog(url: url, date: date)
        }.sorted { $0.date > $1.date }
    }
}
