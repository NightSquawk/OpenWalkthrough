import Foundation

/// The complete allowlist of artifacts the sharing client can send.
enum SharedAsset: String, Codable, CaseIterable, Identifiable {
    case plan = "floor-plan.pdf", model = "room.glb", mesh = "room.obj", notes = "notes.txt"
    var id: Self { self }
    var mimeType: String {
        switch self {
        case .plan: "application/pdf"
        case .model: "model/gltf-binary"
        case .mesh: "application/octet-stream"
        case .notes: "text/plain; charset=utf-8"
        }
    }
}

struct SharedUploadDraft: Codable, Equatable, Sendable {
    struct File: Codable, Equatable { let asset: SharedAsset; let size: Int64 }
    struct Selection: Sendable {
        let plan: URL?
        let model: URL?
        let mesh: URL?
        let noteTexts: [String]
    }

    let id: UUID
    let origin: URL
    let title: String
    let files: [File]

    static func cleanedTitle(_ text: String) -> String? {
        let title = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !title.isEmpty && title.utf8.count <= 512 && title.rangeOfCharacter(from: .controlCharacters) == nil ? title : nil
    }

    static func size(of url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0 else { throw ScanSharingError.localFiles }
        return Int64(size)
    }

    static func pending(in directory: URL) throws -> Self? {
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: directory.appending(component: "upload.json")))
    }

    /// A stable ID and immutable file copies let the user retry an interrupted share without duplicating it.
    static func prepare(title: String, origin: URL, selection: Selection, in directory: URL) throws -> Self {
        guard let title = cleanedTitle(title) else { throw ScanSharingError.title }
        let manager = FileManager.default
        var root = directory.deletingLastPathComponent()
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try root.setResourceValues(flags)
        let staging = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: directory, create: true)
        defer { try? manager.removeItem(at: staging) }
        var files: [File] = []
        for (asset, source) in [(SharedAsset.plan, selection.plan), (.model, selection.model), (.mesh, selection.mesh)] {
            guard let source else { continue }
            _ = try size(of: source)
            let target = staging.appending(component: asset.rawValue)
            try manager.copyItem(at: source, to: target)
            files.append(File(asset: asset, size: try size(of: target)))
        }
        if !selection.noteTexts.isEmpty {
            let file = staging.appending(component: SharedAsset.notes.rawValue)
            let data = Data((selection.noteTexts.joined(separator: "\n\n") + "\n").utf8)
            try data.write(to: file)
            files.append(File(asset: .notes, size: Int64(data.count)))
        }
        guard !files.isEmpty else { throw ScanSharingError.noFiles }
        let draft = Self(id: UUID(), origin: origin, title: title, files: files)
        try JSONEncoder().encode(draft).write(to: staging.appending(component: "upload.json"))
        try manager.moveItem(at: staging, to: directory)
        return draft
    }
}
