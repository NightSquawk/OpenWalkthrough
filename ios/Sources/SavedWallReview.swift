import CryptoKit
import Foundation
import SwiftUI

enum SavedWallReview: Sendable {
    case checking, unavailable, reviewed([String: WallRescanReason])

    private struct CacheEntry: Codable {
        let version: Int
        let planHash: Data
        let meshBytes: Int
        let meshDate: Date
        let flags: [String: WallRescanReason]
    }

    static func load(for scan: SavedScan) async throws -> Self {
        guard let plan = scan.floorPlan else { return .unavailable }
        let mesh = scan.meshURL
        let cache = URL.cachesDirectory.appending(path: "WallReviews", directoryHint: .isDirectory)
            .appending(path: "\(scan.id.uuidString).json")
        let work = Task.detached(priority: .utility) { () throws -> Self in
            let info = try mesh.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            guard let bytes = info.fileSize, bytes > 0, let date = info.contentModificationDate else {
                return .unavailable
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let hash = Data(SHA256.hash(data: try encoder.encode(plan)))
            if let data = try? Data(contentsOf: cache), let entry = try? JSONDecoder().decode(CacheEntry.self, from: data),
               entry.version == 1, entry.planHash == hash, entry.meshBytes == bytes, entry.meshDate == date {
                return .reviewed(entry.flags)
            }
            let flags = try WallRescanAnalysis.flags(for: plan, meshURL: mesh)
            try Task.checkCancellation()
            let entry = CacheEntry(version: 1, planHash: hash, meshBytes: bytes, meshDate: date, flags: flags)
            try? FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? encoder.encode(entry) { try? data.write(to: cache, options: .atomic) }
            return .reviewed(flags)
        }
        do {
            let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            try Task.checkCancellation()
            return result
        } catch {
            try Task.checkCancellation()
            return .unavailable
        }
    }

    /// The LiDAR evidence describes the originally measured outline. Match both identity
    /// and geometry before placing the flag on a manually edited version.
    func flags(in plan: FloorPlan?, original: FloorPlan?) -> [String: WallRescanReason] {
        guard case let .reviewed(flags) = self, !flags.isEmpty, let plan, let original else { return [:] }
        var measured: [String: [CGPoint]] = [:]
        for (feature, id) in zip(original.features, original.referenceIDs) where feature.kind == .wall {
            if let id, flags[id] != nil { measured[id] = feature.outline }
        }
        var visible: [String: WallRescanReason] = [:]
        for (feature, id) in zip(plan.features, plan.referenceIDs) where feature.kind == .wall {
            if let id, measured[id] == feature.outline { visible[id] = flags[id] }
        }
        return visible
    }
}

struct WallRescanGuide: View {
    let review: SavedWallReview
    let flags: [String: WallRescanReason]
    var visibleInVersion: Int? = nil

    var body: some View {
        switch review {
        case .checking:
            ProgressView("Checking wall geometry…").font(.footnote)
        case .unavailable:
            Text("Measured wall geometry unavailable for this scan.").font(.footnote).foregroundStyle(.secondary)
        case let .reviewed(all):
            if !flags.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Walls to rescan", systemImage: "viewfinder").font(.headline)
                    let groups = Dictionary(grouping: flags, by: \.value)
                    ForEach(groups.keys.sorted { $0.rawValue < $1.rawValue }, id: \.self) { reason in
                        let ids = (groups[reason] ?? []).map(\.key).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                        Text(ids.joined(separator: ", ")).font(.subheadline.bold())
                        Text(reason.explanation + " " + reason.guidance).font(.footnote)
                    }
                }.accessibilityElement(children: .combine)
            }
            if (visibleInVersion ?? flags.count) < all.count {
                Text("Open Original scan to see rescan flags for walls moved or hidden in this version.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}
