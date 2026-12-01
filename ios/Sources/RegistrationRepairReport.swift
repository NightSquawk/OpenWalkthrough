import CryptoKit
import Foundation
import simd

/// Provenance of the poses used for fusion. Camera transforms are column-major ARKit matrices.
nonisolated enum RegistrationRepair {
    static let evidenceVersion = RegistrationLocation.solverRevision
    enum Failure: Error { case invalidSource, invalidReport, limit }
    enum EventState: String, Codable { case confirmed, unverified, corroborated }
    enum SegmentState: String, Codable { case original, corrected, quarantined }
    enum LiveCheckpoint: String, Codable { case confirmed, pendingVerification, unconfirmed, unverifiable }
    struct Event: Codable {
        let previousFrameID, currentFrameID: Int
        let state: EventState
        let inlierCount: Int
        let savedResidualMeters, measuredResidualMeters: Float?
        var liveCheckpoint: LiveCheckpoint? = nil
    }
    struct Segment: Codable {
        let firstFrameID, lastFrameID: Int
        let firstTimestamp, lastTimestamp: Double
        let state: SegmentState
        let worldCorrection: [Float]
    }
    struct Revisit: Codable {
        let previousFrameID, currentFrameID, inlierCount: Int
        let savedResidualMeters, measuredResidualMeters: Float
        var separationSeconds: Double? = nil
        var heldFrameIDs: [Int]? = nil
        var disagrees: Bool { savedResidualMeters > max(0.12, measuredResidualMeters * 4) }
    }
    struct Report: Codable {
        let version: Int
        let sourceIdentity: String
        let events: [Event]
        let segments: [Segment]
        let revisits: [Revisit]
        var confirmedJumpCount: Int { events.filter { $0.state == .confirmed }.count }
        var correctedFrameCount: Int { count(.corrected) }
        var excludedFrameCount: Int { count(.quarantined) }
        private func count(_ state: SegmentState) -> Int {
            segments.filter { $0.state == state }.reduce(0) { $0 + $1.lastFrameID - $1.firstFrameID + 1 }
        }
        private func segment(id: Int) -> Segment? {
            var lo = 0
            var hi = segments.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if segments[mid].lastFrameID < id { lo = mid + 1 } else { hi = mid }
            }
            guard lo < segments.count else { return nil }
            return id >= segments[lo].firstFrameID ? segments[lo] : nil
        }
        func mayAdmit(id: Int) -> Bool {
            guard let s = segment(id: id) else { return false }
            return s.state != .quarantined
        }
        func admittedPose(id: Int, timestamp: Double, cameraToWorld: [Float]) -> [Float]? {
            guard let s = segment(id: id), timestamp >= s.firstTimestamp, timestamp <= s.lastTimestamp,
                s.state != .quarantined, let pose = RegistrationRepair.matrix(cameraToWorld)
            else { return nil }
            if s.state == .original { return cameraToWorld }
            guard let correction = RegistrationRepair.matrix(s.worldCorrection) else { return nil }
            return RegistrationRepair.values(correction * pose)
        }
        func admittedRecord(_ record: RGBDKeyframe) -> RGBDKeyframe? {
            guard
                let pose = admittedPose(id: record.id, timestamp: record.timestamp, cameraToWorld: record.cameraToWorld)
            else { return nil }
            if pose == record.cameraToWorld { return record }
            var adjusted = record
            adjusted.cameraToWorld = pose
            return adjusted
        }
        func save(to url: URL) throws {
            try validate()
            try JSONEncoder().encode(self).write(to: url, options: .atomic)
        }
        static func load(from url: URL, raw: URL) throws -> Self? {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
            guard size <= 16 * 1024 * 1024 else { throw Failure.limit }
            let report = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
            try report.validate()
            let checked = try RegistrationRepair.source(raw)
            guard report.sourceIdentity == checked.identity else { throw Failure.invalidSource }
            var next = 0
            for segment in report.segments {
                for id in segment.firstFrameID...segment.lastFrameID {
                    guard next < checked.files.count, checked.files[next].0 == id else { throw Failure.invalidReport }
                    next += 1
                }
            }
            guard next == checked.files.count else { throw Failure.invalidReport }
            return report
        }
        private func validate() throws {
            guard version == 1, sourceIdentity.count == 64, sourceIdentity.allSatisfy(\.isHexDigit),
                segments.count <= 100_000,
                events.count <= 100_000, revisits.count <= 32
            else { throw Failure.invalidReport }
            var eventID = -1
            for e in events {
                guard e.currentFrameID > eventID, e.previousFrameID < e.currentFrameID, e.previousFrameID >= 0,
                    (0...10_000).contains(e.inlierCount),
                    [e.savedResidualMeters, e.measuredResidualMeters].compactMap({ $0 }).allSatisfy({
                        $0.isFinite && $0 >= 0
                    }),
                    e.state == .unverified
                        || (e.inlierCount > 0 && e.savedResidualMeters != nil && e.measuredResidualMeters != nil)
                else { throw Failure.invalidReport }
                eventID = e.currentFrameID
            }
            guard
                revisits.allSatisfy({ r in
                    (r.separationSeconds.map { $0.isFinite && $0 >= 0 } ?? true)
                        && (r.heldFrameIDs.map { ids in
                            ids.count <= 5 && ids == Array(Set(ids)).sorted() && ids.contains(r.currentFrameID)
                                && ids.allSatisfy { $0 >= 0 && !mayAdmit(id: $0) }
                        } ?? true)
                        && r.currentFrameID > r.previousFrameID && r.previousFrameID >= 0
                        && (1...10_000).contains(r.inlierCount) && r.savedResidualMeters.isFinite
                        && r.savedResidualMeters >= 0 && r.measuredResidualMeters.isFinite
                        && r.measuredResidualMeters >= 0
                })
            else { throw Failure.invalidReport }
            var previous = -1
            var previousTime = -Double.infinity
            for s in segments {
                guard s.firstFrameID > previous, s.firstFrameID <= s.lastFrameID, s.lastFrameID < 10_000_000,
                    s.firstTimestamp.isFinite, s.firstTimestamp > previousTime, s.lastTimestamp.isFinite,
                    s.lastTimestamp >= s.firstTimestamp, RegistrationRepair.matrix(s.worldCorrection) != nil,
                    s.state == .corrected || s.worldCorrection == RegistrationRepair.identity
                else { throw Failure.invalidReport }
                previous = s.lastFrameID
                previousTime = s.lastTimestamp
            }
        }
    }

    static let identity = values(matrix_identity_float4x4)
    static func values(_ m: simd_float4x4) -> [Float] { (0..<4).flatMap { c in (0..<4).map { m[c][$0] } } }
    static func matrix(_ a: [Float]) -> simd_float4x4? {
        guard a.count == 16, a.allSatisfy(\.isFinite), abs(a[3]) < 0.001, abs(a[7]) < 0.001,
            abs(a[11]) < 0.001, abs(a[15] - 1) < 0.001
        else { return nil }
        let x = SIMD3(a[0], a[1], a[2])
        let y = SIMD3(a[4], a[5], a[6])
        let z = SIMD3(a[8], a[9], a[10])
        guard abs(simd_length_squared(x) - 1) < 0.005, abs(simd_length_squared(y) - 1) < 0.005,
            abs(simd_length_squared(z) - 1) < 0.005, abs(simd_dot(x, y)) < 0.005, abs(simd_dot(x, z)) < 0.005,
            abs(simd_dot(y, z)) < 0.005, simd_dot(simd_cross(x, y), z) > 0.995,
            max(abs(a[12]), abs(a[13]), abs(a[14])) < 100_000
        else { return nil }
        return simd_float4x4(SIMD4(x, 0), SIMD4(y, 0), SIMD4(z, 0), SIMD4(a[12], a[13], a[14], 1))
    }

    /// Bind the result to the committed RGB-D files, final mesh and any live boundary. All inputs
    /// are local immutable capture artifacts. Resource metadata lets us avoid rereading GB of images.
    static func source(_ raw: URL) throws -> (identity: String, files: [(Int, URL)]) {
        try autoreleasepool { try inventory(in: raw) }
    }

    private static func inventory(in raw: URL) throws -> (identity: String, files: [(Int, URL)]) {
        let fm = FileManager.default
        let dir = raw.deletingLastPathComponent()
        let keys: Set<URLResourceKey> = [
            .fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey,
        ]
        try Task.checkCancellation()
        let urls = try fm.contentsOfDirectory(at: raw, includingPropertiesForKeys: Array(keys))
        guard urls.count <= 600_000 else { throw Failure.limit }
        var hash = SHA256()
        // A result made with earlier mask or checkpoint handling needs to be recomputed.
        hash.update(data: Data("OpenWalkthrough registration evidence v\(evidenceVersion)\n".utf8))
        var records: [(Int, URL)] = []
        var attributes = Data()
        func append(_ url: URL, name: String) throws {
            let v = try url.resourceValues(forKeys: keys)
            guard v.isRegularFile == true, v.isSymbolicLink != true, let size = v.fileSize,
                let date = v.contentModificationDate
            else { throw Failure.invalidSource }
            attributes.append(
                contentsOf: "\(name)\u{0}\(size):\(date.timeIntervalSince1970.bitPattern)\n".utf8)
            if attributes.count >= 65_536 {
                hash.update(data: attributes)
                attributes.removeAll(keepingCapacity: true)
            }
        }
        let named = try urls.enumerated().map { i, url in
            if i.isMultiple(of: 256) { try Task.checkCancellation() }
            return (name: url.lastPathComponent, url: url)
        }.sorted { $0.name < $1.name }
        for (i, entry) in named.enumerated() {
            if i.isMultiple(of: 256) { try Task.checkCancellation() }
            let (name, url) = entry
            if name.hasPrefix(".") { continue }
            try append(url, name: name)
            guard name.hasSuffix(".json") else { continue }
            let stem = name.dropLast(5)
            guard !stem.isEmpty, stem.utf8.allSatisfy({ (48...57).contains($0) }) else { continue }
            guard let id = Int(stem), (0..<10_000_000).contains(id) else { throw Failure.invalidSource }
            records.append((id, url))
        }
        for name in ["Room.obj", "LiveRegistrationBoundary.json"] {
            let url = dir.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) { try append(url, name: name) }
        }
        records.sort { $0.0 < $1.0 }
        guard records.count <= 100_000, !zip(records, records.dropFirst()).contains(where: { $0.0 == $1.0 }) else {
            throw Failure.invalidSource
        }
        hash.update(data: attributes)
        return (hash.finalize().map { String(format: "%02x", $0) }.joined(), records)
    }
}
