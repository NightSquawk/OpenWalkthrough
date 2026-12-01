import Foundation

/// Last durable RGB-D pair in the pre-jump coordinate system for this segment.
struct LiveRegistrationBoundary: Codable, Equatable, Sendable {
    static let filename = "LiveRegistrationBoundary.json"
    let version: Int
    let lastTrustedFrameID: Int
    let firstSuspectFrameID: Int
    let previousTimestamp: Double
    let currentTimestamp: Double
    struct Evidence: Codable, Equatable, Sendable {
        let inlierCount: Int
        let fittedResidualMeters: Float
        let savedResidualMeters: Float

        var confirmsJump: Bool {
            inlierCount >= 12 && fittedResidualMeters.isFinite && (0...0.045).contains(fittedResidualMeters)
                && savedResidualMeters.isFinite && savedResidualMeters > max(0.13, fittedResidualMeters * 4)
        }
    }
    var evidence: Evidence? = nil
    // The candidate is written before its independent fit starts. After a process kill its
    // prefix remains usable even if the verdict never reached disk.
    var pendingVerification: Bool? = nil

    private func validate() throws {
        if let evidence {
            guard evidence.inlierCount > 0, evidence.fittedResidualMeters.isFinite, evidence.fittedResidualMeters >= 0,
                  evidence.savedResidualMeters.isFinite, evidence.savedResidualMeters >= 0 else { throw CocoaError(.fileReadCorruptFile) }
        }
        guard version == 1, lastTrustedFrameID >= 0, firstSuspectFrameID < 10_000_000,
              firstSuspectFrameID > lastTrustedFrameID, firstSuspectFrameID - lastTrustedFrameID == 1,
              previousTimestamp.isFinite, previousTimestamp >= 0, currentTimestamp.isFinite,
              currentTimestamp > previousTimestamp else { throw CocoaError(.fileReadCorruptFile) }
    }

    static func read(in directory: URL) throws -> Self? {
        let url = directory.appendingPathComponent(filename)
        let file: FileHandle
        do { file = try FileHandle(forReadingFrom: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
        defer { try? file.close() }
        let data = try file.read(upToCount: 4097) ?? Data()
        guard !data.isEmpty, data.count <= 4096 else { throw CocoaError(.fileReadCorruptFile) }
        let boundary = try JSONDecoder().decode(Self.self, from: data)
        try boundary.validate()
        return boundary
    }

    func write(in directory: URL) throws {
        try validate()
        try JSONEncoder().encode(self).write(to: directory.appendingPathComponent(Self.filename), options: .atomic)
    }
}
